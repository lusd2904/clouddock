import Foundation
import WebKit
import UIKit
import LocalAuthentication
import Photos
import Security

/// 防止 WKUserContentController 强引用导致内存泄漏的弱代理
final class WeakScriptMessageHandler: NSObject, WKScriptMessageHandler {
    weak var delegate: WKScriptMessageHandler?

    init(delegate: WKScriptMessageHandler) {
        self.delegate = delegate
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        delegate?.userContentController(userContentController, didReceive: message)
    }
}

/// JSBridge v3.0 宿主能力回调协议（新增能力均提供默认实现，保持向后兼容）
@MainActor
protocol CloudShellBridgeHost: AnyObject {
    func bridgeRequestGoHome()
    func bridgeRequestOpenApp(id: String)
    func bridgeRequestSetThemeColor(appId: String, hex: String)
    func bridgeRequestSetBottomBarMode(appId: String, mode: BottomBarStyle)
    func bridgeRequestScanQR(completion: @escaping (String?) -> Void)

    // MARK: - JSBridge v2.0 新增原生能力
    func bridgeRequestShare(title: String?, text: String?, url: URL?)
    func bridgeRequestNotify(title: String, body: String, delaySeconds: TimeInterval, jumpUrl: String)
    func bridgeRequestSaveImage(image: UIImage, completion: @escaping (Result<Void, Error>) -> Void)
    func bridgeRequestSetScreenKeepOn(appId: String, enabled: Bool)
    func bridgeRequestUpdateWidget(id: String, title: String, template: String, payloadJSON: String, appId: String)
    func bridgeRequestOpenFile(url: URL, filename: String?, appId: String)

    // MARK: - JSBridge v3.0 全硬件原生能力（全部提供默认实现，确保旧宿主零破坏）
    func bridgeRequestCalendarEvent(
        appId: String,
        title: String,
        notes: String?,
        startDate: Date,
        endDate: Date,
        alarmMinutesBefore: Int?,
        completion: @escaping (Result<String, Error>) -> Void
    )
    func bridgeRequestReminder(
        appId: String,
        title: String,
        notes: String?,
        dueDate: Date?,
        completion: @escaping (Result<String, Error>) -> Void
    )
    func bridgeRequestDocumentScan(
        appId: String,
        completion: @escaping (Result<[String: Any], Error>) -> Void
    )
    func bridgeRequestSpeechSpeak(
        appId: String,
        text: String,
        rate: Float?,
        language: String?,
        completion: @escaping (Result<Void, Error>) -> Void
    )
    func bridgeRequestSpeechStop(appId: String)
    func bridgeRequestSpeechListen(
        appId: String,
        language: String?,
        completion: @escaping (Result<String, Error>) -> Void
    )
    func bridgeRequestLocation(
        appId: String,
        completion: @escaping (Result<NativeLocationResult, Error>) -> Void
    )
    func bridgeRequestBatchScanQR(
        appId: String,
        completion: @escaping (Result<[String], Error>) -> Void
    )
    func bridgeRequestBusEmit(appId: String, event: String, payload: Any?)
}

@MainActor
extension CloudShellBridgeHost {
    func bridgeRequestShare(title: String?, text: String?, url: URL?) {}

    func bridgeRequestNotify(title: String, body: String, delaySeconds: TimeInterval, jumpUrl: String) {
        LocalNotificationService.shared.presentNotification(
            title: title,
            body: body,
            jumpUrl: jumpUrl,
            delaySeconds: delaySeconds
        )
    }

