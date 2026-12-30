import Foundation
import SwiftData

// MARK: - 1. 细粒度硬件能力权限声明与持久化授权模型

/// 云壳 v3.0 原生硬件能力权限枚举（rawValue 严格对应 Manifest / 服务端声明）
enum CapabilityPermission: String, Codable, CaseIterable, Identifiable, Hashable {
    case calendarWrite = "calendar.write"
    case documentScan = "ocr"
    case speech = "speech"
    case location = "location"
    case barcodeBatch = "barcode.batch"
    case networkLan = "network.lan"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .calendarWrite: return "写入日历与提醒"
        case .documentScan: return "扫描文档与 OCR"
        case .speech: return "语音播报与语音识别"
        case .location: return "获取当前位置"
        case .barcodeBatch: return "连续扫描条码"
        case .networkLan: return "访问局域网接口"
        }
    }

    var iconName: String {
        switch self {
        case .calendarWrite: return "calendar.badge.plus"
        case .documentScan: return "doc.viewfinder.fill"
        case .speech: return "waveform.and.mic"
        case .location: return "location.fill"
        case .barcodeBatch: return "barcode.viewfinder"
        case .networkLan: return "wifi.router.fill"
        }
    }

    var riskDescription: String {
        switch self {
        case .calendarWrite:
            return "允许该应用向你的 iPhone 系统日历与提醒事项写入新日程或待办，请仅授予受信任的业务应用。"
        case .documentScan:
            return "允许调用相机扫描纸质文档并在本地离线进行中英文 OCR 识别，识别文本将返回给该应用。"
        case .speech:
            return "允许在后台播报语音提示，或调用麦克风进行实时语音转文字并将识别结果回传给该应用。"
        case .location:
            return "允许获取你当前的 GPS 经纬度与反地理编码地址信息，涉及个人位置隐私。"
        case .barcodeBatch:
            return "允许调用相机连续批量扫描多个二维码或条形码，并将批量结果传回该应用。"
        case .networkLan:
            return "允许向局域网私有 IP 或本地域名发起原生网络请求，请确保该应用来源可信。"
        }
    }
}

/// 权限授权持久化状态
enum PermissionGrantStatus: String, Codable, CaseIterable, Equatable {
    case always = "always"
    case denied = "denied"

    var displayName: String {
        switch self {
        case .always: return "始终允许"
        case .denied: return "已拒绝"
        }
    }
}

/// 单次权限弹窗用户决策
enum PermissionDecision: String, Codable, Equatable {
    case allowOnce
    case allowAlways
    case deny
}

/// 持久化记录每个应用对单项原生硬件能力的授权结果
@Model
final class AppPermissionGrant {
    @Attribute(.unique) var id: String
    var appId: String
    var appName: String
    var permissionRaw: String
    var statusRaw: String
    var updatedAt: Date

    static func makeId(appId: String, permission: CapabilityPermission) -> String {
        "\(appId)|\(permission.rawValue)"
    }

    init(
        appId: String,
        appName: String,
        permission: CapabilityPermission,
        status: PermissionGrantStatus,
        updatedAt: Date = Date()
    ) {
        self.id = Self.makeId(appId: appId, permission: permission)
        self.appId = appId
        self.appName = appName
        self.permissionRaw = permission.rawValue
        self.statusRaw = status.rawValue
        self.updatedAt = updatedAt
    }

    var permission: CapabilityPermission? {
        CapabilityPermission(rawValue: permissionRaw)
    }

    var status: PermissionGrantStatus {
        get { PermissionGrantStatus(rawValue: statusRaw) ?? .denied }
        set { statusRaw = newValue.rawValue }
    }
}

// MARK: - 2. SDUI 零前端声明式原生微应用协议（12 种原生组件 + 容错解码 + 3 套预置模板）

enum SDUIComponentType: String, Codable, CaseIterable {
    case header = "header"
    case metricGrid = "metricGrid"
    case chart = "chart"
    case list = "list"
    case text = "text"
    case markdown = "markdown"
    case divider = "divider"
    case input = "input"
    case toggle = "toggle"
    case picker = "picker"
    case button = "button"
    case spacer = "spacer"
}

struct SDUIMetricItem: Codable, Identifiable, Equatable {
    var id: String
    var label: String
    var value: String
    var delta: String?
    var trend: String? // "up" | "down" | "flat"
    var accentHex: String?
    var icon: String?

    init(
        id: String = UUID().uuidString,
        label: String,
        value: String,
        delta: String? = nil,
        trend: String? = nil,
        accentHex: String? = nil,
        icon: String? = nil
    ) {
        self.id = id
        self.label = label
        self.value = value
        self.delta = delta
        self.trend = trend
        self.accentHex = accentHex
        self.icon = icon
    }

    private enum CodingKeys: String, CodingKey {
        case id, label, value, delta, trend, accentHex, icon
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = (try? c.decode(String.self, forKey: .id)) ?? UUID().uuidString
        self.label = (try? c.decode(String.self, forKey: .label)) ?? ""
        if let strVal = try? c.decode(String.self, forKey: .value) {
            self.value = strVal
        } else if let numVal = try? c.decode(Double.self, forKey: .value) {
            self.value = String(format: "%g", numVal)
        } else {
            self.value = "—"
        }
        self.delta = try? c.decodeIfPresent(String.self, forKey: .delta)
        self.trend = try? c.decodeIfPresent(String.self, forKey: .trend)
        self.accentHex = try? c.decodeIfPresent(String.self, forKey: .accentHex)
        self.icon = try? c.decodeIfPresent(String.self, forKey: .icon)
    }
}

struct SDUIChartPoint: Codable, Identifiable, Equatable {
    var id: String
    var label: String
    var value: Double
    var series: String?

    init(
        id: String = UUID().uuidString,
        label: String,
        value: Double,
        series: String? = nil
    ) {
        self.id = id
        self.label = label
        self.value = value
        self.series = series
    }

