import SwiftUI

/// 丰富分类应用图标库选择器
/// 支持：108+ 场景分类矢量图标（支持中英文关键词搜索）、1–2 汉字/Emoji 印章微标、16 款渐变配色、以及自定义网络图标 URL
struct IconPickerSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.cloudDockTheme) private var cloudTheme

    @Binding var symbolName: String
    @Binding var accentHex: String
    @Binding var iconURL: String

    enum Tab: String, CaseIterable {
        case symbols = "矢量图标"
        case text = "汉字 / Emoji"
        case remote = "网络图标"
    }

    @State private var tab: Tab = .symbols
    @State private var selectedCategoryId: String = "all"
    @State private var searchQuery: String = ""
    @State private var customTextInput: String = ""

    private let gridColumns = [
        GridItem(.adaptive(minimum: 48, maximum: 56), spacing: 10)
    ]

    /// 中英文图标关键词映射字典
    private static let zhKeywordMap: [String: [String]] = [
        "金融": ["chart", "yen", "dollar", "creditcard", "banknote", "wallet", "building.columns", "percent", "waveform"],
        "股票": ["chart.line", "chart.xyaxis", "chart.bar", "waveform.path.ecg", "yensign", "dollarsign"],
        "行情": ["chart", "waveform", "gauge", "flame", "bolt"],
        "舆情": ["waveform.path.ecg", "megaphone", "newspaper", "bubble", "antenna", "magnifyingglass"],
        "商机": ["antenna", "megaphone", "doc.text.magnifyingglass", "briefcase", "checklist", "bell"],
        "雷达": ["antenna", "location", "waveform", "gauge", "magnifyingglass"],
        "书": ["book", "books", "bookmark", "text.book", "newspaper"],
        "小说": ["book", "books", "text.book", "bookmark", "sparkles", "star"],
        "阅读": ["book", "books", "newspaper", "bookmark", "doc.richtext", "highlighter"],
        "消息": ["bell", "envelope", "bubble", "paperplane", "megaphone", "text.bubble"],
        "通知": ["bell", "megaphone", "envelope", "paperplane"],
        "聊天": ["bubble", "text.bubble", "mic", "paperplane"],
        "代码": ["chevron.left.forwardslash", "terminal", "cpu", "command", "wrench", "hammer"],
        "开发": ["chevron.left.forwardslash", "terminal", "cpu", "memorychip", "wrench", "hammer", "gearshape"],
        "服务器": ["server.rack", "cpu", "externaldrive", "cylinder", "network", "cube"],
        "云": ["cloud", "icloud", "globe", "network", "server.rack"],
        "设置": ["gearshape", "wrench", "hammer", "command", "slider"],
        "日历": ["calendar", "timer", "checklist"],
        "文档": ["doc", "note.text", "folder", "tray", "archivebox", "list.bullet.clipboard", "signature"],
        "笔记": ["note.text", "doc.text", "highlighter", "book", "bookmark"],
        "文件": ["folder", "doc", "tray", "archivebox", "externaldrive", "shippingbox"],
        "安全": ["shield", "lock", "key", "checkmark.seal"],
        "锁": ["lock", "key", "shield"],
        "密码": ["key", "lock", "shield"],
        "ai": ["sparkles", "wand.and.stars", "brain", "bolt", "cpu", "command"],
        "智能": ["sparkles", "brain", "wand.and.stars", "bolt", "cpu"],
        "搜索": ["magnifyingglass", "doc.text.magnifyingglass", "qrcode", "barcode"],
        "扫码": ["qrcode", "barcode", "camera"],
        "音乐": ["music", "headphones", "radio", "waveform"],
        "视频": ["play.rectangle", "film", "tv", "camera"],
        "图片": ["photo", "camera", "paintpalette"],
        "办公": ["briefcase", "building", "person.2", "person.3", "calendar", "checklist"],
        "团队": ["person.2", "person.3", "person.crop", "building"],
        "设备": ["iphone", "desktopcomputer", "cpu", "memorychip", "wifi"],
        "网络": ["network", "globe", "wifi", "antenna"],
        "定位": ["location", "map", "airplane", "car"],
        "地图": ["map", "location", "globe"],
        "购物": ["cart", "bag", "creditcard", "wallet"],
        "生活": ["house", "lightbulb", "sun", "moon", "heart", "car", "airplane"],
        "天气": ["sun", "moon", "cloud.sun", "thermometer"],
        "能源": ["bolt", "flame", "lightbulb", "gauge"],
        "效率": ["bolt", "timer", "checklist", "command", "sparkles"]
    ]

    private var filteredIcons: [String] {
        let pool: [String]
        if selectedCategoryId == "all" {
            pool = DesignTokens.symbolPresets
        } else {
            pool = DesignTokens.symbolCategories.first(where: { $0.id == selectedCategoryId })?.icons ?? []
        }
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return pool }

        var matchedKeywords: [String] = [q]
        for (zhKey, enTokens) in Self.zhKeywordMap {
            if zhKey.contains(q) || q.contains(zhKey) {
                matchedKeywords.append(contentsOf: enTokens)
            }
        }
        // 也匹配分类标题（例如搜「办公」「金融」「媒体」）
        let matchedCatIcons = Set(
            DesignTokens.symbolCategories
                .filter { $0.title.lowercased().contains(q) }
                .flatMap(\.icons)
        )

        return pool.filter { sym in
            let lowerSym = sym.lowercased()
            if matchedCatIcons.contains(sym) { return true }
            return matchedKeywords.contains(where: { lowerSym.contains($0) })
        }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 14) {
                // 顶部实时预览 + 16 色渐变条
                VStack(spacing: 12) {
                    AppGlyphBox(
                        iconURL: iconURL.isEmpty ? nil : iconURL,
                        symbolName: symbolName,
                        accentHex: accentHex,
                        size: 72,
                        cornerRadius: 20
                    )

                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 10) {
                            ForEach(DesignTokens.iconPresets, id: \.startHex) { preset in
                                Button {
                                    accentHex = preset.startHex
                                } label: {
                                    VStack(spacing: 3) {
                                        Circle()
                                            .fill(DesignTokens.gradient(for: preset.startHex))
                                            .frame(width: 30, height: 30)
                                            .overlay {
                                                if accentHex.lowercased() == preset.startHex.lowercased() {
                                                    Image(systemName: "checkmark")
                                                        .font(.system(size: 11, weight: .bold))
                                                        .foregroundStyle(.white)
                                                }
                                            }
                                        Text(preset.name)
                                            .font(.system(size: 9))
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.horizontal, 16)
                    }
                }
                .padding(.top, 10)

                Picker("图标类型", selection: $tab) {
                    ForEach(Tab.allCases, id: \.self) { t in
                        Text(t.rawValue).tag(t)
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 16)

                switch tab {
                case .symbols:
                    symbolsLibraryView
                case .text:
                    textStampView
                case .remote:
                    remoteURLView
                }
            }
            .cloudGlassForm(theme: cloudTheme)
            .navigationTitle("图标库")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                        .bold()
                }
            }
            .onAppear {
                if !iconURL.isEmpty {
                    tab = .remote
                } else if symbolName.hasPrefix("text:") {
                    tab = .text
                    customTextInput = String(symbolName.dropFirst(5))
                } else {
                    tab = .symbols
                }
            }
        }
    }

    private var symbolsLibraryView: some View {
        VStack(spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                TextField("搜中文或英文，如：金融 / 办公 / 阅读 / 云 / 代码", text: $searchQuery)
                    .font(.subheadline)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                if !searchQuery.isEmpty {
                    Button { searchQuery = "" } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(Color.primary.opacity(0.08), lineWidth: 0.8)
            )
            .padding(.horizontal, 16)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    categoryChip(id: "all", title: "全部 (\(DesignTokens.symbolPresets.count))")
                    ForEach(DesignTokens.symbolCategories) { cat in
                        categoryChip(id: cat.id, title: cat.title)
                    }
                }
                .padding(.horizontal, 16)
            }

            if filteredIcons.isEmpty {
                VStack(spacing: 8) {
                    Spacer()
                    Image(systemName: "magnifyingglass")
                        .font(.title2)
                        .foregroundStyle(.secondary)
                    Text("未找到匹配的图标，换个关键词试试")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .frame(maxWidth: .infinity)
            } else {
                ScrollView {
                    LazyVGrid(columns: gridColumns, spacing: 10) {
                        ForEach(filteredIcons, id: \.self) { sym in
                            let isSelected = iconURL.isEmpty && symbolName == sym
                            Button {
                                iconURL = ""
                                symbolName = sym
                            } label: {
                                Image(systemName: sym)
                                    .font(.system(size: 19, weight: .semibold))
                                    .foregroundStyle(isSelected ? .white : .primary)
                                    .frame(width: 48, height: 48)
                                    .background {
                                        if isSelected {
                                            RoundedRectangle(cornerRadius: 13, style: .continuous)
                                                .fill(DesignTokens.gradient(for: accentHex))
                                        } else {
                                            RoundedRectangle(cornerRadius: 13, style: .continuous)
                                                .fill(.ultraThinMaterial)
                                        }
                                    }
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 13, style: .continuous)
                                            .stroke(Color.primary.opacity(isSelected ? 0.25 : 0.08), lineWidth: 0.8)
                                    )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.bottom, 20)
                }
            }
        }
    }

    private var textStampView: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text("输入 1~2 个汉字、字母或 Emoji 制作专属印章图标")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                TextField("例如：烬 / 财 / AI / 🚀", text: $customTextInput)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .onChange(of: customTextInput) { _, val in
                        let clean = String(val.trimmingCharacters(in: .whitespacesAndNewlines).prefix(2))
                        if !clean.isEmpty {
                            iconURL = ""
                            symbolName = "text:\(clean)"
                        }
                    }

                Text("快捷印章")
                    .font(.caption.bold())
                    .foregroundStyle(.secondary)

                LazyVGrid(columns: gridColumns, spacing: 10) {
                    ForEach(DesignTokens.quickTextBadges, id: \.self) { badge in
                        let target = "text:\(badge)"
                        let isSelected = iconURL.isEmpty && symbolName == target
                        Button {
                            iconURL = ""
                            customTextInput = badge
                            symbolName = target
                        } label: {
                            Text(badge)
                                .font(.system(size: badge.count == 1 ? 20 : 15, weight: .bold, design: .serif))
                                .foregroundStyle(isSelected ? .white : .primary)
                                .frame(width: 48, height: 48)
                                .background {
                                    if isSelected {
                                        RoundedRectangle(cornerRadius: 13, style: .continuous)
                                            .fill(DesignTokens.gradient(for: accentHex))
                                    } else {
                                        RoundedRectangle(cornerRadius: 13, style: .continuous)
                                            .fill(.ultraThinMaterial)
                                    }
                                }
                                .overlay(
                                    RoundedRectangle(cornerRadius: 13, style: .continuous)
                                        .stroke(Color.primary.opacity(isSelected ? 0.25 : 0.08), lineWidth: 0.8)
                                )
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 20)
        }
    }

    private var remoteURLView: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("输入 PNG / SVG / Favicon 图片地址，留空则使用矢量或印章图标")
                .font(.caption)
                .foregroundStyle(.secondary)

            TextField("https://example.com/apple-touch-icon.png", text: $iconURL)
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .keyboardType(.URL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()

            if !iconURL.isEmpty {
                Button(role: .destructive) {
                    iconURL = ""
                    tab = .symbols
                } label: {
                    Label("清除网络图标", systemImage: "trash")
                        .font(.caption)
                }
            }

            Spacer()
        }
        .padding(.horizontal, 16)
    }

    private func categoryChip(id: String, title: String) -> some View {
        let active = selectedCategoryId == id
        return Button {
            withAnimation(.snappy(duration: 0.2)) {
                selectedCategoryId = id
            }
        } label: {
            Text(title)
                .font(.caption.bold())
                .foregroundStyle(active ? .white : .primary)
                .padding(.horizontal, 11)
                .padding(.vertical, 6)
                .background {
                    if active {
                        Capsule().fill(DesignTokens.nexusPrimaryGradient)
                    } else {
                        Capsule().fill(.ultraThinMaterial)
                    }
                }
        }
        .buttonStyle(.plain)
    }
}
