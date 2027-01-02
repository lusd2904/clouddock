import Foundation
import SwiftUI
import UIKit

// MARK: - 云端账户、加密密钥、消息中心、动态小组件与 SSE 实时推送管理器

@MainActor
final class CloudAccountManager: ObservableObject {
    @AppStorage("clouddock.server.url") var serverURL: String = "" {
        didSet { objectWillChange.send() }
    }
    @AppStorage("clouddock.server.lastEventId") var lastPushEventId: Int = 0
    @AppStorage("clouddock.server.deviceId") private var storedDeviceId: String = ""

    @Published var currentUser: CloudServerUser? = nil
    @Published var endpoints: CloudServerEndpoints? = nil
    @Published var latestRelease: CloudServerRelease? = nil
    @Published var isStreamConnected: Bool = false
    @Published var requiresRelogin: Bool = false
    @Published var isBusy: Bool = false
    @Published var lastSyncText: String = ""

    // 原有 SSE 回调
    var onAppUpsert: ((CloudServerAppDTO, String?) -> Void)?
    var onAppDelete: ((String, String?) -> Void)?
    var onIPAInstallPush: ((CloudServerRelease, String?) -> Void)?
    var onNewMessage: ((CloudServerMessageDTO) -> Void)?

    // v2.1 / v2.2 / v2.3 新增 SSE 实时回调与断线重连补拉回调
    var onWidgetUpsert: ((CloudServerWidgetDTO, String?) -> Void)?
    var onWidgetDelete: ((String, String?) -> Void)?
    var onScriptUpsert: ((CloudServerScriptDTO, String?) -> Void)?
    var onScriptDelete: ((String, String?) -> Void)?
    var onClipUpsert: ((CloudServerClipDTO, String?) -> Void)?
    var onClipDelete: ((String, String?) -> Void)?
    var onStreamReconnected: (() -> Void)?

    // v3.0 Meta-App OS 新增 SSE 实时回调（自动化流端侧动作 & 离线小程序 OTA 热更新）
    var onFlowClientAction: ((CloudFlowClientActionDTO) -> Void)?
    var onMiniAppUpdate: ((String, String, String, String?) -> Void)?

    var sseTask: Task<Void, Never>?
    private static let shortTimeFormatter: DateFormatter = {
        let fmt = DateFormatter()
        fmt.dateFormat = "HH:mm:ss"
        return fmt
    }()

    var isLoggedIn: Bool {
        currentUser != nil && !CloudAccountTokenStore.readToken().isEmpty && !requiresRelogin
    }

    var isAdmin: Bool {
        isLoggedIn && currentUser?.role == "admin"
    }

    var deviceId: String {
        if storedDeviceId.isEmpty {
            storedDeviceId = "ios-\(UUID().uuidString.prefix(12).lowercased())"
        }
        return storedDeviceId
    }

    /// 可选默认服务器地址：默认留空，如需企业/私有打包预填，可在 Info.plist 中注入 CloudDockDefaultServerURL
    static var defaultConfiguredServerURL: String {
        (Bundle.main.object(forInfoDictionaryKey: "CloudDockDefaultServerURL") as? String ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }

    var normalizedBaseURL: String {
        let raw = serverURL
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return raw.isEmpty ? Self.defaultConfiguredServerURL : raw
    }

    var currentAppVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "3.1.0"
    }

    var currentBuildNumber: String {
        Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "16"
    }

    func isNewerRelease(_ release: CloudServerRelease) -> Bool {
        let cmp = Self.compareVersionStrings(release.version, currentAppVersion)
        if cmp != 0 { return cmp > 0 }
        let remoteBuild = Int(release.buildNumber) ?? 0
        let localBuild = Int(currentBuildNumber) ?? 0
        return remoteBuild > localBuild
    }

    private static func compareVersionStrings(_ a: String, _ b: String) -> Int {
        let pa = a.split(separator: ".").map { Int($0) ?? 0 }
        let pb = b.split(separator: ".").map { Int($0) ?? 0 }
        let count = max(pa.count, pb.count)
        for i in 0..<count {
            let va = i < pa.count ? pa[i] : 0
            let vb = i < pb.count ? pb[i] : 0
            if va != vb { return va > vb ? 1 : -1 }
        }
        return 0
    }