    func bridgeRequestSaveImage(image: UIImage, completion: @escaping (Result<Void, Error>) -> Void) {
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
            guard status == .authorized || status == .limited else {
                DispatchQueue.main.async {
                    completion(.failure(NSError(domain: "CloudShellBridge", code: 403, userInfo: [NSLocalizedDescriptionKey: "未授予相册写入权限"])))
                }
                return
            }
            PHPhotoLibrary.shared().performChanges({
                PHAssetChangeRequest.creationRequestForAsset(from: image)
            }) { success, error in
                DispatchQueue.main.async {
                    if success {
                        completion(.success(()))
                    } else {
                        completion(.failure(error ?? NSError(domain: "CloudShellBridge", code: 500, userInfo: [NSLocalizedDescriptionKey: "保存图片到相册失败"])))
                    }
                }
            }
        }
    }

    func bridgeRequestSetScreenKeepOn(appId: String, enabled: Bool) {
        UIApplication.shared.isIdleTimerDisabled = enabled
    }

    func bridgeRequestUpdateWidget(id: String, title: String, template: String, payloadJSON: String, appId: String) {}
    func bridgeRequestOpenFile(url: URL, filename: String?, appId: String) {}

    // MARK: - JSBridge v3.0 默认实现（宿主未覆写时自动走原生硬件底座或安全返回）

    func bridgeRequestCalendarEvent(
        appId: String,
        title: String,
        notes: String?,
        startDate: Date,
        endDate: Date,
        alarmMinutesBefore: Int?,
        completion: @escaping (Result<String, Error>) -> Void
    ) {
        Task { @MainActor in
            do {
                let eventId = try await NativeHardwareBridge.shared.addCalendarEvent(
                    title: title,
                    notes: notes,
                    startDate: startDate,
                    endDate: endDate,
                    alarmMinutesBefore: alarmMinutesBefore
                )
                completion(.success(eventId))
            } catch {
                completion(.failure(error))
            }
        }
    }

    func bridgeRequestReminder(
        appId: String,
        title: String,
        notes: String?,
        dueDate: Date?,
        completion: @escaping (Result<String, Error>) -> Void
    ) {
        Task { @MainActor in
            do {
                let reminderId = try await NativeHardwareBridge.shared.addReminder(
                    title: title,
                    notes: notes,
                    dueDate: dueDate
                )
                completion(.success(reminderId))
            } catch {
                completion(.failure(error))
            }
        }
    }

    func bridgeRequestDocumentScan(
        appId: String,
        completion: @escaping (Result<[String: Any], Error>) -> Void
    ) {
        completion(.failure(NSError(
            domain: "CloudShellBridge",
            code: 501,
            userInfo: [NSLocalizedDescriptionKey: "当前宿主视图未挂载文档扫描器界面"]
        )))
    }

    func bridgeRequestSpeechSpeak(
        appId: String,
        text: String,
        rate: Float?,
        language: String?,
        completion: @escaping (Result<Void, Error>) -> Void
    ) {
        NativeHardwareBridge.shared.speak(
            text: text,
            rate: rate ?? 0.5,
            language: language ?? "zh-CN"
        )
        completion(.success(()))
    }

    func bridgeRequestSpeechStop(appId: String) {
        NativeHardwareBridge.shared.stopSpeaking()
    }

    func bridgeRequestSpeechListen(
        appId: String,
        language: String?,
        completion: @escaping (Result<String, Error>) -> Void
    ) {
        Task { @MainActor in
            do {
                let text = try await NativeHardwareBridge.shared.listenOnce(language: language ?? "zh-CN")
                completion(.success(text))
            } catch {
                completion(.failure(error))
            }
        }
    }

    func bridgeRequestLocation(
        appId: String,
        completion: @escaping (Result<NativeLocationResult, Error>) -> Void
    ) {
        Task { @MainActor in
            do {
                let loc = try await NativeHardwareBridge.shared.fetchCurrentLocation()
                completion(.success(loc))
            } catch {
                completion(.failure(error))
            }
        }
    }

    func bridgeRequestBatchScanQR(
        appId: String,
        completion: @escaping (Result<[String], Error>) -> Void
    ) {
        completion(.failure(NSError(
            domain: "CloudShellBridge",
            code: 501,
            userInfo: [NSLocalizedDescriptionKey: "当前宿主视图未挂载连续扫码界面"]
        )))
    }

    func bridgeRequestBusEmit(appId: String, event: String, payload: Any?) {
        CloudBus.emit(event: event, payload: payload, fromAppId: appId)
    }
}

/// 注入到受信任子应用中的原生能力桥 (`window.CloudShell` v3.0)
/// - 严格校验 `message.frameInfo.isMainFrame` 与受信任 `securityOrigin` 白名单
/// - 全面使用 `JSONSerialization` 安全传参，杜绝 JS 代码注入
/// - v3.0 硬件调用均经过 `AppPermissionManager` 细粒度权限闸门鉴权
@MainActor
final class CloudShellBridge: NSObject, WKScriptMessageHandler {
    static let handlerName = "cloudShell"
    static let version = "3.0.0"

    let appId: String
    let appName: String
    /// 受信任 Origin 白名单（格式：`scheme://host` 或 `scheme://host:port`，全小写）
    nonisolated let allowedOrigins: Set<String>
    weak var webView: WKWebView?
    weak var host: CloudShellBridgeHost?

    init(appId: String, appName: String = "", allowedOrigins: Set<String> = [], host: CloudShellBridgeHost?) {
        self.appId = appId
        self.appName = appName.isEmpty ? appId : appName
        self.allowedOrigins = Set(allowedOrigins.map { $0.lowercased() })
        self.host = host
    }

    /// 根据应用配置自动构造受信任 Origin 白名单（`entryURL`、`lanURL` 及离线包 `clouddock-app://<bundleKey>`）
    static func allowedOrigins(for app: CloudApp) -> Set<String> {
        var origins = Set<String>()
        if let entry = canonicalOrigin(from: app.entryURL) {
            origins.insert(entry)
        }
        if let lan = app.lanURL, let lanOrigin = canonicalOrigin(from: lan) {
            origins.insert(lanOrigin)
        }
        if let bundleKey = app.offlineBundleKey, !bundleKey.isEmpty {
            let cleanKey = OfflineBundleManager.sanitizeKey(bundleKey).lowercased()
            origins.insert("\(LocalAppSchemeHandler.scheme)://\(cleanKey)")
        }
        if app.entryURL.lowercased().hasPrefix("\(LocalAppSchemeHandler.toolScheme)://") {
            origins.insert("\(LocalAppSchemeHandler.toolScheme)://viewer")
            origins.insert("\(LocalAppSchemeHandler.toolScheme)://devbox")
        }
        return origins
    }