    private enum CodingKeys: String, CodingKey {
        case id, label, value, series, x, y
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = (try? c.decode(String.self, forKey: .id)) ?? UUID().uuidString
        self.label = (try? c.decode(String.self, forKey: .label))
            ?? (try? c.decode(String.self, forKey: .x))
            ?? ""
        if let v = try? c.decode(Double.self, forKey: .value) {
            self.value = v
        } else if let v = try? c.decode(Double.self, forKey: .y) {
            self.value = v
        } else if let s = try? c.decode(String.self, forKey: .value), let parsed = Double(s) {
            self.value = parsed
        } else {
            self.value = 0
        }
        self.series = try? c.decodeIfPresent(String.self, forKey: .series)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(label, forKey: .label)
        try c.encode(value, forKey: .value)
        try c.encodeIfPresent(series, forKey: .series)
    }
}

struct SDUIListItem: Codable, Identifiable, Equatable {
    var id: String
    var title: String
    var subtitle: String?
    var badge: String?
    var accentHex: String?
    var icon: String?
    var url: String?
    var actionType: String?

    init(
        id: String = UUID().uuidString,
        title: String,
        subtitle: String? = nil,
        badge: String? = nil,
        accentHex: String? = nil,
        icon: String? = nil,
        url: String? = nil,
        actionType: String? = nil
    ) {
        self.id = id
        self.title = title
        self.subtitle = subtitle
        self.badge = badge
        self.accentHex = accentHex
        self.icon = icon
        self.url = url
        self.actionType = actionType
    }

    private enum CodingKeys: String, CodingKey {
        case id, title, subtitle, badge, accentHex, icon, url, actionType
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = (try? c.decode(String.self, forKey: .id)) ?? UUID().uuidString
        self.title = (try? c.decode(String.self, forKey: .title)) ?? ""
        self.subtitle = try? c.decodeIfPresent(String.self, forKey: .subtitle)
        self.badge = try? c.decodeIfPresent(String.self, forKey: .badge)
        self.accentHex = try? c.decodeIfPresent(String.self, forKey: .accentHex)
        self.icon = try? c.decodeIfPresent(String.self, forKey: .icon)
        self.url = try? c.decodeIfPresent(String.self, forKey: .url)
        self.actionType = try? c.decodeIfPresent(String.self, forKey: .actionType)
    }
}

/// SDUI 单个声明式组件（容错解码未知字段与异常类型，绝不因 JSON 扩展字段崩溃）
struct SDUIComponent: Codable, Identifiable, Equatable {
    var id: String
    var type: String // header|metricGrid|chart|list|text|markdown|divider|input|toggle|picker|button|spacer
    var key: String?
    var title: String?
    var subtitle: String?
    var text: String?
    var placeholder: String?
    var defaultValue: String?
    var defaultBool: Bool?
    var required: Bool?
    var multiline: Bool?
    var options: [String]?
    var accentHex: String?
    var icon: String?
    var style: String? // primary|danger|default
    var url: String?
    var method: String?
    var confirm: Bool?
    var actionType: String? // submit|webhook|openUrl|openApp|copy
    var metrics: [SDUIMetricItem]?
    var chartType: String? // line|bar|area
    var points: [SDUIChartPoint]?
    var items: [SDUIListItem]?

    var componentType: SDUIComponentType? {
        SDUIComponentType(rawValue: type)
    }

    init(
        id: String = UUID().uuidString,
        type: String,
        key: String? = nil,
        title: String? = nil,
        subtitle: String? = nil,
        text: String? = nil,
        placeholder: String? = nil,
        defaultValue: String? = nil,
        defaultBool: Bool? = nil,
        required: Bool? = nil,
        multiline: Bool? = nil,
        options: [String]? = nil,
        accentHex: String? = nil,
        icon: String? = nil,
        style: String? = nil,
        url: String? = nil,
        method: String? = nil,
        confirm: Bool? = nil,
        actionType: String? = nil,
        metrics: [SDUIMetricItem]? = nil,
        chartType: String? = nil,
        points: [SDUIChartPoint]? = nil,
        items: [SDUIListItem]? = nil
    ) {
        self.id = id
        self.type = type
        self.key = key
        self.title = title
        self.subtitle = subtitle
        self.text = text
        self.placeholder = placeholder
        self.defaultValue = defaultValue
        self.defaultBool = defaultBool
        self.required = required
        self.multiline = multiline
        self.options = options
        self.accentHex = accentHex
        self.icon = icon
        self.style = style
        self.url = url
        self.method = method
        self.confirm = confirm
        self.actionType = actionType
        self.metrics = metrics
        self.chartType = chartType
        self.points = points
        self.items = items
    }

    private enum CodingKeys: String, CodingKey {
        case id, type, key, title, subtitle, text, placeholder, defaultValue, defaultBool
        case required, multiline, options, accentHex, icon, style, url, method, confirm
        case actionType, metrics, chartType, points, items
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = (try? c.decode(String.self, forKey: .id)) ?? UUID().uuidString
        self.type = (try? c.decode(String.self, forKey: .type)) ?? "text"
        self.key = try? c.decodeIfPresent(String.self, forKey: .key)
        self.title = try? c.decodeIfPresent(String.self, forKey: .title)
        self.subtitle = try? c.decodeIfPresent(String.self, forKey: .subtitle)
        self.text = try? c.decodeIfPresent(String.self, forKey: .text)
        self.placeholder = try? c.decodeIfPresent(String.self, forKey: .placeholder)
        if let s = try? c.decodeIfPresent(String.self, forKey: .defaultValue) {
            self.defaultValue = s
        } else if let n = try? c.decodeIfPresent(Double.self, forKey: .defaultValue) {
            self.defaultValue = String(format: "%g", n)
        } else {
            self.defaultValue = nil
        }
        self.defaultBool = try? c.decodeIfPresent(Bool.self, forKey: .defaultBool)
        self.required = try? c.decodeIfPresent(Bool.self, forKey: .required)
        self.multiline = try? c.decodeIfPresent(Bool.self, forKey: .multiline)
        self.options = try? c.decodeIfPresent([String].self, forKey: .options)
        self.accentHex = try? c.decodeIfPresent(String.self, forKey: .accentHex)
        self.icon = try? c.decodeIfPresent(String.self, forKey: .icon)
        self.style = try? c.decodeIfPresent(String.self, forKey: .style)
        self.url = try? c.decodeIfPresent(String.self, forKey: .url)
        self.method = try? c.decodeIfPresent(String.self, forKey: .method)
        self.confirm = try? c.decodeIfPresent(Bool.self, forKey: .confirm)
        self.actionType = try? c.decodeIfPresent(String.self, forKey: .actionType)
        self.metrics = try? c.decodeIfPresent([SDUIMetricItem].self, forKey: .metrics)
        self.chartType = try? c.decodeIfPresent(String.self, forKey: .chartType)
        self.points = try? c.decodeIfPresent([SDUIChartPoint].self, forKey: .points)
        self.items = try? c.decodeIfPresent([SDUIListItem].self, forKey: .items)
    }
}