    func checkLatestRelease() async throws -> CloudServerRelease? {
        struct LatestResp: Codable { let release: CloudServerRelease? }
        let res: LatestResp = try await requestJSON(path: "/api/public/latest-release", method: "GET", requiresAuth: false)
        latestRelease = res.release
        return res.release
    }

    // MARK: - 认证与账户

    func restoreSessionIfPossible() async -> Bool {
        let token = CloudAccountTokenStore.readToken()
        guard !token.isEmpty, !normalizedBaseURL.isEmpty else { return false }
        do {
            try await refreshProfile()
            requiresRelogin = false
            AppLog.account.info("已恢复云端会话 user=\(self.currentUser?.username ?? "unknown", privacy: .public)")
            await registerDevice()
            startRealtimeStream()
            return true
        } catch CloudAccountError.unauthorized {
            AppLog.account.warning("恢复云端会话失败：登录凭据已失效（需要重新登录）")
            requiresRelogin = true
            return false
        } catch {
            AppLog.account.logError(error, context: "恢复云端会话失败")
            return false
        }
    }

    func login(serverURL: String, username: String, password: String) async throws {
        isBusy = true
        defer { isBusy = false }
        self.serverURL = serverURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let res: AuthResponseDTO = try await requestJSON(
            path: "/api/v1/auth/login",
            method: "POST",
            body: ["username": username.trimmingCharacters(in: .whitespacesAndNewlines), "password": password],
            requiresAuth: false
        )
        CloudAccountTokenStore.saveToken(res.token)
        currentUser = res.user
        requiresRelogin = false
        AppLog.account.info("账号登录成功 user=\(res.user.username, privacy: .public) role=\(res.user.role, privacy: .public)")
        try? await refreshProfile()
        await registerDevice()
        startRealtimeStream()
    }

    func register(serverURL: String, username: String, displayName: String, password: String) async throws {
        isBusy = true
        defer { isBusy = false }
        self.serverURL = serverURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let res: AuthResponseDTO = try await requestJSON(
            path: "/api/v1/auth/register",
            method: "POST",
            body: [
                "username": username.trimmingCharacters(in: .whitespacesAndNewlines),
                "displayName": displayName.trimmingCharacters(in: .whitespacesAndNewlines),
                "password": password
            ],
            requiresAuth: false
        )
        CloudAccountTokenStore.saveToken(res.token)
        currentUser = res.user
        requiresRelogin = false
        try? await refreshProfile()
        await registerDevice()
        startRealtimeStream()
    }

    func logout() {
        AppLog.account.info("账号已退出登录 user=\(self.currentUser?.username ?? "unknown", privacy: .public)")
        stopRealtimeStream()
        CloudAccountTokenStore.deleteToken()
        currentUser = nil
        endpoints = nil
        latestRelease = nil
        isStreamConnected = false
        requiresRelogin = false
        lastPushEventId = 0
    }

    func refreshProfile() async throws {
        let me: MeResponseDTO = try await requestJSON(path: "/api/v1/auth/me", method: "GET")
        currentUser = me.user
        endpoints = me.endpoints
        latestRelease = me.latestRelease
        requiresRelogin = false
    }

    func rotatePushKey() async throws -> String {
        isBusy = true
        defer { isBusy = false }
        let res: RotateKeyResponseDTO = try await requestJSON(path: "/api/v1/auth/rotate-key", method: "POST", body: [:])
        try? await refreshProfile()
        return res.pushKey
    }

    func updateProfile(displayName: String, barkUrl: String, newPassword: String = "") async throws {
        isBusy = true
        defer { isBusy = false }
        var body: [String: Any] = [
            "displayName": displayName.trimmingCharacters(in: .whitespacesAndNewlines),
            "barkUrl": barkUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        ]
        if newPassword.count >= 6 { body["newPassword"] = newPassword }
        let _: [String: AnyCodableShim] = try await requestJSON(path: "/api/v1/auth/profile", method: "PUT", body: body)
        try? await refreshProfile()
    }

    func registerDevice() async {
        guard isLoggedIn else { return }
        let dev = UIDevice.current
        let body: [String: Any] = [
            "deviceId": deviceId,
            "deviceName": dev.name,
            "model": dev.model,
            "osVersion": dev.systemVersion,
            "appVersion": currentAppVersion
        ]
        let _: [String: AnyCodableShim]? = try? await requestJSON(path: "/api/v1/devices/register", method: "POST", body: body)
    }

