import CommonCrypto
import CryptoKit
import Foundation
import SwiftData

/// 本地一键全量配置备份与恢复服务（支持 PBKDF2-SHA256 + AES-256-GCM 加密 `.cdbackup` 与明文 `.json`）。
///
/// 设计边界：
/// - 导出内容包含：自定义应用列表（含 Web / 离线元信息 / SDUI Schema）、主屏小组件、按站点 Userscript 与桌面/外观偏好；
/// - 严禁导出 Keychain 中的自动登录密码、云端 JWT 令牌或私有推送 Key，确保备份文件安全可控。
enum CloudBackupService {
    static let currentSchemaVersion = 1
    static let encryptedFormatTag = "clouddock-backup-enc-v1"
    static let pbkdf2Iterations: UInt32 = 120_000

    enum BackupError: LocalizedError {
        case invalidFormat
        case unsupportedSchemaVersion(Int)
        case passphraseRequired
        case wrongPassphraseOrCorrupted
        case keyDerivationFailed

        var errorDescription: String? {
            switch self {
            case .invalidFormat:
                return "无法识别的备份文件格式（需为 CloudDock 导出的 .cdbackup 或 .json）"
            case .unsupportedSchemaVersion(let v):
                return "不支持的备份版本（v\(v)），请升级云壳客户端后重试"
            case .passphraseRequired:
                return "该备份文件已加密，请输入备份密码后恢复"
            case .wrongPassphraseOrCorrupted:
                return "备份密码错误，或备份文件已被篡改/损坏"
            case .keyDerivationFailed:
                return "密钥派生失败，请重试"
            }
        }
    }

    // MARK: - 备份数据结构

    struct AppBackupItem: Codable, Equatable {
        var id: String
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
        var ssoGroup: String?
        var bottomBarStyleRaw: String
        var enableBridge: Bool
        var allowInsecureTLS: Bool
        var keepAlive: Bool
        var requireLock: Bool
        var isHidden: Bool
        var userAgent: String?
        var edgeSwipeBack: Bool
        var darkFilterModeRaw: String
        var adBlockEnabled: Bool
        var enableSSOTicket: Bool
        var appKindRaw: String
        var sduiSchemaJSON: String?
        var declaredPermissionsJSON: String?
    }

    struct WidgetBackupItem: Codable, Equatable {
        var id: String
        var title: String
        var subtitle: String
        var templateRaw: String
        var sizeRaw: String
        var payloadJSON: String
        var accentHex: String
        var iconSymbol: String
        var jumpURL: String
        var sortOrder: Int
        var isVisible: Bool
        var sourceAppId: String?
    }

    struct ScriptBackupItem: Codable, Equatable {
        var id: String
        var name: String
        var matchPattern: String
        var jsCode: String
        var cssCode: String
        var injectionTimeRaw: String
        var isEnabled: Bool
    }

    struct PreferencesBackup: Codable, Equatable {
        var appearanceModeRaw: String
        var defaultBottomBarStyleRaw: String
        var maxAliveWebViews: Int
        var preferLAN: Bool
        var enableHaptics: Bool
        var cloudLayoutSyncEnabled: Bool
        var enabledSystemWidgets: [String]
    }

    struct CloudDockBackupBundle: Codable, Equatable {
        var schemaVersion: Int
        var exportedAt: Date
        var appVersion: String
        var apps: [AppBackupItem]
        var widgets: [WidgetBackupItem]
        var userScripts: [ScriptBackupItem]
        var preferences: PreferencesBackup
    }

    struct EncryptedBackupEnvelope: Codable, Equatable {
        var format: String
        var kdf: String
        var iterations: UInt32
        var salt: String
        var nonce: String
        var ciphertext: String
        var tag: String
    }

    struct RestoreSummary: Equatable {
        var appsAdded: Int = 0
        var appsUpdated: Int = 0
        var widgetsAdded: Int = 0
        var widgetsUpdated: Int = 0
        var scriptsAdded: Int = 0
        var scriptsUpdated: Int = 0
        var appliedPreferences: Bool = false

