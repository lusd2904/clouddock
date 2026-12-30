import SwiftUI
import UIKit

struct SymbolCategory: Identifiable, Hashable {
    let id: String
    let title: String
    let icons: [String]
}

extension AppAppearanceMode {
    /// 与当前主题氛围严格配套的主操作按钮渐变（日出/夕阳暖色系不再强行出现赛博蓝紫）
    var primaryButtonGradient: LinearGradient {
        DesignTokens.primaryButtonGradient(for: self)
    }

    /// 首页小组件玻璃材质层级（实景壁纸下适度加深以保证文字高对比度）
    var widgetGlassMaterial: Material {
        wallpaperImageName != nil ? .thinMaterial : .ultraThinMaterial
    }
}

enum DesignTokens {
    // 品牌核心色系：赛博玻璃极光主题基准色
    static let auroraBlue = Color(hex: "#38BDF8")
    static let auroraCyan = Color(hex: "#00C3FF")
    static let auroraIndigo = Color(hex: "#6366F1")
    static let auroraViolet = Color(hex: "#A78BFA")
    static let runningMint = Color(hex: "#34D399")
    static let warningAmber = Color(hex: "#F59E0B")
    static let dangerCoral = Color(hex: "#F43F5E")

    // 标志性三色渐变发光标题色带（#38bdf8 -> #a78bfa -> #34d399）
    static let nexusTitleGradient = LinearGradient(
        colors: [Color(hex: "#38BDF8"), Color(hex: "#A78BFA"), Color(hex: "#34D399")],
        startPoint: .leading,
        endPoint: .trailing
    )

    // 标志性电光青到靛紫主按钮渐变（保留向后兼容）
    static let nexusPrimaryGradient = LinearGradient(
        colors: [Color(hex: "#00C3FF"), Color(hex: "#6366F1")],
        startPoint: .topLeading,
        endPoint: .bottomTrailing
    )