    // MARK: - 管理员专属 API

    func fetchServerCode() async throws -> CloudServerCodeDTO {
        try await requestJSON(path: "/api/v1/admin/server-code", method: "GET")
    }

    func updateServerCode(random: Bool, customCode: String = "") async throws -> CloudServerCodeDTO {
        let body: [String: Any] = random ? ["random": true] : ["serverCode": customCode.trimmingCharacters(in: .whitespacesAndNewlines)]
        return try await requestJSON(path: "/api/v1/admin/server-code", method: "POST", body: body)
    }

    func fetchAllUsers() async throws -> [CloudServerUser] {
        struct UsersListResp: Codable { let users: [CloudServerUser] }
        let res: UsersListResp = try await requestJSON(path: "/api/v1/admin/users", method: "GET")
        return res.users
    }

    func createUser(username: String, displayName: String, password: String, role: String = "member") async throws -> CloudServerUser {
        struct Resp: Codable { let ok: Bool; let user: CloudServerUser }
        let res: Resp = try await requestJSON(
            path: "/api/v1/admin/users",
            method: "POST",
            body: [
                "username": username.trimmingCharacters(in: .whitespacesAndNewlines),
                "displayName": displayName.trimmingCharacters(in: .whitespacesAndNewlines),
                "password": password,
                "role": role
            ]
        )
        return res.user
    }

    func updateUser(userId: String, displayName: String? = nil, role: String? = nil, status: String? = nil, newPassword: String? = nil) async throws -> CloudServerUser {
        struct Resp: Codable { let ok: Bool; let user: CloudServerUser }
        var body: [String: Any] = [:]
        if let displayName { body["displayName"] = displayName }
        if let role { body["role"] = role }
        if let status { body["status"] = status }
        if let newPassword, newPassword.count >= 6 { body["newPassword"] = newPassword }
        let encoded = userId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? userId
        let res: Resp = try await requestJSON(path: "/api/v1/admin/users/\(encoded)", method: "PUT", body: body)
        return res.user
    }

    func deleteUser(userId: String) async throws {
        let encoded = userId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? userId
        let _: [String: AnyCodableShim] = try await requestJSON(path: "/api/v1/admin/users/\(encoded)", method: "DELETE")
    }

    func rotateUserPushKey(userId: String) async throws -> String {
        let encoded = userId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? userId
        let res: RotateKeyResponseDTO = try await requestJSON(path: "/api/v1/admin/users/\(encoded)/rotate-key", method: "POST", body: [:])
        if userId == currentUser?.id { try? await refreshProfile() }
        return res.pushKey
    }

    func fetchAdminDevices() async throws -> [CloudServerDeviceDTO] {
        struct Resp: Codable { let devices: [CloudServerDeviceDTO] }
        let res: Resp = try await requestJSON(path: "/api/v1/admin/udids", method: "GET")
        return res.devices
    }

    // MARK: - 消息中心 & 交互式动作 API

    func pullMessages() async throws -> [CloudServerMessageDTO] {
        let res: MessagesResponseDTO = try await requestJSON(path: "/api/v1/messages?limit=150", method: "GET")
        return res.messages
    }

    func markMessageRead(remoteId: Int) async {
        let _: [String: AnyCodableShim]? = try? await requestJSON(path: "/api/v1/messages/\(remoteId)/read", method: "POST", body: [:])
    }

    func markAllMessagesRead() async {
        let _: [String: AnyCodableShim]? = try? await requestJSON(path: "/api/v1/messages/read-all", method: "POST", body: [:])
    }

    func deleteRemoteMessage(remoteId: Int) async {
        let _: [String: AnyCodableShim]? = try? await requestJSON(path: "/api/v1/messages/\(remoteId)", method: "DELETE")
    }

    func clearReadRemoteMessages() async {
        let _: [String: AnyCodableShim]? = try? await requestJSON(path: "/api/v1/messages/clear-read", method: "DELETE")
    }

