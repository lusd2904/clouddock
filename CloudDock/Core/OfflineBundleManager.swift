import CryptoKit
import Foundation

struct OfflineBundleInstallResult {
    let bundleKey: String
    let entryURL: String
    let fileCount: Int
    let totalBytes: Int64
    let sha256: String
}

/// 负责从公网直链、WebDAV 云盘或本地 ZIP 包安装离线小程序
/// - v3.0 升级：支持 SHA-256 完整性校验 + A/B 双槽位（`<key>.__prev`）原子热更新与 1 秒回滚
enum OfflineBundleManager {
    enum BundleError: LocalizedError {
        case invalidURL
        case httpError(Int)
        case missingIndexHTML
        case sha256Mismatch(expected: String, actual: String)
        case noRollbackSlot

        var errorDescription: String? {
            switch self {
            case .invalidURL: return "离线包下载地址无效"
            case .httpError(let code): return "下载离线包失败（HTTP \(code)）"
            case .missingIndexHTML: return "压缩包解压成功，但未在根目录找到 index.html"
            case .sha256Mismatch(let expected, let actual):
                return "离线包 SHA-256 校验不匹配（预期 \(expected.prefix(12))…，实际 \(actual.prefix(12))…），已拒绝安装"
            case .noRollbackSlot:
                return "当前应用不存在可回滚的上一版本槽位"
            }
        }
    }

