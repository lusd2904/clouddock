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

enum AnyCodableValue: Codable {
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

struct AuthResponseDTO: Codable {
    let token: String
    let user: CloudServerUser
}

struct MeResponseDTO: Codable {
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

struct AppsResponseDTO: Codable {
    let apps: [CloudServerAppDTO]
    let layout: CloudDesktopLayoutDTO?
    let latestEventId: Int?
}

struct MessagesResponseDTO: Codable {
    let unreadCount: Int
    let messages: [CloudServerMessageDTO]
}

struct PushEventsResponseDTO: Decodable {
    let events: [CloudPushEventEnvelope]
}

struct RotateKeyResponseDTO: Codable {
    let ok: Bool
    let pushKey: String
}

struct ErrorResponseDTO: Codable {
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