    /// 触发消息卡片内的交互式动作按钮（由服务端安全代发防 SSRF）
    func runMessageAction(messageId: Int, actionIndex: Int) async throws -> CloudWebhookRunResultDTO {
        try await requestJSON(
            path: "/api/v1/messages/\(messageId)/action",
            method: "POST",
            body: ["actionIndex": actionIndex]
        )
    }

    // MARK: - 应用列表与桌面排版云同步

    func pullAppsAndLayout() async throws -> CloudAppsSyncResult {
        let res: AppsResponseDTO = try await requestJSON(path: "/api/v1/apps", method: "GET")
        if let maxId = res.latestEventId, lastPushEventId == 0 {
            lastPushEventId = maxId
        }
        lastSyncText = Self.shortTimeNow()
        return CloudAppsSyncResult(apps: res.apps, layout: res.layout)
    }

    func syncDesktopLayout(orderedIds: [String], pinnedIds: [String], widgets: [String]) async {
        guard isLoggedIn else { return }
        let body: [String: Any] = [
            "orderedIds": orderedIds,
            "pinnedIds": pinnedIds,
            "widgets": widgets
        ]
        let _: [String: AnyCodableShim]? = try? await requestJSON(path: "/api/v1/desktop/layout", method: "PUT", body: body)
    }

    func pullMissedPushEvents() async throws -> [CloudPushEventEnvelope] {
        let res: PushEventsResponseDTO = try await requestJSON(path: "/api/v1/push/events?since=\(lastPushEventId)", method: "GET")
        for ev in res.events where ev.eventId > lastPushEventId {
            lastPushEventId = ev.eventId
        }
        return res.events
    }

    func uploadDesktopBackup(apps: [CloudApp], widgets: [String], includeLayout: Bool = true) async throws -> Int {
        isBusy = true
        defer { isBusy = false }
        let sorted = apps.sorted { $0.sortOrder < $1.sortOrder }
        let serialized: [[String: Any]] = sorted.compactMap { app in
            if app.isSystemApp || app.entryURL.hasPrefix("clouddock-tool://") { return nil }
            if app.isBuiltin && app.appKind == .web { return nil }
            var item: [String: Any] = [
                "id": app.id,
                "name": app.name,
                "subtitle": app.subtitle,
                "entry": app.entryURL,
                "lanEntry": app.lanURL ?? "",
                "icon": app.iconURL ?? "",
                "symbol": app.symbolName,
                "themeColor": app.accentHex,
                "category": app.category,
                "sortOrder": app.sortOrder,
                "pinned": app.isPinned,
                "ssoGroup": app.ssoGroup ?? "",
                "bottomBarMode": app.bottomBarStyle.rawValue,
                "enableBridge": app.enableBridge,
                "allowInsecureTLS": app.allowInsecureTLS,
                "keepAlive": app.keepAlive,
                "offlineZipUrl": app.offlineZipURL ?? "",
                "requireLock": app.requireLock,
                "isHidden": app.isHidden,
                "userAgent": app.userAgent ?? "",
                "edgeSwipeBack": app.edgeSwipeBack,
                "appKind": app.appKind.rawValue,
                "permissions": app.declaredPermissions,
                "offlineSha256": app.offlineSha256 ?? "",
                "offlineVersion": app.offlineVersion ?? ""
            ]
            if let schemaStr = app.sduiSchemaJSON,
               let data = schemaStr.data(using: .utf8),
               let parsed = try? JSONSerialization.jsonObject(with: data) {
                item["sduiSchema"] = parsed
            }
            return item
        }
        var payload: [String: Any] = ["apps": serialized]
        if includeLayout {
            payload["layout"] = [
                "orderedIds": sorted.map(\.id),
                "pinnedIds": sorted.filter(\.isPinned).map(\.id),
                "widgets": widgets
            ]
        }
        struct SyncResp: Codable { let ok: Bool; let syncedCount: Int }
        let res: SyncResp = try await requestJSON(
            path: "/api/v1/apps/sync-upload",
            method: "POST",
            body: payload
        )
        lastSyncText = Self.shortTimeNow()
        return res.syncedCount
    }

    func deleteRemoteApp(id: String) async {
        guard isLoggedIn else { return }
        let encoded = id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? id
        let _: [String: AnyCodableShim]? = try? await requestJSON(path: "/api/v1/apps/\(encoded)", method: "DELETE")
    }

