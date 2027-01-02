import AppIntents
import Foundation
import UIKit

/// 接收系统分享网址时的处理模式（配合 iOS 快捷指令挂入系统分享菜单，0 额外 App ID 消耗）
enum SharedURLIntentAction: String, AppEnum, Codable {
    case openInApp = "open"
    case saveToClipboard = "clip"
    case registerNewApp = "register"

    static var typeDisplayRepresentation: TypeDisplayRepresentation {
        TypeDisplayRepresentation(name: "处理方式")
    }

    static var caseDisplayRepresentations: [SharedURLIntentAction: DisplayRepresentation] {
        [
            .openInApp: DisplayRepresentation(title: "在云壳中打开"),
            .saveToClipboard: DisplayRepresentation(title: "存入剪贴板历史"),
            .registerNewApp: DisplayRepresentation(title: "添加为新云应用")
        ]
    }
}

/// 主 App 与 iOS 17 AppIntents / Siri / 快捷指令之间的解耦通信桥
/// （完全运行在主 App 进程内，0 额外 Extension App ID 消耗）
enum CloudDockIntentBridge {
    static let openAppNotification = Notification.Name("com.clouddock.intent.openApp")
    static let cleanMemoryNotification = Notification.Name("com.clouddock.intent.cleanMemory")
    static let savedClipNotification = Notification.Name("com.clouddock.intent.savedClip")
    static let importSharedURLNotification = Notification.Name("com.clouddock.intent.importSharedURL")

    private static let pendingOpenAppKey = "clouddock.intent.pendingOpenAppQuery"
    private static let pendingCleanKey = "clouddock.intent.pendingCleanMemory"
    private static let pendingSharedURLKey = "clouddock.intent.pendingSharedURL"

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

    struct PendingSharedURLPayload: Codable, Equatable {
        let urlString: String
        let title: String?
        let action: SharedURLIntentAction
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

