import SwiftData
import SwiftUI
import UIKit

/// 桌面小组件编辑器（6 种人话模板 · 可视化表单免手敲 JSON · 实时预览 · 开发者配置折叠收纳）
struct WidgetEditorSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    @Environment(\.cloudDockTheme) private var cloudTheme

    var existingWidget: CloudWidget? = nil
    let apps: [CloudApp]
    @ObservedObject var accountManager: CloudAccountManager
    let onSaved: (CloudWidget) -> Void

    enum SourceMode: String, CaseIterable, Identifiable {
        case push = "push"
        case pull = "pull"

        var id: String { rawValue }
        var label: String {
            switch self {
            case .push: return "手动编辑 / 接口推送"
            case .pull: return "定时从网址拉取"
            }
        }
    }

    // 供清单/状态/按钮可视化条目编辑使用的轻量化可变结构
    private struct EditableListRow: Identifiable, Equatable {
        var id = UUID()
        var title: String
        var subtitle: String
        var badge: String
        var jumpUrl: String
    }

    private struct EditableStatusRow: Identifiable, Equatable {
        var id = UUID()
        var name: String
        var status: String // "ok" | "warn" | "error"
        var detail: String
        var latencyText: String
    }

    private struct EditableActionRow: Identifiable, Equatable {
        var id = UUID()
        var label: String
        var url: String
        var isPrimary: Bool
    }

    @State private var widgetId: String = ""
    @State private var title: String = ""
    @State private var subtitle: String = ""
    @State private var template: WidgetTemplate = .metric
    @State private var size: WidgetSize = .medium
    @State private var accentHex: String = "#0284C7"
    @State private var iconSymbol: String = "chart.line.uptrend.xyaxis"
    @State private var jumpURL: String = ""
    @State private var sourceAppId: String = ""
    @State private var sourceMode: SourceMode = .push
    @State private var dataUrl: String = ""
    @State private var refreshSeconds: Int = 300
    @State private var payloadJSON: String = ""
    @State private var isVisible: Bool = true

    // 可视化表单字段（6 大模板）
    @State private var metricValue: String = "+3.42%"
    @State private var metricUnit: String = "今日"
    @State private var metricDelta: String = "+4,280"
    @State private var metricTrend: String = "up"
    @State private var metricFooter: String = ""

    @State private var listRows: [EditableListRow] = []
    @State private var listFooter: String = ""

    @State private var statusRows: [EditableStatusRow] = []
    @State private var statusSummary: String = ""

    @State private var markdownText: String = ""
    @State private var markdownFooter: String = ""

    @State private var progressLabel: String = "本周进度"
    @State private var progressCurrent: Double = 7
    @State private var progressTotal: Double = 10
    @State private var progressUnit: String = "项"
    @State private var progressDetail: String = ""

    @State private var actionRows: [EditableActionRow] = []

    @State private var showDeveloperSection: Bool = false
    @State private var isSaving: Bool = false
    @State private var isTestingPull: Bool = false
    @State private var pullTestNotice: String? = nil
    @State private var pullTestError: Bool = false
    @State private var copyToast: String? = nil
    @State private var showIconPicker: Bool = false

    private var nonSystemApps: [CloudApp] {
        apps.filter { !$0.isSystemApp }.sorted { $0.sortOrder < $1.sortOrder }
    }

    private var isJSONValid: Bool {
        guard let data = payloadJSON.data(using: .utf8), !payloadJSON.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return false
        }
        return (try? JSONSerialization.jsonObject(with: data)) != nil
    }

    private var previewWidget: CloudWidget {
        CloudWidget(
            id: widgetId.isEmpty ? "preview" : widgetId,
            title: title.isEmpty ? Self.humanTemplateName(template) : title,
            subtitle: subtitle,
            template: template,
            size: size,
            payloadJSON: payloadJSON,
            accentHex: accentHex,
            iconSymbol: iconSymbol,
            jumpURL: jumpURL,
            isVisible: isVisible,
            sourceAppId: sourceAppId.isEmpty ? nil : sourceAppId
        )
    }

    fileprivate static func humanTemplateName(_ tpl: WidgetTemplate) -> String {
        switch tpl {
        case .metric: return "数字指标"
        case .list: return "清单列表"
        case .status: return "运行状态"
        case .markdown: return "文字简报"
        case .progress: return "进度条"
        case .actions: return "快捷按钮"
        }
    }

    private static func humanTemplateSubtitle(_ tpl: WidgetTemplate) -> String {
        switch tpl {
        case .metric: return "展示关键数字与涨跌变化"
        case .list: return "展示多条待办或资讯清单"
        case .status: return "展示服务或设备运行状态"
        case .markdown: return "展示一段简短备忘或说明"
        case .progress: return "展示当前目标的完成进度"
        case .actions: return "放几个常点的一键跳转按钮"
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                Group {
                    // 1. 实时预览
                    Section("预览效果") {
                        WidgetLivePreviewCard(widget: previewWidget, theme: cloudTheme)
                            .listRowInsets(EdgeInsets(top: 8, leading: 10, bottom: 8, trailing: 10))
                            .listRowBackground(Color.clear)
                    }

                    // 2. 选择模板
                    Section("卡片样式") {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 10) {
                                ForEach(WidgetTemplate.allCases) { tpl in
                                    let active = template == tpl
                                    Button {
                                        withAnimation(.snappy(duration: 0.2)) {
                                            template = tpl
                                            iconSymbol = tpl.iconName
                                            hydrateTemplateDefaultsIfNeeded(for: tpl)
                                        }
                                    } label: {
                                        VStack(alignment: .leading, spacing: 5) {
                                            HStack {
                                                Image(systemName: tpl.iconName)
                                                    .font(.system(size: 15, weight: .bold))
                                                    .foregroundStyle(active ? .white : Color(hex: accentHex))
                                                Spacer()
                                                if active {
                                                    Image(systemName: "checkmark.circle.fill")
                                                        .font(.caption)
                                                        .foregroundStyle(.white)
                                                }
                                            }
                                            Text(Self.humanTemplateName(tpl))
                                                .font(.caption.bold())
                                                .foregroundStyle(active ? .white : .primary)
                                            Text(Self.humanTemplateSubtitle(tpl))
                                                .font(.system(size: 10))
                                                .foregroundStyle(active ? .white.opacity(0.85) : .secondary)
                                                .lineLimit(2)
                                        }
                                        .padding(10)
                                        .frame(width: 126, height: 82, alignment: .topLeading)
                                        .background {
                                            if active {
                                                RoundedRectangle(cornerRadius: 14, style: .continuous)
                                                    .fill(DesignTokens.gradient(for: accentHex))
                                            } else {
                                                RoundedRectangle(cornerRadius: 14, style: .continuous)
                                                    .fill(.ultraThinMaterial)
                                            }
                                        }
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                                .stroke(active ? Color.white.opacity(0.45) : Color.primary.opacity(0.08), lineWidth: 1)
                                        )
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                            .padding(.vertical, 4)
                        }
                    }

                    // 3. 基础信息
                    Section("基本信息") {
                        TextField("标题", text: $title)
                        TextField("副标题（可选）", text: $subtitle)

                        Picker("尺寸", selection: $size) {
                            ForEach(WidgetSize.allCases) { s in
                                Text(s.displayName).tag(s)
                            }
                        }
                        .pickerStyle(.segmented)

                        Button {
                            showIconPicker = true
                        } label: {
                            HStack {
                                Label("图标与颜色", systemImage: iconSymbol.hasPrefix("text:") ? "sparkles" : iconSymbol)
                                    .foregroundStyle(.primary)
                                Spacer()
                                Circle()
                                    .fill(DesignTokens.gradient(for: accentHex))
                                    .frame(width: 20, height: 20)
                                Image(systemName: "chevron.right")
                                    .font(.caption)
                                    .foregroundStyle(.tertiary)
                            }
                        }

                        ScrollView(.horizontal, showsIndicators: false) {
                            LazyHStack(spacing: 10) {
                                ForEach(DesignTokens.iconPresets, id: \.startHex) { preset in
                                    Button {
                                        accentHex = preset.startHex
                                    } label: {
                                        Circle()
                                            .fill(DesignTokens.gradient(for: preset.startHex))
                                            .frame(width: 26, height: 26)
                                            .overlay {
                                                if accentHex.lowercased() == preset.startHex.lowercased() {
                                                    Image(systemName: "checkmark")
                                                        .font(.system(size: 10, weight: .bold))
                                                        .foregroundStyle(.white)
                                                }
                                            }
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                            .padding(.vertical, 3)
                        }

                        Picker("关联应用", selection: $sourceAppId) {
                            Text("无").tag("")
                            ForEach(nonSystemApps) { app in
                                Text(app.name).tag(app.id)
                            }
                        }

                        TextField("点击后打开的网址（可选）", text: $jumpURL)
                            .keyboardType(.URL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()

                        Toggle("显示在桌面", isOn: $isVisible)
                    }

                    // 4. 人话内容表单编辑（免手敲 JSON）
                    Section("内容编辑（\(Self.humanTemplateName(template))）") {
                        visualContentEditor
                    }

                    // 5. 开发者配置与 AI 接口（默认折叠）
                    Section {
                        DisclosureGroup("开发者配置与 AI 接口", isExpanded: $showDeveloperSection) {
                            Picker("数据来源", selection: $sourceMode) {
                                ForEach(SourceMode.allCases) { m in
                                    Text(m.label).tag(m)
                                }
                            }

                            if sourceMode == .pull {
                                TextField("定时拉取网址", text: $dataUrl)
                                    .keyboardType(.URL)
                                    .textInputAutocapitalization(.never)
                                    .autocorrectionDisabled()

                                Stepper("每 \(refreshSeconds) 秒刷新", value: $refreshSeconds, in: 30...3600, step: 30)

                                Button {
                                    Task { await testPullEndpoint() }
                                } label: {
                                    HStack {
                                        if isTestingPull { ProgressView().controlSize(.small) }
                                        Label(isTestingPull ? "正在获取..." : "测试获取数据", systemImage: "arrow.down.circle")
                                    }
                                }
                                .disabled(dataUrl.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isTestingPull)

                                if let pullTestNotice {
                                    Text(pullTestNotice)
                                        .font(.caption)
                                        .foregroundStyle(pullTestError ? DesignTokens.dangerCoral : DesignTokens.runningMint)
                                }
                            }

                            HStack {
                                Text("组件编号")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Text(widgetId)
                                    .font(.caption.monospaced())
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Button {
                                    UIPasteboard.general.string = widgetId
                                    showCopyFeedback("已复制组件编号")
                                } label: {
                                    Image(systemName: "doc.on.doc").font(.caption)
                                }
                                .buttonStyle(.borderless)
                            }

                            Button {
                                UIPasteboard.general.string = buildAppAndWidgetPushJSON()
                                showCopyFeedback("已复制对接示例给 AI")
                            } label: {
                                Label("复制对接示例给 AI", systemImage: "curlybraces")
                            }

                            Button {
                                UIPasteboard.general.string = buildWidgetRefreshCurlCommand()
                                showCopyFeedback("已复制刷新接口命令")
                            } label: {
                                Label("复制独立刷新命令", systemImage: "terminal.fill")
                            }

                            if let copyToast {
                                Text(copyToast)
                                    .font(.caption.bold())
                                    .foregroundStyle(DesignTokens.runningMint)
                            }

                            VStack(alignment: .leading, spacing: 6) {
                                HStack {
                                    HStack(spacing: 5) {
                                        Circle()
                                            .fill(isJSONValid ? DesignTokens.runningMint : DesignTokens.dangerCoral)
                                            .frame(width: 7, height: 7)
                                        Text(isJSONValid ? "JSON 源码正常" : "JSON 语法有误")
                                            .font(.caption2.bold())
                                            .foregroundStyle(isJSONValid ? DesignTokens.runningMint : DesignTokens.dangerCoral)
                                    }
                                    Spacer()
                                    Button("填充示例") {
                                        fillSampleForCurrentTemplate()
                                    }
                                    .font(.caption2.bold())
                                    .buttonStyle(.borderless)

                                    Button("格式化") {
                                        formatPayloadJSON()
                                    }
                                    .font(.caption2.bold())
                                    .buttonStyle(.borderless)
                                    .disabled(!isJSONValid)
                                }

                                TextEditor(text: $payloadJSON)
                                    .font(.system(size: 11.5, design: .monospaced))
                                    .scrollContentBackground(.hidden)
                                    .frame(minHeight: 130)
                                    .autocorrectionDisabled()
                                    .textInputAutocapitalization(.never)
                                    .onChange(of: payloadJSON) { _, newJSON in
                                        syncFieldsFromJSONIfValid(newJSON)
                                    }
                            }
                            .padding(.top, 4)
                        }
                    }
                }
                .cloudGlassRow(theme: cloudTheme)
            }
            .cloudGlassForm(theme: cloudTheme)
            .navigationTitle(existingWidget == nil ? "新建小组件" : "编辑小组件")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        Task { await saveWidget() }
                    } label: {
                        if isSaving {
                            ProgressView().controlSize(.small)
                        } else {
                            Text("保存").bold()
                        }
                    }
                    .disabled(isSaving || title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !isJSONValid)
                }
            }
            .sheet(isPresented: $showIconPicker) {
                IconPickerSheet(
                    symbolName: $iconSymbol,
                    accentHex: $accentHex,
                    iconURL: .constant("")
                )
            }
            .onAppear {
                bootstrapInitialState()
            }
        }
    }

    // MARK: - 6 种模板可视化表单编辑区

    @ViewBuilder
    private var visualContentEditor: some View {
        switch template {
        case .metric:
            TextField("显示数值（如 +3.42% / 128）", text: $metricValue)
                .onChange(of: metricValue) { _, _ in rebuildJSONFromVisualFields() }
            TextField("单位或说明（如 今日收益）", text: $metricUnit)
                .onChange(of: metricUnit) { _, _ in rebuildJSONFromVisualFields() }
            TextField("变化幅度（可选，如 +420）", text: $metricDelta)
                .onChange(of: metricDelta) { _, _ in rebuildJSONFromVisualFields() }
            Picker("趋势颜色", selection: $metricTrend) {
                Text("上涨").tag("up")
                Text("下跌").tag("down")
                Text("持平").tag("flat")
            }
            .pickerStyle(.segmented)
            .onChange(of: metricTrend) { _, _ in rebuildJSONFromVisualFields() }
            TextField("底部备注（可选）", text: $metricFooter)
                .onChange(of: metricFooter) { _, _ in rebuildJSONFromVisualFields() }

        case .list:
            ForEach($listRows) { $row in
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        TextField("条目标题", text: $row.title)
                            .font(.subheadline.bold())
                            .onChange(of: row.title) { _, _ in rebuildJSONFromVisualFields() }
                        Button(role: .destructive) {
                            listRows.removeAll { $0.id == row.id }
                            rebuildJSONFromVisualFields()
                        } label: {
                            Image(systemName: "minus.circle.fill")
                                .foregroundStyle(DesignTokens.dangerCoral)
                        }
                        .buttonStyle(.borderless)
                    }
                    HStack(spacing: 8) {
                        TextField("说明", text: $row.subtitle)
                            .font(.caption)
                            .onChange(of: row.subtitle) { _, _ in rebuildJSONFromVisualFields() }
                        TextField("标签", text: $row.badge)
                            .font(.caption)
                            .frame(width: 72)
                            .onChange(of: row.badge) { _, _ in rebuildJSONFromVisualFields() }
                    }
                    TextField("点击链接（可选）", text: $row.jumpUrl)
                        .font(.caption2)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .onChange(of: row.jumpUrl) { _, _ in rebuildJSONFromVisualFields() }
                }
                .padding(.vertical, 3)
            }
            Button {
                listRows.append(EditableListRow(title: "新条目", subtitle: "", badge: "", jumpUrl: ""))
                rebuildJSONFromVisualFields()
            } label: {
                Label("添加一条清单", systemImage: "plus.circle.fill")
                    .foregroundStyle(cloudTheme.accentColor)
            }
            TextField("底部备注（可选）", text: $listFooter)
                .onChange(of: listFooter) { _, _ in rebuildJSONFromVisualFields() }

        case .status:
            ForEach($statusRows) { $row in
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        TextField("项目名称", text: $row.name)
                            .font(.subheadline.bold())
                            .onChange(of: row.name) { _, _ in rebuildJSONFromVisualFields() }
                        Picker("", selection: $row.status) {
                            Text("正常").tag("ok")
                            Text("警告").tag("warn")
                            Text("异常").tag("error")
                        }
                        .labelsHidden()
                        .pickerStyle(.menu)
                        .onChange(of: row.status) { _, _ in rebuildJSONFromVisualFields() }
                        Button(role: .destructive) {
                            statusRows.removeAll { $0.id == row.id }
                            rebuildJSONFromVisualFields()
                        } label: {
                            Image(systemName: "minus.circle.fill")
                                .foregroundStyle(DesignTokens.dangerCoral)
                        }
                        .buttonStyle(.borderless)
                    }
                    HStack(spacing: 8) {
                        TextField("状态说明（如 在线）", text: $row.detail)
                            .font(.caption)
                            .onChange(of: row.detail) { _, _ in rebuildJSONFromVisualFields() }
                        TextField("延迟(ms)", text: $row.latencyText)
                            .font(.caption)
                            .keyboardType(.numberPad)
                            .frame(width: 78)
                            .onChange(of: row.latencyText) { _, _ in rebuildJSONFromVisualFields() }
                    }
                }
                .padding(.vertical, 3)
            }
            Button {
                statusRows.append(EditableStatusRow(name: "新服务", status: "ok", detail: "运行正常", latencyText: "35"))
                rebuildJSONFromVisualFields()
            } label: {
                Label("添加一项状态", systemImage: "plus.circle.fill")
                    .foregroundStyle(cloudTheme.accentColor)
            }
            TextField("底部汇总说明（可选）", text: $statusSummary)
                .onChange(of: statusSummary) { _, _ in rebuildJSONFromVisualFields() }

        case .markdown:
            VStack(alignment: .leading, spacing: 6) {
                Text("简报正文（支持换行与列表）")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextEditor(text: $markdownText)
                    .font(.subheadline)
                    .scrollContentBackground(.hidden)
                    .frame(minHeight: 100)
                    .onChange(of: markdownText) { _, _ in rebuildJSONFromVisualFields() }
            }
            TextField("底部备注（可选）", text: $markdownFooter)
                .onChange(of: markdownFooter) { _, _ in rebuildJSONFromVisualFields() }

        case .progress:
            TextField("进度名称", text: $progressLabel)
                .onChange(of: progressLabel) { _, _ in rebuildJSONFromVisualFields() }
            Stepper("当前已完成：\(Int(progressCurrent)) \(progressUnit)", value: $progressCurrent, in: 0...max(progressTotal, 1000))
                .onChange(of: progressCurrent) { _, _ in rebuildJSONFromVisualFields() }
            Stepper("目标总数：\(Int(progressTotal)) \(progressUnit)", value: $progressTotal, in: 1...1000)
                .onChange(of: progressTotal) { _, _ in
                    if progressCurrent > progressTotal { progressCurrent = progressTotal }
                    rebuildJSONFromVisualFields()
                }
            TextField("单位（如 篇 / 项 / %）", text: $progressUnit)
                .onChange(of: progressUnit) { _, _ in rebuildJSONFromVisualFields() }
            TextField("补充说明（可选）", text: $progressDetail)
                .onChange(of: progressDetail) { _, _ in rebuildJSONFromVisualFields() }

        case .actions:
            ForEach($actionRows) { $row in
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        TextField("按钮文字", text: $row.label)
                            .font(.subheadline.bold())
                            .onChange(of: row.label) { _, _ in rebuildJSONFromVisualFields() }
                        Toggle("强调", isOn: $row.isPrimary)
                            .labelsHidden()
                            .onChange(of: row.isPrimary) { _, _ in rebuildJSONFromVisualFields() }
                        Button(role: .destructive) {
                            actionRows.removeAll { $0.id == row.id }
                            rebuildJSONFromVisualFields()
                        } label: {
                            Image(systemName: "minus.circle.fill")
                                .foregroundStyle(DesignTokens.dangerCoral)
                        }
                        .buttonStyle(.borderless)
                    }
                    TextField("点击打开网址（可选）", text: $row.url)
                        .font(.caption)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .onChange(of: row.url) { _, _ in rebuildJSONFromVisualFields() }
                }
                .padding(.vertical, 3)
            }
            Button {
                actionRows.append(EditableActionRow(label: "新按钮", url: "", isPrimary: false))
                rebuildJSONFromVisualFields()
            } label: {
                Label("添加一个快捷按钮", systemImage: "plus.circle.fill")
                    .foregroundStyle(cloudTheme.accentColor)
            }
        }
    }

    // MARK: - 表单与 JSON 双向同步

    private func bootstrapInitialState() {
        if let existing = existingWidget {
            widgetId = existing.id
            title = existing.title
            subtitle = existing.subtitle
            template = existing.template
            size = existing.size
            accentHex = existing.accentHex
            iconSymbol = existing.iconSymbol
            jumpURL = existing.jumpURL
            sourceAppId = existing.sourceAppId ?? ""
            payloadJSON = prettyJSON(existing.payloadJSON)
            isVisible = existing.isVisible
            loadVisualFields(from: existing.payloadJSON, for: existing.template)
        } else {
            widgetId = "widget.\(UUID().uuidString.prefix(8).lowercased())"
            let sample = CloudWidget.sample(for: .metric)
            title = sample.title
            subtitle = sample.subtitle
            template = .metric
            size = .medium
            accentHex = sample.accentHex
            iconSymbol = sample.iconSymbol
            payloadJSON = prettyJSON(sample.payloadJSON)
            isVisible = true
            loadVisualFields(from: sample.payloadJSON, for: .metric)
        }
    }

    private func hydrateTemplateDefaultsIfNeeded(for tpl: WidgetTemplate) {
        let sample = CloudWidget.sample(for: tpl)
        if existingWidget == nil {
            title = sample.title
            subtitle = sample.subtitle
            accentHex = sample.accentHex
        }
        payloadJSON = prettyJSON(sample.payloadJSON)
        loadVisualFields(from: sample.payloadJSON, for: tpl)
    }

    private func loadVisualFields(from jsonStr: String, for tpl: WidgetTemplate) {
        guard let data = jsonStr.data(using: .utf8) else { return }
        switch tpl {
        case .metric:
            if let p = try? JSONDecoder().decode(WidgetMetricPayload.self, from: data) {
                metricValue = p.value
                metricUnit = p.unit ?? ""
                metricDelta = p.delta ?? ""
                metricTrend = p.trend ?? "up"
                metricFooter = p.footer ?? ""
            }
        case .list:
            if let p = try? JSONDecoder().decode(WidgetListPayload.self, from: data) {
                listRows = p.items.map {
                    EditableListRow(title: $0.title, subtitle: $0.subtitle ?? "", badge: $0.badge ?? "", jumpUrl: $0.jumpUrl ?? "")
                }
                listFooter = p.footer ?? ""
            }
        case .status:
            if let p = try? JSONDecoder().decode(WidgetStatusPayload.self, from: data) {
                statusRows = p.items.map {
                    EditableStatusRow(name: $0.name, status: $0.status, detail: $0.detail ?? "", latencyText: $0.latencyMs.map(String.init) ?? "")
                }
                statusSummary = p.summary ?? ""
            }
        case .markdown:
            if let p = try? JSONDecoder().decode(WidgetMarkdownPayload.self, from: data) {
                markdownText = p.markdown
                markdownFooter = p.footer ?? ""
            }
        case .progress:
            if let p = try? JSONDecoder().decode(WidgetProgressPayload.self, from: data) {
                progressLabel = p.label
                progressCurrent = p.current
                progressTotal = max(p.total, 1)
                progressUnit = p.unit ?? ""
                progressDetail = p.detail ?? ""
            }
        case .actions:
            if let p = try? JSONDecoder().decode(WidgetActionsPayload.self, from: data) {
                actionRows = p.actions.map {
                    EditableActionRow(label: $0.label, url: $0.url ?? "", isPrimary: $0.style == "primary")
                }
            }
        }
    }

    private func syncFieldsFromJSONIfValid(_ jsonStr: String) {
        if showDeveloperSection {
            loadVisualFields(from: jsonStr, for: template)
        }
    }

    private func rebuildJSONFromVisualFields() {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]

        func encode<T: Encodable>(_ obj: T) -> String {
            (try? encoder.encode(obj)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
        }

        switch template {
        case .metric:
            let existingSpark = previewWidget.metricPayload?.sparkline ?? [100, 100.6, 101.4, 101.1, 102.5, 103.4]
            let p = WidgetMetricPayload(
                value: metricValue.isEmpty ? "0" : metricValue,
                unit: metricUnit.isEmpty ? nil : metricUnit,
                delta: metricDelta.isEmpty ? nil : metricDelta,
                trend: metricTrend,
                sparkline: existingSpark,
                footer: metricFooter.isEmpty ? nil : metricFooter
            )
            payloadJSON = encode(p)

        case .list:
            let items = listRows.map {
                WidgetListPayload.Item(
                    title: $0.title.isEmpty ? "未命名" : $0.title,
                    subtitle: $0.subtitle.isEmpty ? nil : $0.subtitle,
                    badge: $0.badge.isEmpty ? nil : $0.badge,
                    badgeColor: accentHex,
                    jumpUrl: $0.jumpUrl.isEmpty ? nil : $0.jumpUrl
                )
            }
            payloadJSON = encode(WidgetListPayload(items: items, footer: listFooter.isEmpty ? nil : listFooter))

        case .status:
            let items = statusRows.map {
                WidgetStatusPayload.Item(
                    name: $0.name.isEmpty ? "未命名" : $0.name,
                    status: $0.status,
                    detail: $0.detail.isEmpty ? nil : $0.detail,
                    latencyMs: Int($0.latencyText)
                )
            }
            payloadJSON = encode(WidgetStatusPayload(items: items, summary: statusSummary.isEmpty ? nil : statusSummary))

        case .markdown:
            payloadJSON = encode(WidgetMarkdownPayload(
                markdown: markdownText,
                footer: markdownFooter.isEmpty ? nil : markdownFooter
            ))

        case .progress:
            payloadJSON = encode(WidgetProgressPayload(
                label: progressLabel.isEmpty ? "当前进度" : progressLabel,
                current: progressCurrent,
                total: max(progressTotal, 1),
                unit: progressUnit.isEmpty ? nil : progressUnit,
                detail: progressDetail.isEmpty ? nil : progressDetail
            ))

        case .actions:
            let items = actionRows.map {
                WidgetActionsPayload.ActionItem(
                    label: $0.label.isEmpty ? "操作" : $0.label,
                    icon: $0.isPrimary ? "bolt.fill" : "arrow.up.right",
                    actionId: nil,
                    url: $0.url.isEmpty ? nil : $0.url,
                    method: "GET",
                    confirm: false,
                    style: $0.isPrimary ? "primary" : "default"
                )
            }
            payloadJSON = encode(WidgetActionsPayload(actions: items))
        }
    }

    private func fillSampleForCurrentTemplate() {
        let sample = CloudWidget.sample(for: template)
        if title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || existingWidget == nil {
            title = sample.title
            subtitle = sample.subtitle
        }
        accentHex = sample.accentHex
        iconSymbol = sample.iconSymbol
        payloadJSON = prettyJSON(sample.payloadJSON)
        loadVisualFields(from: sample.payloadJSON, for: template)
    }

    private func formatPayloadJSON() {
        payloadJSON = prettyJSON(payloadJSON)
    }

    private func prettyJSON(_ raw: String) -> String {
        guard let data = raw.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data),
              let pretty = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys]),
              let str = String(data: pretty, encoding: .utf8) else {
            return raw
        }
        return str
    }

    private func testPullEndpoint() async {
        isTestingPull = true
        pullTestNotice = nil
        defer { isTestingPull = false }

        let normalized = MetadataFetcher.normalizeURLString(dataUrl)
        guard let url = URL(string: normalized) else {
            pullTestError = true
            pullTestNotice = "网址格式无效"
            return
        }

        do {
            var req = URLRequest(url: url)
            req.timeoutInterval = 10
            req.setValue("application/json", forHTTPHeaderField: "Accept")
            let (data, resp) = try await URLSession.shared.data(for: req)
            guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                pullTestError = true
                pullTestNotice = "接口返回异常"
                return
            }
            guard let obj = try? JSONSerialization.jsonObject(with: data),
                  let pretty = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys]),
                  let str = String(data: pretty, encoding: .utf8) else {
                pullTestError = true
                pullTestNotice = "返回内容格式无效"
                return
            }
            payloadJSON = str
            loadVisualFields(from: str, for: template)
            pullTestError = false
            pullTestNotice = "获取成功（\(ByteCountFormatter.string(fromByteCount: Int64(data.count), countStyle: .file))）"
        } catch {
            pullTestError = true
            pullTestNotice = "获取失败：\(error.localizedDescription)"
        }
    }

    private func saveWidget() async {
        isSaving = true
        defer { isSaving = false }

        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanSubtitle = subtitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanJump = jumpURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let compactPayload: String = {
            if let data = payloadJSON.data(using: .utf8),
               let obj = try? JSONSerialization.jsonObject(with: data),
               let compact = try? JSONSerialization.data(withJSONObject: obj, options: []),
               let str = String(data: compact, encoding: .utf8) {
                return str
            }
            return payloadJSON
        }()

        let saved: CloudWidget
        if let existing = existingWidget {
            existing.title = cleanTitle
            existing.subtitle = cleanSubtitle
            existing.template = template
            existing.size = size
            existing.payloadJSON = compactPayload
            existing.accentHex = accentHex
            existing.iconSymbol = iconSymbol
            existing.jumpURL = cleanJump
            existing.isVisible = isVisible
            existing.sourceAppId = sourceAppId.isEmpty ? nil : sourceAppId
            existing.updatedAt = Date()
            saved = existing
        } else {
            let created = CloudWidget(
                id: widgetId,
                title: cleanTitle,
                subtitle: cleanSubtitle,
                template: template,
                size: size,
                payloadJSON: compactPayload,
                accentHex: accentHex,
                iconSymbol: iconSymbol,
                jumpURL: cleanJump,
                sortOrder: Int(Date().timeIntervalSince1970) % 10000,
                isVisible: isVisible,
                sourceAppId: sourceAppId.isEmpty ? nil : sourceAppId
            )
            modelContext.insert(created)
            saved = created
        }

        try? modelContext.save()

        if accountManager.isLoggedIn {
            let req = CloudWidgetUpsertRequest(
                id: saved.id,
                title: saved.title,
                subtitle: saved.subtitle,
                template: saved.template.rawValue,
                size: saved.size.rawValue,
                accentHex: saved.accentHex,
                appId: saved.sourceAppId,
                scope: "user",
                sourceMode: sourceMode.rawValue,
                dataUrl: sourceMode == .pull ? MetadataFetcher.normalizeURLString(dataUrl) : "",
                refreshSeconds: refreshSeconds,
                payloadJSON: compactPayload,
                sortOrder: saved.sortOrder,
                isEnabled: saved.isVisible
            )
            _ = try? await accountManager.upsertWidget(req)
        }

        onSaved(saved)
        dismiss()
    }

    private func buildAppAndWidgetPushJSON() -> String {
        let matchedApp = nonSystemApps.first(where: { $0.id == sourceAppId })
        let sampleObj: [String: Any] = [
            "app": [
                "id": matchedApp?.id ?? "com.myplatform.app",
                "name": matchedApp?.name ?? "我的应用",
                "entry": matchedApp?.entryURL ?? "https://app.example.com"
            ],
            "widget": [
                "id": widgetId,
                "title": title.isEmpty ? Self.humanTemplateName(template) : title,
                "subtitle": subtitle,
                "template": template.rawValue,
                "size": size.rawValue,
                "accentHex": accentHex,
                "payload": (try? JSONSerialization.jsonObject(with: Data(payloadJSON.utf8))) ?? [:]
            ]
        ]
        if let data = try? JSONSerialization.data(withJSONObject: sampleObj, options: [.prettyPrinted, .sortedKeys]),
           let str = String(data: data, encoding: .utf8) {
            return str
        }
        return payloadJSON
    }

    private func buildWidgetRefreshCurlCommand() -> String {
        let endpoint = accountManager.endpoints?.widgetPushURL
            ?? "\(accountManager.normalizedBaseURL.isEmpty ? "https://dock.example.com" : accountManager.normalizedBaseURL)/api/v1/widgets"
        let compactPayload = payloadJSON
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "'", with: "'\\''")
        return """
        curl -X POST '\(endpoint)' \\
          -H 'Authorization: Bearer <YOUR_TOKEN>' \\
          -H 'Content-Type: application/json' \\
          -d '{"id":"\(widgetId)","title":"\(title)","template":"\(template.rawValue)","size":"\(size.rawValue)","accentHex":"\(accentHex)","payload":\(compactPayload)}'
        """
    }

    private func showCopyFeedback(_ text: String) {
        withAnimation { copyToast = text }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.2) {
            if copyToast == text {
                withAnimation { copyToast = nil }
            }
        }
    }
}

