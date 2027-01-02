import Foundation
import WebKit

/// 单个正在进行中的下载任务状态
struct ActiveDownloadItem: Identifiable, Equatable {
    let id: String
    let appId: String
    var filename: String
    var sourceURL: String
    var totalBytes: Int64
    var receivedBytes: Int64
    var status: DownloadTaskStatus
    var destinationPath: String?
    var errorMessage: String?

    var progress: Double {
        guard totalBytes > 0 else { return status == .completed ? 1.0 : 0.0 }
        return min(max(Double(receivedBytes) / Double(totalBytes), 0), 1)
    }
}

enum DownloadTaskStatus: String, Codable, Equatable {
    case downloading
    case completed
    case failed
    case cancelled
}

/// 已落盘在 `Documents/Downloads/<appId>/` 中的下载文件条目
struct DownloadedFileItem: Identifiable, Hashable {
    var id: String { fileURL.path }
    let fileURL: URL
    let appId: String
    let filename: String
    let sizeBytes: Int64
    let modifiedAt: Date

    var formattedSize: String {
        ByteCountFormatter.string(fromByteCount: sizeBytes, countStyle: .file)
    }
}

/// 云壳原生下载箱与 `WKDownload` 进度管理器
/// - 流式保存至 `Documents/Downloads/<appId>/`
/// - 支持扫描历史文件、重命名、删除、QuickLook 预览地址获取，以及 Blob Base64 落盘
@MainActor
final class DownloadManager: NSObject, ObservableObject {
    static let shared = DownloadManager()

    @Published private(set) var activeTasks: [ActiveDownloadItem] = []
    @Published private(set) var downloadedFiles: [DownloadedFileItem] = []
    /// 当有文件需要立即打开 QuickLook 预览时可由宿主监听该 URL
    @Published var pendingQuickLookURL: URL? = nil

    var onDownloadEvent: ((String) -> Void)?

    private var downloadAppMap: [ObjectIdentifier: (taskId: String, appId: String, destinationURL: URL?)] = [:]
    private var progressObservations: [ObjectIdentifier: NSKeyValueObservation] = [:]

