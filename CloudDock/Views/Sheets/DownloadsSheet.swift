import SwiftUI
import UIKit

/// 文件下载箱（实时进度 + QuickLook 原生极速预览 + 离线代码查看 + 系统分享/重命名/清理）
struct DownloadsSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.cloudDockTheme) private var cloudTheme

    var embeddedInNavigation: Bool = false
    var onOpenInOfflineViewer: ((URL) -> Void)? = nil

    @ObservedObject private var downloadManager = DownloadManager.shared

    @State private var quickLookItem: PreviewFileWrapper? = nil
    @State private var offlineViewerPayload: OfflineViewerPayload? = nil
    @State private var shareFileItem: PreviewFileWrapper? = nil
    @State private var renameTarget: DownloadedFileItem? = nil
    @State private var renameInput: String = ""
    @State private var confirmClearAll: Bool = false
    @State private var errorNotice: String? = nil

    private struct PreviewFileWrapper: Identifiable {
        let id = UUID()
        let url: URL
    }

    private struct OfflineViewerPayload: Identifiable {
        let id = UUID()
        let filename: String
        let content: String
    }

    private static let textCodeExtensions: Set<String> = [
        "md", "markdown", "json", "log", "txt", "yaml", "yml", "xml",
        "swift", "js", "ts", "tsx", "jsx", "py", "sh", "zsh", "sql",
        "css", "html", "htm", "csv", "toml", "ini", "conf", "env", "go", "rs", "java", "kt"
    ]

    private static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm"
        return f
    }()

    var body: some View {
        Group {
            if embeddedInNavigation {
                downloadsList
            } else {
                NavigationStack {
                    downloadsList
                }
            }
        }
    }

    private var downloadsList: some View {
        List {
            Group {
                if let errorNotice {
                    Section {
                        Text(errorNotice)
                            .font(.caption.bold())
                            .foregroundStyle(DesignTokens.dangerCoral)
                    }
                }

                if !downloadManager.activeTasks.isEmpty {
                    Section {
                        ForEach(downloadManager.activeTasks) { task in
                            VStack(alignment: .leading, spacing: 6) {
                                HStack {
                                    Text(task.filename)
                                        .font(.subheadline.bold())
                                        .lineLimit(1)
                                    Spacer()
                                    taskStatusBadge(task)
                                }
                                if task.status == .downloading {
                                    ProgressView(value: task.progress)
                                        .tint(cloudTheme.accentColor)
                                } else if let err = task.errorMessage {
                                    Text(err)
                                        .font(.caption2)
                                        .foregroundStyle(DesignTokens.dangerCoral)
                                }
                            }
                            .padding(.vertical, 3)
                        }
                    } header: {
                        HStack {
                            Text("下载任务")
                            Spacer()
                            if downloadManager.activeTasks.contains(where: { $0.status != .downloading }) {
                                Button("清除已结束") {
                                    downloadManager.removeFinishedTasksFromList()
                                }
                                .font(.caption2.bold())
                            }
                        }
                    }
                }

                Section("已下载文件（\(downloadManager.downloadedFiles.count)）") {
                    if downloadManager.downloadedFiles.isEmpty {
                        VStack(spacing: 10) {
                            Image(systemName: "arrow.down.doc")
                                .font(.system(size: 34, weight: .light))
                                .foregroundStyle(.secondary)
                            Text("暂无已下载文件")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                            Text("在任意云应用内下载 PDF、文档、压缩包或导出的报表将自动汇聚于此。")
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                                .multilineTextAlignment(.center)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 20)
                    } else {
                        ForEach(downloadManager.downloadedFiles) { item in
                            Button {
                                openFile(item)
                            } label: {
                                HStack(spacing: 12) {
                                    Image(systemName: iconName(for: item.filename))
                                        .font(.system(size: 18, weight: .semibold))
                                        .foregroundStyle(iconColor(for: item.filename))
                                        .frame(width: 34, height: 34)
                                        .background(iconColor(for: item.filename).opacity(0.14), in: RoundedRectangle(cornerRadius: 9, style: .continuous))

                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(item.filename)
                                            .font(.subheadline.bold())
                                            .foregroundStyle(.primary)
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                        Text("\(item.formattedSize) · \(Self.dateFormatter.string(from: item.modifiedAt))")
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }

                                    Spacer()

                                    Button {
                                        shareFileItem = PreviewFileWrapper(url: item.fileURL)
                                    } label: {
                                        Image(systemName: "square.and.arrow.up")
                                            .font(.subheadline)
                                            .foregroundStyle(cloudTheme.accentColor)
                                            .padding(6)
                                    }
                                    .buttonStyle(.borderless)
                                }
                            }
                            .buttonStyle(.plain)
                            .contextMenu {
                                Button {
                                    openFile(item)
                                } label: {
                                    Label("预览文件", systemImage: "eye")
                                }
                                Button {
                                    quickLookItem = PreviewFileWrapper(url: item.fileURL)
                                } label: {
                                    Label("原生 QuickLook 预览", systemImage: "doc.viewfinder")
                                }
                                Button {
                                    shareFileItem = PreviewFileWrapper(url: item.fileURL)
                                } label: {
                                    Label("转发 / 分享", systemImage: "square.and.arrow.up")
                                }
                                Button {
                                    renameInput = item.filename
                                    renameTarget = item
                                } label: {
                                    Label("重命名", systemImage: "pencil")
                                }
                                Divider()
                                Button(role: .destructive) {
                                    downloadManager.deleteFile(item)
                                } label: {
                                    Label("删除", systemImage: "trash")
                                }
                            }
                            .swipeActions(edge: .trailing) {
                                Button(role: .destructive) {
                                    downloadManager.deleteFile(item)
                                } label: {
                                    Label("删除", systemImage: "trash")
                                }
                                Button {
                                    renameInput = item.filename
                                    renameTarget = item
                                } label: {
                                    Label("重命名", systemImage: "pencil")
                                }
                                .tint(DesignTokens.warningAmber)
                            }
                        }
                    }
                }
            }
            .cloudGlassRow(theme: cloudTheme)
        }
        .cloudGlassForm(theme: cloudTheme)
        .navigationTitle("下载的文件")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if !embeddedInNavigation {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
            if !downloadManager.downloadedFiles.isEmpty {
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
        .refreshable {
            downloadManager.refreshDownloadedFiles()
        }
        .onAppear {
            downloadManager.refreshDownloadedFiles()
        }
        .sheet(item: $quickLookItem) { wrapper in
            QuickLookPreviewView(url: wrapper.url)
                .ignoresSafeArea()
        }
        .sheet(item: $offlineViewerPayload) { payload in
            OfflineFileViewerSheet(filename: payload.filename, content: payload.content)
        }
        .sheet(item: $shareFileItem) { wrapper in
            SystemShareSheet(activityItems: [wrapper.url])
        }
        .alert(
            "重命名文件",
            isPresented: Binding(
                get: { renameTarget != nil },
                set: { if !$0 { renameTarget = nil } }
            ),
            presenting: renameTarget
        ) { item in
            TextField("新文件名", text: $renameInput)
            Button("取消", role: .cancel) {}
            Button("保存") {
                do {
                    _ = try downloadManager.renameFile(item, to: renameInput)
                    errorNotice = nil
                } catch {
                    errorNotice = error.localizedDescription
                }
            }
        } message: { item in
            Text("修改「\(item.filename)」的文件名")
        }
        .alert("确认清空全部下载文件？", isPresented: $confirmClearAll) {
            Button("取消", role: .cancel) {}
            Button("全部清空", role: .destructive) {
                downloadManager.clearAllFiles()
            }
        } message: {
            Text("此操作将永久删除已保存的全部 \(downloadManager.downloadedFiles.count) 个文件。")
        }
    }

    private func openFile(_ item: DownloadedFileItem) {
        let ext = item.fileURL.pathExtension.lowercased()
        if Self.textCodeExtensions.contains(ext) {
            if let onOpenInOfflineViewer {
                onOpenInOfflineViewer(item.fileURL)
                return
            }
            if let text = try? String(contentsOf: item.fileURL, encoding: .utf8) {
                offlineViewerPayload = OfflineViewerPayload(filename: item.filename, content: text)
                return
            }
        }
        quickLookItem = PreviewFileWrapper(url: item.fileURL)
    }

    @ViewBuilder
    private func taskStatusBadge(_ task: ActiveDownloadItem) -> some View {
        switch task.status {
        case .downloading:
            Text("\(Int(task.progress * 100))%")
                .font(.caption2.bold().monospacedDigit())
                .foregroundStyle(cloudTheme.accentColor)
        case .completed:
            Text("完成")
                .font(.caption2.bold())
                .foregroundStyle(DesignTokens.runningMint)
        case .failed:
            Text("失败")
                .font(.caption2.bold())
                .foregroundStyle(DesignTokens.dangerCoral)
        case .cancelled:
            Text("已取消")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
    }

    private func iconName(for filename: String) -> String {
        let ext = (filename as NSString).pathExtension.lowercased()
        switch ext {
        case "pdf": return "doc.richtext.fill"
        case "doc", "docx": return "doc.text.fill"
        case "xls", "xlsx", "csv": return "tablecells.fill"
        case "ppt", "pptx": return "rectangle.on.rectangle.angled"
        case "png", "jpg", "jpeg", "webp", "heic", "gif": return "photo.fill"
        case "mp4", "mov", "webm": return "film.fill"
        case "zip", "rar", "7z", "tar", "gz": return "doc.zipper"
        case "md", "markdown", "json", "log", "swift", "js", "ts", "py", "sh", "yaml", "yml":
            return "chevron.left.forwardslash.chevron.right"
        default: return "doc.fill"
        }
    }

    private func iconColor(for filename: String) -> Color {
        let ext = (filename as NSString).pathExtension.lowercased()
        switch ext {
        case "pdf": return DesignTokens.dangerCoral
        case "xls", "xlsx", "csv": return DesignTokens.runningMint
        case "ppt", "pptx": return DesignTokens.warningAmber
        case "png", "jpg", "jpeg", "webp", "heic", "gif": return DesignTokens.auroraViolet
        case "md", "markdown", "json", "log", "swift", "js", "ts", "py": return DesignTokens.auroraCyan
        default: return DesignTokens.auroraBlue
        }
    }
}