    /// 按主题自适应的主按钮/选中胶囊渐变
    static func primaryButtonGradient(for theme: AppAppearanceMode) -> LinearGradient {
        switch theme {
        case .light:
            return LinearGradient(
                colors: [Color(hex: "#0284C7"), Color(hex: "#4F46E5")],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        case .dark:
            return LinearGradient(
                colors: [Color(hex: "#00C3FF"), Color(hex: "#6366F1")],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        case .sunrise:
            return LinearGradient(
                colors: [Color(hex: "#EA580C"), Color(hex: "#F43F5E")],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        case .sunset:
            return LinearGradient(
                colors: [Color(hex: "#F97316"), Color(hex: "#BE185D")],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        case .snow:
            return LinearGradient(
                colors: [Color(hex: "#0284C7"), Color(hex: "#38BDF8")],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        }
    }

    // 圆角规范（Apple Continuous Squircle）
    static let appIconCornerRadius: CGFloat = 18
    static let miniIconCornerRadius: CGFloat = 12
    static let cardCornerRadius: CGFloat = 20
    static let dockCornerRadius: CGFloat = 24
    static let pillCornerRadius: CGFloat = 999

    // 布局尺寸
    static let railWidth: CGFloat = 56
    static let drawerWidth: CGFloat = 264
    static let bottomBarHeight: CGFloat = 48

    // 16 款精选渐变色板
    static let iconPresets: [(name: String, startHex: String, endHex: String)] = [
        ("极光天青", "#0284C7", "#38BDF8"),
        ("午夜靛蓝", "#312E81", "#6366F1"),
        ("绯红印章", "#991B1B", "#DC2626"),
        ("翡翠森林", "#059669", "#34D399"),
        ("落日珊瑚", "#E11D48", "#FB7185"),
        ("琥珀流光", "#D97706", "#FBBF24"),
        ("魅影紫罗", "#7C3AED", "#C084FC"),
        ("石墨极简", "#1E293B", "#475569"),
        ("碧海青翠", "#0D9488", "#2DD4BF"),
        ("皇家蔚蓝", "#1D4ED8", "#60A5FA"),
        ("赛博霓虹", "#00C3FF", "#6366F1"),
        ("樱花粉霞", "#DB2777", "#F472B6"),
        ("鎏金赤铜", "#B45309", "#F59E0B"),
        ("深海松石", "#0F766E", "#14B8A6"),
        ("暗夜星紫", "#4C1D95", "#8B5CF6"),
        ("经典黑曜", "#090D16", "#334155")
    ]

    // 6 大场景分类 · 108 枚精选矢量图标库
    static let symbolCategories: [SymbolCategory] = [
        SymbolCategory(id: "cloud", title: "云与开发", icons: [
            "cloud.fill", "server.rack", "externaldrive.fill", "externaldrive.badge.icloud",
            "terminal.fill", "chevron.left.forwardslash.chevron.right", "cpu.fill", "memorychip.fill",
            "network", "globe", "antenna.radiowaves.left.and.right", "wifi",
            "shippingbox.fill", "cube.fill", "cylinder.split.1x2.fill", "wrench.and.screwdriver.fill",
            "hammer.fill", "gearshape.2.fill"
        ]),
        SymbolCategory(id: "finance", title: "金融与数据", icons: [
            "chart.line.uptrend.xyaxis", "chart.bar.xaxis", "chart.pie.fill", "chart.xyaxis.line",
            "waveform.path.ecg", "yensign.circle.fill", "dollarsign.circle.fill", "creditcard.fill",
            "banknote.fill", "wallet.pass.fill", "building.columns.fill", "percent",
            "scale.3d", "gauge.with.needle.fill", "shield.lefthalf.filled", "lock.shield.fill",
            "exclamationmark.shield.fill", "checkmark.seal.fill"
        ]),
        SymbolCategory(id: "office", title: "办公与商业", icons: [
            "briefcase.fill", "building.2.fill", "doc.text.fill", "doc.richtext.fill",
            "folder.fill", "tray.full.fill", "archivebox.fill", "calendar",
            "checklist", "list.bullet.clipboard.fill", "signature", "person.2.fill",
            "person.3.fill", "person.crop.rectangle.stack.fill", "megaphone.fill", "bell.badge.fill",
            "envelope.fill", "paperplane.fill"
        ]),
        SymbolCategory(id: "ai", title: "AI 与效率", icons: [
            "sparkles", "wand.and.stars", "brain.head.profile", "bolt.fill",
            "bolt.horizontal.fill", "flame.fill", "magnifyingglass", "bubble.left.and.bubble.right.fill",
            "text.bubble.fill", "mic.fill", "waveform", "qrcode.viewfinder",
            "barcode.viewfinder", "doc.text.magnifyingglass", "note.text", "highlighter",
            "timer", "command"
        ]),
        SymbolCategory(id: "media", title: "阅读与影音", icons: [
            "book.closed.fill", "books.vertical.fill", "book.fill", "bookmark.fill",
            "newspaper.fill", "text.book.closed.fill", "headphones", "music.note",
            "music.note.list", "play.rectangle.fill", "film.fill", "tv.fill",
            "photo.on.rectangle.angled", "camera.fill", "paintpalette.fill", "gamecontroller.fill",
            "radio.fill", "star.fill"
        ]),
        SymbolCategory(id: "life", title: "生活与设备", icons: [
            "house.fill", "lightbulb.fill", "thermometer.medium", "sun.max.fill",
            "moon.stars.fill", "cloud.sun.fill", "map.fill", "location.fill",
            "car.fill", "airplane", "cart.fill", "bag.fill",
            "heart.fill", "cross.case.fill", "key.fill", "lock.fill",
            "iphone", "desktopcomputer"
        ])
    ]

    static var symbolPresets: [String] {
        symbolCategories.flatMap(\.icons)
    }

    static let quickTextBadges: [String] = [
        "烬", "云", "财", "标", "书", "记", "盘", "数",
        "码", "网", "信", "控", "AI", "BI", "OA", "NAS",
        "🚀", "⚡", "🔥", "📚", "💎", "🛰️", "🧠", "🛡️"
    ]

    static func gradient(for hex: String) -> LinearGradient {
        let base = Color(hex: hex)
        if let preset = iconPresets.first(where: { $0.startHex.lowercased() == hex.lowercased() }) {
            return LinearGradient(
                colors: [Color(hex: preset.startHex), Color(hex: preset.endHex)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        }
        return LinearGradient(
            colors: [base, base.opacity(0.72)],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }

    static func desktopBackground(theme: AppAppearanceMode = .light, isPaused: Bool = false) -> some View {
        CyberNexusBackground(theme: theme, showCyberParticles: true, isPaused: isPaused)
    }

    static var desktopBackground: some View {
        CyberNexusBackground(theme: .light, showCyberParticles: true)
    }

    static func glassPanelFill(for scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(hex: "#0F172A").opacity(0.62) : Color.white.opacity(0.72)
    }

    /// 首页小组件高可读性液态玻璃底色（提高实景壁纸下的不透明度至 0.36-0.44，保证高对比清晰）
    static func homeWidgetFill(for theme: AppAppearanceMode) -> Color {
        switch theme {
        case .light: return Color.white.opacity(0.36)
        case .sunrise: return Color.white.opacity(0.42)
        case .snow: return Color.white.opacity(0.44)
        case .sunset: return Color(hex: "#1A0D24").opacity(0.42)
        case .dark: return Color(hex: "#0B1224").opacity(0.38)
        }
    }

    /// 首页小组件精致亮边
    static func homeWidgetBorder(for theme: AppAppearanceMode) -> Color {
        theme.isDarkTheme ? Color.white.opacity(0.24) : Color.white.opacity(0.76)
    }

    /// 参考 iOS 系统设置的半透明分组卡片底色（通透又保证列表高对比可读）
    static func settingsRowBackground(for theme: AppAppearanceMode) -> some View {
        Rectangle()
            .fill(.thinMaterial)
            .overlay(
                theme.isDarkTheme
                    ? Color(hex: "#111827").opacity(0.34)
                    : Color.white.opacity(0.48)
            )
    }

    static func glassPanelBorder(for scheme: ColorScheme) -> Color {
        scheme == .dark ? Color.white.opacity(0.16) : Color(hex: "#0F172A").opacity(0.09)
    }

    static func glassPanelShadow(for scheme: ColorScheme) -> Color {
        scheme == .dark ? Color.black.opacity(0.34) : Color(hex: "#1F2687").opacity(0.11)
    }
}

extension Color {
    init(hex: String) {
        let cleaned = hex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        var int: UInt64 = 0
        Scanner(string: cleaned).scanHexInt64(&int)
        let r, g, b, a: UInt64
        switch cleaned.count {
        case 6:
            (r, g, b, a) = ((int >> 16) & 0xFF, (int >> 8) & 0xFF, int & 0xFF, 255)
        case 8:
            (r, g, b, a) = ((int >> 24) & 0xFF, (int >> 16) & 0xFF, (int >> 8) & 0xFF, int & 0xFF)
        default:
            (r, g, b, a) = (14, 165, 233, 255)
        }
        self.init(
            .sRGB,
            red: Double(r) / 255.0,
            green: Double(g) / 255.0,
            blue: Double(b) / 255.0,
            opacity: Double(a) / 255.0
        )
    }

    var isLightColor: Bool {
        let uiColor = UIColor(self)
        var r: CGFloat = 0
        var g: CGFloat = 0
        var b: CGFloat = 0
        var a: CGFloat = 0
        uiColor.getRed(&r, green: &g, blue: &b, alpha: &a)
        let luminance = 0.299 * r + 0.587 * g + 0.114 * b
        return luminance > 0.65
    }
}
