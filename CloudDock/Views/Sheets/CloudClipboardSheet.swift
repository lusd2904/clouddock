import SwiftData
import SwiftUI
import UIKit

/// 跨端云翼剪贴板 / 闪念（快存本机剪贴板 · 分类筛选 · 网址直开 · 代码进离线查看器 · 置顶与云同步）
struct CloudClipboardSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    @Environment(\.cloudDockTheme) private var cloudTheme
    @Query(sort: \CloudClipItem.updatedAt, order: .reverse) private var clips: [CloudClipItem]

    @ObservedObject var accountManager: CloudAccountManager
    var embeddedInNavigation: Bool = false
    let onOpenURL: (String) -> Void
    let onToast: (String) -> Void

    @State private var selectedFilter: String = "all"
    @State private var quickText: String = ""
    @State private var quickTitle: String = ""
    @State private var quickKind: CloudClipKind = .text
    @State private var viewerClip: CloudClipItem? = nil

    private static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm"
        return f
    }()

    private var filteredClips: [CloudClipItem] {
        let base: [CloudClipItem]
        if selectedFilter == "all" {
            base = clips
        } else {
            base = clips.filter { $0.kindRaw == selectedFilter }
        }
        return base.sorted { lhs, rhs in
            if lhs.isPinned != rhs.isPinned { return lhs.isPinned }
            return lhs.updatedAt > rhs.updatedAt
        }
    }

    var body: some View {
        Group {
            if embeddedInNavigation {
                clipboardBody
            } else {
                NavigationStack {
                    clipboardBody
                }
            }
        }
    }

    private var clipboardBody: some View {
        VStack(spacing: 0) {
            // 顶部快捷输入 + 本机剪贴板快存
            VStack(spacing: 8) {
                HStack(spacing: 8) {
                    TextField("快速记录文本、网址、代码片段或闪念...", text: $quickText, axis: .vertical)
                        .lineLimit(1...3)
                        .font(.subheadline)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 9)
                        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .stroke(Color.primary.opacity(0.08), lineWidth: 0.8)
                        )

                    Button {
                        saveQuickInput()
                    } label: {
                        Text("保存")
                            .font(.caption.bold())
                            .foregroundStyle(.white)
                            .padding(.horizontal, 13)
                            .padding(.vertical, 9)
                            .background(
                                quickText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                    ? Color.secondary.opacity(0.4)
                                    : cloudTheme.accentColor,
                                in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                            )
                    }
                    .buttonStyle(.plain)
                    .disabled(quickText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }

                HStack(spacing: 8) {
                    Button {
                        captureSystemPasteboard()
                    } label: {
                        Label("从本机剪贴板快存", systemImage: "doc.on.clipboard.fill")
                            .font(.caption.bold())
                            .foregroundStyle(cloudTheme.accentColor)
                            .padding(.horizontal, 11)
                            .padding(.vertical, 6)
                            .background(cloudTheme.accentColor.opacity(0.14), in: Capsule())
                    }
                    .buttonStyle(.plain)

                    Spacer()

                    Picker("类型", selection: $quickKind) {
                        ForEach(CloudClipKind.allCases) { k in
                            Text(k.displayName).tag(k)
                        }
                    }
                    .pickerStyle(.menu)
                    .font(.caption)
                }

                // 分类筛选条
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        filterChip(id: "all", title: "全部 (\(clips.count))")
                        ForEach(CloudClipKind.allCases) { kind in
                            let count = clips.filter { $0.kind == kind }.count
                            filterChip(id: kind.rawValue, title: "\(kind.displayName)\(count > 0 ? " (\(count))" : "")")
                        }
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 10)
            .padding(.bottom, 8)

            if filteredClips.isEmpty {
                Spacer()
                VStack(spacing: 8) {
                    Image(systemName: "doc.on.clipboard")
                        .font(.system(size: 36, weight: .light))
                        .foregroundStyle(.secondary)
                    Text("暂无剪贴板条目")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            } else {
                List {
                    ForEach(filteredClips) { item in
                        clipCard(item)
                            .listRowBackground(Color.clear)
                            .listRowSeparator(.hidden)
                            .listRowInsets(EdgeInsets(top: 5, leading: 14, bottom: 5, trailing: 14))
                            .swipeActions(edge: .trailing) {
                                Button(role: .destructive) {
                                    deleteClip(item)
                                } label: {
                                    Label("删除", systemImage: "trash")
                                }
                                Button {
                                    togglePin(item)
                                } label: {
                                    Label(item.isPinned ? "取消置顶" : "置顶", systemImage: item.isPinned ? "pin.slash" : "pin")
                                }
                                .tint(DesignTokens.warningAmber)
                            }
                    }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
                .refreshable {
                    await pullClipsFromCloud()
                }
            }
        }
        .cloudGlassForm(theme: cloudTheme)
        .navigationTitle("剪贴板历史")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if !embeddedInNavigation {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
        }
        .task {
            await pullClipsFromCloud()
        }
        .sheet(item: $viewerClip) { clip in
            let ext = looksLikeJSON(clip.content) ? "json" : (clip.kind == .code ? "txt" : "md")
            let fname = (clip.title.isEmpty ? "clip-\(clip.id.prefix(6))" : clip.title) + ".\(ext)"
            OfflineFileViewerSheet(filename: fname, content: clip.content)
        }
    }

    private func filterChip(id: String, title: String) -> some View {
        let active = selectedFilter == id
        return Button {
            withAnimation(.snappy) { selectedFilter = id }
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

    private func clipCard(_ item: CloudClipItem) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                if item.isPinned {
                    Image(systemName: "pin.fill")
                        .font(.caption2)
                        .foregroundStyle(DesignTokens.warningAmber)
                }
                Image(systemName: item.kind.iconName)
                    .font(.caption2)
                    .foregroundStyle(cloudTheme.accentColor)
                Text(item.title.isEmpty ? item.kind.displayName : item.title)
                    .font(.subheadline.bold())
                    .lineLimit(1)
                Spacer()
                Text(Self.dateFormatter.string(from: item.updatedAt))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }

            Text(item.content)
                .font(item.kind == .code ? .caption.monospaced() : .caption)
                .foregroundStyle(.secondary)
                .lineLimit(4)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 12) {
                Button {
                    UIPasteboard.general.string = item.content
                    onToast("已复制到剪贴板")
                } label: {
                    Label("复制", systemImage: "doc.on.doc")
                        .font(.caption2.bold())
                }
                .buttonStyle(.borderless)
                .foregroundStyle(cloudTheme.accentColor)

                if let urlStr = extractFirstURL(from: item.content) {
                    Button {
                        if !embeddedInNavigation { dismiss() }
                        onOpenURL(urlStr)
                    } label: {
                        Label("打开链接", systemImage: "safari")
                            .font(.caption2.bold())
                    }
                    .buttonStyle(.borderless)
                    .foregroundStyle(DesignTokens.runningMint)
                }

                if item.kind == .code || looksLikeJSON(item.content) || item.content.count > 160 {
                    Button {
                        viewerClip = item
                    } label: {
                        Label("离线查看", systemImage: "doc.text.magnifyingglass")
                            .font(.caption2.bold())
                    }
                    .buttonStyle(.borderless)
                    .foregroundStyle(DesignTokens.auroraViolet)
                }

                Spacer()

                Button {
                    togglePin(item)
                } label: {
                    Image(systemName: item.isPinned ? "pin.slash" : "pin")
                        .font(.caption2)
                        .foregroundStyle(item.isPinned ? DesignTokens.warningAmber : .secondary)
                }
                .buttonStyle(.borderless)
            }
        }
        .padding(13)
        .background {
            DesignTokens.settingsRowBackground(for: cloudTheme)
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(item.isPinned ? DesignTokens.warningAmber.opacity(0.42) : Color.primary.opacity(0.08), lineWidth: 0.9)
        )
    }

    private func saveQuickInput() {
        let content = quickText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !content.isEmpty else { return }
        let detectedKind: CloudClipKind = {
            if quickKind != .text { return quickKind }
            return inferKind(from: content)
        }()
        insertClip(title: quickTitle, content: content, kind: detectedKind, sourceApp: "CloudDock")
        quickText = ""
        quickTitle = ""
    }

    private func captureSystemPasteboard() {
        guard let str = UIPasteboard.general.string?.trimmingCharacters(in: .whitespacesAndNewlines), !str.isEmpty else {
            onToast("本机剪贴板暂无文本内容")
            return
        }
        let kind = inferKind(from: str)
        insertClip(title: "", content: str, kind: kind, sourceApp: "本机剪贴板")
        onToast("已从本机剪贴板快存")
    }

    private func insertClip(title: String, content: String, kind: CloudClipKind, sourceApp: String) {
        let item = CloudClipItem(
            title: title,
            content: content,
            kind: kind,
            sourceApp: sourceApp
        )
        modelContext.insert(item)
        try? modelContext.save()
        syncUpsertToCloud(item)
    }

    private func togglePin(_ item: CloudClipItem) {
        item.isPinned.toggle()
        item.updatedAt = Date()
        try? modelContext.save()
        syncUpsertToCloud(item)
    }

    private func deleteClip(_ item: CloudClipItem) {
        let cid = item.id
        modelContext.delete(item)
        try? modelContext.save()
        onToast("已删除记录")
        if accountManager.isLoggedIn {
            Task { try? await accountManager.deleteClip(id: cid) }
        }
    }

    private func syncUpsertToCloud(_ item: CloudClipItem) {
        guard accountManager.isLoggedIn else { return }
        let req = CloudClipUpsertRequest(
            id: item.id,
            title: item.title,
            content: item.content,
            kind: item.kindRaw,
            sourceApp: item.sourceApp,
            isPinned: item.isPinned
        )
        Task { _ = try? await accountManager.upsertClip(req) }
    }

    private func pullClipsFromCloud() async {
        guard accountManager.isLoggedIn else { return }
        guard let remote = try? await accountManager.pullClips() else { return }
        for dto in remote {
            let kind = CloudClipKind(rawValue: dto.kind ?? "") ?? .text
            if let existing = clips.first(where: { $0.id == dto.id }) {
                existing.title = dto.title ?? ""
                existing.content = dto.content
                existing.kind = kind
                existing.sourceApp = dto.sourceApp ?? ""
                existing.isPinned = dto.isPinned ?? false
                existing.updatedAt = Date()
            } else {
                let created = CloudClipItem(
                    id: dto.id,
                    title: dto.title ?? "",
                    content: dto.content,
                    kind: kind,
                    sourceApp: dto.sourceApp ?? "",
                    isPinned: dto.isPinned ?? false
                )
                modelContext.insert(created)
            }
        }
        try? modelContext.save()
    }

    private func inferKind(from text: String) -> CloudClipKind {
        let lower = text.lowercased()
        if lower.hasPrefix("http://") || lower.hasPrefix("https://") { return .link }
        if looksLikeJSON(text) || text.contains("func ") || text.contains("const ") || text.contains("SELECT ") || text.contains("```") {
            return .code
        }
        return .text
    }

    private func looksLikeJSON(_ text: String) -> Bool {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (t.hasPrefix("{") && t.hasSuffix("}")) || (t.hasPrefix("[") && t.hasSuffix("]")),
              let data = t.data(using: .utf8) else { return false }
        return (try? JSONSerialization.jsonObject(with: data)) != nil
    }

    private func extractFirstURL(from text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://"),
           !trimmed.contains(" "), !trimmed.contains("\n") {
            return trimmed
        }
        return nil
    }
}
