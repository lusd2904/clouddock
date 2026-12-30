import Foundation
import SwiftData

enum BottomBarStyle: String, Codable, CaseIterable, Identifiable {
    case dock = "dock"
    case pill = "pill"
    case minimal = "minimal"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .dock: return "Dock"
        case .pill: return "胶囊"
        case .minimal: return "极简"
        }
    }

    var subtitle: String {
        switch self {
        case .dock: return "底部 Dock 与独立前进后退"
        case .pill: return "紧凑悬浮胶囊"
        case .minimal: return "全屏极简返回条"
        }
    }
}

/// 网页护眼深色滤镜模式
enum WebDarkFilterMode: String, Codable, CaseIterable, Identifiable {
    case off = "off"
    case smartDark = "smartDark"
    case warmEyeCare = "warmEyeCare"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .off: return "关闭"
        case .smartDark: return "智能深色"
        case .warmEyeCare: return "暖纸护眼"
        }
    }

    var iconName: String {
        switch self {
        case .off: return "sun.max"
        case .smartDark: return "moon.fill"
        case .warmEyeCare: return "eye.fill"
        }
    }

    var subtitle: String {
        switch self {
        case .off: return "保持网页原始配色"
        case .smartDark: return "智能反色并保护图片、视频与画布原色"
        case .warmEyeCare: return "柔和暖黄滤光，缓解夜间阅读视觉疲劳"
        }
    }
}

/// 应用运行形态（v3.0 Meta-App OS 三态架构：Web 云应用 / 离线静态小程序 / 零前端声明式原生 SDUI 微应用）
enum CloudAppKind: String, Codable, CaseIterable, Identifiable {
    case web = "web"
    case miniapp = "miniapp"
    case sdui = "sdui"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .web: return "网页应用"
        case .miniapp: return "离线应用"
        case .sdui: return "原生页面"
        }
    }

    var iconName: String {
        switch self {
        case .web: return "globe"
        case .miniapp: return "shippingbox.fill"
        case .sdui: return "rectangle.3.group.fill"
        }
    }
}

/// 多账号 Profile 槽位描述
struct WebAppProfile: Codable, Identifiable, Hashable {
    var id: String
    var name: String
    var icon: String

    static let defaultProfileId = "default"

    static let presets: [WebAppProfile] = [
        WebAppProfile(id: "default", name: "主账号", icon: "person.crop.circle.fill"),
        WebAppProfile(id: "work", name: "工作小号", icon: "briefcase.fill"),
        WebAppProfile(id: "alt1", name: "备用账号 1", icon: "person.2.fill"),
        WebAppProfile(id: "alt2", name: "备用账号 2", icon: "theatermasks.fill")
    ]
}

@Model
final class CloudApp {
    static let systemSettingsId = "sys.settings"
    static let systemMessagesId = "sys.messages"
    static let systemCleanerId = "sys.cleaner"

    @Attribute(.unique) var id: String
    var name: String
    var subtitle: String
    var entryURL: String
    var lanURL: String?
    var manifestURL: String?
    var iconURL: String?
    var symbolName: String
    var accentHex: String
    var category: String
    var sortOrder: Int
    var isPinned: Bool
    var sandboxUUID: UUID
    var ssoGroup: String?
    var bottomBarStyleRaw: String
    var enableBridge: Bool
    var allowInsecureTLS: Bool
    var keepAlive: Bool
    var sourceRegistryURL: String?
    var offlineZipURL: String?
    var offlineBundleKey: String?
    var offlineVersion: String?
    var autoLoginEnabled: Bool = false
    var autoLoginUsername: String? = nil
    var autoLoginAutoSubmit: Bool = true
    var autoLoginRequireBiometrics: Bool = false
    var autoLoginUserSelector: String? = nil
    var autoLoginPassSelector: String? = nil
    var autoLoginSubmitSelector: String? = nil
    /// 历史兼容字段（保留列定义避免 SwiftData 旧库迁移失败）
    var customMenusJSON: String? = nil

    // MARK: - v2.1 / v2.2 / v2.3 增强字段（全部带默认值，保证轻量自动迁移零崩溃）
    var requireLock: Bool = false
    var isHidden: Bool = false
    var userAgent: String? = nil
    var edgeSwipeBack: Bool = true
    var darkFilterModeRaw: String = "off"
    var adBlockEnabled: Bool = false
    var enableSSOTicket: Bool = false
    var activeProfileId: String = "default"

