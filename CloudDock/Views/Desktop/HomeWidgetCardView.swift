import Foundation
import SwiftData
import SwiftUI

// MARK: - Pull 型小组件数据源配置缓存（与 CloudWidget 解耦，支持按 dataURL 自动拉取 JSON）

struct WidgetPullConfig: Codable, Equatable {
    var sourceMode: String
    var dataURL: String
    var refreshSeconds: Int
}

enum WidgetPullConfigStore {
    private static let storageKey = "clouddock.widgets.pullConfigs.v1"

    static func config(for widgetId: String) -> WidgetPullConfig? {
        allConfigs()[widgetId]
    }

    static func save(_ config: WidgetPullConfig?, for widgetId: String) {
        var all = allConfigs()
        if let config, !config.dataURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            all[widgetId] = config
        } else {
            all.removeValue(forKey: widgetId)
        }
        if let data = try? JSONEncoder().encode(all) {
            UserDefaults.standard.set(data, forKey: storageKey)
        }
    }

    static func remove(for widgetId: String) {
        save(nil, for: widgetId)
    }

    static func effectiveDataURL(for widget: CloudWidget) -> URL? {
        if let cfg = config(for: widget.id),
           cfg.sourceMode.lowercased() == "pull" || !cfg.dataURL.isEmpty,
           let url = validatedHTTPURL(cfg.dataURL) {
            return url
        }
        // 兼容在 payloadJSON 中直接内嵌 dataUrl / dataURL 字段
        if let data = widget.payloadJSON.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            let raw = (obj["dataUrl"] as? String) ?? (obj["dataURL"] as? String) ?? ""
            if let url = validatedHTTPURL(raw) {
                return url
            }
        }
        return nil
    }

    private static func validatedHTTPURL(_ raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            return nil
        }
        return url
    }

    private static func allConfigs() -> [String: WidgetPullConfig] {
        guard let data = UserDefaults.standard.data(forKey: storageKey),
              let decoded = try? JSONDecoder().decode([String: WidgetPullConfig].self, from: data) else {
            return [:]
        }
        return decoded
    }
}

enum WidgetPullFetcher {
    /// 拉取 Pull 型小组件的远程 JSON 数据并更新 payloadJSON（跨 await 通过纯值 id 重查，杜绝 Detached Fault）
    @MainActor
    static func refreshWidget(_ widget: CloudWidget, modelContext: ModelContext) async -> Bool {
        guard let url = WidgetPullConfigStore.effectiveDataURL(for: widget) else { return false }
        let widgetId = widget.id
        var req = URLRequest(url: url)
        req.timeoutInterval = 12
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        do {
            let (data, response) = try await URLSession.shared.data(for: req)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode),
                  let rawObj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return false
            }
            let descriptor = FetchDescriptor<CloudWidget>(predicate: #Predicate { $0.id == widgetId })
            guard let liveWidget = try? modelContext.fetch(descriptor).first else {
                return false
            }
            if let newTitle = rawObj["title"] as? String, !newTitle.isEmpty {
                liveWidget.title = newTitle
            }
            if let newSubtitle = rawObj["subtitle"] as? String {
                liveWidget.subtitle = newSubtitle
            }
            let payloadObject: Any = rawObj["payload"] ?? rawObj
            if JSONSerialization.isValidJSONObject(payloadObject),
               let encoded = try? JSONSerialization.data(withJSONObject: payloadObject),
               let str = String(data: encoded, encoding: .utf8) {
                liveWidget.payloadJSON = str
                liveWidget.updatedAt = Date()
                try? modelContext.save()
                return true
            }
            return false
        } catch {
            return false
        }
    }
}

// MARK: - 扩展多指标 / 多进度兼容 Payload 结构体

private struct WidgetMultiMetricPayload: Codable {
    struct Entry: Codable, Identifiable {
        var id: String { "\(label)|\(value)" }
        var label: String
        var value: String
        var unit: String?
        var delta: String?
        var trend: String?
        var jumpUrl: String?
    }
    var items: [Entry]
    var footer: String?
}

private struct WidgetMultiProgressPayload: Codable {
    var items: [WidgetProgressPayload]
    var footer: String?
}

// MARK: - 主屏自定义小组件自适应排布引擎（支持小/中/大尺寸自适应排布 + 添加入口）