// MARK: - 实时预览卡片

private struct WidgetLivePreviewCard: View {
    let widget: CloudWidget
    let theme: AppAppearanceMode

    private var accent: Color { Color(hex: widget.accentHex) }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: widget.iconSymbol.hasPrefix("text:") ? "square.grid.2x2.fill" : widget.iconSymbol)
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 26, height: 26)
                    .background(DesignTokens.gradient(for: widget.accentHex), in: RoundedRectangle(cornerRadius: 8, style: .continuous))

                VStack(alignment: .leading, spacing: 1) {
                    Text(widget.title)
                        .font(.subheadline.bold())
                        .lineLimit(1)
                    if !widget.subtitle.isEmpty {
                        Text(widget.subtitle)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                Spacer()
                Text(widget.size.displayName)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(Color.secondary.opacity(0.14), in: Capsule())
            }

            templateBody
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            DesignTokens.settingsRowBackground(for: theme)
                .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        }
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .stroke(DesignTokens.homeWidgetBorder(for: theme), lineWidth: 1)
        )
    }

    @ViewBuilder
    private var templateBody: some View {
        switch widget.template {
        case .metric:
            if let p = widget.metricPayload {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(p.value)
                            .font(.system(size: 28, weight: .bold, design: .rounded))
                            .foregroundStyle(accent)
                        if let unit = p.unit, !unit.isEmpty {
                            Text(unit).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if let delta = p.delta, !delta.isEmpty {
                            Text(delta)
                                .font(.caption2.bold())
                                .foregroundStyle(p.trend == "down" ? DesignTokens.dangerCoral : DesignTokens.runningMint)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background((p.trend == "down" ? DesignTokens.dangerCoral : DesignTokens.runningMint).opacity(0.16), in: Capsule())
                        }
                    }
                    if let pts = p.sparkline, pts.count >= 2 {
                        SparklinePreviewView(points: pts, tint: accent)
                            .frame(height: 30)
                    }
                    if let footer = p.footer, !footer.isEmpty {
                        Text(footer).font(.caption2).foregroundStyle(.tertiary)
                    }
                }
            } else {
                invalidPayloadHint
            }

        case .list:
            if let p = widget.listPayload {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(p.items.prefix(3)) { item in
                        HStack(spacing: 8) {
                            VStack(alignment: .leading, spacing: 1) {
                                Text(item.title).font(.caption.bold()).lineLimit(1)
                                if let sub = item.subtitle, !sub.isEmpty {
                                    Text(sub).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                                }
                            }
                            Spacer()
                            if let badge = item.badge, !badge.isEmpty {
                                let badgeColor = item.badgeColor.map { Color(hex: $0) } ?? accent
                                Text(badge)
                                    .font(.system(size: 10, weight: .bold))
                                    .foregroundStyle(badgeColor)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(badgeColor.opacity(0.16), in: Capsule())
                            }
                        }
                    }
                    if let footer = p.footer, !footer.isEmpty {
                        Text(footer).font(.caption2).foregroundStyle(.tertiary)
                    }
                }
            } else {
                invalidPayloadHint
            }

        case .status:
            if let p = widget.statusPayload {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(p.items.prefix(4)) { item in
                        let dotColor: Color = {
                            switch item.status.lowercased() {
                            case "ok": return DesignTokens.runningMint
                            case "warn": return DesignTokens.warningAmber
                            case "error": return DesignTokens.dangerCoral
                            default: return .secondary
                            }
                        }()
                        HStack(spacing: 8) {
                            Circle().fill(dotColor).frame(width: 8, height: 8)
                            Text(item.name).font(.caption.bold())
                            if let detail = item.detail, !detail.isEmpty {
                                Text(detail).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                            }
                            Spacer()
                            if let ms = item.latencyMs {
                                Text("\(ms)ms")
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    if let summary = p.summary, !summary.isEmpty {
                        Text(summary).font(.caption2).foregroundStyle(.tertiary)
                    }
                }
            } else {
                invalidPayloadHint
            }

        case .markdown:
            if let p = widget.markdownPayload {
                VStack(alignment: .leading, spacing: 6) {
                    Text(LocalizedStringKey(p.markdown))
                        .font(.caption)
                        .foregroundStyle(.primary)
                        .lineLimit(5)
                    if let footer = p.footer, !footer.isEmpty {
                        Text(footer).font(.caption2).foregroundStyle(.tertiary)
                    }
                }
            } else {
                invalidPayloadHint
            }

        case .progress:
            if let p = widget.progressPayload {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(p.label).font(.caption.bold())
                        Spacer()
                        Text("\(Int(p.current))/\(Int(p.total))\(p.unit ?? "")")
                            .font(.caption.bold().monospacedDigit())
                            .foregroundStyle(accent)
                    }
                    ProgressView(value: p.progressRatio)
                        .tint(accent)
                    if let detail = p.detail, !detail.isEmpty {
                        Text(detail).font(.caption2).foregroundStyle(.secondary)
                    }
                }
            } else {
                invalidPayloadHint
            }

        case .actions:
            if let p = widget.actionsPayload {
                HStack(spacing: 8) {
                    ForEach(p.actions.prefix(3)) { act in
                        HStack(spacing: 4) {
                            if let icon = act.icon, !icon.isEmpty {
                                Image(systemName: icon).font(.caption2)
                            }
                            Text(act.label).font(.caption.bold()).lineLimit(1)
                        }
                        .foregroundStyle(act.style == "primary" ? .white : accent)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(
                            act.style == "primary"
                                ? AnyShapeStyle(DesignTokens.gradient(for: widget.accentHex))
                                : AnyShapeStyle(accent.opacity(0.15)),
                            in: Capsule()
                        )
                    }
                }
            } else {
                invalidPayloadHint
            }
        }
    }

    private var invalidPayloadHint: some View {
        Text("内容格式需要更新，请在下方表单重新填写。")
            .font(.caption2)
            .foregroundStyle(DesignTokens.warningAmber)
    }
}

