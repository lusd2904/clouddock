import SwiftData
import SwiftUI
import WebKit

/// 稍后阅读离线库（观察 WebArchiveStore · 搜索 · 断网秒开原汁原味 WebArchive 快照）
struct ReadLaterSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    @Environment(\.cloudDockTheme) private var cloudTheme

    var embeddedInNavigation: Bool = false
    let onToast: (String) -> Void

    @ObservedObject private var archiveStore = WebArchiveStore.shared
    @Query private var dbReadLaterItems: [CloudReadLaterItem]

    @State private var searchQuery: String = ""
    @State private var viewingEntry: WebArchiveEntry? = nil
    @State private var confirmClearAll: Bool = false

    private static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm"
        return f
    }()

    private var filteredEntries: [WebArchiveEntry] {
        archiveStore.search(searchQuery)
    }

    var body: some View {
        Group {
            if embeddedInNavigation {
                readLaterBody
            } else {
                NavigationStack {
                    readLaterBody
                }
            }
        }
    }

    private var readLaterBody: some View {
        VStack(spacing: 0) {
            // 搜索框
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                TextField("搜索离线快照标题、域名或正文摘要...", text: $searchQuery)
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
            .padding(.vertical, 10)

            List {
                Group {
                    if filteredEntries.isEmpty {
                        Section {
                            VStack(spacing: 10) {
                                Image(systemName: "books.vertical")
                                    .font(.system(size: 34, weight: .light))
                                    .foregroundStyle(.secondary)
                                Text(searchQuery.isEmpty ? "暂无离线阅读快照" : "未找到匹配的离线快照")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                                if searchQuery.isEmpty {
                                    Text("在网页内打开「网页工具 → 更多工具 → 离线保存」，断网也能随时打开阅读。")
                                        .font(.caption2)
                                        .foregroundStyle(.tertiary)
                                        .multilineTextAlignment(.center)
                                }
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 20)
                        }
                    } else {
                        Section {
                            ForEach(filteredEntries) { entry in
                                Button {
                                    archiveStore.markRead(id: entry.id, isRead: true)
                                    if let dbItem = dbReadLaterItems.first(where: { $0.id == entry.id }) {
                                        dbItem.isRead = true
                                        try? modelContext.save()
                                    }
                                    viewingEntry = entry
                                } label: {
                                    VStack(alignment: .leading, spacing: 5) {
                                        HStack(spacing: 6) {
                                            if !entry.isRead {
                                                Circle()
                                                    .fill(cloudTheme.accentColor)
                                                    .frame(width: 7, height: 7)
                                            }
                                            Text(entry.title)
                                                .font(.subheadline.bold())
                                                .foregroundStyle(.primary)
                                                .lineLimit(2)
                                        }

                                        if !entry.excerpt.isEmpty {
                                            Text(entry.excerpt)
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                                .lineLimit(2)
                                        }

                                        HStack(spacing: 8) {
                                            Text(entry.host.isEmpty ? "离线网页" : entry.host)
                                                .font(.caption2.monospaced())
                                                .foregroundStyle(.secondary)
                                                .lineLimit(1)
                                            Spacer()
                                            Text("\(entry.formattedSize) · \(Self.dateFormatter.string(from: entry.savedAt))")
                                                .font(.caption2)
                                                .foregroundStyle(.tertiary)
                                        }
                                    }
                                    .padding(.vertical, 3)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .swipeActions(edge: .trailing) {
                                    Button(role: .destructive) {
                                        deleteEntry(entry)
                                    } label: {
                                        Label("删除", systemImage: "trash")
                                    }
                                }
                            }
                        } header: {
                            HStack {
                                Text("离线书架（\(filteredEntries.count)）")
                                Spacer()
                                Text(ByteCountFormatter.string(fromByteCount: archiveStore.totalSizeBytes, countStyle: .file))
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                .cloudGlassRow(theme: cloudTheme)
            }
            .listStyle(.insetGrouped)
        }
        .cloudGlassForm(theme: cloudTheme)
        .navigationTitle("离线网页收藏")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if !embeddedInNavigation {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
            if !archiveStore.entries.isEmpty {
                ToolbarItem(placement: .primaryAction) {
                    Button(role: .destructive) {
                        confirmClearAll = true
                    } label: {
                        Text("清空")
                            .font(.caption.bold())
                            .foregroundStyle(DesignTokens.dangerCoral)
                    }
                }
            }
        }
        .onAppear {
            archiveStore.reloadIndex()
        }
        .sheet(item: $viewingEntry) { entry in
            WebArchiveReaderSheet(entry: entry, onToast: onToast)
        }
        .alert("确认清空所有离线快照？", isPresented: $confirmClearAll) {
            Button("取消", role: .cancel) {}
            Button("全部清空", role: .destructive) {
                archiveStore.clearAll()
                let itemsToDelete = Array(dbReadLaterItems)
                for item in itemsToDelete {
                    modelContext.delete(item)
                }
                try? modelContext.save()
                onToast("已清空离线网页收藏")
            }
        } message: {
            Text("将释放 \(ByteCountFormatter.string(fromByteCount: archiveStore.totalSizeBytes, countStyle: .file)) 本地空间。")
        }
    }

    private func deleteEntry(_ entry: WebArchiveEntry) {
        archiveStore.delete(id: entry.id)
        if let dbItem = dbReadLaterItems.first(where: { $0.id == entry.id }) {
            modelContext.delete(dbItem)
            try? modelContext.save()
        }
        onToast("已删除离线快照")
    }
}

// MARK: - 纯离线 WebArchive 渲染阅读器

private struct WebArchiveReaderSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.cloudDockTheme) private var cloudTheme

    let entry: WebArchiveEntry
    let onToast: (String) -> Void

    @State private var shareURL: URL? = nil

    var body: some View {
        NavigationStack {
            Group {
                if let archiveData = WebArchiveStore.shared.readArchiveData(id: entry.id) {
                    OfflineWebArchiveView(
                        archiveData: archiveData,
                        baseURL: URL(string: entry.url) ?? URL(string: "about:blank")!
                    )
                    .ignoresSafeArea(edges: .bottom)
                } else {
                    VStack(spacing: 10) {
                        Image(systemName: "exclamationmark.triangle")
                            .font(.largeTitle)
                            .foregroundStyle(DesignTokens.warningAmber)
                        Text("离线快照文件不存在或已损坏")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .navigationTitle(entry.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.ultraThinMaterial, for: .navigationBar)
            .preferredColorScheme(cloudTheme.colorScheme)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItemGroup(placement: .primaryAction) {
                    Button {
                        UIPasteboard.general.string = entry.url
                        onToast("已复制原文链接")
                    } label: {
                        Image(systemName: "link")
                    }
                    if let fileURL = WebArchiveStore.shared.fileURL(for: entry.id) {
                        Button {
                            shareURL = fileURL
                        } label: {
                            Image(systemName: "square.and.arrow.up")
                        }
                    }
                }
            }
            .sheet(isPresented: Binding(
                get: { shareURL != nil },
                set: { if !$0 { shareURL = nil } }
            )) {
                if let url = shareURL {
                    SystemShareSheet(activityItems: [url])
                }
            }
        }
    }
}

private struct OfflineWebArchiveView: UIViewRepresentable {
    let archiveData: Data
    let baseURL: URL

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true
        let wv = WKWebView(frame: .zero, configuration: config)
        wv.isOpaque = false
        wv.backgroundColor = .systemBackground
        wv.load(
            archiveData,
            mimeType: "application/x-webarchive",
            characterEncodingName: "utf-8",
            baseURL: baseURL
        )
        return wv
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}
}
