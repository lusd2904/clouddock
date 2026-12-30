import AppIntents
import Foundation
import UIKit

/// 主 App 与 iOS 17 AppIntents / Siri / 快捷指令之间的解耦通信桥
/// （完全运行在主 App 进程内，0 额外 Extension App ID 消耗）
enum CloudDockIntentBridge {
    static let openAppNotification = Notification.Name("com.clouddock.intent.openApp")
    static let cleanMemoryNotification = Notification.Name("com.clouddock.intent.cleanMemory")
    static let savedClipNotification = Notification.Name("com.clouddock.intent.savedClip")

    private static let pendingOpenAppKey = "clouddock.intent.pendingOpenAppQuery"
    private static let pendingCleanKey = "clouddock.intent.pendingCleanMemory"

    /// 待主容器入库并同步到云端的暂存剪贴板队列文件
    static var pendingClipsFileURL: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        return docs.appendingPathComponent("intent_pending_clips.json")
    }

    struct PendingClipPayload: Codable, Identifiable {
        let id: String
        let title: String
        let content: String
        let kind: String
        let sourceApp: String
        let createdAt: Date
    }

    static func enqueueOpenApp(query: String) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        UserDefaults.standard.set(trimmed, forKey: pendingOpenAppKey)
        DispatchQueue.main.async {
            NotificationCenter.default.post(
                name: openAppNotification,
                object: nil,
                userInfo: ["query": trimmed]
            )
        }
    }

    static func consumePendingOpenAppQuery() -> String? {
        let value = UserDefaults.standard.string(forKey: pendingOpenAppKey)
        if value != nil {
            UserDefaults.standard.removeObject(forKey: pendingOpenAppKey)
        }
        return value
    }

    static func enqueueCleanMemory() {
        UserDefaults.standard.set(true, forKey: pendingCleanKey)
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: cleanMemoryNotification, object: nil)
        }
    }

    static func consumePendingCleanMemory() -> Bool {
        let pending = UserDefaults.standard.bool(forKey: pendingCleanKey)
        if pending {
            UserDefaults.standard.removeObject(forKey: pendingCleanKey)
        }
        return pending
    }

    @discardableResult
    static func enqueueClip(content: String, title: String? = nil, sourceApp: String = "快捷指令") -> PendingClipPayload {
        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        let kind: String
        if let u = URL(string: trimmed), let scheme = u.scheme?.lowercased(), scheme == "http" || scheme == "https" {
            kind = CloudClipKind.link.rawValue
        } else {
            kind = CloudClipKind.text.rawValue
        }
        let firstLine = trimmed.split(separator: "\n").first.map(String.init) ?? trimmed
        let finalTitle = (title?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            ? title!.trimmingCharacters(in: .whitespacesAndNewlines)
            : String(firstLine.prefix(60))

        let payload = PendingClipPayload(
            id: "clip_\(UUID().uuidString.prefix(12).lowercased())",
            title: finalTitle,
            content: trimmed,
            kind: kind,
            sourceApp: sourceApp,
            createdAt: Date()
        )

        var list = readPendingClips()
        list.insert(payload, at: 0)
        if let data = try? JSONEncoder().encode(list) {
            try? data.write(to: pendingClipsFileURL, options: .atomic)
        }

        DispatchQueue.main.async {
            NotificationCenter.default.post(
                name: savedClipNotification,
                object: nil,
                userInfo: ["clipId": payload.id, "title": payload.title]
            )
        }
        return payload
    }

    static func readPendingClips() -> [PendingClipPayload] {
        guard let data = try? Data(contentsOf: pendingClipsFileURL),
              let list = try? JSONDecoder().decode([PendingClipPayload].self, from: data) else {
            return []
        }
        return list
    }

    static func consumePendingClips() -> [PendingClipPayload] {
        let items = readPendingClips()
        if !items.isEmpty {
            try? FileManager.default.removeItem(at: pendingClipsFileURL)
        }
        return items
    }
}

// MARK: - 1. 打开指定云应用

struct OpenCloudAppIntent: AppIntent {
    static var title: LocalizedStringResource = "打开云壳子应用"
    static var description = IntentDescription("通过应用名称或应用 ID 直接唤起云壳内的指定云应用。")
    static var openAppWhenRun: Bool = true

    @Parameter(title: "应用名称或 ID", requestValueDialog: IntentDialog("你想打开哪个云应用？"))
    var appQuery: String

    static var parameterSummary: some ParameterSummary {
        Summary("在云壳中打开 \(\.$appQuery)")
    }

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let trimmed = appQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return .result(dialog: "请提供要打开的应用名称或 ID。")
        }
        CloudDockIntentBridge.enqueueOpenApp(query: trimmed)
        return .result(dialog: "正在云壳中打开「\(trimmed)」")
    }
}

// MARK: - 2. 一键清理后台保活内存

struct CleanMemoryIntent: AppIntent {
    static var title: LocalizedStringResource = "一键清理云壳后台"
    static var description = IntentDescription("立即释放云壳内所有后台保活的网页容器实例，回收内存。")
    static var openAppWhenRun: Bool = false

    func perform() async throws -> some IntentResult & ProvidesDialog {
        CloudDockIntentBridge.enqueueCleanMemory()
        return .result(dialog: "已向云壳发送后台内存清理指令。")
    }
}

// MARK: - 3. 快速收藏文本 / 链接到剪贴板

struct QuickSaveClipIntent: AppIntent {
    static var title: LocalizedStringResource = "保存到剪贴板"
    static var description = IntentDescription("将传入的文本/网址或当前系统剪贴板内容保存到云壳的剪贴板历史。")
    static var openAppWhenRun: Bool = false

    @Parameter(title: "内容（留空则读取系统剪贴板）")
    var content: String?

    @Parameter(title: "标题（可选）")
    var title: String?

    static var parameterSummary: some ParameterSummary {
        Summary("将 \(\.$content) 保存到剪贴板")
    }

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let text: String
        if let provided = content?.trimmingCharacters(in: .whitespacesAndNewlines), !provided.isEmpty {
            text = provided
        } else {
            text = await MainActor.run {
                UIPasteboard.general.string?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            }
        }

        guard !text.isEmpty else {
            return .result(dialog: "未检测到可保存的文本或剪贴板内容。")
        }

        let saved = CloudDockIntentBridge.enqueueClip(content: text, title: title, sourceApp: "快捷指令")
        return .result(dialog: "已保存到剪贴板：「\(saved.title)」")
    }
}

// MARK: - 系统快捷指令与 Siri 自动发现注册

struct CloudDockShortcutsProvider: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: OpenCloudAppIntent(),
            phrases: [
                "用\(.applicationName)打开应用",
                "在\(.applicationName)中打开云应用"
            ],
            shortTitle: "打开云应用",
            systemImageName: "app.badge.checkmark"
        )
        AppShortcut(
            intent: CleanMemoryIntent(),
            phrases: [
                "清理\(.applicationName)后台",
                "一键释放\(.applicationName)内存"
            ],
            shortTitle: "一键清理后台",
            systemImageName: "memorychip.fill"
        )
        AppShortcut(
            intent: QuickSaveClipIntent(),
            phrases: [
                "保存到\(.applicationName)剪贴板",
                "把剪贴板存入\(.applicationName)"
            ],
            shortTitle: "保存到剪贴板",
            systemImageName: "doc.on.clipboard.fill"
        )
    }
}