    // MARK: - 自动登录规则加密云同步

    func pullAutoLoginRules() async throws -> [CloudAutoLoginRuleDTO] {
        struct Resp: Codable { let rules: [CloudAutoLoginRuleDTO] }
        let res: Resp = try await requestJSON(path: "/api/v1/autologin/rules", method: "GET")
        return res.rules
    }

    func syncAutoLoginRule(
        id: String,
        siteName: String,
        siteURL: String,
        username: String,
        password: String,
        autoSubmit: Bool,
        requireBiometrics: Bool,
        isEnabled: Bool,
        userSelector: String?,
        passSelector: String?,
        submitSelector: String?
    ) async {
        guard isLoggedIn else { return }
        let item: [String: Any] = [
            "id": id,
            "siteName": siteName,
            "siteURL": siteURL,
            "username": username,
            "password": password,
            "autoSubmit": autoSubmit,
            "requireBiometrics": requireBiometrics,
            "isEnabled": isEnabled,
            "userSelector": userSelector ?? "",
            "passSelector": passSelector ?? "",
            "submitSelector": submitSelector ?? ""
        ]
        let _: [String: AnyCodableShim]? = try? await requestJSON(
            path: "/api/v1/autologin/rules",
            method: "POST",
            body: ["rules": [item]]
        )
    }

    func deleteAutoLoginRule(id: String) async {
        guard isLoggedIn else { return }
        let encoded = id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? id
        let _: [String: AnyCodableShim]? = try? await requestJSON(path: "/api/v1/autologin/rules/\(encoded)", method: "DELETE")
    }

    // MARK: - 主屏动态小组件引擎 API

    func pullWidgets() async throws -> [CloudServerWidgetDTO] {
        struct Resp: Codable { let widgets: [CloudServerWidgetDTO] }
        let res: Resp = try await requestJSON(path: "/api/v1/widgets", method: "GET")
        return res.widgets
    }

    @discardableResult
    func upsertWidget(_ req: CloudWidgetUpsertRequest) async throws -> CloudServerWidgetDTO {
        struct Resp: Codable { let ok: Bool; let widget: CloudServerWidgetDTO }
        var body: [String: Any] = [
            "title": req.title,
            "subtitle": req.subtitle,
            "template": req.template,
            "size": req.size,
            "accentHex": req.accentHex,
            "scope": req.scope,
            "sourceMode": req.sourceMode,
            "dataUrl": req.dataUrl,
            "refreshSeconds": req.refreshSeconds,
            "sortOrder": req.sortOrder,
            "isEnabled": req.isEnabled
        ]
        if let id = req.id, !id.isEmpty { body["id"] = id }
        if let appId = req.appId, !appId.isEmpty { body["appId"] = appId }
        if let data = req.payloadJSON.data(using: .utf8),
           let parsed = try? JSONSerialization.jsonObject(with: data) {
            body["payload"] = parsed
        } else {
            body["payload"] = [:]
        }
        let res: Resp = try await requestJSON(path: "/api/v1/widgets", method: "POST", body: body)
        return res.widget
    }

    func deleteWidget(id: String) async throws {
        let encoded = id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? id
        let _: [String: AnyCodableShim] = try await requestJSON(path: "/api/v1/widgets/\(encoded)", method: "DELETE")
    }

    func reorderWidgets(orderedIds: [String]) async throws {
        let _: [String: AnyCodableShim] = try await requestJSON(
            path: "/api/v1/widgets/reorder",
            method: "PUT",
            body: ["orderedIds": orderedIds]
        )
    }

    // MARK: - 按站点 Userscript / 自定义 CSS API

    func pullScripts() async throws -> [CloudServerScriptDTO] {
        struct Resp: Codable { let scripts: [CloudServerScriptDTO] }
        let res: Resp = try await requestJSON(path: "/api/v1/scripts", method: "GET")
        return res.scripts
    }

    @discardableResult
    func upsertScript(_ req: CloudScriptUpsertRequest) async throws -> CloudServerScriptDTO {
        struct Resp: Codable { let ok: Bool; let script: CloudServerScriptDTO }
        var body: [String: Any] = [
            "name": req.name,
            "matchPattern": req.matchPattern,
            "jsCode": req.jsCode,
            "cssCode": req.cssCode,
            "runAt": req.runAt,
            "isEnabled": req.isEnabled
        ]
        if let id = req.id, !id.isEmpty { body["id"] = id }
        let res: Resp = try await requestJSON(path: "/api/v1/scripts", method: "POST", body: body)
        return res.script
    }