/// 顶层 SDUI 原生微应用页面 Schema
struct SDUIPageSchema: Codable, Equatable {
    var title: String?
    var subtitle: String?
    var accentHex: String?
    var refreshUrl: String?
    var submitUrl: String?
    var submitMethod: String?
    var submitLabel: String?
    var components: [SDUIComponent]

    init(
        title: String? = nil,
        subtitle: String? = nil,
        accentHex: String? = "#0284C7",
        refreshUrl: String? = nil,
        submitUrl: String? = nil,
        submitMethod: String? = "POST",
        submitLabel: String? = "提交保存",
        components: [SDUIComponent] = []
    ) {
        self.title = title
        self.subtitle = subtitle
        self.accentHex = accentHex
        self.refreshUrl = refreshUrl
        self.submitUrl = submitUrl
        self.submitMethod = submitMethod
        self.submitLabel = submitLabel
        self.components = components
    }

    private enum CodingKeys: String, CodingKey {
        case title, subtitle, accentHex, refreshUrl, submitUrl, submitMethod, submitLabel, components
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.title = try? c.decodeIfPresent(String.self, forKey: .title)
        self.subtitle = try? c.decodeIfPresent(String.self, forKey: .subtitle)
        self.accentHex = try? c.decodeIfPresent(String.self, forKey: .accentHex)
        self.refreshUrl = try? c.decodeIfPresent(String.self, forKey: .refreshUrl)
        self.submitUrl = try? c.decodeIfPresent(String.self, forKey: .submitUrl)
        self.submitMethod = try? c.decodeIfPresent(String.self, forKey: .submitMethod)
        self.submitLabel = try? c.decodeIfPresent(String.self, forKey: .submitLabel)
        self.components = (try? c.decode([SDUIComponent].self, forKey: .components)) ?? []
    }

    static func decode(from jsonString: String?) -> SDUIPageSchema? {
        guard let raw = jsonString, let data = raw.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(SDUIPageSchema.self, from: data)
    }

    func toJSONString(pretty: Bool = true) -> String {
        let encoder = JSONEncoder()
        if pretty {
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        } else {
            encoder.outputFormatting = [.withoutEscapingSlashes]
        }
        guard let data = try? encoder.encode(self),
              let str = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return str
    }