    static var rootDirectory: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        return docs.appendingPathComponent("OfflineApps", isDirectory: true)
    }

    /// 计算完整 64 位小写十六进制 SHA-256 摘要
    static func sha256Hex(of data: Data) -> String {
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// 稳定 SHA256 短摘要辅助（彻底替代随机 .hashValue）
    static func stableShortHash(_ input: String) -> String {
        let digest = SHA256.hash(data: Data(input.utf8))
        return digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    static func sanitizeKey(_ raw: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        let cleaned = raw.lowercased().unicodeScalars.map { allowed.contains($0) ? Character($0) : "-" }
        let str = String(cleaned).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return str.isEmpty ? "app-\(stableShortHash(raw))" : String(str.prefix(48))
    }

    static func bundleDirectory(for key: String) -> URL {
        rootDirectory.appendingPathComponent(sanitizeKey(key), isDirectory: true)
    }

    /// 上一版本回滚槽位目录（`OfflineApps/<key>.__prev`）
    static func previousSlotDirectory(for key: String) -> URL {
        rootDirectory.appendingPathComponent("\(sanitizeKey(key)).__prev", isDirectory: true)
    }

    static func isInstalled(bundleKey: String?) -> Bool {
        guard let key = bundleKey, !key.isEmpty else { return false }
        let idx = bundleDirectory(for: key).appendingPathComponent("index.html")
        return FileManager.default.fileExists(atPath: idx.path)
    }

    /// 是否存在可用于 1 秒回滚的上一版本槽位
    static func hasRollbackSlot(bundleKey: String?) -> Bool {
        guard let key = bundleKey, !key.isEmpty else { return false }
        let idx = previousSlotDirectory(for: key).appendingPathComponent("index.html")
        return FileManager.default.fileExists(atPath: idx.path)
    }

    static func installedSizeBytes(bundleKey: String?) -> Int64 {
        guard let key = bundleKey, !key.isEmpty else { return 0 }
        return directorySizeBytes(bundleDirectory(for: key))
    }

    private static func directorySizeBytes(_ dir: URL) -> Int64 {
        guard let enumerator = FileManager.default.enumerator(
            at: dir,
            includingPropertiesForKeys: [.fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else {
            return 0
        }
        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            if let size = try? fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize {
                total += Int64(size)
            }
        }
        return total
    }

    private static func countRegularFiles(in dir: URL) -> Int {
        guard let enumerator = FileManager.default.enumerator(
            at: dir,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return 0
        }
        var count = 0
        for case let fileURL as URL in enumerator {
            if (try? fileURL.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
                count += 1
            }
        }
        return count
    }

    static func formattedSize(bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    /// 从远程 URL 下载 ZIP 包并执行 SHA-256 校验 + A/B 槽位原子安装（默认参数保持与旧调用方 100% 兼容）
    static func downloadAndInstall(
        from urlString: String,
        bundleKey: String,
        authHeader: String? = nil,
        allowInsecureTLS: Bool = false,
        expectedSha256: String? = nil,
        keepPreviousSlot: Bool = true
    ) async throws -> OfflineBundleInstallResult {
        guard let url = URL(string: MetadataFetcher.normalizeURLString(urlString)) else {
            throw BundleError.invalidURL
        }

        var request = URLRequest(url: url)
        request.timeoutInterval = 45
        if let authHeader {
            request.setValue(authHeader, forHTTPHeaderField: "Authorization")
        }

        let (session, ownsSession) = WebDAVURLSessionFactory.makeManagedSession(allowInsecureTLS: allowInsecureTLS)
        defer {
            if ownsSession {
                session.finishTasksAndInvalidate()
            }
        }

        let (data, response) = try await session.data(for: request)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            AppLog.offline.error("下载离线包失败 key=\(bundleKey, privacy: .public) HTTP \(http.statusCode, privacy: .public)")
            throw BundleError.httpError(http.statusCode)
        }

        return try installZipData(
            data,
            bundleKey: bundleKey,
            expectedSha256: expectedSha256,
            keepPreviousSlot: keepPreviousSlot
        )
    }

    /// 从本地 ZIP 文件安装（适用于 Wi-Fi Drop 热重载或本地导入）
    static func installFromLocalZip(
        at zipURL: URL,
        bundleKey: String,
        expectedSha256: String? = nil,
        keepPreviousSlot: Bool = true
    ) throws -> OfflineBundleInstallResult {
        let data = try Data(contentsOf: zipURL)
        return try installZipData(
            data,
            bundleKey: bundleKey,
            expectedSha256: expectedSha256,
            keepPreviousSlot: keepPreviousSlot
        )
    }

    /// 核心安装流水线：SHA-256 校验 -> 同级 `.staging-<uuid>` 解压 -> 校验 `index.html` -> 保留旧槽位 `.__prev` -> 原子替换
    static func installZipData(
        _ data: Data,
        bundleKey: String,
        expectedSha256: String? = nil,
        keepPreviousSlot: Bool = true
    ) throws -> OfflineBundleInstallResult {
        let actualSha256 = sha256Hex(of: data)
        if let expected = expectedSha256?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           !expected.isEmpty,
           actualSha256 != expected {
            AppLog.security.error("离线包 SHA-256 校验不匹配 key=\(bundleKey, privacy: .public)")
            throw BundleError.sha256Mismatch(expected: expected, actual: actualSha256)
        }

        let fm = FileManager.default
        try fm.createDirectory(at: rootDirectory, withIntermediateDirectories: true)

        let cleanKey = sanitizeKey(bundleKey)
        let dest = bundleDirectory(for: cleanKey)
        let prev = previousSlotDirectory(for: cleanKey)
        let stagingDir = rootDirectory.appendingPathComponent(".staging-\(UUID().uuidString)", isDirectory: true)
        defer {
            if fm.fileExists(atPath: stagingDir.path) {
                try? fm.removeItem(at: stagingDir)
            }
        }

        let fileCount = try SimpleZipExtractor.extract(zipData: data, to: stagingDir)

        let stagedIndex = stagingDir.appendingPathComponent("index.html")
        guard fm.fileExists(atPath: stagedIndex.path) else {
            throw BundleError.missingIndexHTML
        }

        if fm.fileExists(atPath: dest.path) {
            if keepPreviousSlot {
                let backupTemp = rootDirectory.appendingPathComponent(".prev-swap-\(UUID().uuidString)", isDirectory: true)
                defer {
                    if fm.fileExists(atPath: backupTemp.path) {
                        try? fm.removeItem(at: backupTemp)
                    }
                }
                // 先暂存已有 prev（若存在），将当前 dest 移入 prev，再将 stagingDir 移入 dest；任意一步失败自动还原
                let hadPrev = fm.fileExists(atPath: prev.path)
                if hadPrev {
                    try fm.moveItem(at: prev, to: backupTemp)
                }
                do {
                    try fm.moveItem(at: dest, to: prev)
                    do {
                        try fm.moveItem(at: stagingDir, to: dest)
                    } catch {
                        // 移入新包失败：把 prev 还原回 dest
                        try? fm.moveItem(at: prev, to: dest)
                        if hadPrev, fm.fileExists(atPath: backupTemp.path) {
                            try? fm.moveItem(at: backupTemp, to: prev)
                        }
                        throw error
                    }
                } catch {
                    if hadPrev, !fm.fileExists(atPath: prev.path), fm.fileExists(atPath: backupTemp.path) {
                        try? fm.moveItem(at: backupTemp, to: prev)
                    }
                    throw error
                }
            } else {
                _ = try fm.replaceItemAt(dest, withItemAt: stagingDir)
            }
        } else {
            try fm.moveItem(at: stagingDir, to: dest)
        }

        let totalBytes = installedSizeBytes(bundleKey: cleanKey)
        AppLog.offline.info("离线包安装完成 key=\(cleanKey, privacy: .public) files=\(fileCount, privacy: .public) bytes=\(totalBytes, privacy: .public)")
        return OfflineBundleInstallResult(
            bundleKey: cleanKey,
            entryURL: "\(LocalAppSchemeHandler.scheme)://\(cleanKey)/index.html",
            fileCount: fileCount,
            totalBytes: totalBytes,
            sha256: actualSha256
        )
    }

    /// 1 秒原子回滚至上一版本槽位（`OfflineApps/<key>.__prev` 与当前目录原子互换）
    @discardableResult
    static func rollbackBundle(bundleKey: String) throws -> OfflineBundleInstallResult {
        let fm = FileManager.default
        let cleanKey = sanitizeKey(bundleKey)
        let dest = bundleDirectory(for: cleanKey)
        let prev = previousSlotDirectory(for: cleanKey)

        guard fm.fileExists(atPath: prev.appendingPathComponent("index.html").path) else {
            throw BundleError.noRollbackSlot
        }

        let swapTmp = rootDirectory.appendingPathComponent(".rollback-swap-\(UUID().uuidString)", isDirectory: true)
        defer {
            if fm.fileExists(atPath: swapTmp.path) {
                try? fm.removeItem(at: swapTmp)
            }
        }

        let hadCurrent = fm.fileExists(atPath: dest.path)
        if hadCurrent {
            try fm.moveItem(at: dest, to: swapTmp)
        }
        do {
            try fm.moveItem(at: prev, to: dest)
            if hadCurrent, fm.fileExists(atPath: swapTmp.path) {
                try? fm.moveItem(at: swapTmp, to: prev)
            }
        } catch {
            if hadCurrent, !fm.fileExists(atPath: dest.path), fm.fileExists(atPath: swapTmp.path) {
                try? fm.moveItem(at: swapTmp, to: dest)
            }
            throw error
        }

        let totalBytes = installedSizeBytes(bundleKey: cleanKey)
        let fileCount = countRegularFiles(in: dest)
        AppLog.offline.info("离线包已回滚至上一槽位 key=\(cleanKey, privacy: .public) files=\(fileCount, privacy: .public)")
        return OfflineBundleInstallResult(
            bundleKey: cleanKey,
            entryURL: "\(LocalAppSchemeHandler.scheme)://\(cleanKey)/index.html",
            fileCount: fileCount,
            totalBytes: totalBytes,
            sha256: ""
        )
    }

    static func removeBundle(bundleKey: String) {
        let dir = bundleDirectory(for: bundleKey)
        let prev = previousSlotDirectory(for: bundleKey)
        try? FileManager.default.removeItem(at: dir)
        try? FileManager.default.removeItem(at: prev)
    }
}