struct HomeWidgetGridSection: View {
    let widgets: [CloudWidget]
    let apps: [CloudApp]
    let theme: AppAppearanceMode
    let isDark: Bool

    let onOpenApp: (CloudApp) -> Void
    let onOpenURL: (String) -> Void
    let onAddWidget: () -> Void
    let onEditWidget: (CloudWidget) -> Void
    let onRefreshWidget: (CloudWidget) -> Void
    let onHideWidget: (String, String) -> Void
    let onDeleteWidget: (String, String) -> Void
    let onRunWidgetAction: (WidgetActionsPayload.ActionItem, CloudWidget) -> Void

    private var visibleWidgets: [CloudWidget] {
        widgets
            .filter(\.isVisible)
            .sorted { lhs, rhs in
                if lhs.sortOrder != rhs.sortOrder { return lhs.sortOrder < rhs.sortOrder }
                return lhs.updatedAt > rhs.updatedAt
            }
    }

    private enum WidgetRow: Identifiable {
        case pair(CloudWidget, CloudWidget?)
        case full(CloudWidget)

        var id: String {
            switch self {
            case .pair(let a, let b): return "pair-\(a.id)-\(b?.id ?? "none")"
            case .full(let w): return "full-\(w.id)"
            }
        }
    }

    private var rows: [WidgetRow] {
        var result: [WidgetRow] = []
        var pendingSmall: CloudWidget? = nil
        for widget in visibleWidgets {
            if widget.size == .small {
                if let first = pendingSmall {
                    result.append(.pair(first, widget))
                    pendingSmall = nil
                } else {
                    pendingSmall = widget
                }
            } else {
                if let first = pendingSmall {
                    result.append(.pair(first, nil))
                    pendingSmall = nil
                }
                result.append(.full(widget))
            }
        }
        if let first = pendingSmall {
            result.append(.pair(first, nil))
        }
        return result
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if !rows.isEmpty {
                ForEach(rows) { row in
                    switch row {
                    case .pair(let first, let second):
                        HStack(alignment: .top, spacing: 12) {
                            cardView(for: first)
                                .frame(maxWidth: .infinity)
                            if let second {
                                cardView(for: second)
                                    .frame(maxWidth: .infinity)
                            } else {
                                addSmallWidgetPlaceholder
                                    .frame(maxWidth: .infinity)
                            }
                        }
                    case .full(let widget):
                        cardView(for: widget)
                            .frame(maxWidth: .infinity)
                    }
                }
            }

            // 克制的「+ 添加小组件」入口按钮
            HStack {
                Spacer()
                Button(action: onAddWidget) {
                    HStack(spacing: 5) {
                        Image(systemName: "plus.circle.fill")
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(theme.accentColor)
                        Text("添加小组件")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6.5)
                    .background(theme.widgetGlassMaterial, in: Capsule())
                    .background(Capsule().fill(DesignTokens.homeWidgetFill(for: theme)))
                    .overlay(Capsule().stroke(DesignTokens.homeWidgetBorder(for: theme), lineWidth: 0.85))
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("home.addWidget")
                Spacer()
            }
            .padding(.top, rows.isEmpty ? 0 : 2)
        }
    }

    private func cardView(for widget: CloudWidget) -> some View {
        HomeWidgetCardView(
            widget: widget,
            linkedApp: widget.sourceAppId.flatMap { sid in apps.first(where: { $0.id == sid }) },
            theme: theme,
            isDark: isDark,
            onOpenApp: onOpenApp,
            onOpenURL: onOpenURL,
            onEdit: { onEditWidget(widget) },
            onRefresh: { onRefreshWidget(widget) },
            onHide: {
                let wid = widget.id
                let wtitle = widget.title
                onHideWidget(wid, wtitle)
            },
            onDelete: {
                let wid = widget.id
                let wtitle = widget.title
                onDeleteWidget(wid, wtitle)
            },
            onRunAction: { action in onRunWidgetAction(action, widget) }
        )
    }

