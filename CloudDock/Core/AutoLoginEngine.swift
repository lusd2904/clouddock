import Foundation
import Security
import LocalAuthentication
import WebKit

/// 单个云应用或全局规则登录密码的 iOS Keychain 加密存储（不落盘到明文数据库）
enum AutoLoginCredentialStore {
    private static let service = "com.clouddock.autologin.password"

    @discardableResult
    static func savePassword(_ password: String, for appId: String) -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: appId
        ]
        SecItemDelete(query as CFDictionary)
        guard !password.isEmpty else { return true }
        var attrs = query
        attrs[kSecValueData as String] = Data(password.utf8)
        attrs[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let status = SecItemAdd(attrs as CFDictionary, nil)
        return status == errSecSuccess
    }

    static func readPassword(for appId: String) -> String {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: appId,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data,
              let str = String(data: data, encoding: .utf8) else {
            return ""
        }
        return str
    }

    @discardableResult
    static func deletePassword(for appId: String) -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: appId
        ]
        let status = SecItemDelete(query as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }
}

struct AutoLoginPayload {
    let appId: String
    let appName: String
    let username: String
    let password: String
    let autoSubmit: Bool
    let requireBiometrics: Bool
    let userSelector: String?
    let passSelector: String?
    let submitSelector: String?
}

enum AutoLoginOutcome: String {
    case submitted = "submitted"
    case filledOnly = "filled_only"
    case filledNeedCaptcha = "filled_need_captcha"
    case noLoginForm = "no_login_form"
    case cancelled = "cancelled"
    case throttled = "throttled"
}

/// 智能自动填表与登录脚本引擎（v2.1 强化版）
/// - 全局 `AutoLoginRule` 优先于老单应用配置，并向后兼容
/// - 按 `appId` 维护取消令牌，彻底杜绝 SPA 多次导航触发双弹 FaceID
/// - 完整支持同源 `iframe.contentDocument` 遍历 + React `_valueTracker` + 提交按钮 `disabled` 检测
/// - 支持退后台清空生物识别会话缓存 (`clearBiometricUnlockCache`)
@MainActor
final class AutoLoginEngine {
    /// 注入网页的轻量辅助脚本：移除阻碍系统密码器弹出的 `autocomplete="off"`，
    /// 自动补全 `username` / `current-password` 语义，让 WKWebView 原生唤起 iOS 系统密码 App
    static func makeSystemPasswordCompatScript() -> WKUserScript {
        let source = """
        (function() {
          const patchDoc = (doc) => {
            if (!doc) return;
            const pwdInputs = doc.querySelectorAll('input[type="password"]');
            if (!pwdInputs.length) return;
            const userHintRe = /(user|account|login|email|mail|phone|mobile|name|uid|账|户|名|手机|邮)/i;
            const captchaHintRe = /(captcha|verify|vcode|sms|otp|code|验证|图形|动态码)/i;

            pwdInputs.forEach(pwd => {
              if (!pwd.getAttribute('autocomplete') || pwd.getAttribute('autocomplete') === 'off' || pwd.getAttribute('autocomplete') === 'new-password') {
                pwd.setAttribute('autocomplete', 'current-password');
              }
              const form = pwd.closest('form');
              if (form && form.getAttribute('autocomplete') === 'off') {
                form.setAttribute('autocomplete', 'on');
              }
              const scope = form || pwd.parentElement?.parentElement?.parentElement || doc;
              const candidates = Array.from(scope.querySelectorAll('input')).filter(el => {
                if (el === pwd) return false;
                const t = (el.type || 'text').toLowerCase();
                return ['text', 'email', 'tel', 'search', ''].includes(t);
              });
              const userInput = candidates.find(el => {
                const meta = [el.name, el.id, el.placeholder, el.getAttribute('aria-label')].join(' ');
                return userHintRe.test(meta) && !captchaHintRe.test(meta);
              }) || candidates.find(el => {
                const meta = [el.name, el.id, el.placeholder].join(' ');
                return !captchaHintRe.test(meta);
              });
              if (userInput && (!userInput.getAttribute('autocomplete') || userInput.getAttribute('autocomplete') === 'off')) {
                userInput.setAttribute('autocomplete', 'username');
              }
            });
          };

          const patchAll = () => {
            patchDoc(document);
            try {
              document.querySelectorAll('iframe').forEach(f => {
                try { if (f.contentDocument) patchDoc(f.contentDocument); } catch (_) {}
              });
            } catch (_) {}
          };

          if (document.readyState === 'loading') {
            document.addEventListener('DOMContentLoaded', patchAll);
          } else {
            patchAll();
          }
          const observer = new MutationObserver(() => patchAll());
          observer.observe(document.documentElement, { childList: true, subtree: true });
          setTimeout(() => observer.disconnect(), 15000);
        })();
        """
        return WKUserScript(source: source, injectionTime: .atDocumentEnd, forMainFrameOnly: false)
    }