    /// 内置 3 套开箱原生微应用模板（金融每日复盘表单 + 走势图、项目商机跟进单、快速运维巡检单）
    static func presetSamples() -> [SDUIPageSchema] {
        [
            // 1. 金融每日复盘记录表单 + 走势图
            SDUIPageSchema(
                title: "金融每日复盘台",
                subtitle: "收盘收益曲线与纪律复盘记录",
                accentHex: "#0284C7",
                submitUrl: "",
                submitMethod: "POST",
                submitLabel: "提交今日复盘",
                components: [
                    SDUIComponent(
                        id: "fin_hdr",
                        type: "header",
                        title: "收盘资金曲线复盘",
                        subtitle: "结合近 7 日净值走势，记录今日交易心态与明日计划",
                        accentHex: "#0284C7",
                        icon: "chart.line.uptrend.xyaxis"
                    ),
                    SDUIComponent(
                        id: "fin_metrics",
                        type: "metricGrid",
                        metrics: [
                            SDUIMetricItem(id: "m1", label: "当日盈亏", value: "+2.18%", delta: "+¥4,620", trend: "up", accentHex: "#059669", icon: "arrow.up.right"),
                            SDUIMetricItem(id: "m2", label: "本月累计", value: "+9.45%", delta: "跑赢沪深300", trend: "up", accentHex: "#0284C7", icon: "chart.bar.fill"),
                            SDUIMetricItem(id: "m3", label: "当前仓位", value: "68%", delta: "均衡防守", trend: "flat", accentHex: "#6366F1", icon: "gauge.with.dots.needle.67percent"),
                            SDUIMetricItem(id: "m4", label: "情绪评分", value: "82", delta: "偏强", trend: "up", accentHex: "#D97706", icon: "flame.fill")
                        ]
                    ),
                    SDUIComponent(
                        id: "fin_chart",
                        type: "chart",
                        title: "近 7 日组合净值走势",
                        accentHex: "#0284C7",
                        chartType: "area",
                        points: [
                            SDUIChartPoint(id: "p1", label: "周一", value: 1.012),
                            SDUIChartPoint(id: "p2", label: "周二", value: 1.028),
                            SDUIChartPoint(id: "p3", label: "周三", value: 1.019),
                            SDUIChartPoint(id: "p4", label: "周四", value: 1.046),
                            SDUIChartPoint(id: "p5", label: "周五", value: 1.063),
                            SDUIChartPoint(id: "p6", label: "今日", value: 1.086)
                        ]
                    ),
                    SDUIComponent(id: "fin_div", type: "divider"),
                    SDUIComponent(
                        id: "fin_mood",
                        type: "picker",
                        key: "market_regime",
                        title: "今日市场风格判断",
                        defaultValue: "主线轮动",
                        options: ["全面普涨", "主线轮动", "高位分歧", "弱势防守"]
                    ),
                    SDUIComponent(
                        id: "fin_discipline",
                        type: "toggle",
                        key: "followed_discipline",
                        title: "严格执行止盈止损纪律",
                        defaultBool: true
                    ),
                    SDUIComponent(
                        id: "fin_note",
                        type: "input",
                        key: "review_summary",
                        title: "复盘笔记与明日观察标的",
                        placeholder: "记录关键买卖点、情绪周期变化与次日计划...",
                        required: true,
                        multiline: true
                    ),
                    SDUIComponent(
                        id: "fin_btn",
                        type: "button",
                        title: "保存并推送复盘记录",
                        icon: "paperplane.fill",
                        style: "primary",
                        actionType: "submit"
                    )
                ]
            ),

            // 2. 项目商机跟进单
            SDUIPageSchema(
                title: "项目商机跟进单",
                subtitle: "重点客户需求与项目进度快速建档研判",
                accentHex: "#312E81",
                submitUrl: "",
                submitMethod: "POST",
                submitLabel: "提交跟进结论",
                components: [
                    SDUIComponent(
                        id: "prj_hdr",
                        type: "header",
                        title: "重点项目进展研判",
                        subtitle: "快速登记项目名称、预算规模与下一步执行动作",
                        accentHex: "#312E81",
                        icon: "briefcase.fill"
                    ),
                    SDUIComponent(
                        id: "prj_list",
                        type: "list",
                        title: "近期重点项目速览",
                        items: [
                            SDUIListItem(id: "p1", title: "企业级数据中台一期建设", subtitle: "预计下周评审 · 技术方案就绪", badge: "高优先", accentHex: "#059669", icon: "cylinder.split.1x2.fill"),
                            SDUIListItem(id: "p2", title: "云原生微服务观测平台升级", subtitle: "性能压测阶段 · 本月上线", badge: "重点跟进", accentHex: "#D97706", icon: "waveform.path.ecg")
                        ]
                    ),
                    SDUIComponent(id: "prj_div", type: "divider"),
                    SDUIComponent(
                        id: "prj_name",
                        type: "input",
                        key: "project_name",
                        title: "项目名称",
                        placeholder: "请输入项目名称或编号",
                        required: true
                    ),
                    SDUIComponent(
                        id: "prj_budget",
                        type: "input",
                        key: "budget_wan",
                        title: "预算规模（万元）",
                        placeholder: "例如 120"
                    ),
                    SDUIComponent(
                        id: "prj_stage",
                        type: "picker",
                        key: "follow_stage",
                        title: "跟进优先级",
                        defaultValue: "A级-立即推进",
                        options: ["A级-立即推进", "B级-持续跟进", "C级-归档观察"]
                    ),
                    SDUIComponent(
                        id: "prj_onsite",
                        type: "toggle",
                        key: "need_onsite",
                        title: "需安排专项评审与现场对接",
                        defaultBool: true
                    ),
                    SDUIComponent(
                        id: "prj_remark",
                        type: "input",
                        key: "action_plan",
                        title: "关键风险与下一步动作",
                        placeholder: "写明核心需求、关键干系人或技术方案切入点...",
                        multiline: true
                    ),
                    SDUIComponent(
                        id: "prj_submit",
                        type: "button",
                        title: "归档项目跟进单",
                        icon: "checkmark.seal.fill",
                        style: "primary",
                        actionType: "submit"
                    )
                ]
            ),

            // 3. 快速运维巡检单
            SDUIPageSchema(
                title: "快速运维巡检单",
                subtitle: "集群健康度核验与一键值班交接",
                accentHex: "#059669",
                submitUrl: "",
                submitMethod: "POST",
                submitLabel: "提交巡检报告",
                components: [
                    SDUIComponent(
                        id: "ops_hdr",
                        type: "header",
                        title: "私有云节点巡检看板",
                        subtitle: "核对服务存活、备份状态与异常告警闭环",
                        accentHex: "#059669",
                        icon: "server.rack"
                    ),
                    SDUIComponent(
                        id: "ops_metrics",
                        type: "metricGrid",
                        metrics: [
                            SDUIMetricItem(id: "om1", label: "在线节点", value: "4 / 4", delta: "全部健康", trend: "up", accentHex: "#059669", icon: "checkmark.shield.fill"),
                            SDUIMetricItem(id: "om2", label: "平均延迟", value: "36 ms", delta: "-4 ms", trend: "up", accentHex: "#0284C7", icon: "bolt.fill")
                        ]
                    ),
                    SDUIComponent(
                        id: "ops_chart",
                        type: "chart",
                        title: "近 6 小时 API 响应耗时 (ms)",
                        accentHex: "#059669",
                        chartType: "bar",
                        points: [
                            SDUIChartPoint(id: "op1", label: "08:00", value: 41),
                            SDUIChartPoint(id: "op2", label: "10:00", value: 38),
                            SDUIChartPoint(id: "op3", label: "12:00", value: 52),
                            SDUIChartPoint(id: "op4", label: "14:00", value: 35),
                            SDUIChartPoint(id: "op5", label: "16:00", value: 39),
                            SDUIChartPoint(id: "op6", label: "18:00", value: 33)
                        ]
                    ),
                    SDUIComponent(
                        id: "ops_node",
                        type: "picker",
                        key: "target_cluster",
                        title: "巡检集群",
                        defaultValue: "主集群 (Production)",
                        options: ["主集群 (Production)", "灾备节点 (Standby)", "家庭 NAS (LAN)"]
                    ),
                    SDUIComponent(
                        id: "ops_backup",
                        type: "toggle",
                        key: "backup_verified",
                        title: "数据库与配置快照校验正常",
                        defaultBool: true
                    ),
                    SDUIComponent(
                        id: "ops_ssl",
                        type: "toggle",
                        key: "ssl_valid",
                        title: "HTTPS 证书有效期大于 15 天",
                        defaultBool: true
                    ),
                    SDUIComponent(
                        id: "ops_note",
                        type: "input",
                        key: "ops_notes",
                        title: "异常处理与值班备注",
                        placeholder: "无异常可留空，有故障请填写处理结果...",
                        multiline: true
                    ),
                    SDUIComponent(
                        id: "ops_submit",
                        type: "button",
                        title: "签核并上报巡检单",
                        icon: "checkmark.circle.fill",
                        style: "primary",
                        confirm: true,
                        actionType: "submit"
                    )
                ]
            )
        ]
    }
}

