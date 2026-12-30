import Foundation
import Security
import SwiftUI
import UIKit

// MARK: - Keychain JWT 加密存储

enum CloudAccountTokenStore {
    private static let service = "com.clouddock.server.jwt"
    private static let account = "default"

    @discardableResult
    static func saveToken(_ token: String) -> Bool {
        deleteToken()
        guard !token.isEmpty, let data = token.data(using: .utf8) else { return true }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        return SecItemAdd(query as CFDictionary, nil) == errSecSuccess
    }

    static func readToken() -> String {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data else { return "" }
        return String(data: data, encoding: .utf8) ?? ""
    }

    static func deleteToken() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
    }
}

// MARK: - 服务端响应 DTO

struct CloudServerUser: Codable, Equatable, Identifiable {
    let id: String
    let username: String
    let displayName: String
    let role: String
    let status: String?
    let barkUrl: String?
    let pushKey: String?
    let createdAt: String?

    var isActive: Bool {
        (status ?? "active") == "active"
    }
}

struct CloudServerEndpoints: Codable, Equatable {
    let docsURL: String?
    let apiMarkdownURL: String?
    let notifyURL: String?
    let appPushURL: String?
    let appRemoveURL: String?
    let widgetPushURL: String?
    let widgetRemoveURL: String?
    let ssoVerifyURL: String?
    let installPageURL: String?
    let autoInstallPageURL: String?
    let udidPageURL: String?
    let anisetteURL: String?
    let sidestoreSourceURL: String?
    let sidestoreAddSourceURL: String?
}

struct CloudAutoLoginRuleDTO: Codable, Equatable {
    let id: String
    let siteName: String
    let siteURL: String
    let username: String
    let password: String?
    /// 当服务端 vault 密钥轮换或解密失败时为 true，客户端必须跳过覆写本地 Keychain 密码！
    let decryptFailed: Bool?
    let keyVersion: Int?
    let autoSubmit: Bool
    let requireBiometrics: Bool
    let isEnabled: Bool
    let userSelector: String?
    let passSelector: String?
    let submitSelector: String?
    let updatedAt: String?
}

struct CloudServerRelease: Codable, Equatable, Identifiable {
    let id: Int
    let appName: String
    let bundleId: String
    let version: String
    let buildNumber: String
    let sizeBytes: Int
    let changelog: String?
    let signingNote: String?
    let ipaURL: String?
    let itmsURL: String?
    let installPageURL: String?
    let autoInstallPageURL: String?
    let sidestoreSourceURL: String?
    let sidestoreAddSourceURL: String?
    let sidestoreInstallURL: String?
}

struct CloudServerAppDTO: Codable {
    let id: String
    let scope: String?
    let name: String
    let subtitle: String?
    let entry: String
    let lanEntry: String?
    let icon: String?
    let symbol: String?
    let themeColor: String?
    let category: String?
    let sortOrder: Int?
    let pinned: Bool?
    let ssoGroup: String?
    let bottomBarMode: String?
    let enableBridge: Bool?
    let allowInsecureTLS: Bool?
    let keepAlive: Bool?
    let offlineZipUrl: String?
    // v2.1+ 新增可选同步字段
    let requireLock: Bool?
    let isHidden: Bool?
    let userAgent: String?
    let edgeSwipeBack: Bool?
    // v3.0 Meta-App OS 新增可选同步字段（SDUI / 离线小程序权限与校验和）
    let appKind: String?
    let sduiSchema: RawJSONValue?
    let permissions: [String]?
    let offlineSha256: String?
    let offlineVersion: String?

    var sduiSchemaJSON: String? {
        sduiSchema?.rawJSON
    }
}

struct CloudDesktopLayoutDTO: Codable {
    let orderedIds: [String]?
    let pinnedIds: [String]?
    let widgets: [String]?
}

struct CloudServerMessageExtraDTO: Codable {
    let actions: [MessageActionItem]?
}