        var descriptionText: String {
            "应用 +\(appsAdded)/更新 \(appsUpdated)，小组件 +\(widgetsAdded)/更新 \(widgetsUpdated)，脚本 +\(scriptsAdded)/更新 \(scriptsUpdated)"
        }
    }

    // MARK: - 快照构建

    @MainActor
    static func createBundle(
        apps: [CloudApp],
        widgets: [CloudWidget],
        userScripts: [CloudUserScript],
        settings: AppSettings
    ) -> CloudDockBackupBundle {
        let appItems = apps
            .filter { !$0.isSystemApp }
            .sorted { $0.sortOrder < $1.sortOrder }
            .map { app in
                AppBackupItem(
                    id: app.id,
                    name: app.name,
                    subtitle: app.subtitle,
                    entryURL: app.entryURL,
                    lanURL: app.lanURL,
                    manifestURL: app.manifestURL,
                    iconURL: app.iconURL,
                    symbolName: app.symbolName,
                    accentHex: app.accentHex,
                    category: app.category,
                    sortOrder: app.sortOrder,
                    isPinned: app.isPinned,
                    ssoGroup: app.ssoGroup,
                    bottomBarStyleRaw: app.bottomBarStyleRaw,
                    enableBridge: app.enableBridge,
                    allowInsecureTLS: app.allowInsecureTLS,
                    keepAlive: app.keepAlive,
                    requireLock: app.requireLock,
                    isHidden: app.isHidden,
                    userAgent: app.userAgent,
                    edgeSwipeBack: app.edgeSwipeBack,
                    darkFilterModeRaw: app.darkFilterModeRaw,
                    adBlockEnabled: app.adBlockEnabled,
                    enableSSOTicket: app.enableSSOTicket,
                    appKindRaw: app.appKindRaw,
                    sduiSchemaJSON: app.sduiSchemaJSON,
                    declaredPermissionsJSON: app.declaredPermissionsJSON
                )
            }

        let widgetItems = widgets
            .sorted { $0.sortOrder < $1.sortOrder }
            .map { w in
                WidgetBackupItem(
                    id: w.id,
                    title: w.title,
                    subtitle: w.subtitle,
                    templateRaw: w.templateRaw,
                    sizeRaw: w.sizeRaw,
                    payloadJSON: w.payloadJSON,
                    accentHex: w.accentHex,
                    iconSymbol: w.iconSymbol,
                    jumpURL: w.jumpURL,
                    sortOrder: w.sortOrder,
                    isVisible: w.isVisible,
                    sourceAppId: w.sourceAppId
                )
            }

        let scriptItems = userScripts.map { s in
            ScriptBackupItem(
                id: s.id,
                name: s.name,
                matchPattern: s.matchPattern,
                jsCode: s.jsCode,
                cssCode: s.cssCode,
                injectionTimeRaw: s.injectionTimeRaw,
                isEnabled: s.isEnabled
            )
        }

        let prefs = PreferencesBackup(
            appearanceModeRaw: settings.appearanceMode.rawValue,
            defaultBottomBarStyleRaw: settings.defaultBottomBarStyle.rawValue,
            maxAliveWebViews: settings.maxAliveWebViews,
            preferLAN: settings.preferLAN,
            enableHaptics: settings.enableHaptics,
            cloudLayoutSyncEnabled: settings.cloudLayoutSyncEnabled,
            enabledSystemWidgets: settings.enabledWidgetKeys
        )

        let appVer = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "3.0.0"
        return CloudDockBackupBundle(
            schemaVersion: currentSchemaVersion,
            exportedAt: Date(),
            appVersion: appVer,
            apps: appItems,
            widgets: widgetItems,
            userScripts: scriptItems,
            preferences: prefs
        )
    }

    // MARK: - 序列化与 AES-256-GCM 加解密

    private static func makeEncoder() -> JSONEncoder {
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        return enc
    }

