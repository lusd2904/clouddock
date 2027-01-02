import SwiftUI
import UIKit

/// 端内运行日志查看器与一键脱敏导出台（基于 iOS `OSLogStore`，零额外权限、离线可用）
struct RuntimeLogsSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.cloudDockTheme) private var cloudTheme

    var embeddedInNavigation: Bool = false
    var onToast: ((String) -> Void)? = nil

    @State private var entries: [AppLogEntry] = []
    @State private var selectedCategory: String = "全部"
    @State private var errorsOnly: Bool = false
    @State private var searchText: String = ""
    @State private var isLoading: Bool = false

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        return f
    }()

    private var availableCategories: [String] {
        let present = Set(entries.map(\.category))
        let ordered = AppLog.allCategories.filter { present.contains($0) }
        let extra = present.subtracting(ordered).sorted()
        return ["全部"] + ordered + extra
    }

    private var filteredEntries: [AppLogEntry] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return entries.filter { item in
            if selectedCategory != "全部", item.category != selectedCategory {
                return false
            }
            if errorsOnly, item.level.severityRank < AppLogLevel.error.severityRank {
                return false
            }
            if !query.isEmpty {
                let hit = item.message.lowercased().contains(query)
                    || item.category.lowercased().contains(query)
                    || item.level.rawValue.lowercased().contains(query)
                if !hit { return false }
            }
            return true
        }
    }

    private var exportReportText: String {
        AppLogReader.formatExportReport(entries: filteredEntries)
    }

    var body: some View {
        Group {
            if embeddedInNavigation {
                logsContent
            } else {
                NavigationStack {
                    logsContent
                }
            }
        }
    }

    private var logsContent: some View {
        List {
            Group {
                Section {
                    HStack(spacing: 12) {
                        ZStack {
                            Circle()
                                .fill(cloudTheme.accentColor.opacity(0.16))
                                .frame(width: 42, height: 42)
                            if isLoading {
                                ProgressView()
                            } else {
                                Image(systemName: "doc.text.magnifyingglass")
                                    .font(.headline)
                                    .foregroundStyle(cloudTheme.accentColor)
                            }
                        }

                        VStack(alignment: .leading, spacing: 2) {
                            Text("当前进程日志（\(filteredEntries.count) / \(entries.count)）")
                                .font(.subheadline.bold())
                            Text("导出时自动脱敏 Token、Key 与加密凭证")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }

                        Spacer()

                        Button {
                            Task { await reloadLogs() }
                        } label: {
                            Image(systemName: "arrow.clockwise")
                                .font(.caption.bold())
                                .foregroundStyle(.white)
                                .padding(8)
                                .background(cloudTheme.accentColor, in: Circle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("刷新运行日志")
                    }
                    .padding(.vertical, 2)

                    Picker("模块筛选", selection: $selectedCategory) {
                        ForEach(availableCategories, id: \.self) { cat in
                            Text(cat).tag(cat)
                        }
                    }

                    Toggle("仅显示错误与崩溃警告", isOn: $errorsOnly)

                    HStack(spacing: 10) {
                        Button {
                            UIPasteboard.general.string = exportReportText
                            onToast?("已复制 \(filteredEntries.count) 条脱敏日志")
                        } label: {
                            Label("复制日志", systemImage: "doc.on.doc")
                                .font(.caption.bold())
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 8)
                                .background(cloudTheme.accentColor.opacity(0.15), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .disabled(filteredEntries.isEmpty)

                        ShareLink(item: exportReportText, subject: Text("CloudDock 诊断日志")) {
                            Label("导出分享", systemImage: "square.and.arrow.up")
                                .font(.caption.bold())
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 8)
                                .background(DesignTokens.runningMint.opacity(0.16), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .disabled(filteredEntries.isEmpty)
                    }
                }

                Section("日志明细（最新在前）") {
                    if filteredEntries.isEmpty {
                        Text(entries.isEmpty ? "当前进程暂无捕获到的日志条目" : "没有符合筛选条件的日志")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(filteredEntries) { entry in
                            VStack(alignment: .leading, spacing: 4) {
                                HStack(spacing: 6) {
                                    Text(entry.level.rawValue)
                                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                                        .foregroundStyle(.white)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(levelColor(entry.level), in: Capsule())

                                    Text(entry.category)
                                        .font(.caption2.bold())
                                        .foregroundStyle(cloudTheme.accentColor)

                                    Spacer()

                                    Text(Self.timeFormatter.string(from: entry.date))
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }

                                Text(entry.message)
                                    .font(.caption.monospaced())
                                    .foregroundStyle(.primary)
                                    .textSelection(.enabled)
                            }
                            .padding(.vertical, 3)
                        }
                    }
                }
            }
            .cloudGlassRow(theme: cloudTheme)
        }
        .cloudGlassForm(theme: cloudTheme)
        .searchable(text: $searchText, prompt: "搜索模块或关键词")
        .navigationTitle("运行日志")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if !embeddedInNavigation {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
        }
        .refreshable {
            await reloadLogs()
        }
        .task {
            if entries.isEmpty {
                await reloadLogs()
            }
        }
    }

    private func levelColor(_ level: AppLogLevel) -> Color {
        switch level {
        case .debug: return .secondary
        case .info: return DesignTokens.runningMint
        case .notice: return cloudTheme.accentColor
        case .error: return DesignTokens.warningAmber
        case .fault: return DesignTokens.dangerCoral
        }
    }

    private func reloadLogs() async {
        guard !isLoading else { return }
        isLoading = true
        defer { isLoading = false }
        let fetched = await Task.detached(priority: .userInitiated) {
            AppLogReader.fetchRecentEntries(limit: 500)
        }.value
        entries = fetched
    }
}