struct CloudServerMessageDTO: Codable, Identifiable {
    let id: Int
    let title: String
    let body: String
    let group: String
    let level: String
    let jumpUrl: String?
    let iconUrl: String?
    let sound: String?
    let isRead: Bool
    let createdAt: String?
    let extra: CloudServerMessageExtraDTO?

    /// 从 `extra.actions` 解析出的交互式动作按钮数组
    var actions: [MessageActionItem] {
        extra?.actions ?? []
    }

    var actionsJSONString: String? {
        let items = actions
        guard !items.isEmpty,
              let data = try? JSONEncoder().encode(items),
              let str = String(data: data, encoding: .utf8) else {
            return nil
        }
        return str
    }
}

struct CloudServerDeviceDTO: Codable, Identifiable {
    var id: String { deviceId }
    let deviceId: String
    let deviceName: String
    let model: String?
    let osVersion: String?
    let appVersion: String?
    let udid: String?
    let username: String?
    let displayName: String?
    let online: Bool
    let lastSeenAt: String?
}

struct CloudServerCodeDTO: Codable {
    let serverCode: String
    let updatedAt: String?
}

// MARK: - v2.1 / v2.2 / v2.3 全新服务端 DTO（小组件 / 脚本 / 运维动作 / 剪贴板 / AI / SSO）

/// 灵活解码任意 JSON 载荷并转换为 JSON 字符串（用于小组件动态 payload）
struct RawJSONValue: Codable {
    let rawJSON: String

    init(rawJSON: String = "{}") {
        self.rawJSON = rawJSON
    }

    init(from decoder: Decoder) throws {
        let single = try decoder.singleValueContainer()
        if let str = try? single.decode(String.self) {
            self.rawJSON = str
            return
        }
        if let obj = try? single.decode([String: AnyCodableValue].self),
           let data = try? JSONEncoder().encode(obj),
           let str = String(data: data, encoding: .utf8) {
            self.rawJSON = str
            return
        }
        if let arr = try? single.decode([AnyCodableValue].self),
           let data = try? JSONEncoder().encode(arr),
           let str = String(data: data, encoding: .utf8) {
            self.rawJSON = str
            return
        }
        self.rawJSON = "{}"
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        if let data = rawJSON.data(using: .utf8),
           let decoded = try? JSONDecoder().decode(AnyCodableValue.self, from: data) {
            try container.encode(decoded)
        } else {
            try container.encode(rawJSON)
        }
    }
}

private enum AnyCodableValue: Codable {
    case null
    case bool(Bool)
    case int(Int)
    case double(Double)
    case string(String)
    case array([AnyCodableValue])
    case object([String: AnyCodableValue])

    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let b = try? c.decode(Bool.self) { self = .bool(b) }
        else if let i = try? c.decode(Int.self) { self = .int(i) }
        else if let d = try? c.decode(Double.self) { self = .double(d) }
        else if let s = try? c.decode(String.self) { self = .string(s) }
        else if let a = try? c.decode([AnyCodableValue].self) { self = .array(a) }
        else if let o = try? c.decode([String: AnyCodableValue].self) { self = .object(o) }
        else { self = .null }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .null: try c.encodeNil()
        case .bool(let v): try c.encode(v)
        case .int(let v): try c.encode(v)
        case .double(let v): try c.encode(v)
        case .string(let v): try c.encode(v)
        case .array(let v): try c.encode(v)
        case .object(let v): try c.encode(v)
        }
    }
}

struct CloudServerWidgetDTO: Codable, Identifiable {
    let id: String
    let scope: String?
    let appId: String?
    let title: String
    let subtitle: String?
    let template: String
    let size: String?
    let accentHex: String?
    let sourceMode: String?
    let dataUrl: String?
    let refreshSeconds: Int?
    let payload: RawJSONValue?
    let sortOrder: Int?
    let isEnabled: Bool?
    let updatedAt: String?

    var payloadJSON: String {
        payload?.rawJSON ?? "{}"
    }
}