    private static func makeDecoder() -> JSONDecoder {
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        return dec
    }

    static func isEncryptedBackupData(_ data: Data) -> Bool {
        guard let envelope = try? JSONDecoder().decode(EncryptedBackupEnvelope.self, from: data) else {
            return false
        }
        return envelope.format == encryptedFormatTag
    }

    /// 将备份打包为字节流：若提供非空 `passphrase` 则使用 PBKDF2-SHA256 + AES-256-GCM 认证加密
    static func encodeBundle(_ bundle: CloudDockBackupBundle, passphrase: String? = nil) throws -> Data {
        let plainJSON = try makeEncoder().encode(bundle)
        let pwd = passphrase?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !pwd.isEmpty else {
            return plainJSON
        }

        var saltBytes = [UInt8](repeating: 0, count: 16)
        let secStatus = SecRandomCopyBytes(kSecRandomDefault, saltBytes.count, &saltBytes)
        let salt = secStatus == errSecSuccess ? Data(saltBytes) : Data((0..<16).map { _ in UInt8.random(in: 0...255) })
        let key = try deriveKey(passphrase: pwd, salt: salt, iterations: pbkdf2Iterations)

        let sealed = try AES.GCM.seal(
            plainJSON,
            using: key,
            authenticating: Data(encryptedFormatTag.utf8)
        )
        let envelope = EncryptedBackupEnvelope(
            format: encryptedFormatTag,
            kdf: "pbkdf2-sha256",
            iterations: pbkdf2Iterations,
            salt: salt.base64EncodedString(),
            nonce: Data(sealed.nonce).base64EncodedString(),
            ciphertext: sealed.ciphertext.base64EncodedString(),
            tag: sealed.tag.base64EncodedString()
        )
        return try makeEncoder().encode(envelope)
    }

    /// 自动识别明文或加密备份并解码还原
    static func decodeBundle(from data: Data, passphrase: String? = nil) throws -> CloudDockBackupBundle {
        let plainData: Data
        if let envelope = try? JSONDecoder().decode(EncryptedBackupEnvelope.self, from: data),
           envelope.format == encryptedFormatTag {
            let pwd = passphrase?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !pwd.isEmpty else {
                throw BackupError.passphraseRequired
            }
            guard let salt = Data(base64Encoded: envelope.salt),
                  let nonceData = Data(base64Encoded: envelope.nonce),
                  let ciphertext = Data(base64Encoded: envelope.ciphertext),
                  let tag = Data(base64Encoded: envelope.tag),
                  let nonce = try? AES.GCM.Nonce(data: nonceData) else {
                throw BackupError.wrongPassphraseOrCorrupted
            }
            let iterations = max(10_000, min(envelope.iterations, 1_000_000))
            let key = try deriveKey(passphrase: pwd, salt: salt, iterations: iterations)
            do {
                let box = try AES.GCM.SealedBox(nonce: nonce, ciphertext: ciphertext, tag: tag)
                plainData = try AES.GCM.open(box, using: key, authenticating: Data(encryptedFormatTag.utf8))
            } catch {
                throw BackupError.wrongPassphraseOrCorrupted
            }
        } else {
            plainData = data
        }

        let bundle: CloudDockBackupBundle
        do {
            bundle = try makeDecoder().decode(CloudDockBackupBundle.self, from: plainData)
        } catch {
            throw BackupError.invalidFormat
        }
        guard bundle.schemaVersion <= currentSchemaVersion else {
            throw BackupError.unsupportedSchemaVersion(bundle.schemaVersion)
        }
        return bundle
    }