private struct SparklinePreviewView: View {
    let points: [Double]
    let tint: Color

    var body: some View {
        GeometryReader { geo in
            let minV = points.min() ?? 0
            let maxV = points.max() ?? 1
            let span = max(maxV - minV, 0.0001)
            let stepX = geo.size.width / CGFloat(max(points.count - 1, 1))

            Path { path in
                for (i, val) in points.enumerated() {
                    let x = CGFloat(i) * stepX
                    let y = geo.size.height * (1 - CGFloat((val - minV) / span))
                    if i == 0 {
                        path.move(to: CGPoint(x: x, y: y))
                    } else {
                        path.addLine(to: CGPoint(x: x, y: y))
                    }
                }
            }
            .stroke(tint, style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
        }
    }
}

// MARK: - 设置页推入的桌面小组件管理列表

struct WidgetManagerListView: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(\.cloudDockTheme) private var cloudTheme

    let widgets: [CloudWidget]
    let apps: [CloudApp]
    @ObservedObject var accountManager: CloudAccountManager
    let onWidgetSaved: (CloudWidget) -> Void
    let onShowToast: (String) -> Void

    @State private var showCreateSheet: Bool = false
    @State private var editingWidget: CloudWidget? = nil

    private var sortedWidgets: [CloudWidget] {
        widgets.sorted { $0.sortOrder < $1.sortOrder }
    }