// MARK: - 3. CloudFlow 自动化流模型（SwiftData 本地缓存 + 服务端 DTO）

@Model
final class CloudFlowRule {
    @Attribute(.unique) var id: String
    var name: String
    var desc: String = ""
    var triggerType: String = "webhook" // webhook | schedule | event | manual
    var triggerConfigJSON: String = "{}"
    var actionsJSON: String = "[]"
    var hookToken: String = ""
    var cooldownSeconds: Int = 0
    var isEnabled: Bool = true
    var runCount: Int = 0
    var lastRunAt: Date? = nil
    var updatedAt: Date = Date()

    init(
        id: String = UUID().uuidString,
        name: String,
        desc: String = "",
        triggerType: String = "webhook",
        triggerConfigJSON: String = "{}",
        actionsJSON: String = "[]",
        hookToken: String = "",
        cooldownSeconds: Int = 0,
        isEnabled: Bool = true,
        runCount: Int = 0,
        lastRunAt: Date? = nil,
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.desc = desc
        self.triggerType = triggerType
        self.triggerConfigJSON = triggerConfigJSON
        self.actionsJSON = actionsJSON
        self.hookToken = hookToken
        self.cooldownSeconds = cooldownSeconds
        self.isEnabled = isEnabled
        self.runCount = runCount
        self.lastRunAt = lastRunAt
        self.updatedAt = updatedAt
    }
}

/// CloudFlow 服务端流定义 DTO
struct CloudFlowDTO: Codable, Identifiable, Equatable {
    let id: String
    let name: String
    let desc: String
    let triggerType: String
    let triggerConfigJSON: String
    let actionsJSON: String
    let hookToken: String
    let webhookURL: String?
    let cooldownSeconds: Int
    let isEnabled: Bool
    let runCount: Int
    let lastRunAt: String?
    let updatedAt: String?

    private enum CodingKeys: String, CodingKey {
        case id, name, desc, description, triggerType, triggerConfig, triggerConfigJSON
        case actions, actionsJSON, hookToken, webhookURL, webhookUrl
        case cooldownSeconds, isEnabled, runCount, lastRunAt, updatedAt
    }

    init(
        id: String,
        name: String,
        desc: String = "",
        triggerType: String = "webhook",
        triggerConfigJSON: String = "{}",
        actionsJSON: String = "[]",
        hookToken: String = "",
        webhookURL: String? = nil,
        cooldownSeconds: Int = 0,
        isEnabled: Bool = true,
        runCount: Int = 0,
        lastRunAt: String? = nil,
        updatedAt: String? = nil
    ) {
        self.id = id
        self.name = name
        self.desc = desc
        self.triggerType = triggerType
        self.triggerConfigJSON = triggerConfigJSON
        self.actionsJSON = actionsJSON
        self.hookToken = hookToken
        self.webhookURL = webhookURL
        self.cooldownSeconds = cooldownSeconds
        self.isEnabled = isEnabled
        self.runCount = runCount
        self.lastRunAt = lastRunAt
        self.updatedAt = updatedAt
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = (try? c.decode(String.self, forKey: .id)) ?? UUID().uuidString
        self.name = (try? c.decode(String.self, forKey: .name)) ?? "未命名自动化流"
        self.desc = (try? c.decode(String.self, forKey: .desc))
            ?? (try? c.decode(String.self, forKey: .description))
            ?? ""
        self.triggerType = (try? c.decode(String.self, forKey: .triggerType)) ?? "webhook"
        if let raw = try? c.decode(RawJSONValue.self, forKey: .triggerConfig) {
            self.triggerConfigJSON = raw.rawJSON
        } else if let str = try? c.decode(String.self, forKey: .triggerConfigJSON) {
            self.triggerConfigJSON = str
        } else {
            self.triggerConfigJSON = "{}"
        }
        if let raw = try? c.decode(RawJSONValue.self, forKey: .actions) {
            self.actionsJSON = raw.rawJSON
        } else if let str = try? c.decode(String.self, forKey: .actionsJSON) {
            self.actionsJSON = str
        } else {
            self.actionsJSON = "[]"
        }
        self.hookToken = (try? c.decode(String.self, forKey: .hookToken)) ?? ""
        self.webhookURL = (try? c.decodeIfPresent(String.self, forKey: .webhookURL))
            ?? (try? c.decodeIfPresent(String.self, forKey: .webhookUrl))
        self.cooldownSeconds = (try? c.decode(Int.self, forKey: .cooldownSeconds)) ?? 0
        self.isEnabled = (try? c.decode(Bool.self, forKey: .isEnabled)) ?? true
        self.runCount = (try? c.decode(Int.self, forKey: .runCount)) ?? 0
        self.lastRunAt = try? c.decodeIfPresent(String.self, forKey: .lastRunAt)
        self.updatedAt = try? c.decodeIfPresent(String.self, forKey: .updatedAt)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encode(desc, forKey: .desc)
        try c.encode(triggerType, forKey: .triggerType)
        try c.encode(triggerConfigJSON, forKey: .triggerConfigJSON)
        try c.encode(actionsJSON, forKey: .actionsJSON)
        try c.encode(hookToken, forKey: .hookToken)
        try c.encodeIfPresent(webhookURL, forKey: .webhookURL)
        try c.encode(cooldownSeconds, forKey: .cooldownSeconds)
        try c.encode(isEnabled, forKey: .isEnabled)
        try c.encode(runCount, forKey: .runCount)
        try c.encodeIfPresent(lastRunAt, forKey: .lastRunAt)
        try c.encodeIfPresent(updatedAt, forKey: .updatedAt)
    }
}