    static var downloadsRootDirectory: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        return docs.appendingPathComponent("Downloads", isDirectory: true)
    }

    private override init() {
        super.init()
        refreshDownloadedFiles()
    }

    /// 扫描 `Documents/Downloads/` 全部已下载文件（按修改时间倒序）
    func refreshDownloadedFiles() {
        let fm = FileManager.default
        let root = Self.downloadsRootDirectory
        try? fm.createDirectory(at: root, withIntermediateDirectories: true)

        var items: [DownloadedFileItem] = []
        guard let enumerator = fm.enumerator(
            at: root,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            downloadedFiles = []
            return
        }

        for case let fileURL as URL in enumerator {
            guard let vals = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]),
                  vals.isRegularFile == true else { continue }
            let parentName = fileURL.deletingLastPathComponent().lastPathComponent
            let appId = parentName == "Downloads" ? "shared" : parentName
            items.append(DownloadedFileItem(
                fileURL: fileURL,
                appId: appId,
                filename: fileURL.lastPathComponent,
                sizeBytes: Int64(vals.fileSize ?? 0),
                modifiedAt: vals.contentModificationDate ?? Date.distantPast
            ))
        }

        downloadedFiles = items.sorted { $0.modifiedAt > $1.modifiedAt }
    }

    /// 绑定一个由 WKWebView 发起的 `WKDownload`
    func track(download: WKDownload, appId: String) {
        let key = ObjectIdentifier(download)
        let taskId = UUID().uuidString
        let sourceURL = download.originalRequest?.url?.absoluteString ?? ""
        let suggested = download.originalRequest?.url?.lastPathComponent ?? "download"

        download.delegate = self
        downloadAppMap[key] = (taskId: taskId, appId: appId, destinationURL: nil)

        activeTasks.insert(
            ActiveDownloadItem(
                id: taskId,
                appId: appId,
                filename: suggested.isEmpty ? "file" : suggested,
                sourceURL: sourceURL,
                totalBytes: 0,
                receivedBytes: 0,
                status: .downloading,
                destinationPath: nil,
                errorMessage: nil
            ),
            at: 0
        )

        let obs = download.progress.observe(\.completedUnitCount, options: [.new]) { [weak self] progress, _ in
            Task { @MainActor [weak self] in
                self?.updateTaskProgress(
                    taskId: taskId,
                    received: progress.completedUnitCount,
                    total: progress.totalUnitCount
                )
            }
        }
        progressObservations[key] = obs
    }

    /// 主动从 HTTP(S) URL 下载文件到本地下载箱（用于 `CloudShell.openFile` 或外链下载）
    func downloadFile(from url: URL, suggestedFilename: String? = nil, appId: String = "shared", openQuickLook: Bool = false) async throws -> URL {
        let taskId = UUID().uuidString
        let safeName = Self.sanitizeFilename(suggestedFilename ?? url.lastPathComponent)
        activeTasks.insert(
            ActiveDownloadItem(
                id: taskId,
                appId: appId,
                filename: safeName,
                sourceURL: url.absoluteString,
                totalBytes: 0,
                receivedBytes: 0,
                status: .downloading,
                destinationPath: nil,
                errorMessage: nil
            ),
            at: 0
        )

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 300
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }

        do {
            let (tempURL, response) = try await session.download(from: url)
            if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                throw URLError(.badServerResponse)
            }
            let finalName = Self.sanitizeFilename(suggestedFilename ?? response.suggestedFilename ?? safeName)
            let destURL = try makeUniqueDestinationURL(appId: appId, filename: finalName)
            try FileManager.default.moveItem(at: tempURL, to: destURL)

            let size = (try? destURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            markCompleted(taskId: taskId, destinationURL: destURL, size: Int64(size))
            if openQuickLook {
                pendingQuickLookURL = destURL
            }
            return destURL
        } catch {
            AppLog.offline.logError(error, context: "下载文件失败 taskId=\(taskId)")
            markFailed(taskId: taskId, error: error.localizedDescription)
            throw error
        }
    }

    /// 将前端 Blob/DataURI Base64 数据直接写入下载箱
    @discardableResult
    func saveBlobBase64(_ base64: String, filename: String, appId: String) throws -> URL {
        let cleaned: String
        if let comma = base64.firstIndex(of: ",") {
            cleaned = String(base64[base64.index(after: comma)...])
        } else {
            cleaned = base64
        }
        guard let data = Data(base64Encoded: cleaned, options: .ignoreUnknownCharacters) else {
            throw NSError(domain: "DownloadManager", code: 400, userInfo: [NSLocalizedDescriptionKey: "无效的 Blob Base64 数据"])
        }
        let safeName = Self.sanitizeFilename(filename)
        let destURL = try makeUniqueDestinationURL(appId: appId, filename: safeName)
        try data.write(to: destURL, options: .atomic)
        refreshDownloadedFiles()
        onDownloadEvent?("已保存下载文件：\(destURL.lastPathComponent)")
        return destURL
    }

    /// 重命名已下载文件
    @discardableResult
    func renameFile(_ item: DownloadedFileItem, to newName: String) throws -> URL {
        let safeName = Self.sanitizeFilename(newName)
        guard !safeName.isEmpty else {
            throw NSError(domain: "DownloadManager", code: 400, userInfo: [NSLocalizedDescriptionKey: "文件名不能为空"])
        }
        let target = item.fileURL.deletingLastPathComponent().appendingPathComponent(safeName)
        if target != item.fileURL {
            if FileManager.default.fileExists(atPath: target.path) {
                throw NSError(domain: "DownloadManager", code: 409, userInfo: [NSLocalizedDescriptionKey: "同名文件已存在"])
            }
            try FileManager.default.moveItem(at: item.fileURL, to: target)
        }
        refreshDownloadedFiles()
        return target
    }

    /// 删除指定已下载文件
    func deleteFile(_ item: DownloadedFileItem) {
        try? FileManager.default.removeItem(at: item.fileURL)
        refreshDownloadedFiles()
    }

    /// 清空全部已下载文件
    func clearAllFiles() {
        try? FileManager.default.removeItem(at: Self.downloadsRootDirectory)
        refreshDownloadedFiles()
    }

    func removeFinishedTasksFromList() {
        activeTasks.removeAll { $0.status != .downloading }
    }

    // MARK: - 内部工具

    private func makeUniqueDestinationURL(appId: String, filename: String) throws -> URL {
        let safeApp = OfflineBundleManager.sanitizeKey(appId)
        let dir = Self.downloadsRootDirectory.appendingPathComponent(safeApp, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let safeName = Self.sanitizeFilename(filename)
        var candidate = dir.appendingPathComponent(safeName)
        let ext = candidate.pathExtension
        let stem = candidate.deletingPathExtension().lastPathComponent

        var counter = 1
        while FileManager.default.fileExists(atPath: candidate.path) {
            let nextName = ext.isEmpty ? "\(stem) (\(counter))" : "\(stem) (\(counter)).\(ext)"
            candidate = dir.appendingPathComponent(nextName)
            counter += 1
        }
        return candidate
    }

    private static func sanitizeFilename(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let base = (trimmed as NSString).lastPathComponent
        let forbidden = CharacterSet(charactersIn: "/\\:*?\"<>|\0")
        let cleaned = base.components(separatedBy: forbidden).joined(separator: "_")
        if cleaned.isEmpty || cleaned == "." || cleaned == ".." {
            return "download-\(Int(Date().timeIntervalSince1970))"
        }
        return String(cleaned.prefix(120))
    }

    private func updateTaskProgress(taskId: String, received: Int64, total: Int64) {
        guard let idx = activeTasks.firstIndex(where: { $0.id == taskId }) else { return }
        activeTasks[idx].receivedBytes = received
        if total > 0 { activeTasks[idx].totalBytes = total }
    }

    private func markCompleted(taskId: String, destinationURL: URL, size: Int64) {
        if let idx = activeTasks.firstIndex(where: { $0.id == taskId }) {
            activeTasks[idx].filename = destinationURL.lastPathComponent
            activeTasks[idx].destinationPath = destinationURL.path
            activeTasks[idx].status = .completed
            if size > 0 {
                activeTasks[idx].totalBytes = size
                activeTasks[idx].receivedBytes = size
            }
        }
        refreshDownloadedFiles()
        onDownloadEvent?("下载完成：\(destinationURL.lastPathComponent)")
    }

    private func markFailed(taskId: String, error: String) {
        if let idx = activeTasks.firstIndex(where: { $0.id == taskId }) {
            activeTasks[idx].status = .failed
            activeTasks[idx].errorMessage = error
        }
        onDownloadEvent?("下载失败：\(error)")
    }
}