    static func canonicalOrigin(from urlString: String) -> String? {
        guard let url = URL(string: urlString.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = url.scheme?.lowercased(),
              let host = url.host?.lowercased(),
              !host.isEmpty else {
            return nil
        }
        if let port = url.port, !isDefaultPort(port, for: scheme) {
            return "\(scheme)://\(host):\(port)"
        }
        return "\(scheme)://\(host)"
    }

    private static func isDefaultPort(_ port: Int, for scheme: String) -> Bool {
        (scheme == "https" && port == 443) || (scheme == "http" && port == 80) || port == 0
    }

    private static func canonicalOrigin(from origin: WKSecurityOrigin) -> String? {
        let scheme = origin.`protocol`.lowercased()
        let host = origin.host.lowercased()
        guard !scheme.isEmpty, !host.isEmpty else { return nil }
        let port = origin.port
        if port > 0 && !isDefaultPort(port, for: scheme) {
            return "\(scheme)://\(host):\(port)"
        }
        return "\(scheme)://\(host)"
    }

    /// 注入前端的轻量 SDK 脚本（文档开始加载时自动注入，appId/appName 使用 JSONSerialization 严格转义）
    static func makeUserScript(appId: String, appName: String) -> WKUserScript {
        let appIdLiteral = jsonStringLiteral(appId)
        let appNameLiteral = jsonStringLiteral(appName)
        let versionLiteral = jsonStringLiteral(version)
        let source = """
        (function() {
          if (window.CloudShell) return;
          const pending = new Map();
          let seq = 1;

          window.__cloudShellResolve = function(id, ok, data, error) {
            const entry = pending.get(id);
            if (!entry) return;
            pending.delete(id);
            if (ok) entry.resolve(data);
            else entry.reject(new Error(error || 'CloudShell 调用失败'));
          };

          function invoke(action, payload) {
            return new Promise((resolve, reject) => {
              const id = 'cs_' + (seq++);
              pending.set(id, { resolve, reject });
              try {
                window.webkit.messageHandlers.cloudShell.postMessage({
                  id,
                  action,
                  payload: payload || {}
                });
              } catch (err) {
                pending.delete(id);
                reject(err);
              }
            });
          }

          window.CloudShell = {
            version: \(versionLiteral),
            appId: \(appIdLiteral),
            appName: \(appNameLiteral),
            isNativeShell: true,
            getInfo: () => invoke('getInfo'),
            haptic: (style = 'medium') => invoke('haptic', { style }),
            goHome: () => invoke('goHome'),
            openApp: (id) => invoke('openApp', { id }),
            setThemeColor: (hex) => invoke('setThemeColor', { hex }),
            setBottomBarMode: (mode) => invoke('setBottomBarMode', { mode }),
            copyText: (text) => invoke('copyText', { text }),
            biometricAuth: (reason = '验证身份以继续操作') => invoke('biometricAuth', { reason }),
            storageSet: (key, value) => invoke('storageSet', { key, value }),
            storageGet: (key) => invoke('storageGet', { key }),
            scanQR: () => invoke('scanQR'),
            fetch: (url, options = {}) => invoke('nativeFetch', { url, ...options }),
            // JSBridge v2.0 新增原生能力
            share: (opts = {}) => invoke('share', opts),
            notify: (opts = {}) => invoke('notify', opts),
            saveImage: (opts = {}) => invoke('saveImage', typeof opts === 'string' ? { base64: opts } : opts),
            setScreenKeepOn: (opts = {}) => invoke('setScreenKeepOn', typeof opts === 'boolean' ? { enabled: opts } : opts),
            updateWidget: (opts = {}) => invoke('updateWidget', opts),
            openFile: (opts = {}) => invoke('openFile', typeof opts === 'string' ? { url: opts } : opts),
            // JSBridge v3.0 全硬件原生能力与跨应用事件总线
            calendar: {
              addEvent: (opts = {}) => invoke('calendar.addEvent', opts),
              addReminder: (opts = {}) => invoke('calendar.addReminder', opts)
            },
            document: {
              scan: (opts = {}) => invoke('document.scan', opts)
            },
            speech: {
              speak: (opts = {}) => invoke('speech.speak', typeof opts === 'string' ? { text: opts } : opts),
              stop: () => invoke('speech.stop'),
              listen: (opts = {}) => invoke('speech.listen', typeof opts === 'string' ? { language: opts } : opts)
            },
            location: {
              getCurrent: (opts = {}) => invoke('location.getCurrent', opts)
            },
            barcode: {
              scanBatch: (opts = {}) => invoke('barcode.scanBatch', opts)
            },
            bus: {
              emit: (event, payload = {}) => invoke('bus.emit', { event, payload }),
              on: (event, handler) => {
                if (typeof handler !== 'function') return () => {};
                const listener = (ev) => {
                  const detail = ev && ev.detail ? ev.detail : {};
                  if (!event || event === '*' || detail.event === event) {
                    try { handler(detail); } catch (_) {}
                  }
                };
                window.addEventListener('cloudshell:bus', listener);
                return () => window.removeEventListener('cloudshell:bus', listener);
              }
            },
            // 废弃能力保持空 noop 兼容老页面不报错
            openSidebar: () => Promise.resolve({ ok: true, deprecated: true }),
            setMenus: () => Promise.resolve({ count: 0, deprecated: true })
          };

          window.dispatchEvent(new CustomEvent('cloudshell:ready', { detail: { version: \(versionLiteral) } }));
        })();
        """
        return WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: true)
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        // 1. 强制校验必须来自主 Frame
        guard message.frameInfo.isMainFrame else {
            return
        }

        // 2. 强制校验 securityOrigin 白名单（防止跳转第三方外链后滥用原生桥）
        let incomingOrigin = Self.canonicalOrigin(from: message.frameInfo.securityOrigin)
        let isAuthorized: Bool
        if let incomingOrigin, !allowedOrigins.isEmpty {
            isAuthorized = allowedOrigins.contains(incomingOrigin)
        } else {
            isAuthorized = false
        }

        guard let body = message.body as? [String: Any],
              let callbackId = body["id"] as? String,
              let action = body["action"] as? String else {
            return
        }

        guard isAuthorized else {
            reject(callbackId: callbackId, error: "当前来源 (\(incomingOrigin ?? "unknown")) 不在受信任 Origin 白名单中，已拒绝桥接调用")
            return
        }

        let payload = body["payload"] as? [String: Any] ?? [:]

        Task { @MainActor [weak self] in
            await self?.handleAction(callbackId: callbackId, action: action, payload: payload)
        }
    }

