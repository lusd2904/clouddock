import Foundation
import Observation
import os
import PDFKit
import SwiftUI
import UIKit
import WebKit

/// 单个应用的独立可观察运行时状态（iOS 17+ `@Observable`）
/// 彻底隔离 `estimatedProgress` 等高频属性，避免重绘整个云桌面与无关视图树
@MainActor
@Observable
final class AppRuntimeState {
    var isLoading: Bool = false
    var estimatedProgress: Double = 0
    var canGoBack: Bool = false
    var canGoForward: Bool = false
    var pageTitle: String = ""
    var currentURL: String = ""
    var errorMessage: String? = nil
    var activeRouteLabel: String = "公网"
    var themeColorHex: String? = nil
    var pageBackgroundHex: String? = nil
    var pageIsLight: Bool? = nil

    // MARK: - v2.1 / v2.2 / v2.3 超级浏览器运行态
    var darkFilterMode: WebDarkFilterMode = .off
    var erudaEnabled: Bool = false
    var adBlockEnabled: Bool = false
    var activeProfileId: String = WebAppProfile.defaultProfileId
    var isPickingBlockElement: Bool = false
    var screenKeepOn: Bool = false
    var needsReloadOnActivate: Bool = false

    // MARK: - 向后兼容别名（保持既有 Views 零破坏）
    var currentURLString: String {
        get { currentURL }
        set { currentURL = newValue }
    }

    var lastError: String? {
        get { errorMessage }
        set { errorMessage = newValue }
    }

    init(
        isLoading: Bool = false,
        estimatedProgress: Double = 0,
        pageTitle: String = "",
        currentURL: String = "",
        activeRouteLabel: String = "公网",
        themeColorHex: String? = nil,
        darkFilterMode: WebDarkFilterMode = .off,
        adBlockEnabled: Bool = false,
        activeProfileId: String = WebAppProfile.defaultProfileId
    ) {
        self.isLoading = isLoading
        self.estimatedProgress = estimatedProgress
        self.pageTitle = pageTitle
        self.currentURL = currentURL
        self.activeRouteLabel = activeRouteLabel
        self.themeColorHex = themeColorHex
        self.darkFilterMode = darkFilterMode
        self.adBlockEnabled = adBlockEnabled
        self.activeProfileId = activeProfileId
    }
}

enum WebViewExportError: LocalizedError {
    case webViewNotFound
    case pdfRenderFailed
    case archiveFailed

    var errorDescription: String? {
        switch self {
        case .webViewNotFound: return "当前应用网页实例未加载"
        case .pdfRenderFailed: return "整页 PDF / 长图渲染失败"
        case .archiveFailed: return "生成网页离线快照失败"
        }
    }
}

/// 多应用 WKWebView 保活容器池（v2.1/v2.2/v2.3 超级浏览器引擎底座）
@MainActor
final class WebViewPoolManager: ObservableObject {
    @Published private(set) var aliveAppIds: [String] = []
    @Published private(set) var activeAppId: String? = nil

    /// 每个应用的独立 `@Observable` 状态（非 `@Published`，避免高频触发 pool 整树刷新）
    private var states: [String: AppRuntimeState] = [:]

    weak var bridgeHost: CloudShellBridgeHost?
    var onAutoLoginFeedback: ((String) -> Void)?
    var onElementBlockedFeedback: ((String) -> Void)?
    var globalAutoLoginRulesProvider: (() -> [AutoLoginRule])?
    var userScriptsProvider: (() -> [CloudUserScriptSnapshot])?
    /// 为启用 `enableSSOTicket` 的自有平台动态签发短期一次性 `X-CloudDock-Ticket`
    var ssoTicketProvider: ((_ appId: String) async -> String?)?

    var maxAliveCount: Int = 10
    var preferLAN: Bool = true

    let autoLoginEngine = AutoLoginEngine()

    private var webViews: [String: WKWebView] = [:]
    private var boundApps: [String: CloudApp] = [:]
    private var coordinators: [String: WebViewCoordinator] = [:]
    private var bridges: [String: CloudShellBridge] = [:]
    private var internalHandlers: [String: InternalWebMessageHandler] = [:]
    private let schemeHandler = LocalAppSchemeHandler()

    /// 进程崩溃熔断追踪：记录最近一次活跃恢复的时间戳（15 秒窗口内最多自动恢复 1 次）
    private var lastCrashRecoveryAt: [String: Date] = [:]
    private var memoryWarningObserver: NSObjectProtocol?
    private var cloudBusObserver: NSObjectProtocol?

    static let elementPickerHandlerName = "__cdElementPicker"
    static let blobDownloadHandlerName = "__cdBlobDownload"