extension DownloadManager: WKDownloadDelegate {
    nonisolated func download(
        _ download: WKDownload,
        decideDestinationUsing response: URLResponse,
        suggestedFilename: String,
        completionHandler: @escaping (URL?) -> Void
    ) {
        Task { @MainActor [weak self] in
            guard let self else {
                completionHandler(nil)
                return
            }
            let key = ObjectIdentifier(download)
            let entry = self.downloadAppMap[key]
            let appId = entry?.appId ?? "shared"
            do {
                let dest = try self.makeUniqueDestinationURL(appId: appId, filename: suggestedFilename)
                if var existing = self.downloadAppMap[key] {
                    existing.destinationURL = dest
                    self.downloadAppMap[key] = existing
                    if let idx = self.activeTasks.firstIndex(where: { $0.id == existing.taskId }) {
                        self.activeTasks[idx].filename = dest.lastPathComponent
                        self.activeTasks[idx].destinationPath = dest.path
                        if response.expectedContentLength > 0 {
                            self.activeTasks[idx].totalBytes = response.expectedContentLength
                        }
                    }
                }
                completionHandler(dest)
            } catch {
                AppLog.offline.logError(error, context: "准备 WKDownload 目标路径失败")
                completionHandler(nil)
            }
        }
    }

    nonisolated func downloadDidFinish(_ download: WKDownload) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            let key = ObjectIdentifier(download)
            self.progressObservations.removeValue(forKey: key)
            guard let entry = self.downloadAppMap.removeValue(forKey: key) else { return }
            if let dest = entry.destinationURL {
                let size = (try? dest.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                self.markCompleted(taskId: entry.taskId, destinationURL: dest, size: Int64(size))
            } else {
                self.refreshDownloadedFiles()
            }
        }
    }

    nonisolated func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            let key = ObjectIdentifier(download)
            self.progressObservations.removeValue(forKey: key)
            guard let entry = self.downloadAppMap.removeValue(forKey: key) else { return }
            self.markFailed(taskId: entry.taskId, error: error.localizedDescription)
        }
    }
}