/// 创建/更新 CloudFlow 请求体
struct CloudFlowUpsertRequest {
    var id: String? = nil
    var name: String
    var desc: String = ""
    var triggerType: String = "webhook"
    var triggerConfigJSON: String = "{}"
    var actionsJSON: String = "[]"
    var cooldownSeconds: Int = 0
    var isEnabled: Bool = true
}

/// CloudFlow 单次执行记录 DTO
struct CloudFlowRunDTO: Codable, Identifiable, Equatable {
    let id: String
    let flowId: String
    let flowName: String?
    let status: String // "success" | "failed" | "skipped" | "running"
    let triggerSource: String?
    let inputJSON: String?
    let outputJSON: String?
    let summary: String?
    let error: String?
    let durationMs: Int?
    let createdAt: String?

    private enum CodingKeys: String, CodingKey {
        case id, flowId, flowName, status, triggerSource, input, inputJSON, output, outputJSON
        case result, summary, error, durationMs, createdAt
    }

    init(
        id: String = UUID().uuidString,
        flowId: String,
        flowName: String? = nil,
        status: String = "success",
        triggerSource: String? = nil,
        inputJSON: String? = nil,
        outputJSON: String? = nil,
        summary: String? = nil,
        error: String? = nil,
        durationMs: Int? = nil,
        createdAt: String? = nil
    ) {
        self.id = id
        self.flowId = flowId
        self.flowName = flowName
        self.status = status
        self.triggerSource = triggerSource
        self.inputJSON = inputJSON
        self.outputJSON = outputJSON
        self.summary = summary
        self.error = error
        self.durationMs = durationMs
        self.createdAt = createdAt
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        if let strId = try? c.decode(String.self, forKey: .id) {
            self.id = strId
        } else if let intId = try? c.decode(Int.self, forKey: .id) {
            self.id = String(intId)
        } else {
            self.id = UUID().uuidString
        }
        self.flowId = (try? c.decode(String.self, forKey: .flowId)) ?? ""
        self.flowName = try? c.decodeIfPresent(String.self, forKey: .flowName)
        self.status = (try? c.decode(String.self, forKey: .status)) ?? "success"
        self.triggerSource = try? c.decodeIfPresent(String.self, forKey: .triggerSource)
        if let raw = try? c.decode(RawJSONValue.self, forKey: .input) {
            self.inputJSON = raw.rawJSON
        } else {
            self.inputJSON = try? c.decodeIfPresent(String.self, forKey: .inputJSON)
        }
        if let raw = try? c.decode(RawJSONValue.self, forKey: .output) {
            self.outputJSON = raw.rawJSON
        } else if let raw = try? c.decode(RawJSONValue.self, forKey: .result) {
            self.outputJSON = raw.rawJSON
        } else {
            self.outputJSON = try? c.decodeIfPresent(String.self, forKey: .outputJSON)
        }
        self.summary = try? c.decodeIfPresent(String.self, forKey: .summary)
        self.error = try? c.decodeIfPresent(String.self, forKey: .error)
        self.durationMs = try? c.decodeIfPresent(Int.self, forKey: .durationMs)
        self.createdAt = try? c.decodeIfPresent(String.self, forKey: .createdAt)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(flowId, forKey: .flowId)
        try c.encodeIfPresent(flowName, forKey: .flowName)
        try c.encode(status, forKey: .status)
        try c.encodeIfPresent(triggerSource, forKey: .triggerSource)
        try c.encodeIfPresent(inputJSON, forKey: .inputJSON)
        try c.encodeIfPresent(outputJSON, forKey: .outputJSON)
        try c.encodeIfPresent(summary, forKey: .summary)
        try c.encodeIfPresent(error, forKey: .error)
        try c.encodeIfPresent(durationMs, forKey: .durationMs)
        try c.encodeIfPresent(createdAt, forKey: .createdAt)
    }
}

/// 服务端自动化流经 SSE 下发到 iOS 客户端执行的端侧动作 DTO（如语音预警播报、打开应用、事件广播等）
struct CloudFlowClientActionDTO: Codable, Identifiable, Equatable {
    let id: String
    let flowId: String?
    let flowName: String?
    let actionType: String // speak | notify | openApp | openUrl | busEmit | calendar | reminder | haptic
    let title: String?
    let text: String?
    let url: String?
    let appId: String?
    let event: String?
    let payloadJSON: String?
    let createdAt: String?

    private enum CodingKeys: String, CodingKey {
        case id, flowId, flowName, actionType, type, action, title, text, message, body
        case url, jumpUrl, appId, event, payload, payloadJSON, createdAt
    }