    /// 记录最近一次自动提交时间，防止登录失败后无限循环重试
    private var lastSubmitAttempt: [String: (urlKey: String, date: Date)] = [:]
    /// 记录本会话已通过 FaceID 授权的应用，避免同一会话反复弹窗
    private var unlockedSessionApps: Set<String> = []
    /// 按 appId 维护进行中的自动登录任务取消令牌，防 SPA 多次触发双弹 FaceID
    private var activeTasks: [String: Task<Void, Never>] = [:]
    private let cooldownSeconds: TimeInterval = 30

    func resetCooldown(for appId: String) {
        lastSubmitAttempt.removeValue(forKey: appId)
        cancelPending(for: appId)
    }

    func cancelPending(for appId: String) {
        activeTasks[appId]?.cancel()
        activeTasks.removeValue(forKey: appId)
    }

    /// App 退后台或触发隐私锁时调用，清空生物识别免重验缓存
    func clearBiometricUnlockCache() {
        unlockedSessionApps.removeAll()
    }

    /// 托管式触发自动登录：自动取消同一 appId 尚未完成的上一次探测/鉴权任务，杜绝双弹 FaceID
    func scheduleAutoLogin(
        for app: CloudApp,
        matchedRule: AutoLoginRule? = nil,
        in webView: WKWebView,
        manualTrigger: Bool = false,
        onCompleted: ((AutoLoginOutcome) -> Void)? = nil
    ) {
        cancelPending(for: app.id)
        let appId = app.id
        let task = Task { @MainActor [weak self, weak webView] in
            guard let self, let webView else { return }
            defer {
                if self.activeTasks[appId] != nil {
                    self.activeTasks.removeValue(forKey: appId)
                }
            }
            let outcome = await self.attemptAutoLogin(
                for: app,
                matchedRule: matchedRule,
                in: webView,
                manualTrigger: manualTrigger
            )
            if !Task.isCancelled {
                onCompleted?(outcome)
            }
        }
        activeTasks[appId] = task
    }

    /// 直接把显式账密注入当前网页表单并登录
    func fillWithExplicitCredentials(
        app: CloudApp,
        username: String,
        password: String,
        autoSubmit: Bool,
        in webView: WKWebView
    ) async -> AutoLoginOutcome {
        let payload = AutoLoginPayload(
            appId: app.id,
            appName: app.name,
            username: username,
            password: password,
            autoSubmit: autoSubmit,
            requireBiometrics: false,
            userSelector: app.autoLoginUserSelector,
            passSelector: app.autoLoginPassSelector,
            submitSelector: app.autoLoginSubmitSelector
        )
        let outcome = await executeFillScript(payload: payload, in: webView)
        if outcome == .submitted {
            lastSubmitAttempt[app.id] = (urlKey: Self.normalizedPageKey(webView.url), date: Date())
        }
        return outcome
    }

