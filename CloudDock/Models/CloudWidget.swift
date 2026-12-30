import Foundation
import SwiftData

/// 主屏动态小组件模板类型（6 大标准化渲染模板）
enum WidgetTemplate: String, Codable, CaseIterable, Identifiable {
    case metric = "metric"
    case list = "list"
    case status = "status"
    case markdown = "markdown"
    case progress = "progress"
    case actions = "actions"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .metric: return "核心指标"
        case .list: return "实时清单"
        case .status: return "节点健康"
        case .markdown: return "摘要便签"
        case .progress: return "进度追踪"
        case .actions: return "快捷操作"
        }
    }

    var iconName: String {
        switch self {
        case .metric: return "chart.line.uptrend.xyaxis"
        case .list: return "list.bullet.rectangle.portrait"
        case .status: return "waveform.path.ecg"
        case .markdown: return "doc.richtext"
        case .progress: return "gauge.with.dots.needle.67percent"
        case .actions: return "bolt.fill"
        }
    }

    var subtitle: String {
        switch self {
        case .metric: return "大字核心数值、涨跌幅与迷你趋势折线"
        case .list: return "多条可点击跳转的摘要列表项"
        case .status: return "多服务绿/黄/红在线状态与延迟面板"
        case .markdown: return "支持富文本与重点高亮的信息卡片"
        case .progress: return "目标完成率与环形/条形进度展示"
        case .actions: return "一键触发 Webhook 或跳转动作面板"
        }
    }
}

/// 主屏动态小组件尺寸规格
enum WidgetSize: String, Codable, CaseIterable, Identifiable {
    case small = "small"
    case medium = "medium"
    case large = "large"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .small: return "小号 (1×1)"
        case .medium: return "中号 (2×1)"
        case .large: return "大号 (2×2)"
        }
    }
}

// MARK: - 强类型 Payload 协议结构体

struct WidgetMetricPayload: Codable, Equatable {
    var value: String
    var unit: String?
    var delta: String?
    var trend: String? // "up" | "down" | "flat"
    var sparkline: [Double]?
    var footer: String?
}

struct WidgetListPayload: Codable, Equatable {
    struct Item: Codable, Equatable, Identifiable {
        var id: String { "\(title)|\(jumpUrl ?? "")|\(badge ?? "")" }
        var title: String
        var subtitle: String?
        var badge: String?
        var badgeColor: String?
        var jumpUrl: String?
    }
    var items: [Item]
    var footer: String?
}

struct WidgetStatusPayload: Codable, Equatable {
    struct Item: Codable, Equatable, Identifiable {
        var id: String { name }
        var name: String
        var status: String // "ok" | "warn" | "error" | "unknown"
        var detail: String?
        var latencyMs: Int?
    }
    var items: [Item]
    var summary: String?
}

struct WidgetMarkdownPayload: Codable, Equatable {
    var markdown: String
    var footer: String?
}

struct WidgetProgressPayload: Codable, Equatable {
    var label: String
    var current: Double
    var total: Double
    var unit: String?
    var detail: String?

    var progressRatio: Double {
        guard total > 0 else { return 0 }
        return min(max(current / total, 0), 1)
    }
}

struct WidgetActionsPayload: Codable, Equatable {
    struct ActionItem: Codable, Equatable, Identifiable {
        var id: String { actionId ?? "\(label)|\(url ?? "")" }
        var label: String
        var icon: String?
        var actionId: String?
        var url: String?
        var method: String?
        var confirm: Bool?
        var style: String?
    }
    var actions: [ActionItem]
}

// MARK: - SwiftData 持久化小组件模型

@Model
final class CloudWidget {
    @Attribute(.unique) var id: String
    var title: String
    var subtitle: String = ""
    var templateRaw: String = WidgetTemplate.metric.rawValue
    var sizeRaw: String = WidgetSize.medium.rawValue
    var payloadJSON: String = "{}"
    var accentHex: String = "#0284C7"
    var iconSymbol: String = "square.grid.2x2.fill"
    var jumpURL: String = ""
    var sortOrder: Int = 0
    var isVisible: Bool = true
    var sourceAppId: String? = nil
    var updatedAt: Date = Date()

    init(
        id: String = UUID().uuidString,
        title: String,
        subtitle: String = "",
        template: WidgetTemplate = .metric,
        size: WidgetSize = .medium,
        payloadJSON: String = "{}",
        accentHex: String = "#0284C7",
        iconSymbol: String = "square.grid.2x2.fill",
        jumpURL: String = "",
        sortOrder: Int = 0,
        isVisible: Bool = true,
        sourceAppId: String? = nil,
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.title = title
        self.subtitle = subtitle
        self.templateRaw = template.rawValue
        self.sizeRaw = size.rawValue
        self.payloadJSON = payloadJSON
        self.accentHex = accentHex
        self.iconSymbol = iconSymbol
        self.jumpURL = jumpURL
        self.sortOrder = sortOrder
        self.isVisible = isVisible
        self.sourceAppId = sourceAppId
        self.updatedAt = updatedAt
    }

    var template: WidgetTemplate {
        get { WidgetTemplate(rawValue: templateRaw) ?? .metric }
        set { templateRaw = newValue.rawValue }
    }

    var size: WidgetSize {
        get { WidgetSize(rawValue: sizeRaw) ?? .medium }
        set { sizeRaw = newValue.rawValue }
    }

    // MARK: - 强类型 Payload 解码辅助

    func decodePayload<T: Decodable>(_ type: T.Type) -> T? {
        guard let data = payloadJSON.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }

    func encodePayload<T: Encodable>(_ value: T) {
        guard let data = try? JSONEncoder().encode(value),
              let str = String(data: data, encoding: .utf8) else { return }
        payloadJSON = str
        updatedAt = Date()
    }