    private var addSmallWidgetPlaceholder: some View {
        Button(action: onAddWidget) {
            VStack(spacing: 8) {
                Image(systemName: "plus.square.dashed")
                    .font(.system(size: 24, weight: .medium))
                    .foregroundStyle(theme.accentColor.opacity(0.85))
                Text("添加卡片")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, minHeight: 132)
            .background(theme.widgetGlassMaterial, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
            .background(
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .fill(DesignTokens.homeWidgetFill(for: theme).opacity(0.7))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .strokeBorder(DesignTokens.homeWidgetBorder(for: theme).opacity(0.75), style: StrokeStyle(lineWidth: 1, dash: [5, 4]))
            )
        }
        .buttonStyle(.plain)
    }
}

// MARK: - 单张高颜值毛玻璃自定义小组件卡片（完整支持 6 大模板）

struct HomeWidgetCardView: View {
    let widget: CloudWidget
    let linkedApp: CloudApp?
    let theme: AppAppearanceMode
    let isDark: Bool

    let onOpenApp: (CloudApp) -> Void
    let onOpenURL: (String) -> Void
    let onEdit: () -> Void
    let onRefresh: () -> Void
    let onHide: () -> Void
    let onDelete: () -> Void
    let onRunAction: (WidgetActionsPayload.ActionItem) -> Void

    @Environment(\.colorScheme) private var colorScheme

    private static let relativeFormatter: RelativeDateTimeFormatter = {
        let f = RelativeDateTimeFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.unitsStyle = .abbreviated
        return f
    }()

    private var accentColor: Color {
        Color(hex: widget.accentHex)
    }

