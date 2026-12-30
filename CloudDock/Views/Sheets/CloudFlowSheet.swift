import SwiftData
import SwiftUI
import UIKit

/// 自动任务管理页（内置 3 个开箱模板 · 支持开关/测试运行/查看执行记录/自定义编排）
struct CloudFlowSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    @Environment(\.cloudDockTheme) private var cloudTheme
    @Query(sort: \CloudFlowRule.updatedAt, order: .reverse) private var flows: [CloudFlowRule]

    @ObservedObject var accountManager: CloudAccountManager
    var embeddedInNavigation: Bool = false
    let onToast: (String) -> Void

    @State private var showCreateSheet: Bool = false
    @State private var editingFlow: CloudFlowRule? = nil
    @State private var inspectingFlow: CloudFlowRule? = nil
    @State private var runningFlowId: String? = nil
    @State private var pendingDeleteFlow: CloudFlowRule? = nil
    @State private var isSyncing: Bool = false

    private struct QuickTemplate: Identifiable {
        let id: String
        let title: String
        let subtitle: String
        let icon: String
        let accentHex: String
        let triggerType: String
        let triggerConfigJSON: String
        let actionsJSON: String
    }

    private static let templates: [QuickTemplate] = [
        QuickTemplate(
            id: "tpl.voice_alert",
            title: "高优消息自动语音播报",
            subtitle: "收到重要提醒时自动朗读内容",
            icon: "speaker.wave.2.fill",
            accentHex: "#0284C7",
            triggerType: "event",
            triggerConfigJSON: "{\"event\":\"message_new\",\"level\":\"critical\"}",
            actionsJSON: "[{\"type\":\"speak\",\"text\":\"收到重要消息提醒，请及时查看\"}]"
        ),
        QuickTemplate(
            id: "tpl.deadline_calendar",
            title: "截止提醒自动加日历",
            subtitle: "收到重要截止通知时自动写入系统日历",
            icon: "calendar.badge.plus",
            accentHex: "#312E81",
            triggerType: "event",
            triggerConfigJSON: "{\"event\":\"message_new\",\"keyword\":\"截止\"}",
            actionsJSON: "[{\"type\":\"calendar\",\"title\":\"重要截止跟进\",\"alarmMinutes\":30}]"
        ),
        QuickTemplate(
            id: "tpl.widget_refresh",
            title: "定时刷新桌面小组件",
            subtitle: "每天定时拉取最新数据更新桌面卡片",
            icon: "arrow.triangle.2.circlepath.circle.fill",
            accentHex: "#059669",
            triggerType: "schedule",
            triggerConfigJSON: "{\"cron\":\"0 9 * * *\",\"label\":\"每天 09:00\"}",
            actionsJSON: "[{\"type\":\"refresh_widget\",\"title\":\"刷新全部小组件\"}]"
        )
    ]

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm"
        return f
    }()

    var body: some View {
        Group {
            if embeddedInNavigation {
                flowList
            } else {
                NavigationStack {
                    flowList
                }
            }
        }
    }

    private var flowList: some View {
        List {
            Group {
                // 1. 开箱模板
                Section("一键添加常用模板") {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 10) {
                            ForEach(Self.templates) { tpl in
                                Button {
                                    Task { await addFromTemplate(tpl) }
                                } label: {
                                    VStack(alignment: .leading, spacing: 6) {
                                        HStack {
                                            Image(systemName: tpl.icon)
                                                .font(.system(size: 16, weight: .bold))
                                                .foregroundStyle(.white)
                                                .frame(width: 30, height: 30)
                                                .background(DesignTokens.gradient(for: tpl.accentHex), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                                            Spacer()
                                            Image(systemName: "plus.circle.fill")
                                                .font(.subheadline)
                                                .foregroundStyle(Color(hex: tpl.accentHex))
                                        }
                                        Text(tpl.title)
                                            .font(.caption.bold())
                                            .foregroundStyle(.primary)
                                            .lineLimit(2)
                                        Text(tpl.subtitle)
                                            .font(.system(size: 10))
                                            .foregroundStyle(.secondary)
                                            .lineLimit(2)
                                    }
                                    .padding(11)
                                    .frame(width: 158, height: 108, alignment: .topLeading)
                                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                                            .stroke(Color(hex: tpl.accentHex).opacity(0.28), lineWidth: 1)
                                    )
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                    .listRowInsets(EdgeInsets(top: 6, leading: 12, bottom: 6, trailing: 12))
                }

                // 2. 我的自动任务列表
                Section("我的自动任务（\(flows.count)）") {
                    if flows.isEmpty {
                        VStack(spacing: 10) {
                            Image(systemName: "sparkles.rectangle.stack")
                                .font(.system(size: 34, weight: .light))
                                .foregroundStyle(.secondary)
                            Text("还没有自动任务")
                                .font(.subheadline.bold())
                            Text("点上方模板一键添加，或点右上角新建自定义任务。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 20)
                    } else {
                        ForEach(flows) { flow in
                            flowRow(flow)
                                .swipeActions(edge: .trailing) {
                                    Button(role: .destructive) {
                                        deleteFlow(flow)
                                    } label: {
                                        Label("删除", systemImage: "trash")
                                    }
                                }
                                .contextMenu {
                                    Button {
                                        Task { await testRunFlow(flow) }
                                    } label: {
                                        Label("测试运行", systemImage: "play.fill")
                                    }
                                    Button {
                                        editingFlow = flow
                                    } label: {
                                        Label("编辑任务", systemImage: "pencil")
                                    }
                                    Button {
                                        inspectingFlow = flow
                                    } label: {
                                        Label("运行记录", systemImage: "clock.arrow.circlepath")
                                    }
                                    Divider()
                                    Button(role: .destructive) {
                                        pendingDeleteFlow = flow
                                    } label: {
                                        Label("删除", systemImage: "trash")
                                    }
                                }
                        }
                    }
                }
            }
            .cloudGlassRow(theme: cloudTheme)
        }
        .cloudGlassForm(theme: cloudTheme)
        .navigationTitle("自动任务")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if !embeddedInNavigation {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
            ToolbarItem(placement: .primaryAction) {
                Button { showCreateSheet = true } label: {
                    Image(systemName: "plus")
                }
            }
        }
        .refreshable {
            await pullFlowsFromCloud()
        }
        .task {
            await pullFlowsFromCloud()
        }
        .sheet(isPresented: $showCreateSheet) {
            FlowRuleEditorSheet(existing: nil, accountManager: accountManager) { msg in
                onToast(msg)
            }
        }
        .sheet(item: $editingFlow) { flow in
            FlowRuleEditorSheet(existing: flow, accountManager: accountManager) { msg in
                onToast(msg)
            }
        }
        .sheet(item: $inspectingFlow) { flow in
            FlowRunsHistorySheet(flow: flow, accountManager: accountManager) {
                editingFlow = flow
            }
        }
        .alert(
            "确认删除自动任务？",
            isPresented: Binding(
                get: { pendingDeleteFlow != nil },
                set: { if !$0 { pendingDeleteFlow = nil } }
            ),
            presenting: pendingDeleteFlow
        ) { target in
            Button("取消", role: .cancel) {}
            Button("删除", role: .destructive) {
                deleteFlow(target)
            }
        } message: { target in
            Text("删除后「\(target.name)」将不再自动触发。")
        }
    }

    private func flowRow(_ flow: CloudFlowRule) -> some View {
        let isRunning = runningFlowId == flow.id
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Button {
                    inspectingFlow = flow
                } label: {
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Text(flow.name)
                                .font(.subheadline.bold())
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            Text(triggerDisplayName(flow.triggerType))
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(cloudTheme.accentColor)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1.5)
                                .background(cloudTheme.accentColor.opacity(0.14), in: Capsule())
                        }
                        Text(flow.desc.isEmpty ? actionSummary(from: flow.actionsJSON) : flow.desc)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Toggle("", isOn: Binding(
                    get: { flow.isEnabled },
                    set: { enabled in
                        flow.isEnabled = enabled
                        flow.updatedAt = Date()
                        try? modelContext.save()
                        syncFlowToCloud(flow)
                    }
                ))
                .labelsHidden()
            }

            HStack(spacing: 10) {
                if let last = flow.lastRunAt {
                    Text("最近运行：\(Self.timeFormatter.string(from: last)) · 共 \(flow.runCount) 次")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                } else {
                    Text("尚未运行 · 共 \(flow.runCount) 次")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }

                Spacer()

                Button {
                    Task { await testRunFlow(flow) }
                } label: {
                    HStack(spacing: 4) {
                        if isRunning {
                            ProgressView().controlSize(.mini)
                        } else {
                            Image(systemName: "play.fill")
                                .font(.system(size: 9))
                        }
                        Text(isRunning ? "运行中" : "测试运行")
                            .font(.caption2.bold())
                    }
                    .foregroundStyle(cloudTheme.accentColor)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(cloudTheme.accentColor.opacity(0.14), in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(runningFlowId != nil)
            }
        }
        .padding(.vertical, 4)
    }

    private func triggerDisplayName(_ type: String) -> String {
        switch type.lowercased() {
        case "event": return "收到消息"
        case "schedule": return "定时触发"
        case "webhook": return "外部调用"
        case "manual": return "手动运行"
        default: return "自动触发"
        }
    }

    private func actionSummary(from json: String) -> String {
        guard let data = json.data(using: .utf8),
              let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]],
              let first = arr.first else {
            return "点击查看详情与运行记录"
        }
        let kind = (first["type"] as? String) ?? ""
        switch kind {
        case "speak": return "执行动作：语音播报"
        case "calendar": return "执行动作：写入系统日历"
        case "refresh_widget": return "执行动作：刷新桌面小组件"
        case "notify": return "执行动作：发送系统提醒"
        case "http_request": return "执行动作：调用指定接口"
        default: return "执行动作：自定义步骤"
        }
    }

    private func addFromTemplate(_ tpl: QuickTemplate) async {
        let rule = CloudFlowRule(
            name: tpl.title,
            desc: tpl.subtitle,
            triggerType: tpl.triggerType,
            triggerConfigJSON: tpl.triggerConfigJSON,
            actionsJSON: tpl.actionsJSON,
            isEnabled: true
        )
        modelContext.insert(rule)
        try? modelContext.save()

        if accountManager.isLoggedIn {
            let req = CloudFlowUpsertRequest(
                id: rule.id,
                name: rule.name,
                desc: rule.desc,
                triggerType: rule.triggerType,
                triggerConfigJSON: rule.triggerConfigJSON,
                actionsJSON: rule.actionsJSON,
                cooldownSeconds: rule.cooldownSeconds,
                isEnabled: rule.isEnabled
            )
            if let synced = try? await accountManager.upsertFlow(req) {
                rule.hookToken = synced.hookToken
                try? modelContext.save()
            }
        }
        onToast("已添加自动任务「\(tpl.title)」")
    }

    private func testRunFlow(_ flow: CloudFlowRule) async {
        let flowId = flow.id
        let flowName = flow.name
        runningFlowId = flowId
        defer { runningFlowId = nil }

        if accountManager.isLoggedIn {
            do {
                let run = try await accountManager.runFlow(id: flowId)
                flow.runCount += 1
                flow.lastRunAt = Date()
                try? modelContext.save()
                if run.status == "failed" {
                    onToast("运行失败：\(run.error ?? "请检查任务配置")")
                } else {
                    let msg = (run.summary?.isEmpty == false) ? run.summary! : "「\(flowName)」测试运行成功"
                    onToast(msg)
                }
            } catch {
                onToast("测试运行失败：\(error.localizedDescription)")
            }
        } else {
            // 未登录时支持本地动作试跑（语音播报/提醒）
            flow.runCount += 1
            flow.lastRunAt = Date()
            try? modelContext.save()
            if flow.actionsJSON.contains("\"speak\"") {
                NativeHardwareBridge.shared.speak(text: "自动任务「\(flowName)」测试运行成功")
            }
            onToast("「\(flowName)」本地试跑完成（登录后可云端持续运行）")
        }
    }

    private func deleteFlow(_ flow: CloudFlowRule) {
        let fid = flow.id
        let fname = flow.name
        modelContext.delete(flow)
        try? modelContext.save()
        onToast("已删除「\(fname)」")
        if accountManager.isLoggedIn {
            Task { try? await accountManager.deleteFlow(id: fid) }
        }
    }

    private func syncFlowToCloud(_ flow: CloudFlowRule) {
        guard accountManager.isLoggedIn else { return }
        let req = CloudFlowUpsertRequest(
            id: flow.id,
            name: flow.name,
            desc: flow.desc,
            triggerType: flow.triggerType,
            triggerConfigJSON: flow.triggerConfigJSON,
            actionsJSON: flow.actionsJSON,
            cooldownSeconds: flow.cooldownSeconds,
            isEnabled: flow.isEnabled
        )
        Task { _ = try? await accountManager.upsertFlow(req) }
    }

    private func pullFlowsFromCloud() async {
        guard accountManager.isLoggedIn, !isSyncing else { return }
        isSyncing = true
        defer { isSyncing = false }

        guard let remote = try? await accountManager.pullFlows() else { return }
        let iso = ISO8601DateFormatter()
        for dto in remote {
            let parsedLast = dto.lastRunAt.flatMap { iso.date(from: $0) }
            if let existing = flows.first(where: { $0.id == dto.id }) {
                existing.name = dto.name
                existing.desc = dto.desc
                existing.triggerType = dto.triggerType
                existing.triggerConfigJSON = dto.triggerConfigJSON
                existing.actionsJSON = dto.actionsJSON
                existing.hookToken = dto.hookToken
                existing.cooldownSeconds = dto.cooldownSeconds
                existing.isEnabled = dto.isEnabled
                existing.runCount = dto.runCount
                if let parsedLast { existing.lastRunAt = parsedLast }
                existing.updatedAt = Date()
            } else {
                let created = CloudFlowRule(
                    id: dto.id,
                    name: dto.name,
                    desc: dto.desc,
                    triggerType: dto.triggerType,
                    triggerConfigJSON: dto.triggerConfigJSON,
                    actionsJSON: dto.actionsJSON,
                    hookToken: dto.hookToken,
                    cooldownSeconds: dto.cooldownSeconds,
                    isEnabled: dto.isEnabled,
                    runCount: dto.runCount,
                    lastRunAt: parsedLast
                )
                modelContext.insert(created)
            }
        }
        try? modelContext.save()
    }
}