    func attemptAutoLogin(
        for app: CloudApp,
        matchedRule: AutoLoginRule? = nil,
        in webView: WKWebView,
        manualTrigger: Bool = false
    ) async -> AutoLoginOutcome {
        // 优先级调整：全局 AutoLoginRule 优先于老单应用配置（同时向后兼容）
        let useGlobalRule = (matchedRule?.isEnabled == true)
        let useAppConfig = !useGlobalRule && app.autoLoginEnabled
        guard useGlobalRule || useAppConfig else { return .noLoginForm }

        let username: String
        let password: String
        let autoSubmit: Bool
        let requireBiometrics: Bool
        let userSelector: String?
        let passSelector: String?
        let submitSelector: String?

        if useGlobalRule, let rule = matchedRule {
            username = rule.username.trimmingCharacters(in: .whitespacesAndNewlines)
            password = AutoLoginCredentialStore.readPassword(for: rule.keychainAccountKey)
            autoSubmit = rule.autoSubmit
            requireBiometrics = rule.requireBiometrics
            userSelector = rule.userSelector
            passSelector = rule.passSelector
            submitSelector = rule.submitSelector
        } else if useAppConfig {
            username = (app.autoLoginUsername ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            password = AutoLoginCredentialStore.readPassword(for: app.id)
            autoSubmit = app.autoLoginAutoSubmit
            requireBiometrics = app.autoLoginRequireBiometrics
            userSelector = app.autoLoginUserSelector
            passSelector = app.autoLoginPassSelector
            submitSelector = app.autoLoginSubmitSelector
        } else {
            return .noLoginForm
        }
        guard !username.isEmpty || !password.isEmpty else { return .noLoginForm }

        let urlKey = Self.normalizedPageKey(webView.url)

        // 自动触发时检查 30 秒防死循环冷却（手动点击「立即填充」不受冷却限制）
        if !manualTrigger, let prev = lastSubmitAttempt[app.id] {
            if prev.urlKey == urlKey && Date().timeIntervalSince(prev.date) < cooldownSeconds {
                return .throttled
            }
        }

        // 先探测页面（含同源 iframe）是否真的存在可见登录密码框，避免在已登录首页误弹 FaceID
        let hasForm = await waitForLoginForm(
            in: webView,
            passSelector: passSelector,
            timeoutSeconds: manualTrigger ? 1.5 : 4.5
        )
        guard !Task.isCancelled else { return .cancelled }
        guard hasForm else { return .noLoginForm }

        // 若开启了 FaceID 保护且本会话尚未解锁，先验证身份
        if requireBiometrics && !unlockedSessionApps.contains(app.id) {
            let ok = await authenticateBiometrics(appName: app.name)
            guard !Task.isCancelled else { return .cancelled }
            guard ok else { return .cancelled }
            unlockedSessionApps.insert(app.id)
        }

        guard !Task.isCancelled else { return .cancelled }

        let payload = AutoLoginPayload(
            appId: app.id,
            appName: app.name,
            username: username,
            password: password,
            autoSubmit: autoSubmit,
            requireBiometrics: requireBiometrics,
            userSelector: userSelector,
            passSelector: passSelector,
            submitSelector: submitSelector
        )

        let outcome = await executeFillScript(payload: payload, in: webView)
        if outcome == .submitted {
            lastSubmitAttempt[app.id] = (urlKey: Self.normalizedPageKey(webView.url), date: Date())
        }
        return outcome
    }

    private func waitForLoginForm(
        in webView: WKWebView,
        passSelector: String?,
        timeoutSeconds: TimeInterval
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        let selectorJSON = Self.jsString(passSelector ?? "")

        let probeJS = """
        (function() {
          const customSel = \(selectorJSON);
          const collectDocs = (rootDoc) => {
            const list = [rootDoc];
            try {
              const frames = rootDoc.querySelectorAll('iframe');
              for (const f of frames) {
                try {
                  if (f.contentDocument) list.push(f.contentDocument);
                } catch (_) {}
              }
            } catch (_) {}
            return list;
          };
          const isVisible = (el) => {
            if (!el || el.disabled || el.readOnly) return false;
            const win = el.ownerDocument?.defaultView || window;
            const style = win.getComputedStyle(el);
            if (style.display === 'none' || style.visibility === 'hidden' || parseFloat(style.opacity) === 0) return false;
            const rect = el.getBoundingClientRect();
            return rect.width > 12 && rect.height > 12;
          };
          for (const doc of collectDocs(document)) {
            if (customSel) {
              try {
                const customEl = doc.querySelector(customSel);
                if (isVisible(customEl)) return true;
              } catch (_) {}
            }
            const pwdInputs = Array.from(doc.querySelectorAll('input[type="password"]'));
            if (pwdInputs.some(isVisible)) return true;
          }
          return false;
        })();
        """

        while Date() < deadline {
            if Task.isCancelled { return false }
            if let found = try? await webView.evaluateJavaScript(probeJS) as? Bool, found {
                return true
            }
            try? await Task.sleep(nanoseconds: 300_000_000)
        }
        return false
    }

    private func executeFillScript(payload: AutoLoginPayload, in webView: WKWebView) async -> AutoLoginOutcome {
        let js = """
        (function() {
          const username = \(Self.jsString(payload.username));
          const password = \(Self.jsString(payload.password));
          const autoSubmit = \(payload.autoSubmit ? "true" : "false");
          const customUserSel = \(Self.jsString(payload.userSelector ?? ""));
          const customPassSel = \(Self.jsString(payload.passSelector ?? ""));
          const customSubmitSel = \(Self.jsString(payload.submitSelector ?? ""));

          const collectDocs = (rootDoc) => {
            const list = [rootDoc];
            try {
              const frames = rootDoc.querySelectorAll('iframe');
              for (const f of frames) {
                try {
                  if (f.contentDocument) list.push(f.contentDocument);
                } catch (_) {}
              }
            } catch (_) {}
            return list;
          };

          const isVisible = (el) => {
            if (!el || el.disabled || el.readOnly) return false;
            const win = el.ownerDocument?.defaultView || window;
            const style = win.getComputedStyle(el);
            if (style.display === 'none' || style.visibility === 'hidden' || parseFloat(style.opacity) === 0) return false;
            const rect = el.getBoundingClientRect();
            return rect.width > 12 && rect.height > 12;
          };

          const isButtonEnabled = (el) => {
            if (!el) return false;
            if (el.disabled === true) return false;
            if (el.getAttribute('aria-disabled') === 'true') return false;
            if (el.classList && (el.classList.contains('is-disabled') || el.classList.contains('disabled') || el.classList.contains('ant-btn-disabled'))) return false;
            return true;
          };

          const setNativeValue = (el, val) => {
            if (!el) return;
            const win = el.ownerDocument?.defaultView || window;
            el.focus();
            const prevValue = el.value;
            const proto = Object.getPrototypeOf(el);
            const desc = Object.getOwnPropertyDescriptor(proto, 'value')
              || Object.getOwnPropertyDescriptor(win.HTMLInputElement.prototype, 'value');
            if (desc && desc.set) {
              desc.set.call(el, val);
            } else {
              el.value = val;
            }
            // React 16/17/18/19 受控组件 _valueTracker 兼容
            try {
              if (el._valueTracker && typeof el._valueTracker.setValue === 'function') {
                el._valueTracker.setValue(prevValue === val ? '' : prevValue);
              }
            } catch (_) {}
            el.dispatchEvent(new Event('input', { bubbles: true }));
            el.dispatchEvent(new Event('change', { bubbles: true }));
            try {
              el.dispatchEvent(new InputEvent('input', { bubbles: true, inputType: 'insertText', data: val }));
            } catch (_) {}
            el.dispatchEvent(new Event('blur', { bubbles: true }));
          };

          // 1. 遍历主文档及所有同源 iframe 定位密码框
          let targetDoc = null;
          let passInput = null;
          for (const doc of collectDocs(document)) {
            let candidate = null;
            if (customPassSel) {
              try { candidate = doc.querySelector(customPassSel); } catch (_) {}
            }
            if (!isVisible(candidate)) {
              candidate = Array.from(doc.querySelectorAll('input[type="password"]')).find(isVisible) || null;
            }
            if (candidate) {
              targetDoc = doc;
              passInput = candidate;
              break;
            }
          }
          if (!passInput || !targetDoc) return 'no_login_form';

          const scope = passInput.closest('form') || passInput.parentElement?.parentElement?.parentElement || targetDoc;

          // 2. 定位账号框
          let userInput = null;
          if (customUserSel) {
            try { userInput = targetDoc.querySelector(customUserSel); } catch (_) {}
          }
          if (!isVisible(userInput)) {
            const candidates = Array.from(scope.querySelectorAll('input')).filter(el => {
              if (el === passInput || !isVisible(el)) return false;
              const t = (el.type || 'text').toLowerCase();
              return ['text', 'email', 'tel', 'search', ''].includes(t);
            });
            const userHintRe = /(user|account|login|email|mail|phone|mobile|name|uid|账|户|名|手机|邮)/i;
            const captchaHintRe = /(captcha|verify|vcode|sms|otp|code|验证|图形|动态码)/i;

            userInput = candidates.find(el => {
              const meta = [el.name, el.id, el.placeholder, el.autocomplete, el.getAttribute('aria-label')].join(' ');
              return userHintRe.test(meta) && !captchaHintRe.test(meta);
            }) || candidates.find(el => {
              const meta = [el.name, el.id, el.placeholder].join(' ');
              return !captchaHintRe.test(meta);
            }) || null;

            if (!userInput) {
              const allInputs = Array.from(targetDoc.querySelectorAll('input')).filter(isVisible);
              const pwdIdx = allInputs.indexOf(passInput);
              for (let i = pwdIdx - 1; i >= 0; i--) {
                const el = allInputs[i];
                const t = (el.type || 'text').toLowerCase();
                const meta = [el.name, el.id, el.placeholder].join(' ');
                if (['text', 'email', 'tel', 'search', ''].includes(t) && !captchaHintRe.test(meta)) {
                  userInput = el;
                  break;
                }
              }
            }
          }

          // 3. 检测可见验证码输入框
          const captchaRe = /(captcha|verify|vcode|checkcode|图形|验证码)/i;
          const captchaInput = Array.from(scope.querySelectorAll('input')).find(el => {
            if (el === userInput || el === passInput || !isVisible(el)) return false;
            const meta = [el.name, el.id, el.placeholder, el.getAttribute('aria-label')].join(' ');
            return captchaRe.test(meta);
          }) || null;

          // 4. 写入账密
          if (userInput && username) setNativeValue(userInput, username);
          if (passInput && password) setNativeValue(passInput, password);

          if (captchaInput) {
            captchaInput.focus();
            return 'filled_need_captcha';
          }

          if (!autoSubmit) {
            return 'filled_only';
          }

          // 5. 定位登录提交按钮（忽略禁用/忘记密码/注册/第三方登录）
          const submitBtnTextRe = /(登\\s*录|sign\\s*in|log\\s*in|login|立即进入|进\\s*入|入\\s*阁|提\\s*交|确\\s*定|开\\s*启)/i;
          const ignoreBtnTextRe = /(注册|忘记|重置|扫码|微信|钉钉|飞书|github|google|apple|取消|获取验证码|发送|切换)/i;

          const findSubmitButton = () => {
            let btn = null;
            if (customSubmitSel) {
              try { btn = targetDoc.querySelector(customSubmitSel); } catch (_) {}
            }
            if (!isVisible(btn)) {
              btn = scope.querySelector('button[type="submit"], input[type="submit"]');
            }
            if (!isVisible(btn)) {
              const buttons = Array.from(scope.querySelectorAll('button, [role="button"], a, .el-button--primary, .ant-btn-primary')).filter(isVisible);
              btn = buttons.find(el => {
                const txt = (el.innerText || el.value || el.getAttribute('aria-label') || '').trim();
                return submitBtnTextRe.test(txt) && !ignoreBtnTextRe.test(txt);
              }) || buttons.find(el => {
                const cls = (el.className || '').toString();
                return /primary|submit|login/i.test(cls) && !ignoreBtnTextRe.test(el.innerText || '');
              }) || buttons.find(el => {
                const rect = el.getBoundingClientRect();
                const pwdRect = passInput.getBoundingClientRect();
                return rect.top >= pwdRect.top && rect.width >= 100 && !ignoreBtnTextRe.test(el.innerText || '');
              }) || null;
            }
            return btn;
          };

          // 延迟 180ms 让 Vue/React 响应式校验与按钮解禁完成，再检测 disabled 状态后提交
          setTimeout(() => {
            const submitBtn = findSubmitButton();
            if (submitBtn) {
              if (!isButtonEnabled(submitBtn)) return;
              submitBtn.click();
            } else if (passInput.form) {
              if (typeof passInput.form.requestSubmit === 'function') {
                passInput.form.requestSubmit();
              } else {
                passInput.form.submit();
              }
            } else {
              passInput.dispatchEvent(new KeyboardEvent('keydown', { key: 'Enter', code: 'Enter', keyCode: 13, bubbles: true }));
              passInput.dispatchEvent(new KeyboardEvent('keyup', { key: 'Enter', code: 'Enter', keyCode: 13, bubbles: true }));
            }
          }, 180);

          return 'submitted';
        })();
        """

        guard let raw = try? await webView.evaluateJavaScript(js) as? String,
              let outcome = AutoLoginOutcome(rawValue: raw) else {
            return .noLoginForm
        }
        return outcome
    }

    private func authenticateBiometrics(appName: String) async -> Bool {
        let context = LAContext()
        var err: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &err) else {
            return true
        }
        return (try? await context.evaluatePolicy(
            .deviceOwnerAuthentication,
            localizedReason: "验证身份以自动登录「\(appName)」"
        )) ?? false
    }

    nonisolated static func normalizedPageKey(_ url: URL?) -> String {
        guard let url else { return "" }
        let host = url.host?.lowercased() ?? ""
        let path = url.path
        let query = url.query ?? ""
        let fragment = url.fragment ?? ""
        return "\(host)\(path)?\(query)#\(fragment)"
    }

    private static func jsString(_ value: String) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: [value], options: []),
              let arr = String(data: data, encoding: .utf8),
              arr.count >= 2 else {
            return "\"\""
        }
        return String(arr.dropFirst().dropLast())
    }
}