    // MARK: - v3.0 Meta-App OS 旗舰版字段（全部带默认值，保证老用户覆盖升级零崩溃轻量迁移）
    var appKindRaw: String = "web"
    var sduiSchemaJSON: String? = nil
    var declaredPermissionsJSON: String? = nil
    var offlineSha256: String? = nil
    var previousOfflineBundleKey: String? = nil
    var previousOfflineVersion: String? = nil

    var createdAt: Date
    var lastOpenedAt: Date?

    init(
        id: String = UUID().uuidString,
        name: String,
        subtitle: String = "",
        entryURL: String,
        lanURL: String? = nil,
        manifestURL: String? = nil,
        iconURL: String? = nil,
        symbolName: String = "cloud.fill",
        accentHex: String = "#0284C7",
        category: String = "自有平台",
        sortOrder: Int = 0,
        isPinned: Bool = false,
        sandboxUUID: UUID = UUID(),
        ssoGroup: String? = nil,
        bottomBarStyle: BottomBarStyle = .dock,
        enableBridge: Bool = true,
        allowInsecureTLS: Bool = false,
        keepAlive: Bool = true,
        sourceRegistryURL: String? = nil,
        offlineZipURL: String? = nil,
        offlineBundleKey: String? = nil,
        offlineVersion: String? = nil,
        autoLoginEnabled: Bool = false,
        autoLoginUsername: String? = nil,
        autoLoginAutoSubmit: Bool = true,
        autoLoginRequireBiometrics: Bool = false,
        autoLoginUserSelector: String? = nil,
        autoLoginPassSelector: String? = nil,
        autoLoginSubmitSelector: String? = nil,
        requireLock: Bool = false,
        isHidden: Bool = false,
        userAgent: String? = nil,
        edgeSwipeBack: Bool = true,
        darkFilterMode: WebDarkFilterMode = .off,
        adBlockEnabled: Bool = false,
        enableSSOTicket: Bool = false,
        activeProfileId: String = "default",
        appKind: CloudAppKind = .web,
        sduiSchemaJSON: String? = nil,
        declaredPermissions: [String] = [],
        offlineSha256: String? = nil,
        previousOfflineBundleKey: String? = nil,
        previousOfflineVersion: String? = nil
    ) {
        self.id = id
        self.name = name
        self.subtitle = subtitle
        self.entryURL = entryURL
        self.lanURL = lanURL
        self.manifestURL = manifestURL
        self.iconURL = iconURL
        self.symbolName = symbolName
        self.accentHex = accentHex
        self.category = category
        self.sortOrder = sortOrder
        self.isPinned = isPinned
        self.sandboxUUID = sandboxUUID
        self.ssoGroup = ssoGroup
        self.bottomBarStyleRaw = bottomBarStyle.rawValue
        self.enableBridge = enableBridge
        self.allowInsecureTLS = allowInsecureTLS
        self.keepAlive = keepAlive
        self.sourceRegistryURL = sourceRegistryURL
        self.offlineZipURL = offlineZipURL
        self.offlineBundleKey = offlineBundleKey
        self.offlineVersion = offlineVersion
        self.autoLoginEnabled = autoLoginEnabled
        self.autoLoginUsername = autoLoginUsername
        self.autoLoginAutoSubmit = autoLoginAutoSubmit
        self.autoLoginRequireBiometrics = autoLoginRequireBiometrics
        self.autoLoginUserSelector = autoLoginUserSelector
        self.autoLoginPassSelector = autoLoginPassSelector
        self.autoLoginSubmitSelector = autoLoginSubmitSelector
        self.customMenusJSON = nil
        self.requireLock = requireLock
        self.isHidden = isHidden
        self.userAgent = userAgent
        self.edgeSwipeBack = edgeSwipeBack
        self.darkFilterModeRaw = darkFilterMode.rawValue
        self.adBlockEnabled = adBlockEnabled
        self.enableSSOTicket = enableSSOTicket
        self.activeProfileId = activeProfileId.isEmpty ? "default" : activeProfileId
        self.appKindRaw = appKind.rawValue
        self.sduiSchemaJSON = sduiSchemaJSON
        if declaredPermissions.isEmpty {
            self.declaredPermissionsJSON = nil
        } else if let data = try? JSONEncoder().encode(declaredPermissions),
                  let str = String(data: data, encoding: .utf8) {
            self.declaredPermissionsJSON = str
        } else {
            self.declaredPermissionsJSON = nil
        }
        self.offlineSha256 = offlineSha256
        self.previousOfflineBundleKey = previousOfflineBundleKey
        self.previousOfflineVersion = previousOfflineVersion
        self.createdAt = Date()
        self.lastOpenedAt = nil
    }

