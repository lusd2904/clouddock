import Foundation
import SwiftData
import WebKit

// MARK: - 1. 按站点 Userscript / 自定义 CSS 模型

enum ScriptInjectionTiming: String, Codable, CaseIterable, Identifiable {
    case documentStart = "documentStart"
    case documentEnd = "documentEnd"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .documentStart: return "文档开始时 (documentStart)"
        case .documentEnd: return "文档加载后 (documentEnd)"
        }
    }

    var wkInjectionTime: WKUserScriptInjectionTime {
        switch self {
        case .documentStart: return .atDocumentStart
        case .documentEnd: return .atDocumentEnd
        }
    }
}

@Model
final class CloudUserScript {
    @Attribute(.unique) var id: String
    var name: String
    /// 匹配规则：支持 `*`、精确域名 `app.example.com`、通配域名 `*.example.com`、或完整前缀
    var matchPattern: String
    var jsCode: String = ""
    var cssCode: String = ""
    var injectionTimeRaw: String = ScriptInjectionTiming.documentEnd.rawValue
    var isEnabled: Bool = true
    var updatedAt: Date = Date()

    init(
        id: String = UUID().uuidString,
        name: String,
        matchPattern: String,
        jsCode: String = "",
        cssCode: String = "",
        injectionTime: ScriptInjectionTiming = .documentEnd,
        isEnabled: Bool = true,
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.matchPattern = matchPattern
        self.jsCode = jsCode
        self.cssCode = cssCode
        self.injectionTimeRaw = injectionTime.rawValue
        self.isEnabled = isEnabled
        self.updatedAt = updatedAt
    }

    var injectionTime: ScriptInjectionTiming {
        get { ScriptInjectionTiming(rawValue: injectionTimeRaw) ?? .documentEnd }
        set { injectionTimeRaw = newValue.rawValue }
    }