    init(
        id: String = UUID().uuidString,
        flowId: String? = nil,
        flowName: String? = nil,
        actionType: String,
        title: String? = nil,
        text: String? = nil,
        url: String? = nil,
        appId: String? = nil,
        event: String? = nil,
        payloadJSON: String? = nil,
        createdAt: String? = nil
    ) {
        self.id = id
        self.flowId = flowId
        self.flowName = flowName
        self.actionType = actionType
        self.title = title
        self.text = text
        self.url = url
        self.appId = appId
        self.event = event
        self.payloadJSON = payloadJSON
        self.createdAt = createdAt
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = (try? c.decode(String.self, forKey: .id)) ?? UUID().uuidString
        self.flowId = try? c.decodeIfPresent(String.self, forKey: .flowId)
        self.flowName = try? c.decodeIfPresent(String.self, forKey: .flowName)
        self.actionType = (try? c.decode(String.self, forKey: .actionType))
            ?? (try? c.decode(String.self, forKey: .type))
            ?? (try? c.decode(String.self, forKey: .action))
            ?? "notify"
        self.title = try? c.decodeIfPresent(String.self, forKey: .title)
        self.text = (try? c.decodeIfPresent(String.self, forKey: .text))
            ?? (try? c.decodeIfPresent(String.self, forKey: .body))
            ?? (try? c.decodeIfPresent(String.self, forKey: .message))
        self.url = (try? c.decodeIfPresent(String.self, forKey: .url))
            ?? (try? c.decodeIfPresent(String.self, forKey: .jumpUrl))
        self.appId = try? c.decodeIfPresent(String.self, forKey: .appId)
        self.event = try? c.decodeIfPresent(String.self, forKey: .event)
        if let raw = try? c.decode(RawJSONValue.self, forKey: .payload) {
            self.payloadJSON = raw.rawJSON
        } else {
            self.payloadJSON = try? c.decodeIfPresent(String.self, forKey: .payloadJSON)
        }
        self.createdAt = try? c.decodeIfPresent(String.self, forKey: .createdAt)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encodeIfPresent(flowId, forKey: .flowId)
        try c.encodeIfPresent(flowName, forKey: .flowName)
        try c.encode(actionType, forKey: .actionType)
        try c.encodeIfPresent(title, forKey: .title)
        try c.encodeIfPresent(text, forKey: .text)
        try c.encodeIfPresent(url, forKey: .url)
        try c.encodeIfPresent(appId, forKey: .appId)
        try c.encodeIfPresent(event, forKey: .event)
        try c.encodeIfPresent(payloadJSON, forKey: .payloadJSON)
        try c.encodeIfPresent(createdAt, forKey: .createdAt)
    }
}

// MARK: - 4. Circle Store 私有小程序商店包 DTO

struct StorePackageDTO: Codable, Identifiable, Equatable {
    let id: String
    let name: String
    let subtitle: String?
    let description: String?
    let appKind: String // "miniapp" | "sdui" | "web"
    let version: String
    let author: String?
    let symbol: String?
    let accentHex: String?
    let category: String?
    let iconUrl: String?
    let zipUrl: String?
    let sha256: String?
    let sizeBytes: Int64?
    let entryUrl: String?
    let sduiSchemaJSON: String?
    let permissions: [String]
    let installCount: Int
    let changelog: String?
    let createdAt: String?
    let updatedAt: String?

    private enum CodingKeys: String, CodingKey {
        case id, name, subtitle, description, desc, packageKind, appKind, kind, version, author, authorName
        case iconSymbol, symbol, accentHex, themeColor, category, iconUrl, icon, zipUrl, offlineZipUrl
        case zipSha256, sha256, offlineSha256, zipSizeBytes, sizeBytes, entryUrl, entry, sduiSchema, sduiSchemaJSON
        case permissions, installCount, downloads, changelog, createdAt, updatedAt
    }