    private func handleAction(callbackId: String, action: String, payload: [String: Any]) async {
        switch action {
        case "getInfo":
            let device = UIDevice.current
            let info: [String: Any] = [
                "shell": "CloudDock",
                "version": Self.version,
                "appId": appId,
                "systemName": device.systemName,
                "systemVersion": device.systemVersion,
                "model": device.model,
                "idiom": device.userInterfaceIdiom == .pad ? "ipad" : "iphone",
                "timestamp": Int(Date().timeIntervalSince1970 * 1000)
            ]
            resolve(callbackId: callbackId, data: info)

        case "haptic":
            let style = payload["style"] as? String ?? "medium"
            triggerHaptic(style: style)
            resolve(callbackId: callbackId, data: ["ok": true, "style": style])

        case "goHome":
            triggerHaptic(style: "light")
            host?.bridgeRequestGoHome()
            resolve(callbackId: callbackId, data: ["ok": true])

        case "openSidebar":
            resolve(callbackId: callbackId, data: ["ok": true, "deprecated": true])

        case "setMenus":
            resolve(callbackId: callbackId, data: ["count": 0, "deprecated": true])

        case "openApp":
            if let targetId = payload["id"] as? String, !targetId.isEmpty {
                host?.bridgeRequestOpenApp(id: targetId)
                resolve(callbackId: callbackId, data: ["ok": true, "id": targetId])
            } else {
                reject(callbackId: callbackId, error: "缺少目标应用 id")
            }

        case "setThemeColor":
            if let hex = payload["hex"] as? String {
                host?.bridgeRequestSetThemeColor(appId: appId, hex: hex)
                resolve(callbackId: callbackId, data: ["ok": true, "hex": hex])
            } else {
                reject(callbackId: callbackId, error: "缺少 hex 颜色参数")
            }

        case "setBottomBarMode":
            if let raw = payload["mode"] as? String, let mode = BottomBarStyle(rawValue: raw) {
                host?.bridgeRequestSetBottomBarMode(appId: appId, mode: mode)
                resolve(callbackId: callbackId, data: ["ok": true, "mode": raw])
            } else {
                reject(callbackId: callbackId, error: "无效底栏模式，支持 dock / pill / minimal")
            }

        case "copyText":
            let text = payload["text"] as? String ?? ""
            UIPasteboard.general.string = text
            triggerHaptic(style: "success")
            resolve(callbackId: callbackId, data: ["copied": true])

        case "biometricAuth":
            let reason = payload["reason"] as? String ?? "验证身份以继续"
            let result = await performBiometricAuth(reason: reason)
            if result.success {
                resolve(callbackId: callbackId, data: ["authenticated": true, "biometry": result.type])
            } else {
                reject(callbackId: callbackId, error: result.message)
            }

        case "storageSet":
            guard let key = payload["key"] as? String, let value = payload["value"] as? String else {
                reject(callbackId: callbackId, error: "key 与 value 必须为字符串")
                return
            }
            let saved = KeychainStorage.save(service: "com.clouddock.kv.\(appId)", account: key, value: value)
            if saved {
                resolve(callbackId: callbackId, data: ["saved": true, "key": key])
            } else {
                reject(callbackId: callbackId, error: "Keychain 写入失败")
            }

        case "storageGet":
            guard let key = payload["key"] as? String else {
                reject(callbackId: callbackId, error: "缺少 key")
                return
            }
            let value: Any = KeychainStorage.read(service: "com.clouddock.kv.\(appId)", account: key) ?? NSNull()
            let resultDict: [String: Any] = ["key": key, "value": value]
            resolve(callbackId: callbackId, data: resultDict)

        case "scanQR":
            guard let host else {
                reject(callbackId: callbackId, error: "当前宿主不支持扫码")
                return
            }
            host.bridgeRequestScanQR { [weak self] scanned in
                if let scanned, !scanned.isEmpty {
                    self?.resolve(callbackId: callbackId, data: ["code": scanned])
                } else {
                    self?.reject(callbackId: callbackId, error: "用户取消了扫码")
                }
            }

        case "nativeFetch":
            guard let urlString = payload["url"] as? String, let url = URL(string: urlString) else {
                reject(callbackId: callbackId, error: "无效 URL")
                return
            }
            await performNativeFetch(callbackId: callbackId, url: url, payload: payload)

        // MARK: - JSBridge v2.0 新增动作
        case "share":
            let title = payload["title"] as? String
            let text = payload["text"] as? String
            let url = (payload["url"] as? String).flatMap(URL.init(string:))
            guard title != nil || text != nil || url != nil else {
                reject(callbackId: callbackId, error: "至少提供 title、text 或 url 之一")
                return
            }
            host?.bridgeRequestShare(title: title, text: text, url: url)
            resolve(callbackId: callbackId, data: ["ok": true])

        case "notify":
            let title = (payload["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let body = (payload["body"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let delay = (payload["delaySeconds"] as? Double) ?? Double(payload["delaySeconds"] as? Int ?? 0)
            let jumpUrl = (payload["jumpUrl"] as? String) ?? ""
            guard !title.isEmpty || !body.isEmpty else {
                reject(callbackId: callbackId, error: "title 与 body 不能同时为空")
                return
            }
            if let host {
                host.bridgeRequestNotify(title: title.isEmpty ? "提醒" : title, body: body, delaySeconds: max(0, delay), jumpUrl: jumpUrl)
            } else {
                LocalNotificationService.shared.presentNotification(
                    title: title.isEmpty ? "提醒" : title,
                    body: body,
                    jumpUrl: jumpUrl,
                    delaySeconds: max(0, delay)
                )
            }
            resolve(callbackId: callbackId, data: ["ok": true, "delaySeconds": max(0, delay)])

        case "saveImage":
            guard let rawBase64 = payload["base64"] as? String, !rawBase64.isEmpty else {
                reject(callbackId: callbackId, error: "缺少 base64 图片数据")
                return
            }
            let cleaned: String
            if let comma = rawBase64.firstIndex(of: ",") {
                cleaned = String(rawBase64[rawBase64.index(after: comma)...])
            } else {
                cleaned = rawBase64
            }
            guard let data = Data(base64Encoded: cleaned, options: .ignoreUnknownCharacters),
                  data.count <= 20 * 1024 * 1024,
                  let image = UIImage(data: data) else {
                reject(callbackId: callbackId, error: "无效的图片 Base64 数据或超出 20MB 限制")
                return
            }
            let completion: (Result<Void, Error>) -> Void = { [weak self] result in
                switch result {
                case .success:
                    self?.triggerHaptic(style: "success")
                    self?.resolve(callbackId: callbackId, data: ["saved": true])
                case .failure(let err):
                    self?.reject(callbackId: callbackId, error: err.localizedDescription)
                }
            }
            if let host {
                host.bridgeRequestSaveImage(image: image, completion: completion)
            } else {
                PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
                    guard status == .authorized || status == .limited else {
                        DispatchQueue.main.async {
                            completion(.failure(NSError(domain: "CloudShellBridge", code: 403, userInfo: [NSLocalizedDescriptionKey: "未授予相册写入权限"])))
                        }
                        return
                    }
                    PHPhotoLibrary.shared().performChanges({
                        PHAssetChangeRequest.creationRequestForAsset(from: image)
                    }) { ok, err in
                        DispatchQueue.main.async {
                            if ok { completion(.success(())) }
                            else { completion(.failure(err ?? NSError(domain: "CloudShellBridge", code: 500, userInfo: [NSLocalizedDescriptionKey: "保存图片失败"]))) }
                        }
                    }
                }
            }

        case "setScreenKeepOn":
            let enabled = (payload["enabled"] as? Bool) ?? false
            if let host {
                host.bridgeRequestSetScreenKeepOn(appId: appId, enabled: enabled)
            } else {
                UIApplication.shared.isIdleTimerDisabled = enabled
            }
            resolve(callbackId: callbackId, data: ["ok": true, "enabled": enabled])

        case "updateWidget":
            guard let widgetId = payload["id"] as? String, !widgetId.isEmpty,
                  let title = payload["title"] as? String, !title.isEmpty else {
                reject(callbackId: callbackId, error: "updateWidget 需要提供 id 与 title")
                return
            }
            let template = (payload["template"] as? String) ?? WidgetTemplate.metric.rawValue
            let payloadJSON: String
            if let str = payload["payload"] as? String {
                payloadJSON = str
            } else if let obj = payload["payload"],
                      JSONSerialization.isValidJSONObject(obj),
                      let data = try? JSONSerialization.data(withJSONObject: obj),
                      let str = String(data: data, encoding: .utf8) {
                payloadJSON = str
            } else {
                payloadJSON = "{}"
            }
            host?.bridgeRequestUpdateWidget(id: widgetId, title: title, template: template, payloadJSON: payloadJSON, appId: appId)
            resolve(callbackId: callbackId, data: ["ok": true, "id": widgetId])

        case "openFile":
            guard let urlStr = payload["url"] as? String,
                  let url = URL(string: urlStr),
                  let scheme = url.scheme?.lowercased(),
                  scheme == "http" || scheme == "https" else {
                reject(callbackId: callbackId, error: "openFile 仅支持 http/https 文件链接")
                return
            }
            let filename = payload["filename"] as? String
            host?.bridgeRequestOpenFile(url: url, filename: filename, appId: appId)
            resolve(callbackId: callbackId, data: ["ok": true, "url": url.absoluteString])

        // MARK: - JSBridge v3.0 全硬件原生动作（统一经 AppPermissionManager 鉴权）
        case "calendar.addEvent":
            let title = (payload["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !title.isEmpty else {
                reject(callbackId: callbackId, error: "缺少日程标题 title")
                return
            }
            let allowed = await AppPermissionManager.shared.requestPermission(
                .calendarWrite,
                appId: appId,
                appName: appName,
                detail: "写入系统日历日程：\(title)"
            )
            guard allowed else {
                reject(callbackId: callbackId, error: "用户拒绝了日历写入权限")
                return
            }
            let notes = payload["notes"] as? String
            let startDate = Self.parseDateValue(payload["startDate"]) ?? Date().addingTimeInterval(3600)
            let endDate = Self.parseDateValue(payload["endDate"]) ?? startDate.addingTimeInterval(1800)
            let alarmMinutes = payload["alarmMinutesBefore"] as? Int
            let onResult: (Result<String, Error>) -> Void = { [weak self] res in
                switch res {
                case .success(let eventId):
                    self?.triggerHaptic(style: "success")
                    self?.resolve(callbackId: callbackId, data: ["ok": true, "eventId": eventId])
                case .failure(let err):
                    self?.reject(callbackId: callbackId, error: err.localizedDescription)
                }
            }
            if let host {
                host.bridgeRequestCalendarEvent(
                    appId: appId,
                    title: title,
                    notes: notes,
                    startDate: startDate,
                    endDate: endDate,
                    alarmMinutesBefore: alarmMinutes,
                    completion: onResult
                )
            } else {
                do {
                    let eventId = try await NativeHardwareBridge.shared.addCalendarEvent(
                        title: title,
                        notes: notes,
                        startDate: startDate,
                        endDate: endDate,
                        alarmMinutesBefore: alarmMinutes
                    )
                    onResult(.success(eventId))
                } catch {
                    onResult(.failure(error))
                }
            }

        case "calendar.addReminder":
            let title = (payload["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !title.isEmpty else {
                reject(callbackId: callbackId, error: "缺少提醒事项标题 title")
                return
            }
            let allowed = await AppPermissionManager.shared.requestPermission(
                .calendarWrite,
                appId: appId,
                appName: appName,
                detail: "写入系统提醒事项：\(title)"
            )
            guard allowed else {
                reject(callbackId: callbackId, error: "用户拒绝了提醒事项写入权限")
                return
            }
            let notes = payload["notes"] as? String
            let dueDate = Self.parseDateValue(payload["dueDate"])
            let onResult: (Result<String, Error>) -> Void = { [weak self] res in
                switch res {
                case .success(let reminderId):
                    self?.triggerHaptic(style: "success")
                    self?.resolve(callbackId: callbackId, data: ["ok": true, "reminderId": reminderId])
                case .failure(let err):
                    self?.reject(callbackId: callbackId, error: err.localizedDescription)
                }
            }
            if let host {
                host.bridgeRequestReminder(appId: appId, title: title, notes: notes, dueDate: dueDate, completion: onResult)
            } else {
                do {
                    let reminderId = try await NativeHardwareBridge.shared.addReminder(title: title, notes: notes, dueDate: dueDate)
                    onResult(.success(reminderId))
                } catch {
                    onResult(.failure(error))
                }
            }

        case "document.scan":
            let allowed = await AppPermissionManager.shared.requestPermission(
                .documentScan,
                appId: appId,
                appName: appName,
                detail: "调用相机扫描纸质文档并在本地离线进行 OCR 文字识别"
            )
            guard allowed else {
                reject(callbackId: callbackId, error: "用户拒绝了文档扫描与 OCR 权限")
                return
            }
            guard let host else {
                reject(callbackId: callbackId, error: "当前宿主未挂载文档扫描界面")
                return
            }
            host.bridgeRequestDocumentScan(appId: appId) { [weak self] res in
                switch res {
                case .success(let dict):
                    self?.resolve(callbackId: callbackId, data: dict)
                case .failure(let err):
                    self?.reject(callbackId: callbackId, error: err.localizedDescription)
                }
            }

        case "speech.speak":
            let text = (payload["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !text.isEmpty else {
                reject(callbackId: callbackId, error: "缺少待播报文本 text")
                return
            }
            let allowed = await AppPermissionManager.shared.requestPermission(
                .speech,
                appId: appId,
                appName: appName,
                detail: "通过原生语音引擎播报文本：\(String(text.prefix(40)))"
            )
            guard allowed else {
                reject(callbackId: callbackId, error: "用户拒绝了语音播报权限")
                return
            }
            let rateNum: Float? = (payload["rate"] as? Double).map(Float.init) ?? (payload["rate"] as? Float)
            let language = payload["language"] as? String
            let onResult: (Result<Void, Error>) -> Void = { [weak self] res in
                switch res {
                case .success:
                    self?.resolve(callbackId: callbackId, data: ["ok": true, "speaking": true])
                case .failure(let err):
                    self?.reject(callbackId: callbackId, error: err.localizedDescription)
                }
            }
            if let host {
                host.bridgeRequestSpeechSpeak(appId: appId, text: text, rate: rateNum, language: language, completion: onResult)
            } else {
                NativeHardwareBridge.shared.speak(text: text, rate: rateNum ?? 0.5, language: language ?? "zh-CN")
                onResult(.success(()))
            }

        case "speech.stop":
            if let host {
                host.bridgeRequestSpeechStop(appId: appId)
            } else {
                NativeHardwareBridge.shared.stopSpeaking()
            }
            resolve(callbackId: callbackId, data: ["ok": true, "speaking": false])

        case "speech.listen":
            let allowed = await AppPermissionManager.shared.requestPermission(
                .speech,
                appId: appId,
                appName: appName,
                detail: "调用麦克风进行实时语音转文字"
            )
            guard allowed else {
                reject(callbackId: callbackId, error: "用户拒绝了语音识别权限")
                return
            }
            let language = payload["language"] as? String
            let onResult: (Result<String, Error>) -> Void = { [weak self] res in
                switch res {
                case .success(let text):
                    self?.resolve(callbackId: callbackId, data: ["ok": true, "text": text])
                case .failure(let err):
                    self?.reject(callbackId: callbackId, error: err.localizedDescription)
                }
            }
            if let host {
                host.bridgeRequestSpeechListen(appId: appId, language: language, completion: onResult)
            } else {
                do {
                    let text = try await NativeHardwareBridge.shared.listenOnce(language: language ?? "zh-CN")
                    onResult(.success(text))
                } catch {
                    onResult(.failure(error))
                }
            }

        case "location.getCurrent":
            let allowed = await AppPermissionManager.shared.requestPermission(
                .location,
                appId: appId,
                appName: appName,
                detail: "获取当前 GPS 经纬度与反地理编码地址"
            )
            guard allowed else {
                reject(callbackId: callbackId, error: "用户拒绝了定位权限")
                return
            }
            let onResult: (Result<NativeLocationResult, Error>) -> Void = { [weak self] res in
                switch res {
                case .success(let loc):
                    self?.resolve(callbackId: callbackId, data: loc.asDictionary)
                case .failure(let err):
                    self?.reject(callbackId: callbackId, error: err.localizedDescription)
                }
            }
            if let host {
                host.bridgeRequestLocation(appId: appId, completion: onResult)
            } else {
                do {
                    let loc = try await NativeHardwareBridge.shared.fetchCurrentLocation()
                    onResult(.success(loc))
                } catch {
                    onResult(.failure(error))
                }
            }

        case "barcode.scanBatch":
            let allowed = await AppPermissionManager.shared.requestPermission(
                .barcodeBatch,
                appId: appId,
                appName: appName,
                detail: "调用相机连续批量扫描多个二维码/条形码"
            )
            guard allowed else {
                reject(callbackId: callbackId, error: "用户拒绝了连续扫码权限")
                return
            }
            guard let host else {
                reject(callbackId: callbackId, error: "当前宿主未挂载连续扫码界面")
                return
            }
            host.bridgeRequestBatchScanQR(appId: appId) { [weak self] res in
                switch res {
                case .success(let codes):
                    self?.resolve(callbackId: callbackId, data: ["ok": true, "codes": codes, "count": codes.count])
                case .failure(let err):
                    self?.reject(callbackId: callbackId, error: err.localizedDescription)
                }
            }

        case "bus.emit":
            guard let eventName = (payload["event"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !eventName.isEmpty else {
                reject(callbackId: callbackId, error: "bus.emit 需要提供非空 event 名称")
                return
            }
            let eventPayload = payload["payload"]
            if let host {
                host.bridgeRequestBusEmit(appId: appId, event: eventName, payload: eventPayload)
            } else {
                CloudBus.emit(event: eventName, payload: eventPayload, fromAppId: appId)
            }
            resolve(callbackId: callbackId, data: ["ok": true, "event": eventName])

        default:
            reject(callbackId: callbackId, error: "未知动作: \(action)")
        }
    }

    private func triggerHaptic(style: String) {
        switch style {
        case "light":
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
        case "heavy":
            UIImpactFeedbackGenerator(style: .heavy).impactOccurred()
        case "success":
            UINotificationFeedbackGenerator().notificationOccurred(.success)
        case "warning":
            UINotificationFeedbackGenerator().notificationOccurred(.warning)
        case "error":
            UINotificationFeedbackGenerator().notificationOccurred(.error)
        default:
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        }
    }

    private func performBiometricAuth(reason: String) async -> (success: Bool, type: String, message: String) {
        let context = LAContext()
        var error: NSError?
        let canEval = context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error)
        let typeName: String
        switch context.biometryType {
        case .faceID: typeName = "FaceID"
        case .touchID: typeName = "TouchID"
        case .opticID: typeName = "OpticID"
        default: typeName = "Passcode"
        }
        guard canEval else {
            return (false, typeName, error?.localizedDescription ?? "当前设备未开启生物识别或密码")
        }
        do {
            let ok = try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)
            return (ok, typeName, ok ? "ok" : "验证未通过")
        } catch {
            return (false, typeName, error.localizedDescription)
        }
    }

    private func performNativeFetch(callbackId: String, url: URL, payload: [String: Any]) async {
        // 1. 严格限制仅允许 http / https，彻底禁止 file://、data: 等协议
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            reject(callbackId: callbackId, error: "nativeFetch 仅允许 http/https 协议")
            return
        }

        // 2. 防私网 SSRF：私网/回环/本地域名若不在白名单 Origin 中，需经用户授予 network.lan 权限才允许访问
        if let host = url.host?.lowercased(), Self.isPrivateOrLocalHost(host) {
            let targetOrigin = Self.canonicalOrigin(from: url.absoluteString)
            let inWhitelist = targetOrigin.map { allowedOrigins.contains($0) } ?? false
            if !inWhitelist {
                let allowed = await AppPermissionManager.shared.requestPermission(
                    .networkLan,
                    appId: appId,
                    appName: appName,
                    detail: "向局域网/本地地址 \(host) 发起网络请求"
                )
                guard allowed else {
                    AppLog.security.warning("JSBridge nativeFetch 已拦截私网请求 appId=\(self.appId, privacy: .public) host=\(host, privacy: .public)")
                    reject(callbackId: callbackId, error: "已拦截对非白名单内网/回环地址 (\(host)) 的请求")
                    return
                }
            }
        }

        var req = URLRequest(url: url)
        req.httpMethod = (payload["method"] as? String ?? "GET").uppercased()
        req.timeoutInterval = 15
        if let headers = payload["headers"] as? [String: String] {
            for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        }
        if let bodyStr = payload["body"] as? String {
            req.httpBody = Data(bodyStr.utf8)
        }

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 30
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }

        do {
            let (data, response) = try await session.data(for: req)
            let http = response as? HTTPURLResponse
            let bodyText = String(data: data.prefix(200_000), encoding: .utf8) ?? ""
            resolve(callbackId: callbackId, data: [
                "status": http?.statusCode ?? 200,
                "url": response.url?.absoluteString ?? url.absoluteString,
                "body": bodyText
            ])
        } catch {
            AppLog.bridge.logError(error, context: "JSBridge nativeFetch 失败 appId=\(appId)")
            reject(callbackId: callbackId, error: error.localizedDescription)
        }
    }

    /// 判定主机名是否为回环、链路本地、RFC1918 私网或 `.local` 局域网域名
    static func isPrivateOrLocalHost(_ rawHost: String) -> Bool {
        let host = rawHost
            .trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
            .lowercased()
        if host.isEmpty || host == "localhost" || host.hasSuffix(".local") || host.hasSuffix(".localhost") || host == "::1" {
            return true
        }
        // IPv6 ULA / link-local
        if host.hasPrefix("fc") || host.hasPrefix("fd") || host.hasPrefix("fe80:") || host.hasPrefix("::ffff:") {
            return true
        }
        // IPv4 检查
        let parts = host.split(separator: ".").compactMap { Int($0) }
        if parts.count == 4 && parts.allSatisfy({ (0...255).contains($0) }) {
            let a = parts[0], b = parts[1]
            if a == 10 || a == 127 || a == 0 { return true }
            if a == 169 && b == 254 { return true }
            if a == 172 && (16...31).contains(b) { return true }
            if a == 192 && b == 168 { return true }
            if a == 100 && (64...127).contains(b) { return true } // CGNAT
        }
        return false
    }

    /// 使用 JSONSerialization 安全传参，杜绝 callbackId 或数据字段 JS 注入
    private func resolve(callbackId: String, data: Any) {
        let safeData: Any = JSONSerialization.isValidJSONObject(data) || data is String || data is NSNumber || data is Bool || data is NSNull
            ? data
            : NSNull()
        let args: [Any] = [callbackId, true, safeData, NSNull()]
        guard let jsonData = try? JSONSerialization.data(withJSONObject: args, options: []),
              let argsLiteral = String(data: jsonData, encoding: .utf8) else {
            return
        }
        let js = "window.__cloudShellResolve && window.__cloudShellResolve.apply(null, \(argsLiteral));"
        webView?.evaluateJavaScript(js, completionHandler: nil)
    }

    private func reject(callbackId: String, error: String) {
        let args: [Any] = [callbackId, false, NSNull(), error]
        guard let jsonData = try? JSONSerialization.data(withJSONObject: args, options: []),
              let argsLiteral = String(data: jsonData, encoding: .utf8) else {
            return
        }
        let js = "window.__cloudShellResolve && window.__cloudShellResolve.apply(null, \(argsLiteral));"
        webView?.evaluateJavaScript(js, completionHandler: nil)
    }

    private static func jsonStringLiteral(_ value: String) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: [value], options: []),
              let arr = String(data: data, encoding: .utf8),
              arr.count >= 2 else {
            return "\"\""
        }
        return String(arr.dropFirst().dropLast())
    }