    func matches(url: URL?) -> Bool {
        guard isEnabled, let url else { return false }
        let pattern = matchPattern.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !pattern.isEmpty else { return false }
        if pattern == "*" || pattern == "*://*/*" { return true }

        let targetHost = url.host?.lowercased() ?? ""
        let targetAbs = url.absoluteString.lowercased()

        // 支持逗号/换行分隔多条规则
        let rules = pattern
            .components(separatedBy: CharacterSet(charactersIn: ",\n;"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        for rule in rules {
            if rule == "*" { return true }
            if rule.hasPrefix("*.") {
                let suffix = String(rule.dropFirst(2))
                if targetHost == suffix || targetHost.hasSuffix(".\(suffix)") {
                    return true
                }
            } else if rule.contains("://") {
                let prefix = rule.hasSuffix("*") ? String(rule.dropLast()) : rule
                if targetAbs.hasPrefix(prefix) { return true }
            } else if targetHost == rule {
                return true
            }
        }
        return false
    }
}

/// 纯值类型快照，方便在非 SwiftData 上下文或 WebView 创建阶段零阻塞注入
struct CloudUserScriptSnapshot: Codable, Identifiable, Hashable {
    var id: String
    var name: String
    var matchPattern: String
    var jsCode: String
    var cssCode: String
    var injectionTimeRaw: String
    var isEnabled: Bool

    init(from model: CloudUserScript) {
        self.id = model.id
        self.name = model.name
        self.matchPattern = model.matchPattern
        self.jsCode = model.jsCode
        self.cssCode = model.cssCode
        self.injectionTimeRaw = model.injectionTimeRaw
        self.isEnabled = model.isEnabled
    }

    init(
        id: String = UUID().uuidString,
        name: String,
        matchPattern: String,
        jsCode: String = "",
        cssCode: String = "",
        injectionTimeRaw: String = ScriptInjectionTiming.documentEnd.rawValue,
        isEnabled: Bool = true
    ) {
        self.id = id
        self.name = name
        self.matchPattern = matchPattern
        self.jsCode = jsCode
        self.cssCode = cssCode
        self.injectionTimeRaw = injectionTimeRaw
        self.isEnabled = isEnabled
    }

    var injectionTime: ScriptInjectionTiming {
        ScriptInjectionTiming(rawValue: injectionTimeRaw) ?? .documentEnd
    }

    func matches(url: URL?) -> Bool {
        guard isEnabled, let url else { return false }
        let pattern = matchPattern.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !pattern.isEmpty else { return false }
        if pattern == "*" || pattern == "*://*/*" { return true }

        let targetHost = url.host?.lowercased() ?? ""
        let targetAbs = url.absoluteString.lowercased()
        let rules = pattern
            .components(separatedBy: CharacterSet(charactersIn: ",\n;"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        for rule in rules {
            if rule == "*" { return true }
            if rule.hasPrefix("*.") {
                let suffix = String(rule.dropFirst(2))
                if targetHost == suffix || targetHost.hasSuffix(".\(suffix)") { return true }
            } else if rule.contains("://") {
                let prefix = rule.hasSuffix("*") ? String(rule.dropLast()) : rule
                if targetAbs.hasPrefix(prefix) { return true }
            } else if targetHost == rule {
                return true
            }
        }
        return false
    }
}

// MARK: - 2. 运维快捷磁贴（Webhook Action）

@Model
final class CloudWebhookAction {
    @Attribute(.unique) var id: String
    var name: String
    var subtitle: String = ""
    var iconSymbol: String = "bolt.circle.fill"
    var accentHex: String = "#0284C7"
    var url: String
    var method: String = "POST"
    var headersJSON: String = "{}"
    var bodyTemplate: String = ""
    var requireConfirm: Bool = true
    var sortOrder: Int = 0
    var lastRunAt: Date? = nil
    var lastResultSummary: String = ""
    var updatedAt: Date = Date()

    init(
        id: String = UUID().uuidString,
        name: String,
        subtitle: String = "",
        iconSymbol: String = "bolt.circle.fill",
        accentHex: String = "#0284C7",
        url: String,
        method: String = "POST",
        headersJSON: String = "{}",
        bodyTemplate: String = "",
        requireConfirm: Bool = true,
        sortOrder: Int = 0,
        lastRunAt: Date? = nil,
        lastResultSummary: String = "",
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.subtitle = subtitle
        self.iconSymbol = iconSymbol
        self.accentHex = accentHex
        self.url = url
        self.method = method.uppercased()
        self.headersJSON = headersJSON
        self.bodyTemplate = bodyTemplate
        self.requireConfirm = requireConfirm
        self.sortOrder = sortOrder
        self.lastRunAt = lastRunAt
        self.lastResultSummary = lastResultSummary
        self.updatedAt = updatedAt
    }

    var headersDict: [String: String] {
        guard let data = headersJSON.data(using: .utf8),
              let dict = try? JSONDecoder().decode([String: String].self, from: data) else {
            return [:]
        }
        return dict
    }
}

// MARK: - 3. 云翼剪贴板 / 闪念条目

enum CloudClipKind: String, Codable, CaseIterable, Identifiable {
    case text = "text"
    case link = "link"
    case code = "code"
    case note = "note"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .text: return "文本"
        case .link: return "链接"
        case .code: return "代码"
        case .note: return "闪念"
        }
    }

    var iconName: String {
        switch self {
        case .text: return "doc.on.clipboard"
        case .link: return "link"
        case .code: return "chevron.left.forwardslash.chevron.right"
        case .note: return "lightbulb.fill"
        }
    }
}

@Model
final class CloudClipItem {
    @Attribute(.unique) var id: String
    var title: String = ""
    var content: String
    var kindRaw: String = CloudClipKind.text.rawValue
    var sourceApp: String = ""
    var tagsRaw: String = ""
    var isPinned: Bool = false
    var createdAt: Date = Date()
    var updatedAt: Date = Date()

    init(
        id: String = UUID().uuidString,
        title: String = "",
        content: String,
        kind: CloudClipKind = .text,
        sourceApp: String = "",
        tags: [String] = [],
        isPinned: Bool = false,
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.title = title
        self.content = content
        self.kindRaw = kind.rawValue
        self.sourceApp = sourceApp
        self.tagsRaw = tags.joined(separator: ",")
        self.isPinned = isPinned
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    var kind: CloudClipKind {
        get { CloudClipKind(rawValue: kindRaw) ?? .text }
        set { kindRaw = newValue.rawValue }
    }

    var tags: [String] {
        get {
            tagsRaw
                .split(separator: ",")
                .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        }
        set {
            tagsRaw = newValue.joined(separator: ",")
        }
    }
}

// MARK: - 4. 网页离线快照（WebArchive）稍后阅读书架条目

@Model
final class CloudReadLaterItem {
    @Attribute(.unique) var id: String
    var title: String
    var url: String
    var host: String
    var excerpt: String = ""
    var archiveFilename: String
    var fileSizeBytes: Int64 = 0
    var appId: String? = nil
    var savedAt: Date = Date()
    var isRead: Bool = false

    init(
        id: String = UUID().uuidString,
        title: String,
        url: String,
        host: String = "",
        excerpt: String = "",
        archiveFilename: String,
        fileSizeBytes: Int64 = 0,
        appId: String? = nil,
        savedAt: Date = Date(),
        isRead: Bool = false
    ) {
        self.id = id
        self.title = title
        self.url = url
        self.host = host.isEmpty ? (URL(string: url)?.host ?? "") : host
        self.excerpt = excerpt
        self.archiveFilename = archiveFilename
        self.fileSizeBytes = fileSizeBytes
        self.appId = appId
        self.savedAt = savedAt
        self.isRead = isRead
    }
}

// MARK: - 5. 按域名保存的点选隐藏元素 CSS 规则

@Model
final class SiteElementBlockRule {
    @Attribute(.unique) var id: String
    var host: String
    var selector: String
    var note: String = ""
    var isEnabled: Bool = true
    var createdAt: Date = Date()

    init(
        id: String = UUID().uuidString,
        host: String,
        selector: String,
        note: String = "",
        isEnabled: Bool = true,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.host = host.lowercased()
        self.selector = selector
        self.note = note
        self.isEnabled = isEnabled
        self.createdAt = createdAt
    }
}

/// 轻量 JSON 持久化缓存：支持 WebViewPoolManager 在不依赖 ModelContext 时即时读写点选屏蔽规则
struct SiteElementBlockRuleRecord: Codable, Identifiable, Hashable {
    var id: String
    var host: String
    var selector: String
    var note: String
    var isEnabled: Bool
    var createdAt: Date

    init(
        id: String = UUID().uuidString,
        host: String,
        selector: String,
        note: String = "",
        isEnabled: Bool = true,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.host = host.lowercased()
        self.selector = selector
        self.note = note
        self.isEnabled = isEnabled
        self.createdAt = createdAt
    }
}

@MainActor
final class SiteElementBlockRuleStore: ObservableObject {
    static let shared = SiteElementBlockRuleStore()

    @Published private(set) var rules: [SiteElementBlockRuleRecord] = []

    private var fileURL: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        return docs.appendingPathComponent("site_element_block_rules.json")
    }

    private init() {
        load()
    }

    func load() {
        guard let data = try? Data(contentsOf: fileURL),
              let decoded = try? JSONDecoder().decode([SiteElementBlockRuleRecord].self, from: data) else {
            rules = []
            return
        }
        rules = decoded
    }

    private func persist() {
        guard let data = try? JSONEncoder().encode(rules) else { return }
        try? data.write(to: fileURL, options: .atomic)
    }

    func selectors(forHost host: String) -> [String] {
        let target = host.lowercased()
        return rules
            .filter { $0.isEnabled && ($0.host == target || $0.host == "*") }
            .map(\.selector)
    }

    @discardableResult
    func addRule(host: String, selector: String, note: String = "") -> SiteElementBlockRuleRecord {
        let normalizedHost = host.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanedSelector = selector.trimmingCharacters(in: .whitespacesAndNewlines)
        if let existing = rules.first(where: { $0.host == normalizedHost && $0.selector == cleanedSelector }) {
            return existing
        }
        let rec = SiteElementBlockRuleRecord(host: normalizedHost, selector: cleanedSelector, note: note)
        rules.insert(rec, at: 0)
        persist()
        return rec
    }

    func removeRule(id: String) {
        rules.removeAll { $0.id == id }
        persist()
    }

    func clearRules(forHost host: String) {
        let target = host.lowercased()
        rules.removeAll { $0.host == target }
        persist()
    }
}