struct CloudWidgetUpsertRequest {
    var id: String?
    var title: String
    var subtitle: String = ""
    var template: String = WidgetTemplate.metric.rawValue
    var size: String = WidgetSize.medium.rawValue
    var accentHex: String = "#0284C7"
    var appId: String? = nil
    var scope: String = "user"
    var sourceMode: String = "push"
    var dataUrl: String = ""
    var refreshSeconds: Int = 300
    var payloadJSON: String = "{}"
    var sortOrder: Int = 0
    var isEnabled: Bool = true
}

struct CloudServerScriptDTO: Codable, Identifiable {
    let id: String
    let name: String
    let matchPattern: String
    let jsCode: String?
    let cssCode: String?
    let runAt: String?
    let isEnabled: Bool?
    let updatedAt: String?
}

struct CloudScriptUpsertRequest {
    var id: String?
    var name: String
    var matchPattern: String
    var jsCode: String = ""
    var cssCode: String = ""
    var runAt: String = "end" // "start" | "end"
    var isEnabled: Bool = true
}

struct CloudServerActionDTO: Codable, Identifiable {
    let id: String
    let name: String
    let subtitle: String?
    let icon: String?
    let accentHex: String?
    let method: String
    let url: String
    let hasHeaders: Bool?
    let headerKeys: [String]?
    let bodyTemplate: String?
    let requireConfirm: Bool?
    let requireBiometrics: Bool?
    let extractPath: String?
    let sortOrder: Int?
    let updatedAt: String?
}

struct CloudActionUpsertRequest {
    var id: String?
    var name: String
    var subtitle: String = ""
    var icon: String = "bolt.fill"
    var accentHex: String = "#0284C7"
    var method: String = "POST"
    var url: String
    var headers: [String: String]? = nil
    var bodyTemplate: String = ""
    var requireConfirm: Bool = true
    var requireBiometrics: Bool = false
    var extractPath: String = ""
    var sortOrder: Int = 50
}

struct CloudWebhookRunResultDTO: Codable {
    let ok: Bool
    let statusCode: Int?
    let summary: String?
    let error: String?
}

struct CloudServerClipDTO: Codable, Identifiable {
    let id: String
    let title: String?
    let content: String
    let kind: String?
    let sourceApp: String?
    let isPinned: Bool?
    let createdAt: String?
    let updatedAt: String?
}

struct CloudClipUpsertRequest {
    var id: String?
    var title: String = ""
    var content: String
    var kind: String = CloudClipKind.text.rawValue
    var sourceApp: String = ""
    var isPinned: Bool = false
}

struct CloudAIChatMessage: Codable, Equatable, Identifiable {
    var id: String = UUID().uuidString
    var role: String // "user" | "assistant" | "system"
    var content: String

    private enum CodingKeys: String, CodingKey {
        case role, content
    }
}

struct CloudSSOTicketDTO: Codable {
    let ok: Bool
    let ticket: String
    let expiresAt: String?
    let headerName: String?
    let queryParam: String?
}

struct MiniAppUpdateEventDTO: Decodable {
    let appId: String?
    let version: String
    let zipUrl: String
    let sha256: String?

    private enum CodingKeys: String, CodingKey {
        case appId, version, zipUrl, offlineZipUrl, sha256, offlineSha256
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.appId = try? c.decodeIfPresent(String.self, forKey: .appId)
        self.version = (try? c.decode(String.self, forKey: .version)) ?? ""
        self.zipUrl = (try? c.decode(String.self, forKey: .zipUrl))
            ?? (try? c.decode(String.self, forKey: .offlineZipUrl))
            ?? ""
        self.sha256 = (try? c.decodeIfPresent(String.self, forKey: .sha256))
            ?? (try? c.decodeIfPresent(String.self, forKey: .offlineSha256))
    }
}

// MARK: - SSE 推送事件封装

