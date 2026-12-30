import Foundation

/// 离线快照保存结果
struct WebArchiveSaveResult: Equatable {
    let id: String
    let title: String
    let url: String
    let host: String
    let excerpt: String
    let filename: String
    let fileURL: URL
    let sizeBytes: Int64
    let savedAt: Date
}

/// 离线网页快照（WebArchive）元数据索引条目
struct WebArchiveEntry: Codable, Identifiable, Hashable {
    let id: String
    var title: String
    var url: String
    var host: String
    var excerpt: String
    var filename: String
    var sizeBytes: Int64
    var appId: String?
    var savedAt: Date
    var isRead: Bool

    var formattedSize: String {
        ByteCountFormatter.string(fromByteCount: sizeBytes, countStyle: .file)
    }
}

/// 网页离线快照（`Documents/WebArchives/<id>.webarchive`）持久化与检索引擎
@MainActor
final class WebArchiveStore: ObservableObject {
    static let shared = WebArchiveStore()

    @Published private(set) var entries: [WebArchiveEntry] = []

    static var archivesDirectory: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        return docs.appendingPathComponent("WebArchives", isDirectory: true)
    }

    private var indexFileURL: URL {
        Self.archivesDirectory.appendingPathComponent("index.json")
    }

    private init() {
        reloadIndex()
    }

    func reloadIndex() {
        let fm = FileManager.default
        try? fm.createDirectory(at: Self.archivesDirectory, withIntermediateDirectories: true)

        guard let data = try? Data(contentsOf: indexFileURL),
              let decoded = try? JSONDecoder().decode([WebArchiveEntry].self, from: data) else {
            entries = []
            return
        }

        // 自动过滤掉磁盘已缺失的孤儿记录
        let valid = decoded.filter { entry in
            fm.fileExists(atPath: fileURL(forFilename: entry.filename).path)
        }
        entries = valid.sorted { $0.savedAt > $1.savedAt }
        if valid.count != decoded.count {
            persistIndex()
        }
    }

    private func persistIndex() {
        try? FileManager.default.createDirectory(at: Self.archivesDirectory, withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(entries) else { return }
        try? data.write(to: indexFileURL, options: .atomic)
    }

    func fileURL(forFilename filename: String) -> URL {
        Self.archivesDirectory.appendingPathComponent((filename as NSString).lastPathComponent)
    }

    func fileURL(for id: String) -> URL? {
        guard let entry = entries.first(where: { $0.id == id }) else { return nil }
        let url = fileURL(forFilename: entry.filename)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// 保存 `.webarchive` 原始二进制数据并写入元数据索引
    @discardableResult
    func save(
        archiveData: Data,
        title: String,
        url: String,
        excerpt: String = "",
        appId: String? = nil
    ) throws -> WebArchiveSaveResult {
        try FileManager.default.createDirectory(at: Self.archivesDirectory, withIntermediateDirectories: true)
        let id = UUID().uuidString
        let filename = "\(id).webarchive"
        let dest = fileURL(forFilename: filename)
        try archiveData.write(to: dest, options: .atomic)

        let host = URL(string: url)?.host?.lowercased() ?? ""
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalTitle = cleanTitle.isEmpty ? (host.isEmpty ? "离线网页快照" : host) : cleanTitle
        let now = Date()

        let entry = WebArchiveEntry(
            id: id,
            title: finalTitle,
            url: url,
            host: host,
            excerpt: String(excerpt.prefix(300)),
            filename: filename,
            sizeBytes: Int64(archiveData.count),
            appId: appId,
            savedAt: now,
            isRead: false
        )
        entries.insert(entry, at: 0)
        persistIndex()

        return WebArchiveSaveResult(
            id: id,
            title: finalTitle,
            url: url,
            host: host,
            excerpt: entry.excerpt,
            filename: filename,
            fileURL: dest,
            sizeBytes: entry.sizeBytes,
            savedAt: now
        )
    }

    /// 读取指定快照的原始 `Data`（供 `WKWebView.load(_:mimeType:characterEncodingName:baseURL:)` 加载 `application/x-webarchive`）
    func readArchiveData(id: String) -> Data? {
        guard let url = fileURL(for: id) else { return nil }
        return try? Data(contentsOf: url)
    }

    /// 标题/域名/摘要模糊检索
    func search(_ query: String) -> [WebArchiveEntry] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return entries }
        return entries.filter { item in
            item.title.lowercased().contains(q)
                || item.host.lowercased().contains(q)
                || item.excerpt.lowercased().contains(q)
                || item.url.lowercased().contains(q)
        }
    }

    func markRead(id: String, isRead: Bool = true) {
        guard let idx = entries.firstIndex(where: { $0.id == id }) else { return }
        entries[idx].isRead = isRead
        persistIndex()
    }

    func delete(id: String) {
        if let entry = entries.first(where: { $0.id == id }) {
            try? FileManager.default.removeItem(at: fileURL(forFilename: entry.filename))
        }
        entries.removeAll { $0.id == id }
        persistIndex()
    }

    func clearAll() {
        try? FileManager.default.removeItem(at: Self.archivesDirectory)
        entries = []
    }

    var totalSizeBytes: Int64 {
        entries.reduce(0) { $0 + $1.sizeBytes }
    }
}