    private var hasHeaderNavigation: Bool {
        linkedApp != nil || !widget.jumpURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var cardMinHeight: CGFloat {
        switch widget.size {
        case .small: return 132
        case .medium: return 110
        case .large: return 188
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            widgetHeader

            templateBody
                .frame(maxWidth: .infinity, alignment: .leading)

            if widget.size == .small {
                Spacer(minLength: 0)
            }
        }
        .padding(widget.size == .small ? 13 : 15)
        .frame(maxWidth: .infinity, minHeight: cardMinHeight, alignment: .topLeading)
        .background(theme.widgetGlassMaterial, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .background(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .fill(DesignTokens.homeWidgetFill(for: theme))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .stroke(DesignTokens.homeWidgetBorder(for: theme), lineWidth: 1)
        )
        .shadow(color: DesignTokens.glassPanelShadow(for: colorScheme).opacity(0.45), radius: 14, y: 6)
        .contextMenu {
            Button(action: onEdit) {
                Label("编辑小组件", systemImage: "slider.horizontal.3")
            }
            Button(action: onRefresh) {
                Label("立即刷新", systemImage: "arrow.clockwise")
            }
            if hasHeaderNavigation {
                Button(action: triggerHeaderJump) {
                    Label("打开关联应用", systemImage: "arrow.up.forward.app")
                }
            }
            Button(action: onHide) {
                Label("隐藏卡片", systemImage: "eye.slash")
            }
            Divider()
            Button(role: .destructive, action: onDelete) {
                Label("删除小组件", systemImage: "trash")
            }
        }
    }

    private var widgetHeader: some View {
        Button {
            if hasHeaderNavigation {
                triggerHeaderJump()
            }
        } label: {
            HStack(spacing: 8) {
                ZStack {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(DesignTokens.gradient(for: widget.accentHex))
                        .frame(width: 24, height: 24)
                    Image(systemName: widget.iconSymbol.isEmpty ? widget.template.iconName : widget.iconSymbol)
                        .font(.system(size: 11.5, weight: .bold))
                        .foregroundStyle(.white)
                }

                VStack(alignment: .leading, spacing: 1) {
                    Text(widget.title)
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    if !widget.subtitle.isEmpty && widget.size != .small {
                        Text(widget.subtitle)
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }

                Spacer(minLength: 4)

                if widget.size != .small {
                    Text(Self.relativeFormatter.localizedString(for: widget.updatedAt, relativeTo: Date()))
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                }

                if hasHeaderNavigation {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.secondary)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private var templateBody: some View {
        switch widget.template {
        case .metric:
            metricTemplateView
        case .list:
            listTemplateView
        case .status:
            statusTemplateView
        case .markdown:
            markdownTemplateView
        case .progress:
            progressTemplateView
        case .actions:
            actionsTemplateView
        }
    }

    // MARK: - 模板 1: metric（支持单指标+折线 或 2~4 宫格指标）

    @ViewBuilder
    private var metricTemplateView: some View {
        if let multi = widget.decodePayload(WidgetMultiMetricPayload.self), !multi.items.isEmpty {
            let cols = multi.items.count == 3 ? 3 : 2
            let grid = Array(repeating: GridItem(.flexible(), spacing: 8), count: widget.size == .small ? 1 : cols)
            VStack(alignment: .leading, spacing: 8) {
                LazyVGrid(columns: grid, spacing: 8) {
                    ForEach(Array(multi.items.prefix(widget.size == .small ? 2 : 4))) { entry in
                        Button {
                            if let jump = entry.jumpUrl, !jump.isEmpty {
                                onOpenURL(jump)
                            } else {
                                triggerHeaderJump()
                            }
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(entry.label)
                                    .font(.system(size: 10.5, weight: .medium))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                HStack(alignment: .firstTextBaseline, spacing: 3) {
                                    Text(entry.value)
                                        .font(.system(size: 18, weight: .bold, design: .rounded))
                                        .monospacedDigit()
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                        .minimumScaleFactor(0.75)
                                    if let unit = entry.unit, !unit.isEmpty {
                                        Text(unit)
                                            .font(.system(size: 10))
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                if let delta = entry.delta, !delta.isEmpty {
                                    trendBadge(delta: delta, trend: entry.trend)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(9)
                            .background(rowItemFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        }
                        .buttonStyle(.plain)
                    }
                }
                if let footer = multi.footer, !footer.isEmpty {
                    Text(footer)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        } else if let m = widget.metricPayload {
            Button {
                triggerHeaderJump()
            } label: {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .firstTextBaseline, spacing: 5) {
                        Text(m.value)
                            .font(.system(size: widget.size == .small ? 24 : 30, weight: .bold, design: .rounded))
                            .monospacedDigit()
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.7)

                        if let unit = m.unit, !unit.isEmpty {
                            Text(unit)
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }

                        Spacer(minLength: 4)

                        if let delta = m.delta, !delta.isEmpty {
                            trendBadge(delta: delta, trend: m.trend)
                        }
                    }

                    if let points = m.sparkline, points.count >= 2 {
                        MiniSparklineView(points: points, color: trendColor(for: m.trend, fallback: accentColor))
                            .frame(height: widget.size == .small ? 26 : 34)
                    }

                    if let footer = m.footer, !footer.isEmpty {
                        Text(footer)
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
            }
            .buttonStyle(.plain)
        } else {
            emptyPayloadHint("暂无指标数据")
        }
    }

    // MARK: - 模板 2: list（精选条目列表，每行可点直达 jumpUrl）

    @ViewBuilder
    private var listTemplateView: some View {
        if let list = widget.listPayload, !list.items.isEmpty {
            let maxCount = widget.size == .small ? 2 : (widget.size == .large ? 6 : 3)
            VStack(alignment: .leading, spacing: 7) {
                ForEach(Array(list.items.prefix(maxCount))) { item in
                    Button {
                        if let jump = item.jumpUrl, !jump.isEmpty {
                            onOpenURL(jump)
                        } else {
                            triggerHeaderJump()
                        }
                    } label: {
                        HStack(spacing: 8) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.title)
                                    .font(.system(size: 12.5, weight: .semibold))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                if let sub = item.subtitle, !sub.isEmpty {
                                    Text(sub)
                                        .font(.system(size: 10.5))
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                            }
                            Spacer(minLength: 6)
                            if let badge = item.badge, !badge.isEmpty {
                                let bColor = item.badgeColor.map { Color(hex: $0) } ?? accentColor
                                Text(badge)
                                    .font(.system(size: 10, weight: .bold))
                                    .foregroundStyle(bColor)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 3)
                                    .background(bColor.opacity(isDark ? 0.22 : 0.14), in: Capsule())
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7.5)
                        .background(rowItemFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
                if let footer = list.footer, !footer.isEmpty {
                    Text(footer)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        } else {
            emptyPayloadHint("暂无列表数据")
        }
    }

    // MARK: - 模板 3: status（服务/节点绿/黄/红灯探针阵列 + 延迟标注）

    @ViewBuilder
    private var statusTemplateView: some View {
        if let st = widget.statusPayload, !st.items.isEmpty {
            let maxCount = widget.size == .small ? 3 : (widget.size == .large ? 8 : 4)
            VStack(alignment: .leading, spacing: 7) {
                ForEach(Array(st.items.prefix(maxCount))) { item in
                    let dotColor = statusColor(for: item.status)
                    HStack(spacing: 8) {
                        ZStack {
                            Circle()
                                .fill(dotColor.opacity(0.26))
                                .frame(width: 14, height: 14)
                            Circle()
                                .fill(dotColor)
                                .frame(width: 7.5, height: 7.5)
                        }

                        Text(item.name)
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)

                        if let detail = item.detail, !detail.isEmpty, widget.size != .small {
                            Text(detail)
                                .font(.system(size: 10.5))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }

                        Spacer(minLength: 4)

                        if let latency = item.latencyMs {
                            Text("\(latency)ms")
                                .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                                .foregroundStyle(dotColor)
                                .padding(.horizontal, 6.5)
                                .padding(.vertical, 2.5)
                                .background(dotColor.opacity(isDark ? 0.18 : 0.12), in: Capsule())
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6.5)
                    .background(rowItemFill, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                }

                if let summary = st.summary, !summary.isEmpty {
                    Text(summary)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        } else {
            emptyPayloadHint("暂无状态数据")
        }
    }

    // MARK: - 模板 4: markdown（晨报/摘要精简排版）

    @ViewBuilder
    private var markdownTemplateView: some View {
        if let md = widget.markdownPayload, !md.markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                if let attr = try? AttributedString(
                    markdown: md.markdown,
                    options: AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
                ) {
                    Text(attr)
                        .font(.system(size: 12.5))
                        .foregroundStyle(.primary)
                        .lineSpacing(3.5)
                        .lineLimit(widget.size == .large ? 10 : (widget.size == .small ? 4 : 6))
                } else {
                    Text(md.markdown)
                        .font(.system(size: 12.5))
                        .foregroundStyle(.primary)
                        .lineSpacing(3.5)
                        .lineLimit(widget.size == .large ? 10 : (widget.size == .small ? 4 : 6))
                }
                if let footer = md.footer, !footer.isEmpty {
                    Text(footer)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        } else {
            emptyPayloadHint("暂无内容")
        }
    }

    // MARK: - 模板 5: progress（单条或多条进度/配额彩色进度条 + 百分比与数值）

    @ViewBuilder
    private var progressTemplateView: some View {
        if let multi = widget.decodePayload(WidgetMultiProgressPayload.self), !multi.items.isEmpty {
            VStack(alignment: .leading, spacing: 9) {
                ForEach(Array(multi.items.prefix(widget.size == .large ? 5 : 3).enumerated()), id: \.offset) { _, item in
                    singleProgressRow(item)
                }
                if let footer = multi.footer, !footer.isEmpty {
                    Text(footer)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        } else if let p = widget.progressPayload {
            singleProgressRow(p)
        } else {
            emptyPayloadHint("暂无进度数据")
        }
    }

    private func singleProgressRow(_ p: WidgetProgressPayload) -> some View {
        let pct = Int((p.progressRatio * 100).rounded())
        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(p.label)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Text("\(pct)%")
                    .font(.system(size: 12, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(accentColor)
            }

            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(isDark ? Color.white.opacity(0.12) : Color.black.opacity(0.08))
                    Capsule()
                        .fill(DesignTokens.gradient(for: widget.accentHex))
                        .frame(width: max(8, geo.size.width * p.progressRatio))
                }
            }
            .frame(height: 8)

            HStack {
                Text("\(Self.formatNum(p.current)) / \(Self.formatNum(p.total))\(p.unit.map { " \($0)" } ?? "")")
                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(.secondary)
                Spacer()
                if let detail = p.detail, !detail.isEmpty, widget.size != .small {
                    Text(detail)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        }
    }

    // MARK: - 模板 6: actions（快捷指令按钮行）

    @ViewBuilder
    private var actionsTemplateView: some View {
        if let acts = widget.actionsPayload, !acts.actions.isEmpty {
            let cols = widget.size == .small ? 1 : min(acts.actions.count, 3)
            let grid = Array(repeating: GridItem(.flexible(), spacing: 8), count: max(1, cols))
            LazyVGrid(columns: grid, spacing: 8) {
                ForEach(Array(acts.actions.prefix(widget.size == .large ? 6 : 4))) { action in
                    let isPrimary = action.style?.lowercased() == "primary"
                    let isDanger = action.style?.lowercased() == "destructive" || action.style?.lowercased() == "danger"
                    Button {
                        onRunAction(action)
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: action.icon?.isEmpty == false ? action.icon! : "bolt.fill")
                                .font(.system(size: 11.5, weight: .semibold))
                            Text(action.label)
                                .font(.system(size: 12, weight: .semibold))
                                .lineLimit(1)
                        }
                        .foregroundStyle(isPrimary || isDanger ? Color.white : Color.primary)
                        .frame(maxWidth: .infinity, minHeight: 36)
                        .padding(.horizontal, 10)
                        .background {
                            if isDanger {
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .fill(DesignTokens.dangerCoral)
                            } else if isPrimary {
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .fill(theme.primaryButtonGradient)
                            } else {
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .fill(rowItemFill)
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                                            .stroke(DesignTokens.homeWidgetBorder(for: theme).opacity(0.6), lineWidth: 0.7)
                                    )
                            }
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
        } else {
            emptyPayloadHint("暂无快捷按钮")
        }
    }

    // MARK: - 辅助渲染

    private var rowItemFill: Color {
        isDark ? Color.white.opacity(0.09) : Color.white.opacity(0.38)
    }

    private func trendBadge(delta: String, trend: String?) -> some View {
        let color = trendColor(for: trend, fallback: accentColor)
        let arrow: String = {
            switch trend?.lowercased() {
            case "up": return "arrow.up.right"
            case "down": return "arrow.down.right"
            default: return ""
            }
        }()
        return HStack(spacing: 2.5) {
            if !arrow.isEmpty {
                Image(systemName: arrow)
                    .font(.system(size: 9, weight: .bold))
            }
            Text(delta)
                .font(.system(size: 10.5, weight: .bold, design: .rounded))
                .monospacedDigit()
                .lineLimit(1)
        }
        .foregroundStyle(color)
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(color.opacity(isDark ? 0.22 : 0.14), in: Capsule())
    }

    private func trendColor(for trend: String?, fallback: Color) -> Color {
        switch trend?.lowercased() {
        case "up": return Color(hex: "#10B981")
        case "down": return DesignTokens.dangerCoral
        case "flat": return .secondary
        default: return fallback
        }
    }

    private func statusColor(for status: String) -> Color {
        switch status.lowercased() {
        case "ok", "up", "healthy", "online": return Color(hex: "#10B981")
        case "warn", "warning", "degraded": return DesignTokens.warningAmber
        case "error", "down", "critical", "offline": return DesignTokens.dangerCoral
        default: return Color.secondary
        }
    }

    private func emptyPayloadHint(_ text: String) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .padding(.vertical, 4)
    }

    private func triggerHeaderJump() {
        let jump = widget.jumpURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if !jump.isEmpty {
            onOpenURL(jump)
        } else if let linkedApp {
            onOpenApp(linkedApp)
        }
    }

    private static func formatNum(_ value: Double) -> String {
        if value.truncatingRemainder(dividingBy: 1) == 0 {
            return String(Int(value))
        }
        return String(format: "%.1f", value)
    }
}

private struct MiniSparklineView: View {
    let points: [Double]
    let color: Color

    var body: some View {
        Canvas { context, size in
            guard points.count >= 2, size.width > 2, size.height > 2 else { return }
            let minVal = points.min() ?? 0
            let maxVal = points.max() ?? 1
            let span = max(maxVal - minVal, 0.0001)
            let stepX = size.width / CGFloat(points.count - 1)

            var line = Path()
            var fill = Path()
            for (idx, v) in points.enumerated() {
                let x = CGFloat(idx) * stepX
                let ratio = CGFloat((v - minVal) / span)
                let y = size.height - 3 - ratio * (size.height - 6)
                if idx == 0 {
                    line.move(to: CGPoint(x: x, y: y))
                    fill.move(to: CGPoint(x: x, y: size.height))
                    fill.addLine(to: CGPoint(x: x, y: y))
                } else {
                    line.addLine(to: CGPoint(x: x, y: y))
                    fill.addLine(to: CGPoint(x: x, y: y))
                }
            }
            fill.addLine(to: CGPoint(x: size.width, y: size.height))
            fill.closeSubpath()

            context.fill(
                fill,
                with: .linearGradient(
                    Gradient(colors: [color.opacity(0.28), color.opacity(0.02)]),
                    startPoint: CGPoint(x: 0, y: 0),
                    endPoint: CGPoint(x: 0, y: size.height)
                )
            )
            context.stroke(
                line,
                with: .color(color),
                style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round)
            )
        }
    }
}
