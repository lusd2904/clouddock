import AVFoundation
import SwiftData
import SwiftUI
import UIKit

/// 当前网页工具半屏毛玻璃面板（极简高频常用项 + 折叠更多工具）
struct CloudWingSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext

    let app: CloudApp
    var runtime: AppRuntimeState
    @ObservedObject var pool: WebViewPoolManager
    @ObservedObject var settings: AppSettings
    @ObservedObject var accountManager: CloudAccountManager

    let onRefresh: () -> Void
    let onCopyURL: () -> Void
    let onShareURL: () -> Void
    let onOpenDownloads: () -> Void
    let onOpenAI: () -> Void
    let onOpenReadLater: () -> Void
    let onOpenClipboard: () -> Void
    let onEditApp: () -> Void
    let onToast: (String) -> Void

    @StateObject private var speechReader = PageSpeechReader()
    @ObservedObject private var blockRuleStore = SiteElementBlockRuleStore.shared

    @State private var isExportingPDF: Bool = false
    @State private var isExportingImage: Bool = false
    @State private var isSavingArchive: Bool = false
    @State private var shareFileURL: URL? = nil
    @State private var showMoreTools: Bool = false

    private var theme: AppAppearanceMode { settings.appearanceMode }

    private var currentHost: String {
        URL(string: runtime.currentURL)?.host ?? app.displayHost
    }

    private var siteBlockedCount: Int {
        blockRuleStore.selectors(forHost: currentHost).count
    }

    private let profileSlots: [(id: String, name: String, icon: String)] = [
        ("default", "主账号", "person.crop.circle.fill"),
        ("alt1", "小号 1", "person.2.fill"),
        ("alt2", "小号 2", "person.crop.square.fill")
    ]

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 14) {
                    headerCard
                    quickGridSection
                    commonToolsSection
                    moreToolsSection
                }
                .padding(.horizontal, 16)
                .padding(.top, 10)
                .padding(.bottom, 26)
            }
            .cloudGlassForm(theme: theme)
            .navigationTitle("网页工具")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }.bold()
                }
            }
            .sheet(isPresented: Binding(
                get: { shareFileURL != nil },
                set: { if !$0 { shareFileURL = nil } }
            )) {
                if let url = shareFileURL {
                    SystemShareSheet(activityItems: [url])
                }
            }
            .onDisappear {
                speechReader.stop()
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    // MARK: - 顶部当前应用名与域名

    private var headerCard: some View {
        HStack(spacing: 12) {
            AppGlyphBox(
                iconURL: app.iconURL,
                symbolName: app.symbolName,
                accentHex: app.accentHex,
                size: 44,
                cornerRadius: 12
            )
            VStack(alignment: .leading, spacing: 3) {
                Text(runtime.pageTitle.isEmpty ? app.name : runtime.pageTitle)
                    .font(.subheadline.bold())
                    .lineLimit(1)
                Text(currentHost)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
        }
        .padding(12)
        .background(cardBackground)
    }

    // MARK: - 顶排 4 个高频图标按钮：刷新 / 复制链接 / 分享 / 朗读

    private var quickGridSection: some View {
        let cols = Array(repeating: GridItem(.flexible(), spacing: 10), count: 4)
        return LazyVGrid(columns: cols, spacing: 10) {
            quickGridButton(title: "刷新", icon: "arrow.clockwise", tint: DesignTokens.auroraBlue) {
                dismiss()
                onRefresh()
            }
            quickGridButton(title: "复制链接", icon: "link", tint: DesignTokens.runningMint) {
                dismiss()
                onCopyURL()
            }
            quickGridButton(title: "分享", icon: "square.and.arrow.up", tint: DesignTokens.warningAmber) {
                dismiss()
                onShareURL()
            }
            quickGridButton(
                title: speechReader.isSpeaking ? "停止" : "朗读",
                icon: speechReader.isSpeaking ? "stop.circle.fill" : "speaker.wave.2.fill",
                tint: speechReader.isSpeaking ? DesignTokens.dangerCoral : DesignTokens.auroraViolet
            ) {
                Task { await toggleSpeechReading() }
            }
        }
    }

    private func quickGridButton(title: String, icon: String, tint: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 7) {
                Image(systemName: icon)
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(tint)
                    .frame(width: 40, height: 40)
                    .background(tint.opacity(0.15), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                Text(title)
                    .font(.caption2.bold())
                    .foregroundStyle(.primary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 10)
            .background(cardBackground)
        }
        .buttonStyle(.plain)
    }

    // MARK: - 常用区

    private var commonToolsSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            // 页面主题（原样 / 深色 / 护眼）
            VStack(alignment: .leading, spacing: 6) {
                Text("页面主题")
                    .font(.caption.bold())
                    .foregroundStyle(.secondary)
                Picker("页面主题", selection: Binding(
                    get: { runtime.darkFilterMode },
                    set: { mode in
                        pool.setDarkFilterMode(mode, for: app.id)
                        try? modelContext.save()
                    }
                )) {
                    Text("原样").tag(WebDarkFilterMode.off)
                    Text("深色").tag(WebDarkFilterMode.smartDark)
                    Text("护眼").tag(WebDarkFilterMode.warmEyeCare)
                }
                .pickerStyle(.segmented)
            }

            Divider()

            Toggle(isOn: Binding(
                get: { runtime.adBlockEnabled },
                set: { enabled in
                    pool.setAdBlockEnabled(enabled, for: app.id)
                    try? modelContext.save()
                }
            )) {
                Label("拦截广告", systemImage: "hand.raised.fill")
                    .font(.subheadline)
            }

            Divider()

            // 隐藏页面元素 + 导出
            HStack(spacing: 10) {
                toolChip(title: "隐藏页面元素", icon: "eye.slash", tint: theme.accentColor, busy: false) {
                    pool.setElementPickerEnabled(true, for: app.id)
                    onToast("轻点页面上的遮挡区域即可隐藏")
                    dismiss()
                }
                toolChip(title: "存为 PDF", icon: "doc.richtext.fill", tint: DesignTokens.dangerCoral, busy: isExportingPDF) {
                    Task { await exportPDFAction() }
                }
                toolChip(title: "保存长图", icon: "photo.on.rectangle.angled", tint: DesignTokens.auroraBlue, busy: isExportingImage) {
                    Task { await exportLongImageAction() }
                }
            }

            if siteBlockedCount > 0 {
                HStack {
                    Text("当前网站已隐藏 \(siteBlockedCount) 处元素")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("恢复显示") {
                        blockRuleStore.clearRules(forHost: currentHost)
                        pool.applySiteElementBlockRules(for: app.id)
                        onToast("已恢复隐藏的页面元素")
                    }
                    .font(.caption2.bold())
                    .foregroundStyle(DesignTokens.warningAmber)
                }
            }

            Divider()

            // 切换账号
            VStack(alignment: .leading, spacing: 8) {
                Text("切换账号")
                    .font(.caption.bold())
                    .foregroundStyle(.secondary)

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(profileSlots, id: \.id) { slot in
                            let active = app.effectiveProfileId == slot.id
                            Button {
                                guard !active else { return }
                                _ = pool.switchProfile(for: app, profileId: slot.id)
                                try? modelContext.save()
                                onToast("已切换至「\(slot.name)」")
                                dismiss()
                            } label: {
                                HStack(spacing: 5) {
                                    Image(systemName: slot.icon)
                                        .font(.caption)
                                    Text(slot.name)
                                        .font(.caption.bold())
                                }
                                .foregroundStyle(active ? .white : .primary)
                                .padding(.horizontal, 13)
                                .padding(.vertical, 7)
                                .background {
                                    if active {
                                        Capsule().fill(theme.primaryButtonGradient)
                                    } else {
                                        Capsule().fill(Color.secondary.opacity(0.14))
                                    }
                                }
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }

            Divider()

            // 下载的文件 + 编辑应用
            VStack(spacing: 0) {
                shortcutRow(title: "下载的文件", icon: "arrow.down.doc.fill", tint: DesignTokens.auroraBlue) {
                    dismiss()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) { onOpenDownloads() }
                }
                Divider().padding(.leading, 34)
                shortcutRow(title: "编辑应用", icon: "slider.horizontal.3", tint: theme.accentColor) {
                    dismiss()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) { onEditApp() }
                }
            }
        }
        .padding(14)
        .background(cardBackground)
    }

    // MARK: - 底部折叠：更多工具

    private var moreToolsSection: some View {
        DisclosureGroup(isExpanded: $showMoreTools) {
            VStack(spacing: 0) {
                Divider().padding(.vertical, 6)

                shortcutRow(title: "AI 总结", icon: "sparkles", tint: DesignTokens.auroraViolet) {
                    dismiss()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) { onOpenAI() }
                }
                Divider().padding(.leading, 34)

                Button {
                    Task { await saveWebArchiveAction() }
                } label: {
                    HStack(spacing: 12) {
                        if isSavingArchive {
                            ProgressView().controlSize(.small).frame(width: 22)
                        } else {
                            Image(systemName: "bookmark.fill")
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(DesignTokens.runningMint)
                                .frame(width: 22)
                        }
                        Text("离线保存")
                            .font(.subheadline)
                            .foregroundStyle(.primary)
                        Spacer()
                        Button("查看收藏") {
                            dismiss()
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) { onOpenReadLater() }
                        }
                        .font(.caption.bold())
                        .foregroundStyle(theme.accentColor)
                    }
                    .padding(.vertical, 10)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(isSavingArchive)

                Divider().padding(.leading, 34)

                shortcutRow(title: "剪贴板", icon: "doc.on.clipboard.fill", tint: DesignTokens.warningAmber) {
                    dismiss()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) { onOpenClipboard() }
                }
                Divider().padding(.leading, 34)

                Toggle(isOn: Binding(
                    get: { runtime.erudaEnabled },
                    set: { enabled in
                        pool.setErudaEnabled(enabled, for: app.id)
                        onToast(enabled ? "已开启网页调试面板" : "已关闭网页调试面板")
                    }
                )) {
                    HStack(spacing: 12) {
                        Image(systemName: "ant.fill")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 22)
                        Text("网页调试")
                            .font(.subheadline)
                    }
                }
                .padding(.vertical, 6)
            }
        } label: {
            Text("更多工具")
                .font(.subheadline.bold())
                .foregroundStyle(.primary)
        }
        .padding(14)
        .background(cardBackground)
    }

    private var cardBackground: some View {
        DesignTokens.settingsRowBackground(for: theme)
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private func toolChip(title: String, icon: String, tint: Color, busy: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 5) {
                if busy {
                    ProgressView().controlSize(.small).frame(height: 20)
                } else {
                    Image(systemName: icon)
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(tint)
                        .frame(height: 20)
                }
                Text(title)
                    .font(.caption2.bold())
                    .foregroundStyle(.primary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 9)
            .background(tint.opacity(0.11), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(busy)
    }

    private func shortcutRow(title: String, icon: String, tint: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: icon)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(tint)
                    .frame(width: 22)
                Text(title)
                    .font(.subheadline)
                    .foregroundStyle(.primary)
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
            .padding(.vertical, 10)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: - 动作实现

    private func toggleSpeechReading() async {
        if speechReader.isSpeaking {
            speechReader.stop()
            onToast("已停止朗读")
            return
        }
        let content = await pool.extractPageContent(for: app.id)
        let spoken = content.selection.isEmpty ? content.text : content.selection
        guard !spoken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            onToast("当前页面没有可朗读的文字")
            return
        }
        speechReader.speak(String(spoken.prefix(6000)))
        onToast("开始朗读当前页面")
    }

    private func exportPDFAction() async {
        isExportingPDF = true
        defer { isExportingPDF = false }
        do {
            let pdfData = try await pool.exportPDF(for: app.id)
            let safeName = (runtime.pageTitle.isEmpty ? app.name : runtime.pageTitle)
                .replacingOccurrences(of: "/", with: "-")
                .prefix(40)
            let tempURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("\(safeName)-\(Int(Date().timeIntervalSince1970)).pdf")
            try pdfData.write(to: tempURL, options: .atomic)
            shareFileURL = tempURL
        } catch {
            onToast("导出 PDF 失败：\(error.localizedDescription)")
        }
    }

    private func exportLongImageAction() async {
        isExportingImage = true
        defer { isExportingImage = false }
        do {
            let image = try await pool.exportLongSnapshot(for: app.id)
            try await PhotoLibrarySaver.saveImage(image)
            onToast("长图已保存到系统相册")
        } catch {
            onToast("保存长图失败：\(error.localizedDescription)")
        }
    }

    private func saveWebArchiveAction() async {
        isSavingArchive = true
        defer { isSavingArchive = false }
        do {
            let res = try await pool.saveWebArchive(for: app.id)
            let item = CloudReadLaterItem(
                id: res.id,
                title: res.title,
                url: res.url,
                host: res.host,
                excerpt: res.excerpt,
                archiveFilename: res.filename,
                fileSizeBytes: res.sizeBytes,
                appId: app.id,
                savedAt: res.savedAt
            )
            modelContext.insert(item)
            try? modelContext.save()
            onToast("已离线保存「\(res.title)」")
        } catch {
            onToast("离线保存失败：\(error.localizedDescription)")
        }
    }
}

// MARK: - 语音朗读控制器

@MainActor
private final class PageSpeechReader: NSObject, ObservableObject, AVSpeechSynthesizerDelegate {
    @Published var isSpeaking: Bool = false
    private let synthesizer = AVSpeechSynthesizer()

    override init() {
        super.init()
        synthesizer.delegate = self
    }

    func speak(_ text: String) {
        stop()
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = AVSpeechSynthesisVoice(language: "zh-CN")
        utterance.rate = AVSpeechUtteranceDefaultSpeechRate
        isSpeaking = true
        synthesizer.speak(utterance)
    }

    func stop() {
        if synthesizer.isSpeaking {
            synthesizer.stopSpeaking(at: .immediate)
        }
        isSpeaking = false
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor in
            self.isSpeaking = false
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        Task { @MainActor in
            self.isSpeaking = false
        }
    }
}
