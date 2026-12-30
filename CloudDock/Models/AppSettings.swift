import Foundation
import Security
import SwiftUI

enum AppAppearanceMode: String, Codable, CaseIterable, Identifiable {
    case light = "light"
    case sunrise = "sunrise"
    case sunset = "sunset"
    case snow = "snow"
    case dark = "dark"

    var id: String { rawValue }

    var shortName: String {
        switch self {
        case .light: return "晴空"
        case .sunrise: return "日出"
        case .sunset: return "夕阳"
        case .snow: return "雪景"
        case .dark: return "极夜"
        }
    }

    var displayName: String {
        switch self {
        case .light: return "晴空浅色"
        case .sunrise: return "晨曦日出"
        case .sunset: return "暮色夕阳"
        case .snow: return "凛冬雪景"
        case .dark: return "极夜深色"
        }
    }

    var iconName: String {
        switch self {
        case .light: return "sun.max.fill"
        case .sunrise: return "sunrise.fill"
        case .sunset: return "sunset.fill"
        case .snow: return "snowflake"
        case .dark: return "moon.stars.fill"
        }
    }

    var isDarkTheme: Bool {
        switch self {
        case .dark, .sunset: return true
        case .light, .sunrise, .snow: return false
        }
    }

    var colorScheme: ColorScheme? {
        isDarkTheme ? .dark : .light
    }

    var accentColor: Color {
        switch self {
        case .light: return Color(hex: "#2563EB")
        case .sunrise: return Color(hex: "#EA580C")
        case .sunset: return Color(hex: "#FB923C")
        case .snow: return Color(hex: "#0284C7")
        case .dark: return Color(hex: "#38BDF8")
        }
    }

    var wallpaperImageName: String? {
        switch self {
        case .sunrise: return "ThemeBgSunrise"
        case .sunset: return "ThemeBgSunset"
        case .snow: return "ThemeBgSnow"
        case .light, .dark: return nil
        }
    }

    var previewColors: [Color] {
        switch self {
        case .light:
            return [Color(hex: "#DCEBFF"), Color(hex: "#E8E2FF"), Color(hex: "#D5F5EC")]
        case .sunrise:
            return [Color(hex: "#7DD3FC"), Color(hex: "#FBCFE8"), Color(hex: "#FDBA74")]
        case .sunset:
            return [Color(hex: "#2E1065"), Color(hex: "#BE185D"), Color(hex: "#F97316")]
        case .snow:
            return [Color(hex: "#BAE6FD"), Color(hex: "#E2E8F0"), Color(hex: "#F8FAFC")]
        case .dark:
            return [Color(hex: "#020617"), Color(hex: "#1E1B4B"), Color(hex: "#0F3D3E")]
        }
    }

    var titleGradient: LinearGradient {
        switch self {
        case .light, .dark:
            return DesignTokens.nexusTitleGradient
        case .sunrise:
            return LinearGradient(
                colors: [Color(hex: "#EA580C"), Color(hex: "#EC4899"), Color(hex: "#2563EB")],
                startPoint: .leading,
                endPoint: .trailing
            )
        case .sunset:
            return LinearGradient(
                colors: [Color(hex: "#FDE047"), Color(hex: "#FB923C"), Color(hex: "#F472B6")],
                startPoint: .leading,
                endPoint: .trailing
            )
        case .snow:
            return LinearGradient(
                colors: [Color(hex: "#0369A1"), Color(hex: "#38BDF8"), Color(hex: "#6366F1")],
                startPoint: .leading,
                endPoint: .trailing
            )
        }
    }

    /// 底部固定 Dock 不透明底托色（彻底杜绝底部透底重叠杂乱）
    var dockTrayBackground: Color {
        switch self {
        case .light: return Color(hex: "#EDF2F7")
        case .sunrise: return Color(hex: "#FCE7D8")
        case .sunset: return Color(hex: "#1D1028")
        case .snow: return Color(hex: "#E6F0FA")
        case .dark: return Color(hex: "#0B1120")
        }
    }

    /// 底部固定 Dock 顶部分隔线颜色
    var dockTrayDivider: Color {
        isDarkTheme ? Color.white.opacity(0.12) : Color.black.opacity(0.08)
    }
}

private struct CloudDockThemeKey: EnvironmentKey {
    static let defaultValue: AppAppearanceMode = .light
}

extension EnvironmentValues {
    var cloudDockTheme: AppAppearanceMode {
        get { self[CloudDockThemeKey.self] }
        set { self[CloudDockThemeKey.self] = newValue }
    }
}

/// AI 自定义备用端点 API Key 与隐藏空间暗码的安全 Keychain 存储
enum SecurePreferencesStore {
    private static let service = "com.clouddock.secure.prefs"