    static func enqueueSharedURL(urlString: String, title: String? = nil, action: SharedURLIntentAction) {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let payload = PendingSharedURLPayload(urlString: trimmed, title: title, action: action)
        if let data = try? JSONEncoder().encode(payload) {
            UserDefaults.standard.set(data, forKey: pendingSharedURLKey)
        }
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: importSharedURLNotification, object: nil)
        }
    }

    static func consumePendingSharedURL() -> PendingSharedURLPayload? {
        guard let data = UserDefaults.standard.data(forKey: pendingSharedURLKey) else {
            return nil
        }
        UserDefaults.standard.removeObject(forKey: pendingSharedURLKey)
        return try? JSONDecoder().decode(PendingSharedURLPayload.self, from: data)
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

    /// 供后台 AppIntents 直连当前已登录的云壳服务端（零前台唤醒）
    static func configuredServerCredentials() -> (baseURL: String, token: String)? {
        let stored = (UserDefaults.standard.string(forKey: "clouddock.server.url") ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let base = stored.isEmpty
            ? ((Bundle.main.object(forInfoDictionaryKey: "CloudDockDefaultServerURL") as? String ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .trimmingCharacters(in: CharacterSet(charactersIn: "/")))
            : stored
        let token = CloudAccountTokenStore.readToken()
        guard !base.isEmpty, !token.isEmpty else { return nil }
        return (base, token)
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

// MARK: - 4. 接收来自系统分享菜单的网址（0 额外 Extension App ID）

struct ImportSharedURLIntent: AppIntent {
    static var title: LocalizedStringResource = "发送网址到云壳"
    static var description = IntentDescription("将其他 App 分享的网址在云壳中打开、添加为新应用，或存入云剪贴板（可固定至 iOS 分享菜单，不占用额外签名 App ID）。")
    static var openAppWhenRun: Bool = true

    @Parameter(title: "网址", requestValueDialog: IntentDialog("请提供要发送到云壳的网址"))
    var url: URL

    @Parameter(title: "处理方式", default: .openInApp)
    var action: SharedURLIntentAction

    @Parameter(title: "标题（可选）")
    var title: String?

    static var parameterSummary: some ParameterSummary {
        Summary("将 \(\.$url) 以 \(\.$action) 方式发送到云壳")
    }

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let abs = url.absoluteString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            return .result(dialog: "仅支持 http 或 https 网址。")
        }
        if action == .saveToClipboard {
            let saved = CloudDockIntentBridge.enqueueClip(content: abs, title: title, sourceApp: "系统分享")
            return .result(dialog: "已将网址存入云壳剪贴板：「\(saved.title)」")
        }
        CloudDockIntentBridge.enqueueSharedURL(urlString: abs, title: title, action: action)
        let desc = action == .registerNewApp ? "准备添加为新应用" : "正在云壳中打开"
        return .result(dialog: "\(desc)：\(url.host ?? abs)")
    }
}

// MARK: - 5. 后台一键触发 CloudFlow 自动化流

struct RunCloudFlowIntent: AppIntent {
    static var title: LocalizedStringResource = "触发云壳自动化流"
    static var description = IntentDescription("按名称或 ID 立即运行云端配置好的 CloudFlow 自动化流，无需打开 App。")
    static var openAppWhenRun: Bool = false

    @Parameter(title: "自动化流名称或 ID", requestValueDialog: IntentDialog("你想触发哪个自动化流？"))
    var flowQuery: String

    @Parameter(title: "附带输入文本（可选）")
    var inputText: String?

    static var parameterSummary: some ParameterSummary {
        Summary("触发自动化流 \(\.$flowQuery)")
    }

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let query = flowQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else {
            return .result(dialog: "请提供要触发的自动化流名称或 ID。")
        }
        guard let creds = CloudDockIntentBridge.configuredServerCredentials(),
              let listURL = URL(string: "\(creds.baseURL)/api/v1/flows") else {
            return .result(dialog: "请先在云壳内登录服务器账号后再运行自动化流。")
        }

        var listReq = URLRequest(url: listURL)
        listReq.timeoutInterval = 12
        listReq.setValue("Bearer \(creds.token)", forHTTPHeaderField: "Authorization")

        struct FlowBrief: Decodable { let id: String; let name: String }
        struct FlowListResp: Decodable { let flows: [FlowBrief] }
        struct FlowRunResp: Decodable { let ok: Bool?; let summary: String?; let error: String? }

        do {
            let (listData, listResp) = try await URLSession.shared.data(for: listReq)
            guard let http = listResp as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                return .result(dialog: "无法获取自动化流列表，请检查网络或重新登录云壳。")
            }
            let decoded = try JSONDecoder().decode(FlowListResp.self, from: listData)
            let needle = query.lowercased()
            guard let matched = decoded.flows.first(where: { $0.id.lowercased() == needle })
                ?? decoded.flows.first(where: { $0.name.lowercased() == needle })
                ?? decoded.flows.first(where: { $0.name.lowercased().contains(needle) }) else {
                return .result(dialog: "未找到名为「\(query)」的自动化流。")
            }

            guard let encodedId = matched.id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
                  let runURL = URL(string: "\(creds.baseURL)/api/v1/flows/\(encodedId)/run") else {
                return .result(dialog: "自动化流 ID 格式无效。")
            }

            var runReq = URLRequest(url: runURL)
            runReq.httpMethod = "POST"
            runReq.timeoutInterval = 20
            runReq.setValue("Bearer \(creds.token)", forHTTPHeaderField: "Authorization")
            runReq.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
            var payload: [String: Any] = ["source": "shortcuts"]
            if let inputText, !inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                payload["input"] = ["text": inputText]
            }
            runReq.httpBody = try JSONSerialization.data(withJSONObject: payload)

            let (runData, runResp) = try await URLSession.shared.data(for: runReq)
            guard let runHttp = runResp as? HTTPURLResponse else {
                return .result(dialog: "服务端响应异常。")
            }
            let runResult = try? JSONDecoder().decode(FlowRunResp.self, from: runData)
            if (200...299).contains(runHttp.statusCode) {
                let summary = runResult?.summary?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if summary.isEmpty {
                    return .result(dialog: "已触发自动化流「\(matched.name)」")
                }
                return .result(dialog: "「\(matched.name)」执行完成：\(summary)")
            } else {
                return .result(dialog: "触发失败：\(runResult?.error ?? "HTTP \(runHttp.statusCode)")")
            }
        } catch {
            AppLog.flow.logError(error, context: "快捷指令触发 CloudFlow 失败 query=\(query)")
            return .result(dialog: "执行出错：\(error.localizedDescription)")
        }
    }
}

