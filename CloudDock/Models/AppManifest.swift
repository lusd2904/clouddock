import Foundation

/// 单个云应用的标准清单格式 (`app-manifest.json`)
struct CloudAppManifest: Codable {
    let id: String?
    let name: String
    let subtitle: String?
    let version: String?
    let entry: String
    let lanEntry: String?
    let icon: String?
    let symbol: String?
    let themeColor: String?
    let category: String?
    let pinned: Bool?
    let ssoGroup: String?
    let bottomBarMode: String?
    let enableBridge: Bool?
    let allowInsecureTLS: Bool?
    let keepAlive: Bool?
    let offlineZipUrl: String?
}

/// 云端应用商店 / 云盘注册表订阅源格式 (`registry.json`)
struct CloudRegistryManifest: Codable {
    let platformName: String?
    let updatedAt: String?
    let apps: [CloudAppManifest]
}