    func deleteScript(id: String) async throws {
        let encoded = id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? id
        let _: [String: AnyCodableShim] = try await requestJSON(path: "/api/v1/scripts/\(encoded)", method: "DELETE")
    }

    // MARK: - 运维快捷动作（Webhook Actions）API

    func pullActions() async throws -> [CloudServerActionDTO] {
        struct Resp: Codable { let actions: [CloudServerActionDTO] }
        let res: Resp = try await requestJSON(path: "/api/v1/actions", method: "GET")
        return res.actions
    }

    @discardableResult
    func upsertAction(_ req: CloudActionUpsertRequest) async throws -> CloudServerActionDTO {
        struct Resp: Codable { let ok: Bool; let action: CloudServerActionDTO }
        var body: [String: Any] = [
            "name": req.name,
            "subtitle": req.subtitle,
            "icon": req.icon,
            "accentHex": req.accentHex,
            "method": req.method.uppercased(),
            "url": req.url,
            "bodyTemplate": req.bodyTemplate,
            "requireConfirm": req.requireConfirm,
            "requireBiometrics": req.requireBiometrics,
            "extractPath": req.extractPath,
            "sortOrder": req.sortOrder
        ]
        if let id = req.id, !id.isEmpty { body["id"] = id }
        if let headers = req.headers { body["headers"] = headers }
        let res: Resp = try await requestJSON(path: "/api/v1/actions", method: "POST", body: body)
        return res.action
    }

    func deleteAction(id: String) async throws {
        let encoded = id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? id
        let _: [String: AnyCodableShim] = try await requestJSON(path: "/api/v1/actions/\(encoded)", method: "DELETE")
    }

    func runAction(id: String) async throws -> CloudWebhookRunResultDTO {
        let encoded = id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? id
        return try await requestJSON(path: "/api/v1/actions/\(encoded)/run", method: "POST", body: [:])
    }

    // MARK: - 跨端云翼剪贴板 / 闪念 API

    func pullClips() async throws -> [CloudServerClipDTO] {
        struct Resp: Codable { let clips: [CloudServerClipDTO] }
        let res: Resp = try await requestJSON(path: "/api/v1/clips", method: "GET")
        return res.clips
    }

    @discardableResult
    func upsertClip(_ req: CloudClipUpsertRequest) async throws -> CloudServerClipDTO {
        struct Resp: Codable { let ok: Bool; let clip: CloudServerClipDTO }
        var body: [String: Any] = [
            "title": req.title,
            "content": req.content,
            "kind": req.kind,
            "sourceApp": req.sourceApp,
            "isPinned": req.isPinned
        ]
        if let id = req.id, !id.isEmpty { body["id"] = id }
        let res: Resp = try await requestJSON(path: "/api/v1/clips", method: "POST", body: body)
        return res.clip
    }

    func deleteClip(id: String) async throws {
        let encoded = id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? id
        let _: [String: AnyCodableShim] = try await requestJSON(path: "/api/v1/clips/\(encoded)", method: "DELETE")
    }

    // MARK: - AI 流式速读问答代理