    private static func parseDateValue(_ raw: Any?) -> Date? {
        if let num = raw as? Double {
            return num > 10_000_000_000 ? Date(timeIntervalSince1970: num / 1000) : Date(timeIntervalSince1970: num)
        }
        if let num = raw as? Int {
            let d = Double(num)
            return d > 10_000_000_000 ? Date(timeIntervalSince1970: d / 1000) : Date(timeIntervalSince1970: d)
        }
        if let str = raw as? String {
            let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
            if let num = Double(trimmed) {
                return num > 10_000_000_000 ? Date(timeIntervalSince1970: num / 1000) : Date(timeIntervalSince1970: num)
            }
            let isoFrac = ISO8601DateFormatter()
            isoFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let d = isoFrac.date(from: trimmed) { return d }
            let iso = ISO8601DateFormatter()
            if let d = iso.date(from: trimmed) { return d }
            let fmt = DateFormatter()
            fmt.locale = Locale(identifier: "en_US_POSIX")
            fmt.dateFormat = "yyyy-MM-dd HH:mm:ss"
            if let d = fmt.date(from: trimmed) { return d }
            fmt.dateFormat = "yyyy-MM-dd HH:mm"
            if let d = fmt.date(from: trimmed) { return d }
        }
        return nil
    }
}

private enum KeychainStorage {
    static func save(service: String, account: String, value: String) -> Bool {
        let data = Data(value.utf8)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
        var attrs = query
        attrs[kSecValueData as String] = data
        attrs[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(attrs as CFDictionary, nil) == errSecSuccess
    }

    static func read(service: String, account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }
}