    var bottomBarStyle: BottomBarStyle {
        get { BottomBarStyle(rawValue: bottomBarStyleRaw) ?? .dock }
        set { bottomBarStyleRaw = newValue.rawValue }
    }

    var darkFilterMode: WebDarkFilterMode {
        get { WebDarkFilterMode(rawValue: darkFilterModeRaw) ?? .off }
        set { darkFilterModeRaw = newValue.rawValue }
    }

    var appKind: CloudAppKind {
        get { CloudAppKind(rawValue: appKindRaw) ?? .web }
        set { appKindRaw = newValue.rawValue }
    }

    var declaredPermissions: [String] {
        get {
            guard let raw = declaredPermissionsJSON,
                  let data = raw.data(using: .utf8),
                  let arr = try? JSONDecoder().decode([String].self, from: data) else {
                return []
            }
            return arr
        }
        set {
            if newValue.isEmpty {
                declaredPermissionsJSON = nil
            } else if let data = try? JSONEncoder().encode(newValue),
                      let str = String(data: data, encoding: .utf8) {
                declaredPermissionsJSON = str
            }
        }
    }

    var effectiveProfileId: String {
        let trimmed = activeProfileId.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? WebAppProfile.defaultProfileId : trimmed
    }

    /// 是否为云壳原生固定系统应用（设置 / 消息中心 / 一键清理，不可删除）
    var isSystemApp: Bool {
        id.hasPrefix("sys.") || entryURL.hasPrefix("clouddock-sys://")
    }

    var isBuiltin: Bool {
        entryURL.hasPrefix("clouddock-app://") || entryURL.hasPrefix("clouddock-tool://") || isSystemApp
    }

    var isOfflineInstalled: Bool {
        OfflineBundleManager.isInstalled(bundleKey: offlineBundleKey)
    }

    var displayHost: String {
        if isSystemApp { return "云壳内置系统应用" }
        if appKind == .sdui { return "原生页面" }
        if entryURL.hasPrefix("clouddock-tool://") { return "内置离线工具" }
        if appKind == .miniapp || isBuiltin { return "本地离线静态包" }
        guard let url = URL(string: entryURL), let host = url.host else {
            return entryURL
        }
        if let port = url.port {
            return "\(host):\(port)"
        }
        return host
    }

    /// 3 个内置固定系统应用（不可误删，可自由拖动排版）
    static var systemBuiltins: [CloudApp] {
        [
            CloudApp(
                id: systemSettingsId,
                name: "系统设置",
                subtitle: "添加应用 · 登录 · 用户与密钥管理",
                entryURL: "clouddock-sys://settings",
                symbolName: "gearshape.fill",
                accentHex: "#1E293B",
                category: "系统",
                sortOrder: -100,
                isPinned: false
            ),
            CloudApp(
                id: systemMessagesId,
                name: "消息中心",
                subtitle: "外部应用通用消息提醒（类 Bark）",
                entryURL: "clouddock-sys://messages",
                symbolName: "bell.badge.fill",
                accentHex: "#E11D48",
                category: "系统",
                sortOrder: -90,
                isPinned: false
            ),
            CloudApp(
                id: systemCleanerId,
                name: "一键清理",
                subtitle: "释放全部后台保活内存",
                entryURL: "clouddock-sys://cleaner",
                symbolName: "memorychip.fill",
                accentHex: "#059669",
                category: "系统",
                sortOrder: -80,
                isPinned: false
            )
        ]
    }

    /// 开箱体验的通用公开演示应用（可随时在桌面长按移除或替换为你自己的私有平台）
    static var starterSampleApps: [CloudApp] {
        [
            CloudApp(
                id: "example.docs",
                name: "开源文档",
                subtitle: "GitHub 开源示例",
                entryURL: "https://github.com",
                symbolName: "book.closed.fill",
                accentHex: "#0284C7",
                category: "示例应用",
                sortOrder: -20,
                isPinned: true,
                bottomBarStyle: .dock,
                enableBridge: true
            ),
            CloudApp(
                id: "example.status",
                name: "示例站点",
                subtitle: "Web 应用容器演示",
                entryURL: "https://example.com",
                symbolName: "globe",
                accentHex: "#6366F1",
                category: "示例应用",
                sortOrder: -10,
                isPinned: true,
                bottomBarStyle: .dock,
                enableBridge: true
            )
        ]
    }

    static var defaultStarterApps: [CloudApp] {
        systemBuiltins + starterSampleApps
    }
}