    static func save(_ value: String, key: String) -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key
        ]
        SecItemDelete(query as CFDictionary)
        guard !value.isEmpty else { return true }
        var attrs = query
        attrs[kSecValueData as String] = Data(value.utf8)
        attrs[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(attrs as CFDictionary, nil) == errSecSuccess
    }

    static func read(key: String) -> String {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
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

    static func delete(key: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key
        ]
        SecItemDelete(query as CFDictionary)
    }

    // 快捷封装
    static func saveAICustomApiKey(_ key: String) -> Bool { save(key, key: "ai.custom.apikey") }
    static func readAICustomApiKey() -> String { read(key: "ai.custom.apikey") }
    static func saveHiddenSpacePasscode(_ code: String) -> Bool { save(code, key: "privacy.hidden.passcode") }
    static func readHiddenSpacePasscode() -> String { read(key: "privacy.hidden.passcode") }
}

@MainActor
final class AppSettings: ObservableObject {
    // MARK: - 外观与基础配置
    @AppStorage("clouddock.appearanceMode") var appearanceModeRaw: String = AppAppearanceMode.light.rawValue {
        didSet { objectWillChange.send() }
    }
    @AppStorage("clouddock.defaultBottomBarStyle") var defaultBottomBarStyleRaw: String = BottomBarStyle.dock.rawValue {
        didSet { objectWillChange.send() }
    }
    @AppStorage("clouddock.maxAliveWebViews") var maxAliveWebViews: Int = 10 {
        didSet { objectWillChange.send() }
    }
    @AppStorage("clouddock.registryURL") var registryURL: String = "" {
        didSet { objectWillChange.send() }
    }
    @AppStorage("clouddock.preferLAN") var preferLAN: Bool = true {
        didSet { objectWillChange.send() }
    }
    @AppStorage("clouddock.showRunningStrip") var showRunningStrip: Bool = false {
        didSet { objectWillChange.send() }
    }
    @AppStorage("clouddock.enableHaptics") var enableHaptics: Bool = true {
        didSet { objectWillChange.send() }
    }

    // MARK: - WebDAV 配置
    @AppStorage("clouddock.webdavURL") var webdavURL: String = "" {
        didSet { objectWillChange.send() }
    }
    @AppStorage("clouddock.webdavUsername") var webdavUsername: String = "" {
        didSet { objectWillChange.send() }
    }
    @AppStorage("clouddock.webdavAllowInsecureTLS") var webdavAllowInsecureTLS: Bool = true {
        didSet { objectWillChange.send() }
    }
    @AppStorage("clouddock.autoSyncOnLaunch") var autoSyncOnLaunch: Bool = false {
        didSet { objectWillChange.send() }
    }

    // MARK: - 主屏小组件显隐配置（支持云端同步与自定义显隐）
    @AppStorage("clouddock.widget.clock") var widgetShowClock: Bool = true {
        didSet { objectWillChange.send() }
    }
    @AppStorage("clouddock.widget.quickApps") var widgetShowQuickApps: Bool = true {
        didSet { objectWillChange.send() }
    }
    @AppStorage("clouddock.widget.messages") var widgetShowMessages: Bool = true {
        didSet { objectWillChange.send() }
    }
    @AppStorage("clouddock.widget.system") var widgetShowSystemCard: Bool = true {
        didSet { objectWillChange.send() }
    }
    @AppStorage("clouddock.cloudLayoutSync") var cloudLayoutSyncEnabled: Bool = true {
        didSet { objectWillChange.send() }
    }

    // MARK: - v2.1/v2.2/v2.3 全局隐私锁与隐藏空间
    @AppStorage("clouddock.privacy.globalLock") var globalPrivacyLockEnabled: Bool = false {
        didSet { objectWillChange.send() }
    }
    @AppStorage("clouddock.privacy.lockTimeoutSeconds") var privacyLockTimeoutSeconds: Int = 60 {
        didSet { objectWillChange.send() }
    }
    @AppStorage("clouddock.privacy.curtainEnabled") var privacyCurtainEnabled: Bool = true {
        didSet { objectWillChange.send() }
    }
    /// 在搜索框输入该暗码即可触发隐藏空间解锁（默认 #secret，可自定义或配合生物识别）
    @AppStorage("clouddock.privacy.hiddenTrigger") var hiddenSpaceTriggerKeyword: String = "#secret" {
        didSet { objectWillChange.send() }
    }

    // MARK: - 自定义壁纸与动态 AppIcon
    /// 指向 Documents/Wallpapers/ 下的自定义图片相对或绝对路径
    @AppStorage("clouddock.wallpaper.customPath") var customWallpaperPath: String = "" {
        didSet { objectWillChange.send() }
    }
    @AppStorage("clouddock.wallpaper.blurRadius") var wallpaperBlurRadius: Double = 0.0 {
        didSet { objectWillChange.send() }
    }
    @AppStorage("clouddock.wallpaper.dimOpacity") var wallpaperDimOpacity: Double = 0.18 {
        didSet { objectWillChange.send() }
    }
    /// 当前启用的备选图标名（空字符串代表默认主图标）
    @AppStorage("clouddock.appIcon.currentName") var currentAppIconName: String = "" {
        didSet { objectWillChange.send() }
    }

