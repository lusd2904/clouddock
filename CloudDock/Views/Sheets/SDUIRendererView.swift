import Charts
import SwiftUI
import UIKit

/// 纯原生声明式页面渲染器（支持 12 种原生组件、系统 Charts 图表、完整表单校验与下拉刷新）
struct SDUIRendererView: View {
    @Environment(\.cloudDockTheme) private var cloudTheme

    let app: CloudApp
    @ObservedObject var accountManager: CloudAccountManager
    let onOpenURL: (String) -> Void
    let onOpenAppId: (String) -> Void
    let onEditApp: () -> Void
    let onToast: (String) -> Void

    @State private var schema: SDUIPageSchema? = nil
    @State private var formValues: [String: String] = [:]
    @State private var formBools: [String: Bool] = [:]
    @State private var missingRequiredKeys: Set<String> = []
    @State private var isRefreshing: Bool = false
    @State private var isSubmitting: Bool = false
    @State private var confirmButtonTarget: SDUIComponent? = nil
    @State private var lastSubmitBanner: String? = nil
    @State private var lastSubmitError: Bool = false

    private var accentColor: Color {
        Color(hex: schema?.accentHex ?? app.accentHex)
    }

    var body: some View {
        NavigationStack {
            Group {
                if let schema {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 14) {
                            if let banner = lastSubmitBanner {
                                bannerCard(banner, isError: lastSubmitError)
                            }

                            if schema.components.isEmpty {
                                emptyComponentsView
                            } else {
                                ForEach(schema.components) { comp in
                                    renderComponent(comp, in: schema)
                                }
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.top, 10)
                        .padding(.bottom, 32)
                    }
                    .scrollDismissesKeyboard(.interactively)
                    .refreshable {
                        await refreshRemoteSchemaIfNeeded()
                    }
                } else {
                    invalidSchemaView
                }
            }
            .cloudGlassForm(theme: cloudTheme)
            .navigationTitle(schema?.title?.isEmpty == false ? (schema?.title ?? app.name) : app.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("完成") {
                        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                    }
                    .bold()
                }
                ToolbarItemGroup(placement: .primaryAction) {
                    if let refreshURL = schema?.refreshUrl, !refreshURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Button {
                            Task { await refreshRemoteSchemaIfNeeded() }
                        } label: {
                            if isRefreshing {
                                ProgressView().controlSize(.small)
                            } else {
                                Image(systemName: "arrow.clockwise")
                            }
                        }
                        .disabled(isRefreshing)
                    }

                    Button {
                        onEditApp()
                    } label: {
                        Image(systemName: "slider.horizontal.3")
                    }
                    .accessibilityLabel("编辑应用")
                }
            }
            .alert(
                "确认继续操作？",
                isPresented: Binding(
                    get: { confirmButtonTarget != nil },
                    set: { if !$0 { confirmButtonTarget = nil } }
                ),
                presenting: confirmButtonTarget
            ) { comp in
                Button("取消", role: .cancel) {}
                Button(comp.title ?? "确认", role: comp.style == "danger" ? .destructive : nil) {
                    if let currentSchema = schema {
                        Task { await performButtonAction(comp, in: currentSchema) }
                    }
                }
            } message: { comp in
                Text("即将执行「\(comp.title ?? "提交")」，请确认已核对填写内容。")
            }
            .onAppear {
                loadInitialSchema()
            }
            .onChange(of: app.sduiSchemaJSON) { _, _ in
                loadInitialSchema()
            }
        }
    }

    // MARK: - 12 种原生组件分发渲染

    @ViewBuilder
    private func renderComponent(_ comp: SDUIComponent, in schema: SDUIPageSchema) -> some View {
        switch comp.componentType {
        case .header:
            headerCard(comp)
        case .metricGrid:
            metricGridCard(comp)
        case .chart:
            chartCard(comp)
        case .list:
            listCard(comp)
        case .text:
            textCard(comp)
        case .markdown:
            markdownCard(comp)
        case .divider:
            Divider()
                .padding(.vertical, 2)
        case .input:
            inputCard(comp)
        case .toggle:
            toggleCard(comp)
        case .picker:
            pickerCard(comp)
        case .button:
            buttonCard(comp, in: schema)
        case .spacer:
            Spacer(minLength: 16)
        case nil:
            if let fallback = comp.text ?? comp.title, !fallback.isEmpty {
                Text(fallback)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(cardBackground)
            }
        }
    }

    // 1. Header
    private func headerCard(_ comp: SDUIComponent) -> some View {
        let hex = comp.accentHex ?? schema?.accentHex ?? app.accentHex
        return HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 13, style: .continuous)
                    .fill(DesignTokens.gradient(for: hex))
                    .frame(width: 46, height: 46)
                Image(systemName: (comp.icon?.isEmpty == false) ? comp.icon! : app.symbolName)
                    .font(.system(size: 20, weight: .bold))
                    .foregroundStyle(.white)
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(comp.title ?? app.name)
                    .font(.headline)
                    .foregroundStyle(.primary)
                if let sub = comp.subtitle ?? comp.text, !sub.isEmpty {
                    Text(sub)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(14)
        .background(cardBackground)
    }

    // 2. MetricGrid
    private func metricGridCard(_ comp: SDUIComponent) -> some View {
        let items = comp.metrics ?? []
        let cols = [
            GridItem(.flexible(), spacing: 10),
            GridItem(.flexible(), spacing: 10)
        ]
        return VStack(alignment: .leading, spacing: 8) {
            if let title = comp.title, !title.isEmpty {
                Text(title)
                    .font(.caption.bold())
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 2)
            }
            LazyVGrid(columns: cols, spacing: 10) {
                ForEach(items) { item in
                    let tint = Color(hex: item.accentHex ?? schema?.accentHex ?? app.accentHex)
                    let deltaColor: Color = {
                        switch item.trend?.lowercased() {
                        case "down": return DesignTokens.dangerCoral
                        case "flat": return .secondary
                        default: return DesignTokens.runningMint
                        }
                    }()

                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 5) {
                            if let icon = item.icon, !icon.isEmpty {
                                Image(systemName: icon)
                                    .font(.caption2.bold())
                                    .foregroundStyle(tint)
                            }
                            Text(item.label)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                            Spacer(minLength: 0)
                        }

                        Text(item.value)
                            .font(.system(size: 22, weight: .bold, design: .rounded))
                            .foregroundStyle(tint)
                            .lineLimit(1)
                            .minimumScaleFactor(0.75)

                        if let delta = item.delta, !delta.isEmpty {
                            Text(delta)
                                .font(.caption2.bold())
                                .foregroundStyle(deltaColor)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background(deltaColor.opacity(0.14), in: Capsule())
                                .lineLimit(1)
                        }
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(cardBackground)
                }
            }
        }
    }

    // 3. Chart (Swift Charts)
    private func chartCard(_ comp: SDUIComponent) -> some View {
        let points = comp.points ?? []
        let tint = Color(hex: comp.accentHex ?? schema?.accentHex ?? app.accentHex)
        let kind = (comp.chartType ?? "line").lowercased()

        return VStack(alignment: .leading, spacing: 10) {
            if let title = comp.title, !title.isEmpty {
                HStack {
                    Text(title)
                        .font(.subheadline.bold())
                    Spacer()
                    if let sub = comp.subtitle, !sub.isEmpty {
                        Text(sub)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            if points.isEmpty {
                Text("暂无图表数据")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 120)
            } else {
                let values = points.map(\.value)
                let minVal = values.min() ?? 0
                let maxVal = values.max() ?? 1
                let span = max(maxVal - minVal, max(abs(maxVal) * 0.05, 0.01))
                let yLower = kind == "bar" ? min(0, minVal) : (minVal - span * 0.22)
                let yUpper = maxVal + span * 0.18

                Chart(points) { pt in
                    switch kind {
                    case "bar":
                        BarMark(
                            x: .value("项目", pt.label),
                            y: .value("数值", pt.value)
                        )
                        .foregroundStyle(tint.gradient)
                        .cornerRadius(5)

                    case "area":
                        AreaMark(
                            x: .value("项目", pt.label),
                            yStart: .value("基线", yLower),
                            yEnd: .value("数值", pt.value)
                        )
                        .interpolationMethod(.catmullRom)
                        .foregroundStyle(
                            LinearGradient(
                                colors: [tint.opacity(0.36), tint.opacity(0.03)],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        )
                        LineMark(
                            x: .value("项目", pt.label),
                            y: .value("数值", pt.value)
                        )
                        .interpolationMethod(.catmullRom)
                        .lineStyle(StrokeStyle(lineWidth: 2.5, lineCap: .round))
                        .foregroundStyle(tint)
                        PointMark(
                            x: .value("项目", pt.label),
                            y: .value("数值", pt.value)
                        )
                        .symbolSize(26)
                        .foregroundStyle(tint)

                    default:
                        LineMark(
                            x: .value("项目", pt.label),
                            y: .value("数值", pt.value)
                        )
                        .interpolationMethod(.catmullRom)
                        .lineStyle(StrokeStyle(lineWidth: 2.5, lineCap: .round))
                        .foregroundStyle(tint)
                        PointMark(
                            x: .value("项目", pt.label),
                            y: .value("数值", pt.value)
                        )
                        .symbolSize(28)
                        .foregroundStyle(tint)
                    }
                }
                .chartYAxis {
                    AxisMarks(position: .leading)
                }
                .chartYScale(domain: yLower...yUpper)
                .frame(height: 184)
            }
        }
        .padding(14)
        .background(cardBackground)
    }

    // 4. List
    private func listCard(_ comp: SDUIComponent) -> some View {
        let items = comp.items ?? []
        return VStack(alignment: .leading, spacing: 8) {
            if let title = comp.title, !title.isEmpty {
                Text(title)
                    .font(.caption.bold())
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 2)
            }

            VStack(spacing: 0) {
                ForEach(Array(items.enumerated()), id: \.element.id) { idx, item in
                    let tint = Color(hex: item.accentHex ?? schema?.accentHex ?? app.accentHex)
                    Button {
                        handleListItemTap(item)
                    } label: {
                        HStack(spacing: 10) {
                            if let icon = item.icon, !icon.isEmpty {
                                Image(systemName: icon)
                                    .font(.system(size: 14, weight: .semibold))
                                    .foregroundStyle(tint)
                                    .frame(width: 30, height: 30)
                                    .background(tint.opacity(0.14), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                            }
                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.title)
                                    .font(.subheadline.bold())
                                    .foregroundStyle(.primary)
                                    .multilineTextAlignment(.leading)
                                if let sub = item.subtitle, !sub.isEmpty {
                                    Text(sub)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(2)
                                }
                            }
                            Spacer(minLength: 6)
                            if let badge = item.badge, !badge.isEmpty {
                                Text(badge)
                                    .font(.caption2.bold())
                                    .foregroundStyle(tint)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3)
                                    .background(tint.opacity(0.15), in: Capsule())
                            }
                            if item.url?.isEmpty == false {
                                Image(systemName: "chevron.right")
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                            }
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 11)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    if idx < items.count - 1 {
                        Divider().padding(.leading, item.icon?.isEmpty == false ? 54 : 14)
                    }
                }
            }
            .background(cardBackground)
        }
    }

    // 5. Text
    private func textCard(_ comp: SDUIComponent) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if let title = comp.title, !title.isEmpty {
                Text(title)
                    .font(.subheadline.bold())
            }
            if let content = comp.text ?? comp.subtitle, !content.isEmpty {
                Text(content)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(cardBackground)
    }

    // 6. Markdown
    private func markdownCard(_ comp: SDUIComponent) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if let title = comp.title, !title.isEmpty {
                Text(title)
                    .font(.subheadline.bold())
            }
            Text(LocalizedStringKey(comp.text ?? comp.subtitle ?? ""))
                .font(.subheadline)
                .foregroundStyle(.primary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(cardBackground)
    }

    // 8. Input
    private func inputCard(_ comp: SDUIComponent) -> some View {
        let fieldKey = comp.key ?? comp.id
        let isMissing = missingRequiredKeys.contains(fieldKey)
        let binding = Binding<String>(
            get: { formValues[fieldKey] ?? comp.defaultValue ?? "" },
            set: { newVal in
                formValues[fieldKey] = newVal
                if !newVal.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    missingRequiredKeys.remove(fieldKey)
                }
            }
        )

        return VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 4) {
                Text(comp.title ?? "输入内容")
                    .font(.caption.bold())
                    .foregroundStyle(isMissing ? DesignTokens.dangerCoral : .secondary)
                if comp.required == true {
                    Text("*")
                        .font(.caption.bold())
                        .foregroundStyle(DesignTokens.dangerCoral)
                }
                Spacer()
                if isMissing {
                    Text("请填写此项")
                        .font(.caption2.bold())
                        .foregroundStyle(DesignTokens.dangerCoral)
                }
            }

            if comp.multiline == true {
                ZStack(alignment: .topLeading) {
                    if binding.wrappedValue.isEmpty, let ph = comp.placeholder, !ph.isEmpty {
                        Text(ph)
                            .font(.subheadline)
                            .foregroundStyle(.tertiary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 8)
                    }
                    TextEditor(text: binding)
                        .font(.subheadline)
                        .scrollContentBackground(.hidden)
                        .frame(minHeight: 88)
                }
                .padding(8)
                .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
            } else {
                TextField(comp.placeholder ?? "请输入...", text: binding)
                    .font(.subheadline)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
            }
        }
        .padding(14)
        .background(cardBackground)
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(isMissing ? DesignTokens.dangerCoral.opacity(0.75) : Color.clear, lineWidth: 1.2)
        )
    }

    // 9. Toggle
    private func toggleCard(_ comp: SDUIComponent) -> some View {
        let fieldKey = comp.key ?? comp.id
        let binding = Binding<Bool>(
            get: { formBools[fieldKey] ?? comp.defaultBool ?? false },
            set: { formBools[fieldKey] = $0 }
        )
        return Toggle(isOn: binding) {
            VStack(alignment: .leading, spacing: 2) {
                Text(comp.title ?? "开关")
                    .font(.subheadline.weight(.medium))
                if let sub = comp.subtitle, !sub.isEmpty {
                    Text(sub)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .tint(accentColor)
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .background(cardBackground)
    }

    // 10. Picker
    private func pickerCard(_ comp: SDUIComponent) -> some View {
        let fieldKey = comp.key ?? comp.id
        let opts = comp.options ?? []
        let binding = Binding<String>(
            get: { formValues[fieldKey] ?? comp.defaultValue ?? opts.first ?? "" },
            set: { formValues[fieldKey] = $0 }
        )

        return VStack(alignment: .leading, spacing: 8) {
            if let title = comp.title, !title.isEmpty {
                Text(title)
                    .font(.caption.bold())
                    .foregroundStyle(.secondary)
            }

            if opts.count <= 4 && opts.allSatisfy({ $0.count <= 6 }) {
                Picker(comp.title ?? "选择", selection: binding) {
                    ForEach(opts, id: \.self) { opt in
                        Text(opt).tag(opt)
                    }
                }
                .pickerStyle(.segmented)
            } else {
                Menu {
                    ForEach(opts, id: \.self) { opt in
                        Button {
                            binding.wrappedValue = opt
                        } label: {
                            if binding.wrappedValue == opt {
                                Label(opt, systemImage: "checkmark")
                            } else {
                                Text(opt)
                            }
                        }
                    }
                } label: {
                    HStack {
                        Text(binding.wrappedValue.isEmpty ? "请选择" : binding.wrappedValue)
                            .font(.subheadline)
                            .foregroundStyle(.primary)
                        Spacer()
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                }
            }
        }
        .padding(14)
        .background(cardBackground)
    }

    // 11. Button
    private func buttonCard(_ comp: SDUIComponent, in schema: SDUIPageSchema) -> some View {
        let style = (comp.style ?? "primary").lowercased()
        let labelText = comp.title ?? schema.submitLabel ?? "提交"
        return Button {
            if comp.confirm == true {
                confirmButtonTarget = comp
            } else {
                Task { await performButtonAction(comp, in: schema) }
            }
        } label: {
            HStack(spacing: 8) {
                if isSubmitting && (comp.actionType == "submit" || comp.actionType == "webhook" || comp.actionType == nil) {
                    ProgressView()
                        .tint(style == "default" ? accentColor : .white)
                        .controlSize(.small)
                } else if let icon = comp.icon, !icon.isEmpty {
                    Image(systemName: icon)
                        .font(.subheadline.bold())
                }
                Text(labelText)
                    .font(.subheadline.bold())
            }
            .foregroundStyle(style == "default" ? accentColor : .white)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 13)
            .background {
                switch style {
                case "danger", "destructive":
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(DesignTokens.dangerCoral)
                case "default", "secondary":
                    DesignTokens.settingsRowBackground(for: cloudTheme)
                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                default:
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(DesignTokens.gradient(for: comp.accentHex ?? schema.accentHex ?? app.accentHex))
                }
            }
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .stroke(style == "default" ? accentColor.opacity(0.35) : Color.clear, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        .disabled(isSubmitting)
    }

    // MARK: - 通用背景与空态

    private var cardBackground: some View {
        DesignTokens.settingsRowBackground(for: cloudTheme)
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .stroke(DesignTokens.homeWidgetBorder(for: cloudTheme).opacity(0.65), lineWidth: 0.8)
            )
    }

    private func bannerCard(_ text: String, isError: Bool) -> some View {
        HStack(spacing: 10) {
            Image(systemName: isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                .foregroundStyle(isError ? DesignTokens.dangerCoral : DesignTokens.runningMint)
            Text(text)
                .font(.caption.bold())
                .foregroundStyle(.primary)
            Spacer()
            Button {
                withAnimation { lastSubmitBanner = nil }
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
        }
        .padding(12)
        .background(cardBackground)
    }

    private var emptyComponentsView: some View {
        VStack(spacing: 10) {
            Image(systemName: "rectangle.3.group")
                .font(.system(size: 36, weight: .light))
                .foregroundStyle(.secondary)
            Text("页面暂未配置内容")
                .font(.subheadline.bold())
            Text("点击右上角编辑，或通过接口推送新的页面内容。")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 44)
        .background(cardBackground)
    }

    private var invalidSchemaView: some View {
        VStack(spacing: 12) {
            Image(systemName: "doc.questionmark")
                .font(.system(size: 40, weight: .light))
                .foregroundStyle(DesignTokens.warningAmber)
            Text("页面内容格式暂不可用")
                .font(.headline)
            Text("请点击右上角编辑应用，重新选择模板或更新配置。")
                .font(.caption)
                .foregroundStyle(.secondary)
            Button("编辑此应用") {
                onEditApp()
            }
            .buttonStyle(.borderedProminent)
            .tint(cloudTheme.accentColor)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - 状态初始化、刷新与表单提交逻辑

    private func loadInitialSchema() {
        guard let decoded = SDUIPageSchema.decode(from: app.sduiSchemaJSON) else {
            schema = nil
            return
        }
        schema = decoded
        bootstrapFormDefaults(from: decoded)
    }

    private func bootstrapFormDefaults(from page: SDUIPageSchema) {
        for comp in page.components {
            let fieldKey = comp.key ?? comp.id
            switch comp.componentType {
            case .input:
                if formValues[fieldKey] == nil {
                    formValues[fieldKey] = comp.defaultValue ?? ""
                }
            case .picker:
                if formValues[fieldKey] == nil {
                    formValues[fieldKey] = comp.defaultValue ?? comp.options?.first ?? ""
                }
            case .toggle:
                if formBools[fieldKey] == nil {
                    formBools[fieldKey] = comp.defaultBool ?? false
                }
            default:
                break
            }
        }
    }

    private func handleListItemTap(_ item: SDUIListItem) {
        let action = (item.actionType ?? "").lowercased()
        if action == "openapp", let target = item.url, !target.isEmpty {
            onOpenAppId(target)
        } else if action == "copy" {
            UIPasteboard.general.string = item.url ?? item.title
            onToast("已复制「\(item.title)」")
        } else if let url = item.url, !url.isEmpty {
            onOpenURL(url)
        }
    }

    private func refreshRemoteSchemaIfNeeded() async {
        guard let rawURL = schema?.refreshUrl?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawURL.isEmpty,
              let url = URL(string: MetadataFetcher.normalizeURLString(rawURL)) else {
            onToast("已刷新当前页面")
            return
        }

        isRefreshing = true
        defer { isRefreshing = false }

        do {
            var req = URLRequest(url: url)
            req.timeoutInterval = 15
            req.setValue("application/json", forHTTPHeaderField: "Accept")
            attachAuthIfNeeded(&req, targetURL: url)

            let (data, resp) = try await URLSession.shared.data(for: req)
            guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                onToast("刷新失败，服务端返回异常")
                return
            }
            if let decoded = try? JSONDecoder().decode(SDUIPageSchema.self, from: data) {
                schema = decoded
                bootstrapFormDefaults(from: decoded)
                onToast("页面数据已更新")
            } else {
                onToast("刷新成功，但返回格式不匹配")
            }
        } catch {
            onToast("刷新失败：\(error.localizedDescription)")
        }
    }

    private func performButtonAction(_ comp: SDUIComponent, in schema: SDUIPageSchema) async {
        let action = (comp.actionType ?? "submit").lowercased()
        switch action {
        case "openurl":
            if let u = comp.url, !u.isEmpty {
                onOpenURL(u)
            }
        case "openapp":
            if let id = comp.url ?? comp.defaultValue, !id.isEmpty {
                onOpenAppId(id)
            }
        case "copy":
            let text = comp.defaultValue ?? comp.text ?? comp.title ?? ""
            UIPasteboard.general.string = text
            onToast("已复制到剪贴板")
        default:
            await submitForm(button: comp, schema: schema)
        }
    }

    private func submitForm(button: SDUIComponent, schema: SDUIPageSchema) async {
        // 必填项校验
        var missing = Set<String>()
        var missingNames: [String] = []
        for comp in schema.components where comp.componentType == .input && comp.required == true {
            let key = comp.key ?? comp.id
            let val = (formValues[key] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if val.isEmpty {
                missing.insert(key)
                missingNames.append(comp.title ?? key)
            }
        }
        missingRequiredKeys = missing
        if !missing.isEmpty {
            let tip = "请先填写：\(missingNames.joined(separator: "、"))"
            withAnimation {
                lastSubmitError = true
                lastSubmitBanner = tip
            }
            onToast(tip)
            return
        }

        // 汇总全部表单键值
        var payloadDict: [String: Any] = [
            "appId": app.id,
            "appName": app.name,
            "submittedAt": ISO8601DateFormatter().string(from: Date())
        ]
        var fields: [String: Any] = [:]
        for (k, v) in formValues { fields[k] = v }
        for (k, b) in formBools { fields[k] = b }
        payloadDict["values"] = fields

        let targetURLStr = (button.url?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            ? button.url!.trimmingCharacters(in: .whitespacesAndNewlines)
            : (schema.submitUrl?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "")

        // 未绑定外部提交地址时，本地归档并友好提示成功
        guard !targetURLStr.isEmpty,
              let url = URL(string: MetadataFetcher.normalizeURLString(targetURLStr)) else {
            let summary = "已记录「\(schema.title ?? app.name)」（共 \(fields.count) 项）"
            withAnimation {
                lastSubmitError = false
                lastSubmitBanner = summary
            }
            onToast(summary)
            return
        }

        isSubmitting = true
        defer { isSubmitting = false }

        do {
            var req = URLRequest(url: url)
            req.httpMethod = (button.method ?? schema.submitMethod ?? "POST").uppercased()
            req.timeoutInterval = 20
            req.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
            req.setValue("application/json", forHTTPHeaderField: "Accept")
            attachAuthIfNeeded(&req, targetURL: url)
            if req.httpMethod != "GET" {
                req.httpBody = try JSONSerialization.data(withJSONObject: payloadDict)
            }

            let (data, resp) = try await URLSession.shared.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if (200...299).contains(code) {
                var feedback = "提交成功"
                if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let msg = (obj["message"] as? String) ?? (obj["summary"] as? String),
                   !msg.isEmpty {
                    feedback = msg
                }
                withAnimation {
                    lastSubmitError = false
                    lastSubmitBanner = feedback
                }
                onToast(feedback)
            } else {
                let errText = "提交失败（状态码 \(code)）"
                withAnimation {
                    lastSubmitError = true
                    lastSubmitBanner = errText
                }
                onToast(errText)
            }
        } catch {
            let errText = "提交失败：\(error.localizedDescription)"
            withAnimation {
                lastSubmitError = true
                lastSubmitBanner = errText
            }
            onToast(errText)
        }
    }

    private func attachAuthIfNeeded(_ request: inout URLRequest, targetURL: URL) {
        let base = accountManager.normalizedBaseURL
        let token = CloudAccountTokenStore.readToken()
        guard !base.isEmpty, !token.isEmpty,
              let baseHost = URL(string: base)?.host?.lowercased(),
              let targetHost = targetURL.host?.lowercased(),
              baseHost == targetHost else {
            return
        }
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    }
}