    var body: some View {
        List {
            Group {
                if sortedWidgets.isEmpty {
                    Section {
                        VStack(spacing: 12) {
                            Image(systemName: "square.grid.2x2.fill")
                                .font(.system(size: 34))
                                .foregroundStyle(cloudTheme.accentColor)
                            Text("还没有桌面小组件")
                                .font(.subheadline.bold())
                            Text("支持数字指标、清单列表、运行状态、文字简报、进度条和快捷按钮 6 种样式。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                            HStack(spacing: 10) {
                                Button("新建小组件") { showCreateSheet = true }
                                    .buttonStyle(.borderedProminent)
                                    .tint(cloudTheme.accentColor)
                                    .controlSize(.small)
                                Button("添加示例") { seedSampleWidgets() }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                            }
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 18)
                    }
                } else {
                    Section("桌面小组件（\(sortedWidgets.count)）") {
                        ForEach(sortedWidgets) { widget in
                            HStack(spacing: 12) {
                                Image(systemName: widget.iconSymbol.hasPrefix("text:") ? "square.grid.2x2.fill" : widget.iconSymbol)
                                    .font(.system(size: 16, weight: .bold))
                                    .foregroundStyle(.white)
                                    .frame(width: 34, height: 34)
                                    .background(DesignTokens.gradient(for: widget.accentHex), in: RoundedRectangle(cornerRadius: 9, style: .continuous))

                                VStack(alignment: .leading, spacing: 2) {
                                    Text(widget.title)
                                        .font(.subheadline.bold())
                                        .lineLimit(1)
                                    Text("\(WidgetEditorSheet.humanTemplateName(widget.template)) · \(widget.size.displayName)")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }

                                Spacer()

                                Toggle("", isOn: Binding(
                                    get: { widget.isVisible },
                                    set: { val in
                                        widget.isVisible = val
                                        widget.updatedAt = Date()
                                        try? modelContext.save()
                                        onWidgetSaved(widget)
                                    }
                                ))
                                .labelsHidden()
                            }
                            .contentShape(Rectangle())
                            .onTapGesture { editingWidget = widget }
                            .swipeActions(edge: .trailing) {
                                Button(role: .destructive) {
                                    deleteWidget(widget)
                                } label: {
                                    Label("删除", systemImage: "trash")
                                }
                            }
                        }
                        .onMove(perform: moveWidgets)
                    }
                }
            }
            .cloudGlassRow(theme: cloudTheme)
        }
        .cloudGlassForm(theme: cloudTheme)
        .navigationTitle("桌面小组件")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                if !sortedWidgets.isEmpty {
                    EditButton()
                }
                Button {
                    showCreateSheet = true
                } label: {
                    Image(systemName: "plus")
                }
            }
        }
        .sheet(isPresented: $showCreateSheet) {
            WidgetEditorSheet(
                existingWidget: nil,
                apps: apps,
                accountManager: accountManager,
                onSaved: { w in
                    onWidgetSaved(w)
                    onShowToast("已创建「\(w.title)」")
                }
            )
        }
        .sheet(item: $editingWidget) { widget in
            WidgetEditorSheet(
                existingWidget: widget,
                apps: apps,
                accountManager: accountManager,
                onSaved: { w in
                    onWidgetSaved(w)
                    onShowToast("已保存「\(w.title)」")
                }
            )
        }
    }

    private func seedSampleWidgets() {
        for sample in CloudWidget.presetSamples().prefix(3) {
            let unique = CloudWidget(
                id: "widget.\(sample.template.rawValue).\(UUID().uuidString.prefix(6).lowercased())",
                title: sample.title,
                subtitle: sample.subtitle,
                template: sample.template,
                size: sample.size,
                payloadJSON: sample.payloadJSON,
                accentHex: sample.accentHex,
                iconSymbol: sample.iconSymbol,
                jumpURL: sample.jumpURL,
                sortOrder: sample.sortOrder
            )
            modelContext.insert(unique)
            onWidgetSaved(unique)
        }
        try? modelContext.save()
        onShowToast("已添加 3 个示例小组件")
    }

    private func moveWidgets(from source: IndexSet, to destination: Int) {
        var reordered = sortedWidgets
        reordered.move(fromOffsets: source, toOffset: destination)
        for (idx, w) in reordered.enumerated() {
            w.sortOrder = idx * 10
        }
        try? modelContext.save()
        let ids = reordered.map(\.id)
        if accountManager.isLoggedIn {
            Task { try? await accountManager.reorderWidgets(orderedIds: ids) }
        }
    }

    private func deleteWidget(_ widget: CloudWidget) {
        // 先提取纯值变量，杜绝 SwiftData 删除后访问模型导致崩溃
        let wid = widget.id
        let title = widget.title
        modelContext.delete(widget)
        try? modelContext.save()
        onShowToast("已删除「\(title)」")
        if accountManager.isLoggedIn {
            Task { try? await accountManager.deleteWidget(id: wid) }
        }
    }
}