    init() {
        AppLog.webview.debug("WebViewPoolManager 初始化完成")
        memoryWarningObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleMemoryWarning()
            }
        }
        cloudBusObserver = NotificationCenter.default.addObserver(
            forName: CloudBus.notificationName,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let msg = note.userInfo?["message"] as? CloudBus.Message else { return }
            Task { @MainActor [weak self] in
                self?.broadcastCloudBusEvent(
                    event: msg.event,
                    payloadJSON: msg.payloadJSON,
                    fromAppId: msg.fromAppId,
                    timestamp: msg.timestamp
                )
            }
        }
    }

    deinit {
        if let observer = memoryWarningObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        if let observer = cloudBusObserver {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    /// 将 CloudBus 跨应用事件广播到所有保活中的 WKWebView（触发 `cloudshell:bus` CustomEvent）
    func broadcastCloudBusEvent(event: String, payloadJSON: String, fromAppId: String, timestamp: Double) {
        let payloadObj: Any
        if let data = payloadJSON.data(using: .utf8),
           let parsed = try? JSONSerialization.jsonObject(with: data) {
            payloadObj = parsed
        } else {
            payloadObj = payloadJSON
        }
        let detail: [String: Any] = [
            "event": event,
            "payload": payloadObj,
            "fromAppId": fromAppId,
            "timestamp": timestamp
        ]
        guard JSONSerialization.isValidJSONObject(detail),
              let data = try? JSONSerialization.data(withJSONObject: detail),
              let detailLiteral = String(data: data, encoding: .utf8) else {
            return
        }
        let js = "window.dispatchEvent(new CustomEvent('cloudshell:bus', { detail: \(detailLiteral) }));"
        for wv in webViews.values {
            wv.evaluateJavaScript(js, completionHandler: nil)
        }
    }

    // MARK: - 实例查询与状态访问

    func isAlive(_ appId: String) -> Bool {
        webViews[appId] != nil
    }

    func existingWebView(for appId: String) -> WKWebView? {
        webViews[appId]
    }

    /// 返回该应用专属的 `@Observable AppRuntimeState` 实例（稳定引用，供视图精细订阅）
    func state(for appId: String) -> AppRuntimeState {
        if let existing = states[appId] {
            return existing
        }
        let created = AppRuntimeState()
        states[appId] = created
        return created
    }

    /// 切换当前前台活跃应用：
    /// - 切离 `keepAlive == false` 的旧应用时自动释放实例
    /// - 自动同步屏幕常亮 `isIdleTimerDisabled`
    /// - 激活曾被系统回收 WebContent 的应用时延迟重载恢复
    func setActiveApp(_ appId: String?) {
        let previousId = activeAppId
        activeAppId = appId

        if let previousId, previousId != appId {
            if let prevApp = boundApps[previousId], !prevApp.keepAlive {
                closeInstance(previousId)
            }
        }

        if let appId {
            let st = state(for: appId)
            UIApplication.shared.isIdleTimerDisabled = st.screenKeepOn
            if st.needsReloadOnActivate, let wv = webViews[appId] {
                st.needsReloadOnActivate = false
                if wv.url != nil {
                    wv.reload()
                } else if let app = boundApps[appId] {
                    loadInitialURL(for: app, in: wv)
                }
            }
        } else {
            UIApplication.shared.isIdleTimerDisabled = false
        }
    }

    /// 收到系统内存告警时，立即释放除当前前台活跃应用外的所有后台保活实例
    func handleMemoryWarning() {
        let keepId = activeAppId
        let victims = Array(webViews.keys).filter { $0 != keepId }
        if !victims.isEmpty {
            AppLog.webview.warning("收到系统内存警告，释放 \(victims.count, privacy: .public) 个后台保活实例（保留前台 appId=\(keepId ?? "无", privacy: .public)）")
        }
        for id in victims {
            closeInstance(id)
        }
    }

    /// 获取或创建应用对应的保活 WKWebView，并更新 LRU 队列
    func webView(for app: CloudApp) -> WKWebView {
        boundApps[app.id] = app
        let desiredProfile = app.effectiveProfileId

        if let existing = webViews[app.id] {
            let st = state(for: app.id)
            if st.activeProfileId == desiredProfile {
                touchLRU(app.id)
                existing.allowsBackForwardNavigationGestures = app.edgeSwipeBack
                return existing
            }
            // Profile 槽位已变化，重建新沙箱实例
            closeInstance(app.id)
        }

        evictIfNeeded(excluding: app.id)

        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true
        config.allowsPictureInPictureMediaPlayback = true
        config.defaultWebpagePreferences.allowsContentJavaScript = true
        config.preferences.isElementFullscreenEnabled = true
        config.applicationNameForUserAgent = "CloudDock/3.0"

        // iOS 17+ 独立持久化沙箱 + 多账号 Profile 槽位
        let dataStoreUUID = Self.resolveDataStoreUUID(for: app, profileId: desiredProfile)
        config.websiteDataStore = WKWebsiteDataStore(forIdentifier: dataStoreUUID)

        // 注册离线本地协议（clouddock-app:// 与 clouddock-tool://）
        config.setURLSchemeHandler(schemeHandler, forURLScheme: LocalAppSchemeHandler.scheme)
        config.setURLSchemeHandler(schemeHandler, forURLScheme: LocalAppSchemeHandler.toolScheme)

        let controller = WKUserContentController()
        controller.addUserScript(AutoLoginEngine.makeSystemPasswordCompatScript())
        controller.addUserScript(Self.makeBlobDownloadHookScript())

        // 内部点选屏蔽与 Blob 下载消息代理
        let internalHandler = InternalWebMessageHandler(appId: app.id, pool: self)
        internalHandlers[app.id] = internalHandler
        controller.add(WeakScriptMessageHandler(delegate: internalHandler), name: Self.elementPickerHandlerName)
        controller.add(WeakScriptMessageHandler(delegate: internalHandler), name: Self.blobDownloadHandlerName)

        // 按需注入受信任 Origin 白名单保护的 CloudShell JSBridge v3.0
        if app.enableBridge || app.isBuiltin {
            let allowed = CloudShellBridge.allowedOrigins(for: app)
            let bridge = CloudShellBridge(appId: app.id, appName: app.name, allowedOrigins: allowed, host: bridgeHost)
            bridges[app.id] = bridge
            controller.add(WeakScriptMessageHandler(delegate: bridge), name: CloudShellBridge.handlerName)
            controller.addUserScript(CloudShellBridge.makeUserScript(appId: app.id, appName: app.name))
        }

        // 注入匹配当前应用入口域名的 Userscript / 自定义 CSS
        installMatchingUserScripts(for: app, into: controller)

        config.userContentController = controller

        let wv = WKWebView(frame: .zero, configuration: config)
        wv.allowsBackForwardNavigationGestures = app.edgeSwipeBack
        wv.isOpaque = false
        wv.backgroundColor = .clear
        wv.scrollView.backgroundColor = .clear
        wv.scrollView.contentInsetAdjustmentBehavior = .automatic
        if let ua = app.userAgent?.trimmingCharacters(in: .whitespacesAndNewlines), !ua.isEmpty {
            wv.customUserAgent = ua
        }

        bridges[app.id]?.webView = wv

        // 精准 TLS 放行范围：仅允许应用自身的 entryURL / lanURL 主机与局域网私网 IP
        var trustedTLSHosts = Set<String>()
        if let h = URL(string: app.entryURL)?.host?.lowercased() { trustedTLSHosts.insert(h) }
        if let lan = app.lanURL, let h = URL(string: lan)?.host?.lowercased() { trustedTLSHosts.insert(h) }

        let coordinator = WebViewCoordinator(
            appId: app.id,
            allowInsecureTLS: app.allowInsecureTLS,
            allowedTLSHosts: trustedTLSHosts,
            pool: self
        )
        wv.navigationDelegate = coordinator
        wv.uiDelegate = coordinator
        coordinator.observe(webView: wv)

        AppLog.webview.info("创建新的 WKWebView 实例 appId=\(app.id, privacy: .public) profile=\(desiredProfile, privacy: .public)")
        webViews[app.id] = wv
        coordinators[app.id] = coordinator
        touchLRU(app.id)

        let st = state(for: app.id)
        st.isLoading = true
        st.estimatedProgress = 0.1
        st.pageTitle = app.name
        st.currentURL = app.entryURL
        st.errorMessage = nil
        st.activeRouteLabel = app.isBuiltin ? "离线" : "公网"
        st.themeColorHex = app.accentHex
        st.darkFilterMode = app.darkFilterMode
        st.adBlockEnabled = app.adBlockEnabled
        st.activeProfileId = desiredProfile
        st.erudaEnabled = false
        st.isPickingBlockElement = false
        st.needsReloadOnActivate = false

        // 挂载原生广告屏蔽规则（异步编译/挂载不阻塞首帧）
        if app.adBlockEnabled {
            Task { @MainActor [weak wv] in
                guard let wv else { return }
                await ContentBlockerManager.shared.attach(to: wv)
            }
        }

        loadInitialURL(for: app, in: wv)
        return wv
    }

    /// 切换多账号 Profile 槽位并立即重建隔离沙箱实例
    @discardableResult
    func switchProfile(for app: CloudApp, profileId: String) -> WKWebView {
        let normalized = profileId.trimmingCharacters(in: .whitespacesAndNewlines)
        app.activeProfileId = normalized.isEmpty ? WebAppProfile.defaultProfileId : normalized
        closeInstance(app.id)
        return webView(for: app)
    }

    fileprivate func loadInitialURL(for app: CloudApp, in webView: WKWebView) {
        let appId = app.id
        let useSSO = app.enableSSOTicket
        let lanStr = app.lanURL?.trimmingCharacters(in: .whitespacesAndNewlines)

        Task { @MainActor [weak self, weak webView] in
            guard let self, let webView else { return }
            var ticket: String? = nil
            if useSSO, let provider = self.ssoTicketProvider {
                ticket = await provider(appId)
            }

            if let lanStr, !lanStr.isEmpty, self.preferLAN, let lanURL = URL(string: lanStr) {
                let reachable = await Self.probeReachable(url: lanURL, timeout: 1.2)
                if reachable {
                    self.state(for: appId).activeRouteLabel = "内网"
                    webView.load(Self.makeRequest(url: lanURL, ssoTicket: ticket))
                    return
                }
            }

            if let mainURL = URL(string: app.entryURL) {
                self.state(for: appId).activeRouteLabel = app.isBuiltin ? "离线" : "公网"
                webView.load(Self.makeRequest(url: mainURL, ssoTicket: ticket))
            }
        }
    }

    private static func makeRequest(url: URL, ssoTicket: String?) -> URLRequest {
        var req = URLRequest(url: url)
        if let ssoTicket, !ssoTicket.isEmpty {
            req.setValue(ssoTicket, forHTTPHeaderField: "X-CloudDock-Ticket")
        }
        return req
    }

    func switchRoute(for app: CloudApp, useLAN: Bool) {
        guard let wv = webViews[app.id] else { return }
        let useSSO = app.enableSSOTicket
        let appId = app.id
        Task { @MainActor [weak self, weak wv] in
            guard let self, let wv else { return }
            let ticket = useSSO ? await self.ssoTicketProvider?(appId) : nil
            if useLAN, let lanStr = app.lanURL, let lanURL = URL(string: lanStr) {
                self.state(for: appId).activeRouteLabel = "内网"
                wv.load(Self.makeRequest(url: lanURL, ssoTicket: ticket))
            } else if let url = URL(string: app.entryURL) {
                self.state(for: appId).activeRouteLabel = app.isBuiltin ? "离线" : "公网"
                wv.load(Self.makeRequest(url: url, ssoTicket: ticket))
            }
        }
    }

    func reload(_ appId: String) {
        let st = state(for: appId)
        st.errorMessage = nil
        st.needsReloadOnActivate = false
        guard let wv = webViews[appId] else { return }

        if let app = boundApps[appId], app.enableSSOTicket, let currentURL = wv.url ?? URL(string: app.entryURL) {
            Task { @MainActor [weak self, weak wv] in
                guard let self, let wv else { return }
                let ticket = await self.ssoTicketProvider?(appId)
                wv.load(Self.makeRequest(url: currentURL, ssoTicket: ticket))
            }
            return
        }

        if wv.url != nil {
            wv.reload()
        } else if let app = boundApps[appId] {
            loadInitialURL(for: app, in: wv)
        }
    }

    func goBack(_ appId: String) {
        webViews[appId]?.goBack()
    }

    func goForward(_ appId: String) {
        webViews[appId]?.goForward()
    }

    func loadHome(_ app: CloudApp) {
        guard let wv = webViews[app.id] else { return }
        loadInitialURL(for: app, in: wv)
    }

    func setEdgeSwipeBack(for appId: String, enabled: Bool) {
        webViews[appId]?.allowsBackForwardNavigationGestures = enabled
    }

    func setScreenKeepOn(for appId: String, enabled: Bool) {
        state(for: appId).screenKeepOn = enabled
        if activeAppId == appId {
            UIApplication.shared.isIdleTimerDisabled = enabled
        }
    }

    func closeInstance(_ appId: String) {
        if activeAppId == appId {
            UIApplication.shared.isIdleTimerDisabled = false
        }
        if let wv = webViews.removeValue(forKey: appId) {
            AppLog.webview.debug("关闭并释放 WKWebView 实例 appId=\(appId, privacy: .public)")
            wv.stopLoading()
            wv.navigationDelegate = nil
            wv.uiDelegate = nil
            let ucc = wv.configuration.userContentController
            ucc.removeScriptMessageHandler(forName: CloudShellBridge.handlerName)
            ucc.removeScriptMessageHandler(forName: Self.elementPickerHandlerName)
            ucc.removeScriptMessageHandler(forName: Self.blobDownloadHandlerName)
            wv.removeFromSuperview()
        }
        coordinators.removeValue(forKey: appId)
        bridges.removeValue(forKey: appId)
        internalHandlers.removeValue(forKey: appId)
        boundApps.removeValue(forKey: appId)
        states.removeValue(forKey: appId)
        lastCrashRecoveryAt.removeValue(forKey: appId)
        aliveAppIds.removeAll { $0 == appId }
        autoLoginEngine.resetCooldown(for: appId)
    }

    func closeAllInstances() {
        UIApplication.shared.isIdleTimerDisabled = false
        for id in Array(webViews.keys) {
            closeInstance(id)
        }
    }

    // MARK: - 自动登录集成

    func triggerAutoLogin(for appId: String, manual: Bool = false) {
        guard let app = boundApps[appId], let wv = webViews[appId] else { return }
        let currentURL = wv.url ?? URL(string: app.entryURL)
        let matchedRule = globalAutoLoginRulesProvider?().first(where: { $0.matches(url: currentURL) })
        guard app.autoLoginEnabled || matchedRule != nil else { return }

        autoLoginEngine.scheduleAutoLogin(
            for: app,
            matchedRule: matchedRule,
            in: wv,
            manualTrigger: manual
        ) { [weak self] outcome in
            self?.emitFeedback(outcome: outcome, appName: app.name, manual: manual)
        }
    }

    private func emitFeedback(outcome: AutoLoginOutcome, appName: String, manual: Bool) {
        switch outcome {
        case .submitted:
            onAutoLoginFeedback?("🔑 已为「\(appName)」自动填充并登录")
        case .filledNeedCaptcha:
            onAutoLoginFeedback?("🔑 已自动填好账密，请输入验证码")
        case .filledOnly:
            onAutoLoginFeedback?("🔑 已自动填充账号密码")
        case .throttled:
            if manual {
                onAutoLoginFeedback?("请稍候再试自动登录")
            } else {
                onAutoLoginFeedback?("自动登录未通过，请检查密码或手动登录")
            }
        case .noLoginForm:
            if manual {
                onAutoLoginFeedback?("当前页面未检测到登录密码框")
            }
        case .cancelled:
            break
        }
    }

    // MARK: - 沙箱数据清理与磁盘回收

    func clearSandboxData(for app: CloudApp) async {
        // 先在 await 前提取全部纯值字段，避免跨 await 访问 SwiftData @Model
        let appId = app.id
        let profile = app.effectiveProfileId
        let targetUUID = Self.resolveDataStoreUUID(for: app, profileId: profile)
        let normalizedGroup = app.ssoGroup?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""

        AppLog.webview.info("开始清理沙盒数据 appId=\(appId, privacy: .public) uuid=\(targetUUID.uuidString, privacy: .public)")
        // 确保 WebKit 主线程 RunLoop 已完成初始化，规避静态/异步 DataStore 接口偶发 SIGSEGV
        _ = WKWebsiteDataStore.default()
        let store = WKWebsiteDataStore(forIdentifier: targetUUID)
        let types = WKWebsiteDataStore.allWebsiteDataTypes()
        await store.removeData(ofTypes: types, modifiedSince: .distantPast)
        AppLog.webview.info("沙盒数据清理完成 appId=\(appId, privacy: .public)")

        // 若属于共享 ssoGroup，同步重载同组同 Profile 的全部活跃实例
        if !normalizedGroup.isEmpty {
            let sameGroupIds = boundApps.values
                .filter {
                    ($0.ssoGroup?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? "") == normalizedGroup
                    && $0.effectiveProfileId == profile
                }
                .map(\.id)
            for id in sameGroupIds {
                reload(id)
            }
        } else {
            reload(appId)
        }
    }

    /// 删除非共享应用时彻底从磁盘移除其沙箱（含默认与已知小号槽位）
    /// 同步在删除 @Model 前提取该应用待清理的独立沙箱 UUID（纯值类型，绝不跨 await 访问已删除 SwiftData 模型）
    static func sandboxUUIDsToRemove(for app: CloudApp) -> [UUID] {
        let normalizedGroup = app.ssoGroup?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        guard normalizedGroup.isEmpty else { return [] }
        var profiles = Set(WebAppProfile.presets.map(\.id))
        profiles.insert(app.effectiveProfileId)
        return profiles.map { Self.resolveDataStoreUUID(for: app, profileId: $0) }
    }

    func removeSandboxData(identifiers: [UUID]) async {
        guard !identifiers.isEmpty else { return }
        // 关键防崩：WebKit 静态方法 remove(forIdentifier:) 内部在 IO 队列回调 WTF::RunLoop::main().dispatch，
        // 若进程内尚未创建过任何 WKWebView / WKWebsiteDataStore 实例，RunLoop::main() 为空会导致 SIGSEGV (0x48)。
        // 在主线程先访问默认 DataStore 与 Configuration 以强制完成 WebKit2 与主 RunLoop 初始化。
        _ = WKWebsiteDataStore.default()
        _ = WKWebViewConfiguration()

        // 仅清理磁盘上实际已创建的沙箱 UUID，避免对从未打开过的应用做无意义的底层删除
        let existingIds = Set(await WKWebsiteDataStore.allDataStoreIdentifiers)
        let targets = identifiers.filter { existingIds.contains($0) }
        AppLog.webview.info("准备移除沙盒数据：请求 \(identifiers.count, privacy: .public) 个，磁盘实际存在 \(targets.count, privacy: .public) 个")
        guard !targets.isEmpty else { return }

        // 若该应用 WebView 刚刚关闭，短暂让出主线程确保底层 WebContent 释放存储句柄
        try? await Task.sleep(nanoseconds: 200_000_000)
        for uuid in targets {
            do {
                try await WKWebsiteDataStore.remove(forIdentifier: uuid)
                AppLog.webview.debug("已从磁盘移除沙盒 UUID=\(uuid.uuidString, privacy: .public)")
            } catch {
                AppLog.webview.logError(error, context: "移除沙盒 UUID=\(uuid.uuidString) 失败")
            }
        }
    }

    func removeSandboxData(for app: CloudApp) async {
        let uuids = Self.sandboxUUIDsToRemove(for: app)
        await removeSandboxData(identifiers: uuids)
    }

    func updateThemeColor(appId: String, hex: String) {
        state(for: appId).themeColorHex = hex
    }

    // MARK: - 网页超级增强能力：护眼深色滤镜 / 广告屏蔽 / 点选隐藏 / Userscript / Eruda

    /// 实时切换护眼深色滤镜（`.off` / `.smartDark` / `.warmEyeCare`）
    func setDarkFilterMode(_ mode: WebDarkFilterMode, for appId: String) {
        state(for: appId).darkFilterMode = mode
        if let app = boundApps[appId] {
            app.darkFilterMode = mode
        }
        applyDarkFilter(for: appId)
    }

    fileprivate func applyDarkFilter(for appId: String) {
        guard let wv = webViews[appId] else { return }
        let mode = state(for: appId).darkFilterMode
        let css: String
        switch mode {
        case .off:
            css = ""
        case .smartDark:
            css = """
            html { filter: invert(0.92) hue-rotate(180deg) !important; background-color: #111318 !important; }
            img, video, canvas, svg, picture, iframe, [style*="background-image"] { filter: invert(1) hue-rotate(180deg) !important; }
            """
        case .warmEyeCare:
            css = """
            html::after {
              content: "";
              position: fixed;
              inset: 0;
              pointer-events: none;
              z-index: 2147483647;
              background: rgba(245, 214, 152, 0.24);
              mix-blend-mode: multiply;
            }
            """
        }

        let js: String
        if css.isEmpty {
            js = "document.getElementById('__clouddock_dark_filter__')?.remove();"
        } else {
            let escapedCSS = Self.jsString(css)
            js = """
            (function(){
              let el = document.getElementById('__clouddock_dark_filter__');
              if (!el) {
                el = document.createElement('style');
                el.id = '__clouddock_dark_filter__';
                (document.head || document.documentElement).appendChild(el);
              }
              el.textContent = \(escapedCSS);
            })();
            """
        }
        wv.evaluateJavaScript(js, completionHandler: nil)
    }

    /// 开关原生广告屏蔽（`WKContentRuleList`）
    func setAdBlockEnabled(_ enabled: Bool, for appId: String) {
        state(for: appId).adBlockEnabled = enabled
        if let app = boundApps[appId] {
            app.adBlockEnabled = enabled
        }
        guard let wv = webViews[appId] else { return }
        if enabled {
            Task { @MainActor [weak wv] in
                guard let wv else { return }
                await ContentBlockerManager.shared.attach(to: wv)
                wv.reload()
            }
        } else {
            ContentBlockerManager.shared.detach(from: wv)
            wv.reload()
        }
    }

    /// 开关「点选页面任意元素生成 CSS 规则隐藏并按域名持久化」
    func setElementPickerEnabled(_ enabled: Bool, for appId: String) {
        state(for: appId).isPickingBlockElement = enabled
        guard let wv = webViews[appId] else { return }

        if !enabled {
            let offJS = "window.__cdElementPickerStop && window.__cdElementPickerStop();"
            wv.evaluateJavaScript(offJS, completionHandler: nil)
            return
        }

        let pickerJS = """
        (function() {
          if (window.__cdElementPickerStop) window.__cdElementPickerStop();
          const overlay = document.createElement('div');
          overlay.id = '__cd_picker_banner__';
          overlay.style.cssText = 'position:fixed;top:12px;left:50%;transform:translateX(-50%);z-index:2147483647;background:rgba(15,23,42,0.92);color:#fff;padding:8px 14px;border-radius:999px;font:600 13px -apple-system,sans-serif;box-shadow:0 6px 20px rgba(0,0,0,0.35);pointer-events:none;';
          overlay.textContent = '轻点任意页面元素即可永久隐藏';
          document.documentElement.appendChild(overlay);

          const buildSelector = (el) => {
            if (!el || el === document.body || el === document.documentElement) return '';
            if (el.id && /^[A-Za-z][\\w-]{1,48}$/.test(el.id)) return '#' + CSS.escape(el.id);
            const parts = [];
            let cur = el;
            while (cur && cur.nodeType === 1 && cur !== document.body && parts.length < 4) {
              let seg = cur.tagName.toLowerCase();
              if (cur.classList && cur.classList.length > 0) {
                const cls = Array.from(cur.classList)
                  .filter(c => c.length > 1 && c.length < 40 && !/^(active|hover|focus|open|show)$/i.test(c))
                  .slice(0, 2);
                if (cls.length) seg += '.' + cls.map(c => CSS.escape(c)).join('.');
              }
              parts.unshift(seg);
              if (cur.id) { parts[0] = '#' + CSS.escape(cur.id); break; }
              cur = cur.parentElement;
            }
            return parts.join(' > ');
          };

          let lastHighlighted = null;
          const cleanup = () => {
            if (lastHighlighted) lastHighlighted.style.outline = '';
            overlay.remove();
            document.removeEventListener('click', onClick, true);
            delete window.__cdElementPickerStop;
          };

          const onClick = (ev) => {
            ev.preventDefault();
            ev.stopPropagation();
            const target = ev.target;
            if (!target || target.id === '__cd_picker_banner__') return;
            const selector = buildSelector(target);
            if (selector) {
              target.style.setProperty('display', 'none', 'important');
              try {
                window.webkit.messageHandlers.\(Self.elementPickerHandlerName).postMessage({
                  host: location.hostname,
                  selector: selector
                });
              } catch (_) {}
            }
            cleanup();
          };

          window.__cdElementPickerStop = cleanup;
          document.addEventListener('click', onClick, true);
        })();
        """
        wv.evaluateJavaScript(pickerJS, completionHandler: nil)
    }

    /// 注入该域名已保存的所有点选隐藏 CSS 规则
    func applySiteElementBlockRules(for appId: String) {
        guard let wv = webViews[appId],
              let host = (wv.url ?? URL(string: state(for: appId).currentURL))?.host?.lowercased(),
              !host.isEmpty else {
            return
        }
        let selectors = SiteElementBlockRuleStore.shared.selectors(forHost: host)
        if selectors.isEmpty {
            wv.evaluateJavaScript("document.getElementById('__clouddock_site_blocker__')?.remove();", completionHandler: nil)
            return
        }
        let css = selectors.map { "\($0) { display: none !important; }" }.joined(separator: "\n")
        let js = """
        (function() {
          let el = document.getElementById('__clouddock_site_blocker__');
          if (!el) {
            el = document.createElement('style');
            el.id = '__clouddock_site_blocker__';
            (document.head || document.documentElement).appendChild(el);
          }
          el.textContent = \(Self.jsString(css));
        })();
        """
        wv.evaluateJavaScript(js, completionHandler: nil)
    }

    /// 按当前页面 URL 重新注入匹配的 Userscript / 自定义 CSS
    func reloadUserScripts(for appId: String) {
        guard let wv = webViews[appId] else { return }
        let targetURL = wv.url ?? URL(string: state(for: appId).currentURL)
        let scripts = (userScriptsProvider?() ?? []).filter { $0.matches(url: targetURL) }
        for script in scripts {
            injectRuntimeUserScript(script, into: wv)
        }
    }

    private func installMatchingUserScripts(for app: CloudApp, into controller: WKUserContentController) {
        let entryURL = URL(string: app.entryURL)
        let lanURL = app.lanURL.flatMap(URL.init(string:))
        let scripts = (userScriptsProvider?() ?? []).filter { script in
            script.matches(url: entryURL) || script.matches(url: lanURL)
        }
        for script in scripts {
            if !script.cssCode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let cssJS = """
                (function(){
                  const id = '__cd_us_css_\(Self.safeDOMId(script.id))';
                  let el = document.getElementById(id);
                  if (!el) {
                    el = document.createElement('style');
                    el.id = id;
                    (document.head || document.documentElement).appendChild(el);
                  }
                  el.textContent = \(Self.jsString(script.cssCode));
                })();
                """
                controller.addUserScript(WKUserScript(
                    source: cssJS,
                    injectionTime: script.injectionTime.wkInjectionTime,
                    forMainFrameOnly: true
                ))
            }
            if !script.jsCode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let wrapped = "try { \(script.jsCode)\n } catch (e) { console.error('[CloudDock UserScript]', e); }"
                controller.addUserScript(WKUserScript(
                    source: wrapped,
                    injectionTime: script.injectionTime.wkInjectionTime,
                    forMainFrameOnly: true
                ))
            }
        }
    }

    fileprivate func injectRuntimeUserScript(_ script: CloudUserScriptSnapshot, into webView: WKWebView) {
        if !script.cssCode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let cssJS = """
            (function(){
              const id = '__cd_us_css_\(Self.safeDOMId(script.id))';
              let el = document.getElementById(id);
              if (!el) {
                el = document.createElement('style');
                el.id = id;
                (document.head || document.documentElement).appendChild(el);
              }
              el.textContent = \(Self.jsString(script.cssCode));
            })();
            """
            webView.evaluateJavaScript(cssJS, completionHandler: nil)
        }
        if !script.jsCode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let wrapped = "try { \(script.jsCode)\n } catch (e) { console.error('[CloudDock UserScript]', e); }"
            webView.evaluateJavaScript(wrapped, completionHandler: nil)
        }
    }

    /// 一键开关离线 Eruda 调试器（从 Bundle `BuiltinTools/eruda.min.js` 加载）
    func setErudaEnabled(_ enabled: Bool, for appId: String) {
        state(for: appId).erudaEnabled = enabled
        guard let wv = webViews[appId] else { return }

        if !enabled {
            wv.evaluateJavaScript("window.eruda && window.eruda.destroy();", completionHandler: nil)
            return
        }

        let erudaSource: String? = {
            if let url = Bundle.main.url(forResource: "eruda.min", withExtension: "js", subdirectory: "BuiltinTools")
                ?? Bundle.main.url(forResource: "eruda.min", withExtension: "js") {
                return try? String(contentsOf: url, encoding: .utf8)
            }
            return nil
        }()

        if let erudaSource, !erudaSource.isEmpty {
            let bootJS = """
            (function(){
              if (!window.eruda) {
                \(erudaSource)
              }
              if (window.eruda) {
                try { window.eruda.destroy(); } catch (_) {}
                window.eruda.init();
              }
            })();
            """
            wv.evaluateJavaScript(bootJS, completionHandler: nil)
        } else {
            // 兜底轻量控制台浮窗（若 Bundle 尚未放入 eruda.min.js）
            let fallbackJS = """
            (function(){
              if (window.eruda) { window.eruda.init(); return; }
              console.warn('[CloudDock] BuiltinTools/eruda.min.js 未打包，已启用轻量诊断提示');
            })();
            """
            wv.evaluateJavaScript(fallbackJS, completionHandler: nil)
        }
    }

    // MARK: - 整页转 PDF / 高清长图 / WebArchive 离线快照 / 正文提取

    /// 导出当前网页整页 PDF 二进制数据
    func exportPDF(for appId: String) async throws -> Data {
        guard let wv = webViews[appId] else { throw WebViewExportError.webViewNotFound }
        let config = WKPDFConfiguration()
        return try await wv.pdf(configuration: config)
    }

    /// 导出当前网页高清长图（基于 `createPDF` -> `PDFDocument` 光栅化拼接，限制最大高度防 OOM）
    func exportLongSnapshot(for appId: String, scale: CGFloat = 2.0) async throws -> UIImage {
        let pdfData = try await exportPDF(for: appId)
        guard let doc = PDFDocument(data: pdfData), doc.pageCount > 0 else {
            throw WebViewExportError.pdfRenderFailed
        }

        let maxPages = min(doc.pageCount, 24)
        var pageSizes: [CGSize] = []
        var totalHeight: CGFloat = 0
        var maxWidth: CGFloat = 0

        for idx in 0..<maxPages {
            guard let page = doc.page(at: idx) else { continue }
            let bounds = page.bounds(for: .mediaBox)
            pageSizes.append(bounds.size)
            maxWidth = max(maxWidth, bounds.width)
            totalHeight += bounds.height
        }
        guard maxWidth > 0, totalHeight > 0 else {
            throw WebViewExportError.pdfRenderFailed
        }

        // 控制最大画布像素尺寸，避免超长页面在低内存 iPhone 上 OOM
        let maxCanvasHeightPt: CGFloat = 8000
        let effectiveScale: CGFloat
        if totalHeight * scale > maxCanvasHeightPt * 2 {
            effectiveScale = max(1.0, (maxCanvasHeightPt * 2) / totalHeight)
        } else {
            effectiveScale = scale
        }

        let format = UIGraphicsImageRendererFormat()
        format.scale = effectiveScale
        format.opaque = true

        let canvasSize = CGSize(width: maxWidth, height: min(totalHeight, maxCanvasHeightPt))
        let renderer = UIGraphicsImageRenderer(size: canvasSize, format: format)

        let image = renderer.image { ctx in
            UIColor.white.setFill()
            ctx.fill(CGRect(origin: .zero, size: canvasSize))

            var cursorY: CGFloat = 0
            for idx in 0..<maxPages {
                guard cursorY < canvasSize.height, let page = doc.page(at: idx) else { break }
                let bounds = page.bounds(for: .mediaBox)
                let cgCtx = ctx.cgContext
                cgCtx.saveGState()
                cgCtx.translateBy(x: 0, y: cursorY + bounds.height)
                cgCtx.scaleBy(x: 1.0, y: -1.0)
                page.draw(with: .mediaBox, to: cgCtx)
                cgCtx.restoreGState()
                cursorY += bounds.height
            }
        }
        return image
    }

    /// 保存当前网页为 `.webarchive` 离线快照并存入 `WebArchiveStore`
    func saveWebArchive(for appId: String) async throws -> WebArchiveSaveResult {
        guard let wv = webViews[appId] else { throw WebViewExportError.webViewNotFound }
        let archiveData: Data = try await withCheckedThrowingContinuation { continuation in
            wv.createWebArchiveData { result in
                continuation.resume(with: result)
            }
        }
        let extracted = await extractPageContent(for: appId)
        let finalTitle = extracted.title.isEmpty ? (wv.title ?? state(for: appId).pageTitle) : extracted.title
        let finalURL = extracted.url.isEmpty ? (wv.url?.absoluteString ?? state(for: appId).currentURL) : extracted.url
        let excerpt = String(extracted.text.prefix(260))

        return try WebArchiveStore.shared.save(
            archiveData: archiveData,
            title: finalTitle,
            url: finalURL,
            excerpt: excerpt,
            appId: appId
        )
    }

    /// 提取当前网页标题、URL、选中文本与正文纯文本（用于 AI 速读与稍后阅读）
    func extractPageContent(for appId: String) async -> (title: String, url: String, selection: String, text: String) {
        guard let wv = webViews[appId] else {
            return ("", "", "", "")
        }
        let js = """
        (function() {
          const title = document.title || '';
          const url = location.href || '';
          const selection = (window.getSelection ? window.getSelection().toString() : '').trim();
          const container = document.querySelector('article, main, [role="main"], .article-content, .post-content') || document.body;
          const rawText = (container && container.innerText ? container.innerText : '').replace(/\\n{3,}/g, '\\n\\n').trim();
          return {
            title: title,
            url: url,
            selection: selection.slice(0, 6000),
            text: rawText.slice(0, 24000)
          };
        })();
        """
        guard let dict = try? await wv.evaluateJavaScript(js) as? [String: Any] else {
            return (wv.title ?? "", wv.url?.absoluteString ?? "", "", "")
        }
        return (
            title: dict["title"] as? String ?? (wv.title ?? ""),
            url: dict["url"] as? String ?? (wv.url?.absoluteString ?? ""),
            selection: dict["selection"] as? String ?? "",
            text: dict["text"] as? String ?? ""
        )
    }

    // MARK: - 内部回调与 LRU 管理

    fileprivate func handleElementPicked(appId: String, host: String, selector: String) {
        state(for: appId).isPickingBlockElement = false
        guard !host.isEmpty, !selector.isEmpty else { return }
        SiteElementBlockRuleStore.shared.addRule(host: host, selector: selector)
        applySiteElementBlockRules(for: appId)
        onElementBlockedFeedback?("已永久隐藏该元素（\(host)）")
    }

    fileprivate func handleBlobDownload(appId: String, filename: String, base64: String) {
        _ = try? DownloadManager.shared.saveBlobBase64(base64, filename: filename, appId: appId)
    }

    fileprivate func handleWebContentTerminated(appId: String, webView: WKWebView) {
        let st = state(for: appId)
        let isActive = activeAppId == appId
        AppLog.webview.fault("WebContent 进程已终止 appId=\(appId, privacy: .public) isActive=\(isActive, privacy: .public)")
        // 后台实例仅标记延迟恢复，避免后台风暴
        guard isActive else {
            st.needsReloadOnActivate = true
            AppLog.webview.debug("appId=\(appId, privacy: .public) 处于后台，已标记延迟恢复")
            return
        }

        // 活跃实例 15 秒熔断窗口最多自动恢复 1 次
        let now = Date()
        if let last = lastCrashRecoveryAt[appId], now.timeIntervalSince(last) < 15 {
            st.isLoading = false
            st.errorMessage = "网页渲染进程频繁异常退出，请点击下方重新加载"
            AppLog.webview.error("appId=\(appId, privacy: .public) 15 秒内重复崩溃，触发熔断，停止自动恢复")
            return
        }
        lastCrashRecoveryAt[appId] = now
        st.errorMessage = nil
        AppLog.webview.info("appId=\(appId, privacy: .public) 触发自动恢复重载")

        if webView.url != nil {
            webView.reload()
        } else if let app = boundApps[appId] {
            loadInitialURL(for: app, in: webView)
        }
    }

    private func touchLRU(_ appId: String) {
        aliveAppIds.removeAll { $0 == appId }
        aliveAppIds.insert(appId, at: 0)
    }

    private func evictIfNeeded(excluding keepId: String) {
        let limit = max(1, maxAliveCount)
        while webViews.count >= limit {
            guard let victim = aliveAppIds.last(where: { $0 != keepId && $0 != activeAppId }) else { break }
            closeInstance(victim)
        }
    }

    // MARK: - 确定性沙箱 UUID（与 Build 13 严格兼容，保护既有登录态）

    static func resolveDataStoreUUID(for app: CloudApp, profileId: String? = nil) -> UUID {
        let rawProfile = (profileId ?? app.activeProfileId).trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveProfile = rawProfile.isEmpty ? WebAppProfile.defaultProfileId : rawProfile
        let normalizedGroup = app.ssoGroup?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""

        if effectiveProfile == WebAppProfile.defaultProfileId {
            // 严守与 Build 13 一致的种子字符串，确保老用户升级后 Cookie 登录态零丢失
            if !normalizedGroup.isEmpty {
                return deterministicUUID(from: "clouddock.sso.\(normalizedGroup)")
            }
            return deterministicUUID(from: "clouddock.app.\(app.id)")
        } else {
            if !normalizedGroup.isEmpty {
                return deterministicUUID(from: "clouddock.sso.\(normalizedGroup).profile.\(effectiveProfile)")
            }
            return deterministicUUID(from: "clouddock.app.\(app.id).profile.\(effectiveProfile)")
        }
    }

    private static func deterministicUUID(from string: String) -> UUID {
        var hash1: UInt64 = 14695981039346656037
        var hash2: UInt64 = 1099511628211
        for byte in string.utf8 {
            hash1 = (hash1 ^ UInt64(byte)) &* 1099511628211
            hash2 = (hash2 &* 31) &+ UInt64(byte)
        }
        var bytes = [UInt8](repeating: 0, count: 16)
        withUnsafeBytes(of: hash1.bigEndian) { buf in
            for i in 0..<8 { bytes[i] = buf[i] }
        }
        withUnsafeBytes(of: hash2.bigEndian) { buf in
            for i in 0..<8 { bytes[8 + i] = buf[i] }
        }
        bytes[6] = (bytes[6] & 0x0F) | 0x40
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3],
            bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11],
            bytes[12], bytes[13], bytes[14], bytes[15]
        ))
    }

    private static func probeReachable(url: URL, timeout: TimeInterval) async -> Bool {
        var request = URLRequest(url: url)
        request.httpMethod = "HEAD"
        request.timeoutInterval = timeout
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = timeout
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        do {
            _ = try await session.data(for: request)
            return true
        } catch {
            return false
        }
    }

    /// 捕获前端 `<a href="blob:..." download="...">` 点击，将 Blob 转 Base64 送往 `DownloadManager`
    private static func makeBlobDownloadHookScript() -> WKUserScript {
        let source = """
        (function() {
          if (window.__cdBlobHookInstalled) return;
          window.__cdBlobHookInstalled = true;
          document.addEventListener('click', function(ev) {
            const a = ev.target && ev.target.closest ? ev.target.closest('a[href^="blob:"]') : null;
            if (!a) return;
            const href = a.getAttribute('href') || '';
            if (!href.startsWith('blob:')) return;
            const filename = a.getAttribute('download') || ('export-' + Date.now());
            ev.preventDefault();
            fetch(href).then(r => r.blob()).then(blob => {
              if (blob.size > 30 * 1024 * 1024) return;
              const reader = new FileReader();
              reader.onloadend = function() {
                try {
                  window.webkit.messageHandlers.\(blobDownloadHandlerName).postMessage({
                    filename: filename,
                    base64: String(reader.result || '')
                  });
                } catch (_) {}
              };
              reader.readAsDataURL(blob);
            }).catch(() => {});
          }, true);
        })();
        """
        return WKUserScript(source: source, injectionTime: .atDocumentEnd, forMainFrameOnly: true)
    }

    private static func jsString(_ value: String) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: [value], options: []),
              let arr = String(data: data, encoding: .utf8),
              arr.count >= 2 else {
            return "\"\""
        }
        return String(arr.dropFirst().dropLast())
    }

    private static func safeDOMId(_ raw: String) -> String {
        raw.unicodeScalars.map { CharacterSet.alphanumerics.contains($0) ? Character($0) : "_" }.map(String.init).joined()
    }
}