// MARK: - 自定义自动任务编辑器（人话向导式）

private struct FlowRuleEditorSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    @Environment(\.cloudDockTheme) private var cloudTheme

    let existing: CloudFlowRule?
    @ObservedObject var accountManager: CloudAccountManager
    let onSaved: (String) -> Void

    enum TriggerOption: String, CaseIterable, Identifiable {
        case event = "event"
        case schedule = "schedule"
        case webhook = "webhook"
        case manual = "manual"

        var id: String { rawValue }
        var title: String {
            switch self {
            case .event: return "收到消息时"
            case .schedule: return "按定时计划"
            case .webhook: return "外部系统调用"
            case .manual: return "仅手动点击"
            }
        }
    }

    enum ActionOption: String, CaseIterable, Identifiable {
        case speak = "speak"
        case calendar = "calendar"
        case refreshWidget = "refresh_widget"
        case notify = "notify"
        case httpRequest = "http_request"

        var id: String { rawValue }
        var title: String {
            switch self {
            case .speak: return "语音播报提醒"
            case .calendar: return "写入系统日历"
            case .refreshWidget: return "刷新桌面小组件"
            case .notify: return "发送通知提醒"
            case .httpRequest: return "调用远程接口"
            }
        }
    }

    @State private var name: String = ""
    @State private var desc: String = ""
    @State private var trigger: TriggerOption = .event
    @State private var triggerKeyword: String = ""
    @State private var schedulePreset: String = "每天 09:00"
    @State private var actionType: ActionOption = .speak
    @State private var actionText: String = ""
    @State private var actionURL: String = ""
    @State private var isEnabled: Bool = true
    @State private var isSaving: Bool = false

    private let schedulePresets = ["每小时一次", "每天 09:00", "每天 18:00", "工作日 08:30"]

    var body: some View {
        NavigationStack {
            Form {
                Group {
                    Section("基本信息") {
                        TextField("任务名称", text: $name)
                        TextField("一句话说明（可选）", text: $desc)
                        Toggle("启用任务", isOn: $isEnabled)
                    }

                    Section("第一步：什么时候触发") {
                        Picker("触发方式", selection: $trigger) {
                            ForEach(TriggerOption.allCases) { opt in
                                Text(opt.title).tag(opt)
                            }
                        }

                        if trigger == .event {
                            TextField("关键词筛选（留空则匹配全部消息）", text: $triggerKeyword)
                        } else if trigger == .schedule {
                            Picker("执行频率", selection: $schedulePreset) {
                                ForEach(schedulePresets, id: \.self) { p in
                                    Text(p).tag(p)
                                }
                            }
                        }
                    }

                    Section("第二步：执行什么动作") {
                        Picker("执行动作", selection: $actionType) {
                            ForEach(ActionOption.allCases) { opt in
                                Text(opt.title).tag(opt)
                            }
                        }

                        switch actionType {
                        case .speak:
                            TextField("朗读内容（如：收到高优告警）", text: $actionText)
                        case .calendar:
                            TextField("日历事项标题（如：项目截止提醒）", text: $actionText)
                        case .notify:
                            TextField("提醒正文内容", text: $actionText)
                        case .httpRequest:
                            TextField("目标接口网址", text: $actionURL)
                                .keyboardType(.URL)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                        case .refreshWidget:
                            Text("触发后自动刷新桌面上的动态小组件数据。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .cloudGlassRow(theme: cloudTheme)
            }
            .cloudGlassForm(theme: cloudTheme)
            .navigationTitle(existing == nil ? "新建自动任务" : "编辑自动任务")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { Task { await saveFlow() } }
                        .bold()
                        .disabled(isSaving || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .onAppear {
                bootstrapFromExisting()
            }
        }
    }

    private func bootstrapFromExisting() {
        guard let existing else { return }
        name = existing.name
        desc = existing.desc
        isEnabled = existing.isEnabled
        trigger = TriggerOption(rawValue: existing.triggerType) ?? .event

        if let data = existing.triggerConfigJSON.data(using: .utf8),
           let cfg = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            triggerKeyword = (cfg["keyword"] as? String) ?? ""
            if let lbl = cfg["label"] as? String, schedulePresets.contains(lbl) {
                schedulePreset = lbl
            }
        }

        if let data = existing.actionsJSON.data(using: .utf8),
           let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]],
           let first = arr.first {
            if let t = first["type"] as? String, let opt = ActionOption(rawValue: t) {
                actionType = opt
            }
            actionText = (first["text"] as? String) ?? (first["title"] as? String) ?? ""
            actionURL = (first["url"] as? String) ?? ""
        }
    }

    private func buildTriggerJSON() -> String {
        var dict: [String: Any] = [:]
        switch trigger {
        case .event:
            dict["event"] = "message_new"
            let kw = triggerKeyword.trimmingCharacters(in: .whitespacesAndNewlines)
            if !kw.isEmpty { dict["keyword"] = kw }
        case .schedule:
            dict["label"] = schedulePreset
            switch schedulePreset {
            case "每小时一次": dict["cron"] = "0 * * * *"
            case "每天 18:00": dict["cron"] = "0 18 * * *"
            case "工作日 08:30": dict["cron"] = "30 8 * * 1-5"
            default: dict["cron"] = "0 9 * * *"
            }
        case .webhook:
            dict["mode"] = "external"
        case .manual:
            dict["mode"] = "manual"
        }
        guard let data = try? JSONSerialization.data(withJSONObject: dict),
              let str = String(data: data, encoding: .utf8) else { return "{}" }
        return str
    }

    private func buildActionsJSON() -> String {
        var item: [String: Any] = ["type": actionType.rawValue]
        let cleanText = actionText.trimmingCharacters(in: .whitespacesAndNewlines)
        switch actionType {
        case .speak:
            item["text"] = cleanText.isEmpty ? "自动任务已触发" : cleanText
        case .calendar:
            item["title"] = cleanText.isEmpty ? name : cleanText
            item["alarmMinutes"] = 15
        case .notify:
            item["title"] = name
            item["text"] = cleanText.isEmpty ? "自动任务执行提醒" : cleanText
        case .httpRequest:
            item["url"] = MetadataFetcher.normalizeURLString(actionURL)
            item["method"] = "POST"
        case .refreshWidget:
            item["title"] = "刷新全部小组件"
        }
        guard let data = try? JSONSerialization.data(withJSONObject: [item]),
              let str = String(data: data, encoding: .utf8) else { return "[]" }
        return str
    }

    private func saveFlow() async {
        isSaving = true
        defer { isSaving = false }

        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanDesc = desc.trimmingCharacters(in: .whitespacesAndNewlines)
        let trigJSON = buildTriggerJSON()
        let actJSON = buildActionsJSON()

        let saved: CloudFlowRule
        if let existing {
            existing.name = cleanName
            existing.desc = cleanDesc
            existing.triggerType = trigger.rawValue
            existing.triggerConfigJSON = trigJSON
            existing.actionsJSON = actJSON
            existing.isEnabled = isEnabled
            existing.updatedAt = Date()
            saved = existing
        } else {
            let created = CloudFlowRule(
                name: cleanName,
                desc: cleanDesc,
                triggerType: trigger.rawValue,
                triggerConfigJSON: trigJSON,
                actionsJSON: actJSON,
                isEnabled: isEnabled
            )
            modelContext.insert(created)
            saved = created
        }
        try? modelContext.save()

        if accountManager.isLoggedIn {
            let req = CloudFlowUpsertRequest(
                id: saved.id,
                name: saved.name,
                desc: saved.desc,
                triggerType: saved.triggerType,
                triggerConfigJSON: saved.triggerConfigJSON,
                actionsJSON: saved.actionsJSON,
                cooldownSeconds: saved.cooldownSeconds,
                isEnabled: saved.isEnabled
            )
            if let remote = try? await accountManager.upsertFlow(req) {
                saved.hookToken = remote.hookToken
                try? modelContext.save()
            }
        }

        onSaved(existing == nil ? "已创建自动任务「\(cleanName)」" : "已保存「\(cleanName)」")
        dismiss()
    }
}

// MARK: - 最近运行记录详情页

private struct FlowRunsHistorySheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.cloudDockTheme) private var cloudTheme

    let flow: CloudFlowRule
    @ObservedObject var accountManager: CloudAccountManager
    let onEdit: () -> Void

    @State private var runs: [CloudFlowRunDTO] = []
    @State private var isLoading: Bool = false

    var body: some View {
        NavigationStack {
            List {
                Group {
                    Section("任务概况") {
                        LabeledContent("名称", value: flow.name)
                        LabeledContent("状态", value: flow.isEnabled ? "已开启" : "已暂停")
                        LabeledContent("累计运行", value: "\(flow.runCount) 次")
                        if !flow.hookToken.isEmpty && flow.triggerType == "webhook" {
                            Button {
                                let base = accountManager.normalizedBaseURL.isEmpty ? "https://dock.example.com" : accountManager.normalizedBaseURL
                                UIPasteboard.general.string = "\(base)/api/v1/flows/hook/\(flow.hookToken)"
                            } label: {
                                Label("复制触发地址", systemImage: "doc.on.doc")
                            }
                        }
                    }

                    Section("最近执行记录（\(runs.count)）") {
                        if isLoading && runs.isEmpty {
                            HStack {
                                Spacer(); ProgressView(); Spacer()
                            }
                        } else if runs.isEmpty {
                            Text(accountManager.isLoggedIn ? "暂无执行记录" : "登录后可查看云端历史执行记录")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        } else {
                            ForEach(runs) { run in
                                VStack(alignment: .leading, spacing: 4) {
                                    HStack {
                                        Circle()
                                            .fill(statusColor(run.status))
                                            .frame(width: 8, height: 8)
                                        Text(statusTitle(run.status))
                                            .font(.caption.bold())
                                            .foregroundStyle(statusColor(run.status))
                                        Spacer()
                                        if let ms = run.durationMs {
                                            Text("\(ms) ms")
                                                .font(.caption2.monospacedDigit())
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                    if let summary = run.summary ?? run.error, !summary.isEmpty {
                                        Text(summary)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(3)
                                    }
                                    if let created = run.createdAt, !created.isEmpty {
                                        Text(created)
                                            .font(.caption2)
                                            .foregroundStyle(.tertiary)
                                    }
                                }
                                .padding(.vertical, 3)
                            }
                        }
                    }
                }
                .cloudGlassRow(theme: cloudTheme)
            }
            .cloudGlassForm(theme: cloudTheme)
            .navigationTitle("运行记录")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } }
                ToolbarItem(placement: .primaryAction) {
                    Button("编辑") {
                        dismiss()
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { onEdit() }
                    }
                }
            }
            .task {
                await loadRuns()
            }
        }
    }

    private func loadRuns() async {
        guard accountManager.isLoggedIn else { return }
        isLoading = true
        defer { isLoading = false }
        runs = (try? await accountManager.pullFlowRuns(flowId: flow.id, limit: 30)) ?? []
    }

    private func statusColor(_ status: String) -> Color {
        switch status.lowercased() {
        case "success": return DesignTokens.runningMint
        case "failed": return DesignTokens.dangerCoral
        default: return DesignTokens.warningAmber
        }
    }

    private func statusTitle(_ status: String) -> String {
        switch status.lowercased() {
        case "success": return "执行成功"
        case "failed": return "执行失败"
        case "skipped": return "已跳过"
        default: return "运行中"
        }
    }
}