// MARK: - 6. 后台一键运行运维快捷动作（Webhook Action）

struct RunWebhookActionIntent: AppIntent {
    static var title: LocalizedStringResource = "运行云壳快捷动作"
    static var description = IntentDescription("按名称或 ID 在后台执行已配置的云壳快捷运维动作（Webhook）。")
    static var openAppWhenRun: Bool = false

    @Parameter(title: "动作名称或 ID", requestValueDialog: IntentDialog("你想运行哪个快捷动作？"))
    var actionQuery: String

    static var parameterSummary: some ParameterSummary {
        Summary("运行快捷动作 \(\.$actionQuery)")
    }

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let query = actionQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else {
            return .result(dialog: "请提供要运行的快捷动作名称或 ID。")
        }
        guard let creds = CloudDockIntentBridge.configuredServerCredentials(),
              let listURL = URL(string: "\(creds.baseURL)/api/v1/actions") else {
            return .result(dialog: "请先在云壳内登录服务器账号后再运行快捷动作。")
        }

        var listReq = URLRequest(url: listURL)
        listReq.timeoutInterval = 12
        listReq.setValue("Bearer \(creds.token)", forHTTPHeaderField: "Authorization")

        struct ActionBrief: Decodable { let id: String; let name: String }
        struct ActionListResp: Decodable { let actions: [ActionBrief] }
        struct ActionRunResp: Decodable { let ok: Bool?; let summary: String?; let statusCode: Int?; let error: String? }

        do {
            let (listData, listResp) = try await URLSession.shared.data(for: listReq)
            guard let http = listResp as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                return .result(dialog: "无法获取快捷动作列表，请检查网络或重新登录云壳。")
            }
            let decoded = try JSONDecoder().decode(ActionListResp.self, from: listData)
            let needle = query.lowercased()
            guard let matched = decoded.actions.first(where: { $0.id.lowercased() == needle })
                ?? decoded.actions.first(where: { $0.name.lowercased() == needle })
                ?? decoded.actions.first(where: { $0.name.lowercased().contains(needle) }) else {
                return .result(dialog: "未找到名为「\(query)」的快捷动作。")
            }

            guard let encodedId = matched.id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
                  let runURL = URL(string: "\(creds.baseURL)/api/v1/actions/\(encodedId)/run") else {
                return .result(dialog: "动作 ID 格式无效。")
            }

            var runReq = URLRequest(url: runURL)
            runReq.httpMethod = "POST"
            runReq.timeoutInterval = 20
            runReq.setValue("Bearer \(creds.token)", forHTTPHeaderField: "Authorization")
            runReq.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
            runReq.httpBody = Data("{}".utf8)

            let (runData, runResp) = try await URLSession.shared.data(for: runReq)
            guard let runHttp = runResp as? HTTPURLResponse else {
                return .result(dialog: "服务端响应异常。")
            }
            let runResult = try? JSONDecoder().decode(ActionRunResp.self, from: runData)
            if (200...299).contains(runHttp.statusCode) {
                let summary = runResult?.summary?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if summary.isEmpty {
                    return .result(dialog: "快捷动作「\(matched.name)」执行成功")
                }
                return .result(dialog: "「\(matched.name)」：\(summary)")
            } else {
                return .result(dialog: "执行失败：\(runResult?.error ?? "HTTP \(runHttp.statusCode)")")
            }
        } catch {
            AppLog.network.logError(error, context: "快捷指令运行 Webhook Action 失败 query=\(query)")
            return .result(dialog: "执行出错：\(error.localizedDescription)")
        }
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
        AppShortcut(
            intent: RunCloudFlowIntent(),
            phrases: [
                "运行\(.applicationName)自动化流",
                "用\(.applicationName)触发自动任务"
            ],
            shortTitle: "触发自动化流",
            systemImageName: "sparkles.rectangle.stack.fill"
        )
        AppShortcut(
            intent: RunWebhookActionIntent(),
            phrases: [
                "运行\(.applicationName)快捷动作",
                "用\(.applicationName)执行运维动作"
            ],
            shortTitle: "运行快捷动作",
            systemImageName: "bolt.horizontal.circle.fill"
        )
    }
}