struct CloudPushEventEnvelope: Decodable {
    let eventId: Int
    let eventType: String
    let appId: String
    let message: String?
    let appPayload: CloudServerAppDTO?
    let releasePayload: CloudServerRelease?
    let messagePayload: CloudServerMessageDTO?
    let widgetPayload: CloudServerWidgetDTO?
    let scriptPayload: CloudServerScriptDTO?
    let clipPayload: CloudServerClipDTO?
    let flowActionPayload: CloudFlowClientActionDTO?
    let miniAppUpdatePayload: MiniAppUpdateEventDTO?

    private enum CodingKeys: String, CodingKey {
        case eventId, eventType, appId, message, payload
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        eventId = try c.decode(Int.self, forKey: .eventId)
        eventType = try c.decode(String.self, forKey: .eventType)
        appId = try c.decode(String.self, forKey: .appId)
        message = try c.decodeIfPresent(String.self, forKey: .message)

        appPayload = eventType == "app_upsert" ? (try? c.decode(CloudServerAppDTO.self, forKey: .payload)) : nil
        releasePayload = eventType == "ipa_install" ? (try? c.decode(CloudServerRelease.self, forKey: .payload)) : nil
        messagePayload = eventType == "message_new" ? (try? c.decode(CloudServerMessageDTO.self, forKey: .payload)) : nil
        widgetPayload = eventType == "widget_upsert" ? (try? c.decode(CloudServerWidgetDTO.self, forKey: .payload)) : nil
        scriptPayload = eventType == "script_upsert" ? (try? c.decode(CloudServerScriptDTO.self, forKey: .payload)) : nil
        clipPayload = eventType == "clip_upsert" ? (try? c.decode(CloudServerClipDTO.self, forKey: .payload)) : nil
        flowActionPayload = eventType == "flow_client_action" ? (try? c.decode(CloudFlowClientActionDTO.self, forKey: .payload)) : nil
        miniAppUpdatePayload = eventType == "miniapp_update" ? (try? c.decode(MiniAppUpdateEventDTO.self, forKey: .payload)) : nil
    }
}

private struct AuthResponseDTO: Codable {
    let token: String
    let user: CloudServerUser
}

private struct MeResponseDTO: Codable {
    let user: CloudServerUser
    let unreadMessages: Int?
    let latestEventId: Int?
    let latestRelease: CloudServerRelease?
    let endpoints: CloudServerEndpoints?
}

struct CloudAppsSyncResult {
    let apps: [CloudServerAppDTO]
    let layout: CloudDesktopLayoutDTO?
}

private struct AppsResponseDTO: Codable {
    let apps: [CloudServerAppDTO]
    let layout: CloudDesktopLayoutDTO?
    let latestEventId: Int?
}

private struct MessagesResponseDTO: Codable {
    let unreadCount: Int
    let messages: [CloudServerMessageDTO]
}

private struct PushEventsResponseDTO: Decodable {
    let events: [CloudPushEventEnvelope]
}

private struct RotateKeyResponseDTO: Codable {
    let ok: Bool
    let pushKey: String
}

private struct ErrorResponseDTO: Codable {
    let error: String?
}

enum CloudAccountError: LocalizedError {
    case invalidServerURL
    case notLoggedIn
    case unauthorized(String)
    case serverError(String)