    // MARK: - 消息勿扰时段与静音分组
    @AppStorage("clouddock.notify.dndEnabled") var dndEnabled: Bool = false {
        didSet { objectWillChange.send() }
    }
    @AppStorage("clouddock.notify.dndStartHour") var dndStartHour: Int = 23 {
        didSet { objectWillChange.send() }
    }
    @AppStorage("clouddock.notify.dndStartMinute") var dndStartMinute: Int = 0 {
        didSet { objectWillChange.send() }
    }
    @AppStorage("clouddock.notify.dndEndHour") var dndEndHour: Int = 7 {
        didSet { objectWillChange.send() }
    }
    @AppStorage("clouddock.notify.dndEndMinute") var dndEndMinute: Int = 30 {
        didSet { objectWillChange.send() }
    }
    @AppStorage("clouddock.notify.mutedGroups") var mutedMessageGroupsRaw: String = "" {
        didSet { objectWillChange.send() }
    }

    // MARK: - AI 速读自定义备用端点配置（API Key 存 Keychain）
    @AppStorage("clouddock.ai.useCustomEndpoint") var aiUseCustomEndpoint: Bool = false {
        didSet { objectWillChange.send() }
    }
    @AppStorage("clouddock.ai.customBaseURL") var aiCustomBaseURL: String = "" {
        didSet { objectWillChange.send() }
    }
    @AppStorage("clouddock.ai.customModel") var aiCustomModel: String = "" {
        didSet { objectWillChange.send() }
    }

    // MARK: - 网页增强默认项
    @AppStorage("clouddock.browser.defaultAdBlock") var defaultAdBlockEnabled: Bool = false {
        didSet { objectWillChange.send() }
    }
    @AppStorage("clouddock.browser.defaultDarkFilter") var defaultDarkFilterRaw: String = WebDarkFilterMode.off.rawValue {
        didSet { objectWillChange.send() }
    }

    var enabledWidgetKeys: [String] {
        var keys: [String] = []
        if widgetShowClock { keys.append("clock") }
        if widgetShowQuickApps { keys.append("quickApps") }
        if widgetShowMessages { keys.append("messages") }
        if widgetShowSystemCard { keys.append("system") }
        return keys
    }

    func applyEnabledWidgetKeys(_ keys: [String]) {
        guard !keys.isEmpty else { return }
        widgetShowClock = keys.contains("clock")
        widgetShowQuickApps = keys.contains("quickApps")
        widgetShowMessages = keys.contains("messages")
        widgetShowSystemCard = keys.contains("system")
    }

    var appearanceMode: AppAppearanceMode {
        get { AppAppearanceMode(rawValue: appearanceModeRaw) ?? .light }
        set { appearanceModeRaw = newValue.rawValue }
    }

    var defaultBottomBarStyle: BottomBarStyle {
        get { BottomBarStyle(rawValue: defaultBottomBarStyleRaw) ?? .dock }
        set { defaultBottomBarStyleRaw = newValue.rawValue }
    }

    var defaultDarkFilterMode: WebDarkFilterMode {
        get { WebDarkFilterMode(rawValue: defaultDarkFilterRaw) ?? .off }
        set { defaultDarkFilterRaw = newValue.rawValue }
    }

    var mutedMessageGroups: Set<String> {
        get {
            Set(
                mutedMessageGroupsRaw
                    .split(separator: "\n")
                    .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
            )
        }
        set {
            mutedMessageGroupsRaw = newValue.sorted().joined(separator: "\n")
        }
    }

    func isGroupMuted(_ group: String) -> Bool {
        let trimmed = group.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        return mutedMessageGroups.contains(trimmed)
    }

    func toggleMutedGroup(_ group: String) {
        let trimmed = group.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        var current = mutedMessageGroups
        if current.contains(trimmed) {
            current.remove(trimmed)
        } else {
            current.insert(trimmed)
        }
        mutedMessageGroups = current
    }

    var customWallpaperURL: URL? {
        let trimmed = customWallpaperPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.hasPrefix("/") {
            return URL(fileURLWithPath: trimmed)
        }
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
        return docs?.appendingPathComponent(trimmed)
    }

    /// 保存选中的自定义壁纸到 Documents/Wallpapers/ 并更新设置
    func saveCustomWallpaperData(_ imageData: Data, ext: String = "jpg") throws -> URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        let dir = docs.appendingPathComponent("Wallpapers", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let filename = "wallpaper-\(Int(Date().timeIntervalSince1970)).\(ext)"
        let fileURL = dir.appendingPathComponent(filename)
        try imageData.write(to: fileURL, options: .atomic)
        // 清理旧壁纸避免磁盘堆积
        if let prev = customWallpaperURL, prev != fileURL {
            try? FileManager.default.removeItem(at: prev)
        }
        customWallpaperPath = "Wallpapers/\(filename)"
        return fileURL
    }

    func clearCustomWallpaper() {
        if let prev = customWallpaperURL {
            try? FileManager.default.removeItem(at: prev)
        }
        customWallpaperPath = ""
    }
}