    /// 流式请求 `/api/v1/ai/chat`，逐增量通过 `onDelta` 回调推送，同时返回完整聚合回复
    @discardableResult
    func streamAIChat(
        messages: [CloudAIChatMessage],
        contextText: String = "",
        mode: String = "qa",
        model: String? = nil,
        customBaseURL: String? = nil,
        customApiKey: String? = nil,
        onDelta: @escaping @MainActor (String) -> Void
    ) async throws -> String {
        let base = normalizedBaseURL
        guard !base.isEmpty, let url = URL(string: "\(base)/api/v1/ai/chat") else {
            throw CloudAccountError.invalidServerURL
        }
        let token = CloudAccountTokenStore.readToken()
        guard !token.isEmpty else { throw CloudAccountError.notLoggedIn }

        var payload: [String: Any] = [
            "messages": messages.map { ["role": $0.role, "content": $0.content] },
            "contextText": contextText,
            "mode": mode,
            "stream": true
        ]
        if let model, !model.isEmpty { payload["model"] = model }
        if let customBaseURL, !customBaseURL.isEmpty { payload["customBaseURL"] = customBaseURL }
        if let customApiKey, !customApiKey.isEmpty { payload["customApiKey"] = customApiKey }

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 95
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        req.httpBody = try JSONSerialization.data(withJSONObject: payload)

        let (bytes, response) = try await URLSession.shared.bytes(for: req)
        guard let http = response as? HTTPURLResponse else {
            throw CloudAccountError.serverError("AI 服务响应无效")
        }
        if http.statusCode == 401 || http.statusCode == 403 {
            requiresRelogin = true
            throw CloudAccountError.unauthorized("登录已过期，请重新登录云壳账号")
        }
        if !(200...299).contains(http.statusCode) {
            var errData = Data()
            for try await b in bytes {
                errData.append(b)
                if errData.count > 4096 { break }
            }
            if let errObj = try? JSONDecoder().decode(ErrorResponseDTO.self, from: errData), let msg = errObj.error {
                throw CloudAccountError.serverError(msg)
            }
            throw CloudAccountError.serverError("AI 请求失败 (HTTP \(http.statusCode))")
        }

        var fullReply = ""
        for try await line in bytes.lines {
            if Task.isCancelled { break }
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.hasPrefix("data:") else { continue }
            let bodyStr = String(trimmed.dropFirst(5)).trimmingCharacters(in: .whitespaces)
            if bodyStr == "[DONE]" { break }
            if let data = bodyStr.data(using: .utf8),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let delta = obj["delta"] as? String,
               !delta.isEmpty {
                fullReply.append(delta)
                onDelta(delta)
            }
        }
        return fullReply
    }

    // MARK: - 自有平台免密直达 SSO Ticket

    func issueSSOTicket(appId: String) async throws -> CloudSSOTicketDTO {
        try await requestJSON(
            path: "/api/v1/sso/ticket",
            method: "POST",
            body: ["appId": appId]
        )
    }

    // MARK: - 通用 HTTP JSON 请求

    func requestJSON<T: Decodable>(
        path: String,
        method: String,
        body: [String: Any]? = nil,
        requiresAuth: Bool = true
    ) async throws -> T {
        let base = normalizedBaseURL
        guard !base.isEmpty, let url = URL(string: "\(base)\(path)") else {
            throw CloudAccountError.invalidServerURL
        }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.timeoutInterval = 15
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        if requiresAuth {
            let token = CloudAccountTokenStore.readToken()
            guard !token.isEmpty else { throw CloudAccountError.notLoggedIn }
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        if let body {
            req.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
        }

        let (data, response) = try await URLSession.shared.data(for: req)
        guard let http = response as? HTTPURLResponse else {
            throw CloudAccountError.serverError("网络响应无效")
        }
        if http.statusCode == 401 || http.statusCode == 403 {
            if requiresAuth {
                requiresRelogin = true
            }
            let msg = (try? JSONDecoder().decode(ErrorResponseDTO.self, from: data))?.error
                ?? "登录已失效或无权限 (HTTP \(http.statusCode))"
            AppLog.network.warning("API 鉴权失败 \(method, privacy: .public) \(path, privacy: .public) HTTP \(http.statusCode, privacy: .public)")
            throw CloudAccountError.unauthorized(msg)
        }
        if !(200...299).contains(http.statusCode) {
            AppLog.network.warning("API 请求异常 \(method, privacy: .public) \(path, privacy: .public) HTTP \(http.statusCode, privacy: .public)")
            if let errObj = try? JSONDecoder().decode(ErrorResponseDTO.self, from: data), let msg = errObj.error {
                throw CloudAccountError.serverError(msg)
            }
            throw CloudAccountError.serverError("请求失败 (HTTP \(http.statusCode))")
        }
        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            AppLog.network.logError(error, context: "API 响应解码失败 \(method) \(path)")
            throw error
        }
    }

    static func shortTimeNow() -> String {
        shortTimeFormatter.string(from: Date())
    }
}

struct AnyCodableShim: Decodable {
    init(from decoder: Decoder) throws {}
}