    var metricPayload: WidgetMetricPayload? { decodePayload(WidgetMetricPayload.self) }
    var listPayload: WidgetListPayload? { decodePayload(WidgetListPayload.self) }
    var statusPayload: WidgetStatusPayload? { decodePayload(WidgetStatusPayload.self) }
    var markdownPayload: WidgetMarkdownPayload? { decodePayload(WidgetMarkdownPayload.self) }
    var progressPayload: WidgetProgressPayload? { decodePayload(WidgetProgressPayload.self) }
    var actionsPayload: WidgetActionsPayload? { decodePayload(WidgetActionsPayload.self) }

    // MARK: - 预置模板样例工厂方法

    static func sample(for template: WidgetTemplate, sortOrder: Int = 0) -> CloudWidget {
        let encoder = JSONEncoder()
        func json<T: Encodable>(_ obj: T) -> String {
            (try? encoder.encode(obj)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
        }

        switch template {
        case .metric:
            let payload = WidgetMetricPayload(
                value: "+3.42%",
                unit: "今日核心指标",
                delta: "+1,280",
                trend: "up",
                sparkline: [100, 100.8, 101.2, 100.9, 102.1, 102.9, 103.42],
                footer: "业务指标实时统计"
            )
            return CloudWidget(
                id: "widget.sample.metric",
                title: "每日指标",
                subtitle: "核心业务 · 实时",
                template: .metric,
                size: .small,
                payloadJSON: json(payload),
                accentHex: "#0284C7",
                iconSymbol: "chart.line.uptrend.xyaxis",
                jumpURL: "https://app.example.com/metrics",
                sortOrder: sortOrder
            )

        case .list:
            let payload = WidgetListPayload(
                items: [
                    .init(title: "v3.0 开源版本发布检查清单", subtitle: "进度 95% · 刚刚更新", badge: "优先", badgeColor: "#10B981", jumpUrl: "https://app.example.com/projects/1"),
                    .init(title: "核心网关延迟优化与压测", subtitle: "P99 下降 32% · 2 小时前", badge: "重点", badgeColor: "#F59E0B", jumpUrl: "https://app.example.com/projects/2"),
                    .init(title: "自动化集成测试流水线升级", subtitle: "覆盖率 92% · 今日", badge: "进行中", badgeColor: "#3B82F6", jumpUrl: "https://app.example.com/projects/3")
                ],
                footer: "工作台自动聚合"
            )
            return CloudWidget(
                id: "widget.sample.list",
                title: "项目进度",
                subtitle: "今日更新 3 条",
                template: .list,
                size: .medium,
                payloadJSON: json(payload),
                accentHex: "#312E81",
                iconSymbol: "list.bullet.rectangle.portrait",
                jumpURL: "https://app.example.com/projects",
                sortOrder: sortOrder
            )

        case .status:
            let payload = WidgetStatusPayload(
                items: [
                    .init(name: "API 网关", status: "ok", detail: "节点活跃", latencyMs: 32),
                    .init(name: "任务调度器", status: "ok", detail: "运行正常", latencyMs: 48),
                    .init(name: "文档服务", status: "ok", detail: "在线", latencyMs: 25)
                ],
                summary: "全部核心服务在线"
            )
            return CloudWidget(
                id: "widget.sample.status",
                title: "服务器状态",
                subtitle: "私有云节点",
                template: .status,
                size: .medium,
                payloadJSON: json(payload),
                accentHex: "#059669",
                iconSymbol: "server.rack",
                jumpURL: "",
                sortOrder: sortOrder
            )

        case .markdown:
            let payload = WidgetMarkdownPayload(
                markdown: "**今日重点关注**\n- 核对服务监控告警与性能基线\n- 跟进迭代里程碑与发布清单",
                footer: "支持开放 API 与 JSBridge 实时更新"
            )
            return CloudWidget(
                id: "widget.sample.markdown",
                title: "工作台备忘",
                subtitle: "Markdown 便签",
                template: .markdown,
                size: .medium,
                payloadJSON: json(payload),
                accentHex: "#6366F1",
                iconSymbol: "doc.richtext",
                jumpURL: "",
                sortOrder: sortOrder
            )

        case .progress:
            let payload = WidgetProgressPayload(
                label: "本周技术文档阅读目标",
                current: 7,
                total: 10,
                unit: "篇",
                detail: "已完成 70%，还差 3 篇达标"
            )
            return CloudWidget(
                id: "widget.sample.progress",
                title: "周度目标进度",
                subtitle: "持续追踪",
                template: .progress,
                size: .small,
                payloadJSON: json(payload),
                accentHex: "#D97706",
                iconSymbol: "gauge.with.dots.needle.67percent",
                jumpURL: "",
                sortOrder: sortOrder
            )

        case .actions:
            let payload = WidgetActionsPayload(
                actions: [
                    .init(label: "触发同步", icon: "arrow.triangle.2.circlepath", actionId: nil, url: nil, method: "POST", confirm: true, style: "primary"),
                    .init(label: "打开看板", icon: "sparkles", actionId: nil, url: "https://app.example.com/dashboard", method: "GET", confirm: false, style: "default")
                ]
            )
            return CloudWidget(
                id: "widget.sample.actions",
                title: "常用工具",
                subtitle: "一键触达",
                template: .actions,
                size: .medium,
                payloadJSON: json(payload),
                accentHex: "#0D9488",
                iconSymbol: "bolt.fill",
                jumpURL: "",
                sortOrder: sortOrder
            )
        }
    }

    static func presetSamples() -> [CloudWidget] {
        WidgetTemplate.allCases.enumerated().map { idx, tpl in
            sample(for: tpl, sortOrder: idx * 10)
        }
    }
}