    var errorDescription: String? {
        switch self {
        case .invalidServerURL: return "服务器地址格式无效，请填写 http(s):// 开头地址"
        case .notLoggedIn: return "请先登录云壳服务器账号"
        case .unauthorized(let msg): return msg
        case .serverError(let msg): return msg
        }
    }
}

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

    private var sseTask: Task<Void, Never>?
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
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "3.0.0"
    }

    var currentBuildNumber: String {
        Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "15"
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
            await registerDevice()
            startRealtimeStream()
            return true
        } catch CloudAccountError.unauthorized {
            requiresRelogin = true
            return false
        } catch {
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

    // MARK: - v3.0 SDUI 零前端声明式原生微应用 API

    @discardableResult
    func saveSDUIApp(
        id: String? = nil,
        name: String,
        subtitle: String = "",
        symbol: String = "rectangle.3.group.fill",
        themeColor: String = "#0284C7",
        category: String = "微应用",
        pinned: Bool = false,
        sduiSchemaJSON: String
    ) async throws -> CloudServerAppDTO {
        struct Resp: Codable { let ok: Bool?; let app: CloudServerAppDTO }
        var body: [String: Any] = [
            "name": name.trimmingCharacters(in: .whitespacesAndNewlines),
            "subtitle": subtitle.trimmingCharacters(in: .whitespacesAndNewlines),
            "symbol": symbol,
            "themeColor": themeColor,
            "category": category,
            "pinned": pinned,
            "appKind": CloudAppKind.sdui.rawValue,
            "entry": "clouddock-sdui://\(id ?? UUID().uuidString.lowercased())"
        ]
        if let id, !id.isEmpty {
            body["id"] = id
        }
        if let data = sduiSchemaJSON.data(using: .utf8),
           let parsed = try? JSONSerialization.jsonObject(with: data) {
            body["sduiSchema"] = parsed
        } else {
            body["sduiSchema"] = sduiSchemaJSON
        }
        let res: Resp = try await requestJSON(path: "/api/v1/apps/sdui", method: "POST", body: body)
        return res.app
    }

    // MARK: - v3.0 CloudFlow 跨应用自动化流 API

    func pullFlows() async throws -> [CloudFlowDTO] {
        struct Resp: Codable { let flows: [CloudFlowDTO] }
        let res: Resp = try await requestJSON(path: "/api/v1/flows", method: "GET")
        return res.flows
    }

    @discardableResult
    func upsertFlow(_ req: CloudFlowUpsertRequest) async throws -> CloudFlowDTO {
        struct Resp: Codable { let ok: Bool?; let flow: CloudFlowDTO }
        var body: [String: Any] = [
            "name": req.name.trimmingCharacters(in: .whitespacesAndNewlines),
            "desc": req.desc,
            "triggerType": req.triggerType,
            "cooldownSeconds": req.cooldownSeconds,
            "isEnabled": req.isEnabled
        ]
        if let id = req.id, !id.isEmpty {
            body["id"] = id
        }
        if let cfgData = req.triggerConfigJSON.data(using: .utf8),
           let cfgObj = try? JSONSerialization.jsonObject(with: cfgData) {
            body["triggerConfig"] = cfgObj
        } else {
            body["triggerConfig"] = [:]
        }
        if let actData = req.actionsJSON.data(using: .utf8),
           let actObj = try? JSONSerialization.jsonObject(with: actData) {
            body["actions"] = actObj
        } else {
            body["actions"] = []
        }
        let res: Resp = try await requestJSON(path: "/api/v1/flows", method: "POST", body: body)
        return res.flow
    }

    func deleteFlow(id: String) async throws {
        let encoded = id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? id
        let _: [String: AnyCodableShim] = try await requestJSON(path: "/api/v1/flows/\(encoded)", method: "DELETE")
    }

    @discardableResult
    func runFlow(id: String, input: [String: Any] = [:]) async throws -> CloudFlowRunDTO {
        struct Resp: Codable {
            let ok: Bool?
            let run: CloudFlowRunDTO?
            let id: String?
            let flowId: String?
            let status: String?
            let summary: String?
            let error: String?
            let durationMs: Int?
        }
        let encoded = id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? id
        let res: Resp = try await requestJSON(
            path: "/api/v1/flows/\(encoded)/run",
            method: "POST",
            body: ["input": input]
        )
        if let run = res.run {
            return run
        }
        return CloudFlowRunDTO(
            id: res.id ?? UUID().uuidString,
            flowId: res.flowId ?? id,
            status: res.status ?? ((res.ok ?? true) ? "success" : "failed"),
            summary: res.summary,
            error: res.error,
            durationMs: res.durationMs
        )
    }

    func pullFlowRuns(flowId: String? = nil, limit: Int = 50) async throws -> [CloudFlowRunDTO] {
        struct Resp: Codable { let runs: [CloudFlowRunDTO] }
        let path: String
        if let flowId, !flowId.isEmpty {
            let encoded = flowId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? flowId
            path = "/api/v1/flows/\(encoded)/runs?limit=\(max(1, min(limit, 200)))"
        } else {
            path = "/api/v1/flows/runs?limit=\(max(1, min(limit, 200)))"
        }
        let res: Resp = try await requestJSON(path: path, method: "GET")
        return res.runs
    }

    // MARK: - v3.0 Circle Store 私有小程序商店 API

    func pullStorePackages(category: String? = nil, search: String? = nil) async throws -> [StorePackageDTO] {
        struct Resp: Codable { let packages: [StorePackageDTO] }
        var queryParts: [String] = []
        if let category, !category.isEmpty,
           let q = category.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) {
            queryParts.append("category=\(q)")
        }
        if let search, !search.isEmpty,
           let q = search.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) {
            queryParts.append("q=\(q)")
        }
        let suffix = queryParts.isEmpty ? "" : "?\(queryParts.joined(separator: "&"))"
        let res: Resp = try await requestJSON(path: "/api/v1/store/packages\(suffix)", method: "GET")
        return res.packages
    }

    /// 上传离线小程序 `.zip` 包至服务端商店静态仓库（流式 binary，返回 zipUrl + sha256）
    func uploadStoreZip(data: Data, filename: String) async throws -> StoreUploadZipResultDTO {
        let base = normalizedBaseURL
        let encodedName = filename.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? "miniapp.zip"
        guard !base.isEmpty, let url = URL(string: "\(base)/api/v1/store/upload-zip?filename=\(encodedName)") else {
            throw CloudAccountError.invalidServerURL
        }
        let token = CloudAccountTokenStore.readToken()
        guard !token.isEmpty else { throw CloudAccountError.notLoggedIn }

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 120
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("application/zip", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue(encodedName, forHTTPHeaderField: "X-Filename")
        req.httpBody = data

        let (respData, response) = try await URLSession.shared.data(for: req)
        guard let http = response as? HTTPURLResponse else {
            throw CloudAccountError.serverError("上传响应无效")
        }
        if http.statusCode == 401 || http.statusCode == 403 {
            requiresRelogin = true
            throw CloudAccountError.unauthorized("登录已过期或无上传权限 (HTTP \(http.statusCode))")
        }
        if !(200...299).contains(http.statusCode) {
            if let errObj = try? JSONDecoder().decode(ErrorResponseDTO.self, from: respData), let msg = errObj.error {
                throw CloudAccountError.serverError(msg)
            }
            throw CloudAccountError.serverError("上传小程序包失败 (HTTP \(http.statusCode))")
        }
        return try JSONDecoder().decode(StoreUploadZipResultDTO.self, from: respData)
    }

    @discardableResult
    func publishStorePackage(_ req: StorePackagePublishRequest) async throws -> StorePackageDTO {
        struct Resp: Codable { let ok: Bool?; let package: StorePackageDTO }
        var body: [String: Any] = [
            "name": req.name.trimmingCharacters(in: .whitespacesAndNewlines),
            "subtitle": req.subtitle,
            "description": req.description,
            "packageKind": req.appKind,
            "appKind": req.appKind,
            "version": req.version,
            "iconSymbol": req.symbol,
            "symbol": req.symbol,
            "accentHex": req.accentHex,
            "category": req.category,
            "permissions": req.permissions,
            "changelog": req.changelog
        ]
        if let id = req.id, !id.isEmpty { body["id"] = id }
        if let zipUrl = req.zipUrl, !zipUrl.isEmpty { body["zipUrl"] = zipUrl }
        if let sha256 = req.sha256, !sha256.isEmpty { body["sha256"] = sha256 }
        if let sizeBytes = req.sizeBytes { body["sizeBytes"] = sizeBytes }
        if let entryUrl = req.entryUrl, !entryUrl.isEmpty { body["entryUrl"] = entryUrl }
        if let schemaStr = req.sduiSchemaJSON, !schemaStr.isEmpty {
            if let d = schemaStr.data(using: .utf8), let parsed = try? JSONSerialization.jsonObject(with: d) {
                body["sduiSchema"] = parsed
            } else {
                body["sduiSchema"] = schemaStr
            }
        }
        let res: Resp = try await requestJSON(path: "/api/v1/store/packages", method: "POST", body: body)
        return res.package
    }

    @discardableResult
    func installStorePackage(id: String) async throws -> StoreInstallResultDTO {
        let encoded = id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? id
        return try await requestJSON(path: "/api/v1/store/packages/\(encoded)/install", method: "POST", body: [:])
    }

    func deleteStorePackage(id: String) async throws {
        let encoded = id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? id
        let _: [String: AnyCodableShim] = try await requestJSON(path: "/api/v1/store/packages/\(encoded)", method: "DELETE")
    }

    // MARK: - SSE 实时推送长连接（Header Bearer 鉴权 + 标准空行 \n\n 帧解析 + 401/403 熔断）

    func startRealtimeStream() {
        stopRealtimeStream()
        guard isLoggedIn else { return }

        sseTask = Task { [weak self] in
            var retryDelay: UInt64 = 2
            var hasEverConnected = false

            while !Task.isCancelled {
                guard let self else { return }
                let token = CloudAccountTokenStore.readToken()
                let base = self.normalizedBaseURL
                guard !token.isEmpty, !base.isEmpty,
                      var comps = URLComponents(string: "\(base)/api/v1/stream") else { return }
                // 安全加固：绝不在 URL Query 中透传 JWT Token，仅保留非敏感 deviceId
                comps.queryItems = [
                    URLQueryItem(name: "deviceId", value: self.deviceId)
                ]
                guard let url = comps.url else { return }

                var req = URLRequest(url: url)
                req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
                req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
                req.timeoutInterval = TimeInterval(Int.max)

                var shouldStopForAuth = false

                do {
                    let (bytes, response) = try await URLSession.shared.bytes(for: req)
                    guard let http = response as? HTTPURLResponse else {
                        throw URLError(.badServerResponse)
                    }
                    if http.statusCode == 401 || http.statusCode == 403 {
                        shouldStopForAuth = true
                        self.isStreamConnected = false
                        self.requiresRelogin = true
                        break
                    }
                    guard (200...299).contains(http.statusCode) else {
                        throw URLError(.badServerResponse)
                    }

                    self.isStreamConnected = true
                    self.requiresRelogin = false
                    retryDelay = 2

                    if hasEverConnected {
                        self.onStreamReconnected?()
                    }
                    hasEverConnected = true

                    // 标准 SSE 帧缓冲解析：按字节切分每行（保留空行作为 \n\n 帧分隔符）
                    var lineBuffer = Data()
                    var currentEvent = ""
                    var dataLines: [String] = []

                    let dispatchFrame: () -> Void = {
                        defer {
                            currentEvent = ""
                            dataLines.removeAll(keepingCapacity: true)
                        }
                        guard !dataLines.isEmpty else { return }
                        let joined = dataLines.joined(separator: "\n")
                        if currentEvent == "push" || currentEvent.isEmpty {
                            if let data = joined.data(using: .utf8),
                               let envelope = try? JSONDecoder().decode(CloudPushEventEnvelope.self, from: data) {
                                self.handleIncomingPushEvent(envelope)
                            }
                        }
                    }

                    for try await byte in bytes {
                        if Task.isCancelled { break }
                        if byte == 0x0A { // '\n'
                            if lineBuffer.last == 0x0D { // 兼容 '\r\n'
                                lineBuffer.removeLast()
                            }
                            let line = String(data: lineBuffer, encoding: .utf8) ?? ""
                            lineBuffer.removeAll(keepingCapacity: true)

                            if line.isEmpty {
                                // 空行标志一帧 SSE 事件完整结束
                                dispatchFrame()
                            } else if line.hasPrefix(":") {
                                continue
                            } else if line.hasPrefix("event:") {
                                currentEvent = String(line.dropFirst(6)).trimmingCharacters(in: .whitespaces)
                            } else if line.hasPrefix("data:") {
                                var piece = String(line.dropFirst(5))
                                if piece.hasPrefix(" ") { piece.removeFirst() }
                                dataLines.append(piece)
                            }
                        } else {
                            lineBuffer.append(byte)
                        }
                    }
                    // 流意外关闭前若有残留帧尝试派发
                    if !dataLines.isEmpty {
                        dispatchFrame()
                    }
                } catch {
                    if Task.isCancelled { break }
                }

                self.isStreamConnected = false
                if shouldStopForAuth || self.requiresRelogin {
                    break
                }
                try? await Task.sleep(nanoseconds: retryDelay * 1_000_000_000)
                retryDelay = min(retryDelay * 2, 20)
            }
        }
    }

    func stopRealtimeStream() {
        sseTask?.cancel()
        sseTask = nil
        isStreamConnected = false
    }

    func handleIncomingPushEvent(_ envelope: CloudPushEventEnvelope) {
        if envelope.eventId > lastPushEventId {
            lastPushEventId = envelope.eventId
        }
        switch envelope.eventType {
        case "app_upsert":
            if let app = envelope.appPayload {
                onAppUpsert?(app, envelope.message)
            }
        case "app_delete":
            onAppDelete?(envelope.appId, envelope.message)
        case "ipa_install":
            if let release = envelope.releasePayload {
                latestRelease = release
                onIPAInstallPush?(release, envelope.message)
            }
        case "message_new":
            if let msg = envelope.messagePayload {
                onNewMessage?(msg)
            }
        case "widget_upsert":
            if let widget = envelope.widgetPayload {
                onWidgetUpsert?(widget, envelope.message)
            }
        case "widget_delete":
            onWidgetDelete?(envelope.appId, envelope.message)
        case "script_upsert":
            if let script = envelope.scriptPayload {
                onScriptUpsert?(script, envelope.message)
            }
        case "script_delete":
            onScriptDelete?(envelope.appId, envelope.message)
        case "clip_upsert":
            if let clip = envelope.clipPayload {
                onClipUpsert?(clip, envelope.message)
            }
        case "clip_delete":
            onClipDelete?(envelope.appId, envelope.message)
        case "flow_client_action":
            if let action = envelope.flowActionPayload {
                onFlowClientAction?(action)
            }
        case "miniapp_update":
            if let upd = envelope.miniAppUpdatePayload, !upd.zipUrl.isEmpty {
                let targetAppId = (upd.appId?.isEmpty == false) ? upd.appId! : envelope.appId
                onMiniAppUpdate?(targetAppId, upd.version, upd.zipUrl, upd.sha256)
            }
        default:
            break
        }
    }

    // MARK: - 通用 HTTP JSON 请求

    private func requestJSON<T: Decodable>(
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
            throw CloudAccountError.unauthorized(msg)
        }
        if !(200...299).contains(http.statusCode) {
            if let errObj = try? JSONDecoder().decode(ErrorResponseDTO.self, from: data), let msg = errObj.error {
                throw CloudAccountError.serverError(msg)
            }
            throw CloudAccountError.serverError("请求失败 (HTTP \(http.statusCode))")
        }
        return try JSONDecoder().decode(T.self, from: data)
    }

    private static func shortTimeNow() -> String {
        shortTimeFormatter.string(from: Date())
    }
}

private struct AnyCodableShim: Decodable {
    init(from decoder: Decoder) throws {}
}
