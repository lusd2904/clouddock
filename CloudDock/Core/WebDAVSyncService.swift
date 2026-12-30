import Foundation
import Security
import SwiftData

struct WebDAVRemoteItem: Identifiable, Hashable {
    let id: String
    let name: String
    let fullURL: String
    let isDirectory: Bool
    let isManifestJSON: Bool
    let isZipBundle: Bool
}

struct WebDAVSyncSummary {
    let discoveredJSONCount: Int
    let discoveredZipCount: Int
    let addedApps: Int
    let updatedApps: Int
    let remoteZips: [WebDAVRemoteItem]
}

/// WebDAV 云盘密码安全存储在 iOS Keychain 中（限定仅当前设备首次解锁后可访问）
enum WebDAVCredentialStore {
    private static let service = "com.clouddock.webdav"
    private static let account = "primary_password"

    @discardableResult
    static func savePassword(_ password: String) -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
        guard !password.isEmpty else { return true }
        var attrs = query
        attrs[kSecValueData as String] = Data(password.utf8)
        attrs[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(attrs as CFDictionary, nil) == errSecSuccess
    }

    static func readPassword() -> String {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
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
}

/// 支持自签名 HTTPS 证书（家用 NAS / 私有云盘）的 URLSession 工厂
enum WebDAVURLSessionFactory {
    /// 返回 `(session, ownsSession)`；调用方在 `ownsSession == true` 时务必 `defer { session.finishTasksAndInvalidate() }` 防内存泄漏
    static func makeManagedSession(allowInsecureTLS: Bool) -> (session: URLSession, ownsSession: Bool) {
        guard allowInsecureTLS else { return (URLSession.shared, false) }
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 60
        let session = URLSession(configuration: config, delegate: InsecureTLSDelegate(), delegateQueue: nil)
        return (session, true)
    }

    /// 兼容旧调用签名
    static func makeSession(allowInsecureTLS: Bool) -> URLSession {
        makeManagedSession(allowInsecureTLS: allowInsecureTLS).session
    }

    private final class InsecureTLSDelegate: NSObject, URLSessionDelegate {
        func urlSession(
            _ session: URLSession,
            didReceive challenge: URLAuthenticationChallenge,
            completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
        ) {
            if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
               let trust = challenge.protectionSpace.serverTrust {
                completionHandler(.useCredential, URLCredential(trust: trust))
                return
            }
            completionHandler(.performDefaultHandling, nil)
        }
    }
}

/// WebDAV 带鉴权云盘同步服务（适配 Alist / Nextcloud / 群晖 / 绿联 / 坚果云等标准 WebDAV）
enum WebDAVSyncService {
    enum DAVError: LocalizedError {
        case invalidURL
        case unauthorized
        case httpError(Int)
        case emptyDirectory

        var errorDescription: String? {
            switch self {
            case .invalidURL: return "WebDAV 地址格式无效"
            case .unauthorized: return "WebDAV 鉴权失败（401/403），请检查账号或应用专用密码"
            case .httpError(let code): return "WebDAV 请求失败（HTTP \(code)）"
            case .emptyDirectory: return "云盘目录中未发现 registry.json 或应用清单文件"
            }
        }
    }

    static func basicAuthHeader(username: String, password: String) -> String? {
        let user = username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !user.isEmpty || !password.isEmpty else { return nil }
        let raw = "\(user):\(password)"
        guard let data = raw.data(using: .utf8) else { return nil }
        return "Basic \(data.base64EncodedString())"
    }

