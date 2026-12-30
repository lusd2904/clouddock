import SwiftUI

/// 网络与证书诊断台（一键并发测延迟 · HTTP 状态码 · SSE 通道 · TLS 证书到期天数预警）
struct DiagnosticsSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.cloudDockTheme) private var cloudTheme

    let apps: [CloudApp]
    @ObservedObject var accountManager: CloudAccountManager
    var embeddedInNavigation: Bool = false

    @State private var report: NetworkDiagnosticReport? = nil
    @State private var isRunning: Bool = false

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    var body: some View {
        Group {
            if embeddedInNavigation {
                diagnosticsList
            } else {
                NavigationStack {
                    diagnosticsList
                }
            }
        }
    }

    private var diagnosticsList: some View {
        List {
            Group {
                // 1. 诊断总览卡片
                Section {
                    HStack(spacing: 14) {
                        ZStack {
                            Circle()
                                .fill(cloudTheme.accentColor.opacity(0.16))
                                .frame(width: 46, height: 46)
                            if isRunning {
                                ProgressView()
                            } else {
                                Image(systemName: "waveform.path.ecg")
                                    .font(.title3.bold())
                                    .foregroundStyle(cloudTheme.accentColor)
                            }
                        }

                        VStack(alignment: .leading, spacing: 3) {
                            if let report {
                                Text("在线 \(report.healthyAppCount) / \(report.appItems.count) 个应用")
                                    .font(.headline)
                                Text("最近检测：\(Self.timeFormatter.string(from: report.generatedAt))")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            } else {
                                Text(isRunning ? "正在检测网络连接..." : "网络检测")
                                    .font(.headline)
                                Text("检测各应用访问速度、可用状态与安全证书有效期")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }

                        Spacer()

                        Button {
                            Task { await runDiagnostics() }
                        } label: {
                            Text(isRunning ? "检测中" : "重测")
                                .font(.caption.bold())
                                .foregroundStyle(.white)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .background(cloudTheme.accentColor, in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .disabled(isRunning)
                    }
                    .padding(.vertical, 4)
                }

                // 2. 云壳服务器与 SSE 实时通道
                Section("云壳服务端与实时通道") {
                    HStack {
                        Label("SSE 实时推送通道", systemImage: "antenna.radiowaves.left.and.right")
                            .font(.subheadline)
                        Spacer()
                        let connected = report?.isSSEConnected ?? accountManager.isStreamConnected
                        HStack(spacing: 5) {
                            Circle()
                                .fill(connected ? DesignTokens.runningMint : DesignTokens.warningAmber)
                                .frame(width: 8, height: 8)
                            Text(connected ? "已连接" : "未连接")
                                .font(.caption.bold())
                                .foregroundStyle(connected ? DesignTokens.runningMint : DesignTokens.warningAmber)
                        }
                    }

                    if let server = report?.serverHealthResult {
                        probeRow(server)
                    } else if accountManager.normalizedBaseURL.isEmpty {
                        Text("尚未配置云壳服务器地址")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                // 3. 各云应用探测明细
                if let report {
                    Section("应用链路与证书（\(report.appItems.count)）") {
                        if report.appItems.isEmpty {
                            Text("当前暂无外部网络云应用")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        } else {
                            ForEach(report.appItems) { item in
                                VStack(alignment: .leading, spacing: 8) {
                                    Text(item.appName)
                                        .font(.subheadline.bold())

                                    probeRow(item.primaryResult)

                                    if let lan = item.lanResult {
                                        Divider()
                                        probeRow(lan)
                                    }
                                }
                                .padding(.vertical, 4)
                            }
                        }
                    }
                }
            }
            .cloudGlassRow(theme: cloudTheme)
        }
        .cloudGlassForm(theme: cloudTheme)
        .navigationTitle("网络检测")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if !embeddedInNavigation {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
        }
        .refreshable {
            await runDiagnostics()
        }
        .task {
            if report == nil {
                await runDiagnostics()
            }
        }
    }

    private func probeRow(_ probe: EndpointProbeResult) -> some View {
        let statusColor: Color = {
            if !probe.reachable { return DesignTokens.dangerCoral }
            if let code = probe.statusCode, code >= 400 { return DesignTokens.warningAmber }
            return DesignTokens.runningMint
        }()

        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Circle()
                    .fill(statusColor)
                    .frame(width: 8, height: 8)
                Text(probe.label)
                    .font(.caption.bold())
                    .foregroundStyle(.primary)
                Text(URL(string: probe.url)?.host ?? probe.url)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                Text(probe.statusSummary)
                    .font(.caption2.bold().monospacedDigit())
                    .foregroundStyle(statusColor)
            }

            if let days = probe.tlsDaysRemaining {
                let certColor: Color = days <= 0
                    ? DesignTokens.dangerCoral
                    : (days < 14 ? DesignTokens.warningAmber : DesignTokens.runningMint)
                HStack(spacing: 6) {
                    Image(systemName: days < 14 ? "exclamationmark.shield.fill" : "lock.shield.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(certColor)
                    Text(days <= 0 ? "TLS 证书已过期" : "TLS 证书剩余 \(days) 天")
                        .font(.caption2.bold())
                        .foregroundStyle(certColor)
                    if let subject = probe.tlsSubject, !subject.isEmpty {
                        Text("· \(subject)")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
            }
        }
    }

    private func runDiagnostics() async {
        guard !isRunning else { return }
        isRunning = true
        defer { isRunning = false }
        let base = accountManager.normalizedBaseURL
        let result = await NetworkDiagnosticsService.runFullDiagnostics(
            apps: apps,
            serverBaseURL: base.isEmpty ? nil : base,
            isSSEConnected: accountManager.isStreamConnected
        )
        withAnimation(.easeInOut(duration: 0.2)) {
            report = result
        }
    }
}