// MARK: - 内部消息接收器（点选隐藏元素 + Blob 下载）

private final class InternalWebMessageHandler: NSObject, WKScriptMessageHandler {
    let appId: String
    weak var pool: WebViewPoolManager?

    init(appId: String, pool: WebViewPoolManager) {
        self.appId = appId
        self.pool = pool
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.frameInfo.isMainFrame,
              let body = message.body as? [String: Any] else { return }

        if message.name == WebViewPoolManager.elementPickerHandlerName {
            let host = body["host"] as? String ?? ""
            let selector = body["selector"] as? String ?? ""
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.pool?.handleElementPicked(appId: self.appId, host: host, selector: selector)
            }
        } else if message.name == WebViewPoolManager.blobDownloadHandlerName {
            let filename = body["filename"] as? String ?? "download"
            let base64 = body["base64"] as? String ?? ""
            guard !base64.isEmpty else { return }
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.pool?.handleBlobDownload(appId: self.appId, filename: filename, base64: base64)
            }
        }
    }
}

// MARK: - WKNavigationDelegate / WKUIDelegate / 下载承接协调器

private final class WebViewCoordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
    let appId: String
    let allowInsecureTLS: Bool
    let allowedTLSHosts: Set<String>
    weak var pool: WebViewPoolManager?

    private var progressObs: NSKeyValueObservation?
    private var titleObs: NSKeyValueObservation?
    private var backObs: NSKeyValueObservation?
    private var forwardObs: NSKeyValueObservation?
    private var urlObs: NSKeyValueObservation?
    private var lastObservedURLKey: String = ""

    init(appId: String, allowInsecureTLS: Bool, allowedTLSHosts: Set<String>, pool: WebViewPoolManager) {
        self.appId = appId
        self.allowInsecureTLS = allowInsecureTLS
        self.allowedTLSHosts = allowedTLSHosts
        self.pool = pool
    }

    func observe(webView: WKWebView) {
        progressObs = webView.observe(\.estimatedProgress, options: [.new]) { [weak self] wv, _ in
            guard let self else { return }
            let progress = wv.estimatedProgress
            Task { @MainActor in
                self.pool?.state(for: self.appId).estimatedProgress = progress
            }
        }
        titleObs = webView.observe(\.title, options: [.new]) { [weak self] wv, _ in
            guard let self else { return }
            let title = wv.title
            Task { @MainActor in
                if let title, !title.isEmpty {
                    self.pool?.state(for: self.appId).pageTitle = title
                }
            }
        }
        backObs = webView.observe(\.canGoBack, options: [.new]) { [weak self] wv, _ in
            guard let self else { return }
            let canGoBack = wv.canGoBack
            Task { @MainActor in
                self.pool?.state(for: self.appId).canGoBack = canGoBack
            }
        }
        forwardObs = webView.observe(\.canGoForward, options: [.new]) { [weak self] wv, _ in
            guard let self else { return }
            let canGoForward = wv.canGoForward
            Task { @MainActor in
                self.pool?.state(for: self.appId).canGoForward = canGoForward
            }
        }
        // SPA 路由监听：去重键包含 host + path + query + fragment
        urlObs = webView.observe(\.url, options: [.new]) { [weak self] wv, _ in
            guard let self, let url = wv.url else { return }
            let key = AutoLoginEngine.normalizedPageKey(url)
            guard key != self.lastObservedURLKey else { return }
            self.lastObservedURLKey = key
            let absStr = url.absoluteString
            let isLoading = wv.isLoading
            Task { @MainActor in
                self.pool?.state(for: self.appId).currentURL = absStr
                if !isLoading {
                    self.pool?.triggerAutoLogin(for: self.appId, manual: false)
                    self.pool?.applySiteElementBlockRules(for: self.appId)
                }
            }
        }
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        let absStr = webView.url?.absoluteString
        Task { @MainActor in
            guard let st = pool?.state(for: appId) else { return }
            st.isLoading = true
            st.errorMessage = nil
            if let absStr { st.currentURL = absStr }
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        let canGoBack = webView.canGoBack
        let canGoForward = webView.canGoForward
        let title = webView.title
        let absStr = webView.url?.absoluteString

        Task { @MainActor in
            guard let pool else { return }
            let st = pool.state(for: appId)
            st.isLoading = false
            st.estimatedProgress = 1.0
            st.canGoBack = canGoBack
            st.canGoForward = canGoForward
            if let title, !title.isEmpty { st.pageTitle = title }
            if let absStr { st.currentURL = absStr }

            pool.applyDarkFilter(for: appId)
            pool.applySiteElementBlockRules(for: appId)
            if st.erudaEnabled {
                pool.setErudaEnabled(true, for: appId)
            }
            pool.triggerAutoLogin(for: appId, manual: false)
        }

        // 自动采样网页真实背景色与明暗度，用于全屏沉浸式安全区融合与状态栏自适应
        let sampleBGJS = """
        (function() {
          const metaTheme = document.querySelector('meta[name="theme-color"]')?.content || '';
          const parseRGB = (str) => {
            if (!str || str === 'transparent' || str === 'rgba(0, 0, 0, 0)') return null;
            const m = str.match(/rgba?\\((\\d+),\\s*(\\d+),\\s*(\\d+)(?:,\\s*([\\d.]+))?\\)/);
            if (!m) return null;
            if (m[4] !== undefined && parseFloat(m[4]) < 0.15) return null;
            return [parseInt(m[1]), parseInt(m[2]), parseInt(m[3])];
          };
          const toHex = ([r, g, b]) => '#' + [r, g, b].map(x => x.toString(16).padStart(2, '0')).join('');
          const candidates = [
            document.elementFromPoint(Math.floor(window.innerWidth / 2), 6),
            document.body,
            document.documentElement
          ];
          let rgb = null;
          for (const el of candidates) {
            let cur = el;
            while (cur && cur !== document) {
              const found = parseRGB(window.getComputedStyle(cur).backgroundColor);
              if (found) { rgb = found; break; }
              cur = cur.parentElement;
            }
            if (rgb) break;
          }
          if (!rgb && metaTheme.startsWith('#') && metaTheme.length === 7) {
            rgb = [parseInt(metaTheme.slice(1,3),16), parseInt(metaTheme.slice(3,5),16), parseInt(metaTheme.slice(5,7),16)];
          }
          if (!rgb) return null;
          const lum = (0.299 * rgb[0] + 0.587 * rgb[1] + 0.114 * rgb[2]) / 255;
          return { hex: toHex(rgb), isLight: lum > 0.62 };
        })();
        """
        let applySample: (Any?, Error?) -> Void = { [weak self] val, _ in
            guard let self,
                  let dict = val as? [String: Any],
                  let hex = dict["hex"] as? String,
                  let isLight = dict["isLight"] as? Bool else { return }
            Task { @MainActor in
                guard let st = self.pool?.state(for: self.appId) else { return }
                st.pageBackgroundHex = hex
                st.pageIsLight = isLight
                st.themeColorHex = hex
            }
        }
        webView.evaluateJavaScript(sampleBGJS, completionHandler: applySample)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.65) { [weak webView] in
            webView?.evaluateJavaScript(sampleBGJS, completionHandler: applySample)
        }
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        let nsErr = error as NSError
        // 忽略导航取消与由 WebKit 转为 WKDownload 的 102 帧中断错误
        if nsErr.code == NSURLErrorCancelled || (nsErr.domain == "WebKitErrorDomain" && nsErr.code == 102) {
            return
        }
        AppLog.webview.logError(error, context: "appId=\(appId) 预加载导航失败")
        Task { @MainActor in
            guard let st = pool?.state(for: appId) else { return }
            st.isLoading = false
            st.errorMessage = error.localizedDescription
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        let nsErr = error as NSError
        if nsErr.code == NSURLErrorCancelled { return }
        AppLog.webview.logError(error, context: "appId=\(appId) 导航失败")
        Task { @MainActor in
            guard let st = pool?.state(for: appId) else { return }
            st.isLoading = false
            st.errorMessage = error.localizedDescription
        }
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        Task { @MainActor in
            pool?.handleWebContentTerminated(appId: appId, webView: webView)
        }
    }

    // MARK: - 附件与下载判定（WKDownload）

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        preferences: WKWebpagePreferences,
        decisionHandler: @escaping (WKNavigationActionPolicy, WKWebpagePreferences) -> Void
    ) {
        if navigationAction.shouldPerformDownload {
            decisionHandler(.download, preferences)
            return
        }
        decisionHandler(.allow, preferences)
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationResponse: WKNavigationResponse,
        decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void
    ) {
        if let http = navigationResponse.response as? HTTPURLResponse,
           let disposition = http.value(forHTTPHeaderField: "Content-Disposition")?.lowercased(),
           disposition.contains("attachment") {
            decisionHandler(.download)
            return
        }
        if !navigationResponse.canShowMIMEType {
            decisionHandler(.download)
            return
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        Task { @MainActor in
            DownloadManager.shared.track(download: download, appId: appId)
        }
    }

    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        Task { @MainActor in
            DownloadManager.shared.track(download: download, appId: appId)
        }
    }

    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        if navigationAction.targetFrame == nil, let url = navigationAction.request.url {
            webView.load(URLRequest(url: url))
        }
        return nil
    }

    // MARK: - 精准 TLS 证书作用域校验

    func webView(
        _ webView: WKWebView,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        if allowInsecureTLS,
           challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
           let trust = challenge.protectionSpace.serverTrust {
            let host = challenge.protectionSpace.host.lowercased()
            let isScopedHost = allowedTLSHosts.contains(host) || CloudShellBridge.isPrivateOrLocalHost(host)
            if isScopedHost {
                completionHandler(.useCredential, URLCredential(trust: trust))
                return
            }
        }
        completionHandler(.performDefaultHandling, nil)
    }
}