    /// 执行 PROPFIND (Depth: 1) 列举云盘目录内的 JSON 注册表与离线 ZIP 应用包
    static func listDirectory(
        baseURLString: String,
        username: String,
        password: String,
        allowInsecureTLS: Bool
    ) async throws -> [WebDAVRemoteItem] {
        let normalized = ensureTrailingSlash(MetadataFetcher.normalizeURLString(baseURLString))
        guard let url = URL(string: normalized) else { throw DAVError.invalidURL }

        var request = URLRequest(url: url)
        request.httpMethod = "PROPFIND"
        request.setValue("1", forHTTPHeaderField: "Depth")
        request.setValue("application/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
        if let auth = basicAuthHeader(username: username, password: password) {
            request.setValue(auth, forHTTPHeaderField: "Authorization")
        }
        request.httpBody = Data("""
        <?xml version="1.0" encoding="utf-8"?>
        <D:propfind xmlns:D="DAV:">
          <D:prop>
            <D:resourcetype/>
            <D:displayname/>
          </D:prop>
        </D:propfind>
        """.utf8)

        let (session, owns) = WebDAVURLSessionFactory.makeManagedSession(allowInsecureTLS: allowInsecureTLS)
        defer { if owns { session.finishTasksAndInvalidate() } }

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw DAVError.invalidURL }
        if http.statusCode == 401 || http.statusCode == 403 { throw DAVError.unauthorized }
        guard (200...299).contains(http.statusCode) else { throw DAVError.httpError(http.statusCode) }

        let xml = String(data: data, encoding: .utf8) ?? ""
        return parsePropfindXML(xml, baseURL: url)
    }

    /// 扫描并同步 WebDAV 目录下的 registry.json 及独立 *.json 应用清单
    @MainActor
    static func syncFromWebDAV(
        baseURLString: String,
        username: String,
        password: String,
        allowInsecureTLS: Bool,
        existingApps: [CloudApp],
        context: ModelContext
    ) async throws -> WebDAVSyncSummary {
        let auth = basicAuthHeader(username: username, password: password)
        let items = try await listDirectory(
            baseURLString: baseURLString,
            username: username,
            password: password,
            allowInsecureTLS: allowInsecureTLS
        )

        let jsonItems = items.filter { $0.isManifestJSON }
        let zipItems = items.filter { $0.isZipBundle }

        var collectedManifests: [CloudAppManifest] = []
        let (session, owns) = WebDAVURLSessionFactory.makeManagedSession(allowInsecureTLS: allowInsecureTLS)
        defer { if owns { session.finishTasksAndInvalidate() } }

        for item in jsonItems {
            guard let itemURL = URL(string: item.fullURL) else { continue }
            var req = URLRequest(url: itemURL)
            if let auth { req.setValue(auth, forHTTPHeaderField: "Authorization") }
            guard let (data, resp) = try? await session.data(for: req),
                  let http = resp as? HTTPURLResponse,
                  (200...299).contains(http.statusCode) else {
                continue
            }
            let decoder = JSONDecoder()
            if let reg = try? decoder.decode(CloudRegistryManifest.self, from: data) {
                collectedManifests.append(contentsOf: reg.apps)
            } else if let list = try? decoder.decode([CloudAppManifest].self, from: data) {
                collectedManifests.append(contentsOf: list)
            } else if let single = try? decoder.decode(CloudAppManifest.self, from: data) {
                collectedManifests.append(single)
            }
        }

        let upsertResult = RegistrySyncService.upsert(
            manifests: collectedManifests,
            sourceURL: baseURLString,
            existingApps: existingApps,
            context: context
        )

        return WebDAVSyncSummary(
            discoveredJSONCount: jsonItems.count,
            discoveredZipCount: zipItems.count,
            addedApps: upsertResult.added,
            updatedApps: upsertResult.updated,
            remoteZips: zipItems
        )
    }

