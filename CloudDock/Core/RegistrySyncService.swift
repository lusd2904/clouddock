import Foundation
import CryptoKit
import SwiftData

/// 支持从单个 app-manifest.json 或云盘/服务器 registry.json 批量注册与同步云应用
enum RegistrySyncService {
    enum SyncError: LocalizedError {
        case invalidURL
        case badStatus(Int)
        case invalidPayload

        var errorDescription: String? {
            switch self {
            case .invalidURL: return "订阅地址格式无效"
            case .badStatus(let code): return "服务器返回错误状态码 (\(code))"
            case .invalidPayload: return "JSON 格式不符合 CloudDock 规范"
            }
        }
    }

    /// 跨启动稳定的持久化 ID（SHA256 摘要，彻底替代随机 .hashValue）
    static func stableRegistryAppId(for entryURL: String) -> String {
        let normalized = MetadataFetcher.normalizeURLString(entryURL).lowercased()
        let digest = SHA256.hash(data: Data(normalized.utf8))
        let hex = digest.prefix(8).map { String(format: "%02x", $0) }.joined()
        return "reg.\(hex)"
    }

    static func fetchAppManifest(from urlString: String) async throws -> CloudAppManifest {
        guard let url = URL(string: MetadataFetcher.normalizeURLString(urlString)) else {
            throw SyncError.invalidURL
        }
        let (data, response) = try await URLSession.shared.data(from: url)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw SyncError.badStatus(http.statusCode)
        }
        do {
            return try JSONDecoder().decode(CloudAppManifest.self, from: data)
        } catch {
            throw SyncError.invalidPayload
        }
    }

    static func fetchRegistry(from urlString: String) async throws -> CloudRegistryManifest {
        guard let url = URL(string: MetadataFetcher.normalizeURLString(urlString)) else {
            throw SyncError.invalidURL
        }
        let (data, response) = try await URLSession.shared.data(from: url)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw SyncError.badStatus(http.statusCode)
        }
        let decoder = JSONDecoder()
        if let registry = try? decoder.decode(CloudRegistryManifest.self, from: data) {
            return registry
        }
        // 兼容直接返回数组格式 `[CloudAppManifest]`
        if let list = try? decoder.decode([CloudAppManifest].self, from: data) {
            return CloudRegistryManifest(platformName: "云端订阅源", updatedAt: nil, apps: list)
        }
        throw SyncError.invalidPayload
    }

    @MainActor
    static func upsert(
        manifests: [CloudAppManifest],
        sourceURL: String?,
        existingApps: [CloudApp],
        context: ModelContext
    ) -> (added: Int, updated: Int) {
        var added = 0
        var updated = 0
        var nextSort = (existingApps.map(\.sortOrder).max() ?? -1) + 1

        for item in manifests {
            let normalizedEntry = MetadataFetcher.normalizeURLString(item.entry)
            let targetId = (item.id?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
                ? item.id!
                : stableRegistryAppId(for: normalizedEntry)

            if let existing = existingApps.first(where: {
                $0.id == targetId || MetadataFetcher.normalizeURLString($0.entryURL).lowercased() == normalizedEntry.lowercased()
            }) {
                existing.name = item.name
                existing.subtitle = item.subtitle ?? existing.subtitle
                existing.entryURL = normalizedEntry
                existing.lanURL = item.lanEntry
                existing.iconURL = item.icon ?? existing.iconURL
                if let sym = item.symbol, !sym.isEmpty { existing.symbolName = sym }
                if let hex = item.themeColor, hex.hasPrefix("#") { existing.accentHex = hex }
                if let cat = item.category, !cat.isEmpty { existing.category = cat }
                if let pinned = item.pinned { existing.isPinned = pinned }
                if let sso = item.ssoGroup { existing.ssoGroup = sso }
                if let barRaw = item.bottomBarMode, let bar = BottomBarStyle(rawValue: barRaw) {
                    existing.bottomBarStyle = bar
                }
                if let bridge = item.enableBridge { existing.enableBridge = bridge }
                if let tls = item.allowInsecureTLS { existing.allowInsecureTLS = tls }
                if let alive = item.keepAlive { existing.keepAlive = alive }
                if let zip = item.offlineZipUrl, !zip.isEmpty { existing.offlineZipURL = zip }
                if let ver = item.version, !ver.isEmpty { existing.offlineVersion = ver }
                existing.sourceRegistryURL = sourceURL ?? existing.sourceRegistryURL
                updated += 1
            } else {
                let app = CloudApp(
                    id: targetId,
                    name: item.name,
                    subtitle: item.subtitle ?? "",
                    entryURL: normalizedEntry,
                    lanURL: item.lanEntry,
                    iconURL: item.icon,
                    symbolName: item.symbol ?? "cloud.fill",
                    accentHex: item.themeColor ?? "#0284C7",
                    category: item.category ?? "云端同步",
                    sortOrder: nextSort,
                    isPinned: item.pinned ?? false,
                    ssoGroup: item.ssoGroup,
                    bottomBarStyle: item.bottomBarMode.flatMap(BottomBarStyle.init(rawValue:)) ?? .dock,
                    enableBridge: item.enableBridge ?? true,
                    allowInsecureTLS: item.allowInsecureTLS ?? false,
                    keepAlive: item.keepAlive ?? true,
                    sourceRegistryURL: sourceURL,
                    offlineZipURL: item.offlineZipUrl,
                    offlineVersion: item.version
                )
                nextSort += 1
                context.insert(app)
                added += 1
            }
        }
        try? context.save()
        return (added, updated)
    }
}