    private static func deriveKey(passphrase: String, salt: Data, iterations: UInt32) throws -> SymmetricKey {
        let pwdData = Data(passphrase.utf8)
        var derived = [UInt8](repeating: 0, count: 32)
        let status = derived.withUnsafeMutableBytes { derivedBuf in
            salt.withUnsafeBytes { saltBuf in
                pwdData.withUnsafeBytes { pwdBuf in
                    CCKeyDerivationPBKDF(
                        CCPBKDFAlgorithm(kCCPBKDF2),
                        pwdBuf.bindMemory(to: Int8.self).baseAddress,
                        pwdData.count,
                        saltBuf.bindMemory(to: UInt8.self).baseAddress,
                        salt.count,
                        CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256),
                        iterations,
                        derivedBuf.bindMemory(to: UInt8.self).baseAddress,
                        32
                    )
                }
            }
        }
        guard status == kCCSuccess else {
            throw BackupError.keyDerivationFailed
        }
        return SymmetricKey(data: Data(derived))
    }

    // MARK: - 写入本地 SwiftData

    @MainActor
    static func applyBackup(
        _ bundle: CloudDockBackupBundle,
        to modelContext: ModelContext,
        settings: AppSettings,
        restorePreferences: Bool = true
    ) throws -> RestoreSummary {
        var summary = RestoreSummary()

        let existingApps = (try? modelContext.fetch(FetchDescriptor<CloudApp>())) ?? []
        var appById = Dictionary(uniqueKeysWithValues: existingApps.map { ($0.id, $0) })

        for item in bundle.apps {
            // 保护内置系统应用不被覆盖
            if item.id == CloudApp.systemSettingsId
                || item.id == CloudApp.systemMessagesId
                || item.id == CloudApp.systemCleanerId {
                continue
            }
            if let existing = appById[item.id] {
                existing.name = item.name
                existing.subtitle = item.subtitle
                existing.entryURL = item.entryURL
                existing.lanURL = item.lanURL
                existing.manifestURL = item.manifestURL
                existing.iconURL = item.iconURL
                existing.symbolName = item.symbolName
                existing.accentHex = item.accentHex
                existing.category = item.category
                existing.sortOrder = item.sortOrder
                existing.isPinned = item.isPinned
                existing.ssoGroup = item.ssoGroup
                existing.bottomBarStyleRaw = item.bottomBarStyleRaw
                existing.enableBridge = item.enableBridge
                existing.allowInsecureTLS = item.allowInsecureTLS
                existing.keepAlive = item.keepAlive
                existing.requireLock = item.requireLock
                existing.isHidden = item.isHidden
                existing.userAgent = item.userAgent
                existing.edgeSwipeBack = item.edgeSwipeBack
                existing.darkFilterModeRaw = item.darkFilterModeRaw
                existing.adBlockEnabled = item.adBlockEnabled
                existing.enableSSOTicket = item.enableSSOTicket
                existing.appKindRaw = item.appKindRaw
                existing.sduiSchemaJSON = item.sduiSchemaJSON
                existing.declaredPermissionsJSON = item.declaredPermissionsJSON
                summary.appsUpdated += 1
            } else {
                let created = CloudApp(
                    id: item.id,
                    name: item.name,
                    subtitle: item.subtitle,
                    entryURL: item.entryURL,
                    lanURL: item.lanURL,
                    manifestURL: item.manifestURL,
                    iconURL: item.iconURL,
                    symbolName: item.symbolName,
                    accentHex: item.accentHex,
                    category: item.category,
                    sortOrder: item.sortOrder,
                    isPinned: item.isPinned,
                    ssoGroup: item.ssoGroup,
                    bottomBarStyle: BottomBarStyle(rawValue: item.bottomBarStyleRaw) ?? .dock,
                    enableBridge: item.enableBridge,
                    allowInsecureTLS: item.allowInsecureTLS,
                    keepAlive: item.keepAlive
                )
                created.requireLock = item.requireLock
                created.isHidden = item.isHidden
                created.userAgent = item.userAgent
                created.edgeSwipeBack = item.edgeSwipeBack
                created.darkFilterModeRaw = item.darkFilterModeRaw
                created.adBlockEnabled = item.adBlockEnabled
                created.enableSSOTicket = item.enableSSOTicket
                created.appKindRaw = item.appKindRaw
                created.sduiSchemaJSON = item.sduiSchemaJSON
                created.declaredPermissionsJSON = item.declaredPermissionsJSON
                modelContext.insert(created)
                appById[created.id] = created
                summary.appsAdded += 1
            }
        }

        let existingWidgets = (try? modelContext.fetch(FetchDescriptor<CloudWidget>())) ?? []
        var widgetById = Dictionary(uniqueKeysWithValues: existingWidgets.map { ($0.id, $0) })
        for item in bundle.widgets {
            if let existing = widgetById[item.id] {
                existing.title = item.title
                existing.subtitle = item.subtitle
                existing.templateRaw = item.templateRaw
                existing.sizeRaw = item.sizeRaw
                existing.payloadJSON = item.payloadJSON
                existing.accentHex = item.accentHex
                existing.iconSymbol = item.iconSymbol
                existing.jumpURL = item.jumpURL
                existing.sortOrder = item.sortOrder
                existing.isVisible = item.isVisible
                existing.sourceAppId = item.sourceAppId
                existing.updatedAt = Date()
                summary.widgetsUpdated += 1
            } else {
                let created = CloudWidget(
                    id: item.id,
                    title: item.title,
                    subtitle: item.subtitle,
                    template: WidgetTemplate(rawValue: item.templateRaw) ?? .metric,
                    size: WidgetSize(rawValue: item.sizeRaw) ?? .medium,
                    payloadJSON: item.payloadJSON,
                    accentHex: item.accentHex,
                    iconSymbol: item.iconSymbol,
                    jumpURL: item.jumpURL,
                    sortOrder: item.sortOrder,
                    isVisible: item.isVisible,
                    sourceAppId: item.sourceAppId
                )
                modelContext.insert(created)
                widgetById[created.id] = created
                summary.widgetsAdded += 1
            }
        }

        let existingScripts = (try? modelContext.fetch(FetchDescriptor<CloudUserScript>())) ?? []
        var scriptById = Dictionary(uniqueKeysWithValues: existingScripts.map { ($0.id, $0) })
        for item in bundle.userScripts {
            if let existing = scriptById[item.id] {
                existing.name = item.name
                existing.matchPattern = item.matchPattern
                existing.jsCode = item.jsCode
                existing.cssCode = item.cssCode
                existing.injectionTimeRaw = item.injectionTimeRaw
                existing.isEnabled = item.isEnabled
                existing.updatedAt = Date()
                summary.scriptsUpdated += 1
            } else {
                let created = CloudUserScript(
                    id: item.id,
                    name: item.name,
                    matchPattern: item.matchPattern,
                    jsCode: item.jsCode,
                    cssCode: item.cssCode,
                    injectionTime: ScriptInjectionTiming(rawValue: item.injectionTimeRaw) ?? .documentEnd,
                    isEnabled: item.isEnabled
                )
                modelContext.insert(created)
                scriptById[created.id] = created
                summary.scriptsAdded += 1
            }
        }

        if restorePreferences {
            if let mode = AppAppearanceMode(rawValue: bundle.preferences.appearanceModeRaw) {
                settings.appearanceMode = mode
            }
            if let bar = BottomBarStyle(rawValue: bundle.preferences.defaultBottomBarStyleRaw) {
                settings.defaultBottomBarStyle = bar
            }
            settings.maxAliveWebViews = min(max(bundle.preferences.maxAliveWebViews, 2), 15)
            settings.preferLAN = bundle.preferences.preferLAN
            settings.enableHaptics = bundle.preferences.enableHaptics
            settings.cloudLayoutSyncEnabled = bundle.preferences.cloudLayoutSyncEnabled
            if !bundle.preferences.enabledSystemWidgets.isEmpty {
                settings.applyEnabledWidgetKeys(bundle.preferences.enabledSystemWidgets)
            }
            summary.appliedPreferences = true
        }

        try modelContext.save()
        AppLog.app.info("本地备份恢复完成：\(summary.descriptionText, privacy: .public)")
        return summary
    }
}