    /// 核心上传备份实现：接收纯值类型 `[CloudAppManifest]` DTO（线程安全，绝不跨线程访问 SwiftData 模型）
    static func uploadBackupRegistry(
        manifests: [CloudAppManifest],
        baseURLString: String,
        username: String,
        password: String,
        allowInsecureTLS: Bool
    ) async throws -> String {
        let normalizedDir = ensureTrailingSlash(MetadataFetcher.normalizeURLString(baseURLString))
        guard let targetURL = URL(string: normalizedDir + "registry.json") else {
            throw DAVError.invalidURL
        }

        let payload = CloudRegistryManifest(
            platformName: "云壳 CloudDock 备份",
            updatedAt: ISO8601DateFormatter().string(from: Date()),
            apps: manifests
        )

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let body = try encoder.encode(payload)

        var request = URLRequest(url: targetURL)
        request.httpMethod = "PUT"
        request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        if let auth = basicAuthHeader(username: username, password: password) {
            request.setValue(auth, forHTTPHeaderField: "Authorization")
        }
        request.httpBody = body

        let (session, owns) = WebDAVURLSessionFactory.makeManagedSession(allowInsecureTLS: allowInsecureTLS)
        defer { if owns { session.finishTasksAndInvalidate() } }

        let (_, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw DAVError.invalidURL }
        if http.statusCode == 401 || http.statusCode == 403 { throw DAVError.unauthorized }
        guard (200...299).contains(http.statusCode) else { throw DAVError.httpError(http.statusCode) }
        return targetURL.absoluteString
    }

    /// 向后兼容包装：先在 `@MainActor` 安全提取纯值类型 `[CloudAppManifest]` DTO，再执行异步上传
    @MainActor
    static func uploadBackupRegistry(
        apps: [CloudApp],
        baseURLString: String,
        username: String,
        password: String,
        allowInsecureTLS: Bool
    ) async throws -> String {
        let manifests = apps
            .filter { !$0.isBuiltin && !$0.isSystemApp }
            .map { app in
                CloudAppManifest(
                    id: app.id,
                    name: app.name,
                    subtitle: app.subtitle.isEmpty ? nil : app.subtitle,
                    version: app.offlineVersion,
                    entry: app.entryURL,
                    lanEntry: app.lanURL,
                    icon: app.iconURL,
                    symbol: app.symbolName,
                    themeColor: app.accentHex,
                    category: app.category,
                    pinned: app.isPinned,
                    ssoGroup: app.ssoGroup,
                    bottomBarMode: app.bottomBarStyle.rawValue,
                    enableBridge: app.enableBridge,
                    allowInsecureTLS: app.allowInsecureTLS,
                    keepAlive: app.keepAlive,
                    offlineZipUrl: app.offlineZipURL
                )
            }

        return try await uploadBackupRegistry(
            manifests: manifests,
            baseURLString: baseURLString,
            username: username,
            password: password,
            allowInsecureTLS: allowInsecureTLS
        )
    }

    private static func ensureTrailingSlash(_ str: String) -> String {
        str.hasSuffix("/") ? str : str + "/"
    }

    private static func parsePropfindXML(_ xml: String, baseURL: URL) -> [WebDAVRemoteItem] {
        guard let regex = try? NSRegularExpression(
            pattern: "<(?:[a-zA-Z0-9_-]+:)?href[^>]*>([^<]+)</(?:[a-zA-Z0-9_-]+:)?href>",
            options: [.caseInsensitive]
        ) else {
            return []
        }

        let nsRange = NSRange(xml.startIndex..., in: xml)
        let matches = regex.matches(in: xml, options: [], range: nsRange)
        let basePath = baseURL.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))

        var seen = Set<String>()
        var results: [WebDAVRemoteItem] = []

        for match in matches {
            guard match.numberOfRanges > 1,
                  let range = Range(match.range(at: 1), in: xml) else { continue }
            let rawHref = String(xml[range]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard let resolved = URL(string: rawHref, relativeTo: baseURL)?.absoluteURL else { continue }

            let itemPath = resolved.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            if itemPath == basePath { continue }

            let key = resolved.absoluteString
            guard !seen.contains(key) else { continue }
            seen.insert(key)

            let isDir = rawHref.hasSuffix("/")
            let name = resolved.lastPathComponent.removingPercentEncoding ?? resolved.lastPathComponent
            let lower = name.lowercased()
            results.append(WebDAVRemoteItem(
                id: key,
                name: name,
                fullURL: key,
                isDirectory: isDir,
                isManifestJSON: !isDir && lower.hasSuffix(".json"),
                isZipBundle: !isDir && lower.hasSuffix(".zip")
            ))
        }
        return results
    }
}