    init(
        id: String,
        name: String,
        subtitle: String? = nil,
        description: String? = nil,
        appKind: String = "miniapp",
        version: String = "1.0.0",
        author: String? = nil,
        symbol: String? = nil,
        accentHex: String? = nil,
        category: String? = nil,
        iconUrl: String? = nil,
        zipUrl: String? = nil,
        sha256: String? = nil,
        sizeBytes: Int64? = nil,
        entryUrl: String? = nil,
        sduiSchemaJSON: String? = nil,
        permissions: [String] = [],
        installCount: Int = 0,
        changelog: String? = nil,
        createdAt: String? = nil,
        updatedAt: String? = nil
    ) {
        self.id = id
        self.name = name
        self.subtitle = subtitle
        self.description = description
        self.appKind = appKind
        self.version = version
        self.author = author
        self.symbol = symbol
        self.accentHex = accentHex
        self.category = category
        self.iconUrl = iconUrl
        self.zipUrl = zipUrl
        self.sha256 = sha256
        self.sizeBytes = sizeBytes
        self.entryUrl = entryUrl
        self.sduiSchemaJSON = sduiSchemaJSON
        self.permissions = permissions
        self.installCount = installCount
        self.changelog = changelog
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = (try? c.decode(String.self, forKey: .id)) ?? UUID().uuidString
        self.name = (try? c.decode(String.self, forKey: .name)) ?? "未命名应用包"
        self.subtitle = try? c.decodeIfPresent(String.self, forKey: .subtitle)
        self.description = (try? c.decodeIfPresent(String.self, forKey: .description))
            ?? (try? c.decodeIfPresent(String.self, forKey: .desc))
        self.appKind = (try? c.decode(String.self, forKey: .packageKind))
            ?? (try? c.decode(String.self, forKey: .appKind))
            ?? (try? c.decode(String.self, forKey: .kind))
            ?? "miniapp"
        self.version = (try? c.decode(String.self, forKey: .version)) ?? "1.0.0"
        self.author = (try? c.decodeIfPresent(String.self, forKey: .author))
            ?? (try? c.decodeIfPresent(String.self, forKey: .authorName))
        self.symbol = (try? c.decodeIfPresent(String.self, forKey: .iconSymbol))
            ?? (try? c.decodeIfPresent(String.self, forKey: .symbol))
        self.accentHex = (try? c.decodeIfPresent(String.self, forKey: .accentHex))
            ?? (try? c.decodeIfPresent(String.self, forKey: .themeColor))
        self.category = try? c.decodeIfPresent(String.self, forKey: .category)
        self.iconUrl = (try? c.decodeIfPresent(String.self, forKey: .iconUrl))
            ?? (try? c.decodeIfPresent(String.self, forKey: .icon))
        self.zipUrl = (try? c.decodeIfPresent(String.self, forKey: .zipUrl))
            ?? (try? c.decodeIfPresent(String.self, forKey: .offlineZipUrl))
        self.sha256 = (try? c.decodeIfPresent(String.self, forKey: .zipSha256))
            ?? (try? c.decodeIfPresent(String.self, forKey: .sha256))
            ?? (try? c.decodeIfPresent(String.self, forKey: .offlineSha256))
        self.sizeBytes = (try? c.decodeIfPresent(Int64.self, forKey: .zipSizeBytes))
            ?? (try? c.decodeIfPresent(Int64.self, forKey: .sizeBytes))
        self.entryUrl = (try? c.decodeIfPresent(String.self, forKey: .entryUrl))
            ?? (try? c.decodeIfPresent(String.self, forKey: .entry))
        if let raw = try? c.decode(RawJSONValue.self, forKey: .sduiSchema) {
            self.sduiSchemaJSON = raw.rawJSON
        } else {
            self.sduiSchemaJSON = try? c.decodeIfPresent(String.self, forKey: .sduiSchemaJSON)
        }
        self.permissions = (try? c.decode([String].self, forKey: .permissions)) ?? []
        self.installCount = (try? c.decode(Int.self, forKey: .installCount))
            ?? (try? c.decode(Int.self, forKey: .downloads))
            ?? 0
        self.changelog = try? c.decodeIfPresent(String.self, forKey: .changelog)
        self.createdAt = try? c.decodeIfPresent(String.self, forKey: .createdAt)
        self.updatedAt = try? c.decodeIfPresent(String.self, forKey: .updatedAt)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encodeIfPresent(subtitle, forKey: .subtitle)
        try c.encodeIfPresent(description, forKey: .description)
        try c.encode(appKind, forKey: .appKind)
        try c.encode(version, forKey: .version)
        try c.encodeIfPresent(author, forKey: .author)
        try c.encodeIfPresent(symbol, forKey: .symbol)
        try c.encodeIfPresent(accentHex, forKey: .accentHex)
        try c.encodeIfPresent(category, forKey: .category)
        try c.encodeIfPresent(iconUrl, forKey: .iconUrl)
        try c.encodeIfPresent(zipUrl, forKey: .zipUrl)
        try c.encodeIfPresent(sha256, forKey: .sha256)
        try c.encodeIfPresent(sizeBytes, forKey: .sizeBytes)
        try c.encodeIfPresent(entryUrl, forKey: .entryUrl)
        try c.encodeIfPresent(sduiSchemaJSON, forKey: .sduiSchemaJSON)
        try c.encode(permissions, forKey: .permissions)
        try c.encode(installCount, forKey: .installCount)
        try c.encodeIfPresent(changelog, forKey: .changelog)
        try c.encodeIfPresent(createdAt, forKey: .createdAt)
        try c.encodeIfPresent(updatedAt, forKey: .updatedAt)
    }
}

/// Circle Store 上传 ZIP 返回结构
struct StoreUploadZipResultDTO: Codable, Equatable {
    let ok: Bool?
    let zipUrl: String
    let sha256: String
    let sizeBytes: Int64?
    let filename: String?

    private enum CodingKeys: String, CodingKey {
        case ok, zipUrl, url, sha256, sizeBytes, filename
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.ok = try? c.decodeIfPresent(Bool.self, forKey: .ok)
        self.zipUrl = (try? c.decode(String.self, forKey: .zipUrl))
            ?? (try? c.decode(String.self, forKey: .url))
            ?? ""
        self.sha256 = (try? c.decode(String.self, forKey: .sha256)) ?? ""
        self.sizeBytes = try? c.decodeIfPresent(Int64.self, forKey: .sizeBytes)
        self.filename = try? c.decodeIfPresent(String.self, forKey: .filename)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(ok, forKey: .ok)
        try c.encode(zipUrl, forKey: .zipUrl)
        try c.encode(sha256, forKey: .sha256)
        try c.encodeIfPresent(sizeBytes, forKey: .sizeBytes)
        try c.encodeIfPresent(filename, forKey: .filename)
    }
}

/// Circle Store 发布包请求体
struct StorePackagePublishRequest {
    var id: String? = nil
    var name: String
    var subtitle: String = ""
    var description: String = ""
    var appKind: String = CloudAppKind.miniapp.rawValue
    var version: String = "1.0.0"
    var symbol: String = "shippingbox.fill"
    var accentHex: String = "#0284C7"
    var category: String = "小程序"
    var zipUrl: String? = nil
    var sha256: String? = nil
    var sizeBytes: Int64? = nil
    var entryUrl: String? = nil
    var sduiSchemaJSON: String? = nil
    var permissions: [String] = []
    var changelog: String = ""
}

/// Circle Store 安装响应 DTO
struct StoreInstallResultDTO: Codable {
    let ok: Bool?
    let package: StorePackageDTO?
    let app: CloudServerAppDTO?
    let installCount: Int?
}

// MARK: - 5. 离线小程序版本安装历史与回滚记录（SwiftData）

@Model
final class OfflineReleaseRecord {
    @Attribute(.unique) var id: String
    var appId: String = ""
    var bundleKey: String
    var version: String
    var sha256: String = ""
    var fileCount: Int = 0
    var totalBytes: Int64 = 0
    var sourceURL: String = ""
    var installedAt: Date = Date()

    init(
        id: String = UUID().uuidString,
        appId: String = "",
        bundleKey: String,
        version: String,
        sha256: String = "",
        fileCount: Int = 0,
        totalBytes: Int64 = 0,
        sourceURL: String = "",
        installedAt: Date = Date()
    ) {
        self.id = id
        self.appId = appId
        self.bundleKey = bundleKey
        self.version = version
        self.sha256 = sha256
        self.fileCount = fileCount
        self.totalBytes = totalBytes
        self.sourceURL = sourceURL
        self.installedAt = installedAt
    }

    var formattedSize: String {
        ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file)
    }
}
