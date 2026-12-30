import CoreImage
import CoreImage.CIFilterBuiltins
import SwiftUI
import UIKit

/// 电脑传文件（局域网免数据线互传文件、同步剪贴板、拖入离线应用包）
struct WiFiDropSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.cloudDockTheme) private var cloudTheme

    var embeddedInNavigation: Bool = false
    let onToast: (String) -> Void

    @ObservedObject private var server = WiFiDropServer.shared

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    var body: some View {
        Group {
            if embeddedInNavigation {
                dropBody
            } else {
                NavigationStack {
                    dropBody
                }
            }
        }
    }

    private var dropBody: some View {
        ScrollView {
            VStack(spacing: 16) {
                // 1. 顶部控制卡片
                VStack(spacing: 14) {
                    ZStack {
                        Circle()
                            .fill((server.isRunning ? DesignTokens.runningMint : cloudTheme.accentColor).opacity(0.16))
                            .frame(width: 68, height: 68)
                        Image(systemName: server.isRunning ? "wifi" : "laptopcomputer.and.iphone")
                            .font(.system(size: 28, weight: .bold))
                            .foregroundStyle(server.isRunning ? DesignTokens.runningMint : cloudTheme.accentColor)
                    }

                    VStack(spacing: 4) {
                        Text(server.isRunning ? "传文件服务已开启" : "电脑与手机互传文件")
                            .font(.headline)
                        Text(server.isRunning
                             ? "请确保电脑和手机连接在同一个 Wi-Fi 下"
                             : "无需数据线，用电脑浏览器即可双向传文件、同步剪贴板或安装离线包")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }

                    Button {
                        if server.isRunning {
                            server.stop()
                            onToast("已停止传文件服务")
                        } else {
                            server.start()
                        }
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: server.isRunning ? "stop.fill" : "play.fill")
                            Text(server.isRunning ? "停止服务" : "开启传输")
                                .bold()
                        }
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 13)
                        .background {
                            if server.isRunning {
                                RoundedRectangle(cornerRadius: 14, style: .continuous)
                                    .fill(DesignTokens.dangerCoral)
                            } else {
                                RoundedRectangle(cornerRadius: 14, style: .continuous)
                                    .fill(cloudTheme.primaryButtonGradient)
                            }
                        }
                    }
                    .buttonStyle(.plain)

                    if let err = server.lastError, !err.isEmpty {
                        Text(err)
                            .font(.caption)
                            .foregroundStyle(DesignTokens.dangerCoral)
                    }
                }
                .padding(18)
                .background(cardBackground)

                // 2. 开启后的局域网地址 + 原生高清二维码
                if server.isRunning && !server.serverURL.isEmpty {
                    VStack(spacing: 14) {
                        Text("在电脑浏览器中打开以下网址")
                            .font(.caption.bold())
                            .foregroundStyle(.secondary)

                        HStack(spacing: 10) {
                            Text(server.serverURL)
                                .font(.system(size: 16, weight: .bold, design: .monospaced))
                                .foregroundStyle(cloudTheme.accentColor)
                                .lineLimit(1)
                                .minimumScaleFactor(0.75)
                                .textSelection(.enabled)

                            Spacer()

                            Button {
                                UIPasteboard.general.string = server.serverURL
                                onToast("已复制局域网网址")
                            } label: {
                                Label("复制", systemImage: "doc.on.doc")
                                    .font(.caption.bold())
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 7)
                                    .background(cloudTheme.accentColor, in: Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(12)
                        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 12, style: .continuous))

                        if let qrImage = generateQRCode(from: server.serverURL) {
                            VStack(spacing: 8) {
                                Image(uiImage: qrImage)
                                    .interpolation(.none)
                                    .resizable()
                                    .scaledToFit()
                                    .frame(width: 176, height: 176)
                                    .padding(12)
                                    .background(Color.white, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                                    .shadow(color: .black.opacity(0.08), radius: 8, y: 3)

                                Text("扫码或输入上方网址即可直连")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }

                        VStack(alignment: .leading, spacing: 6) {
                            featureRow(icon: "arrow.up.arrow.down.circle.fill", text: "电脑拖拽文件直接存入手机「下载的文件」")
                            featureRow(icon: "doc.on.clipboard.fill", text: "手机与电脑双向互传剪贴板文字")
                            featureRow(icon: "shippingbox.fill", text: "拖入 .zip 离线包一键安装到桌面")
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.top, 4)
                    }
                    .padding(16)
                    .background(cardBackground)
                }

                // 3. 实时传输记录
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("传输记录（\(server.transferLogs.count)）")
                            .font(.caption.bold())
                            .foregroundStyle(.secondary)
                        Spacer()
                        if !server.transferLogs.isEmpty {
                            Button("清空") {
                                server.clearLogs()
                            }
                            .font(.caption.bold())
                            .foregroundStyle(DesignTokens.dangerCoral)
                            .buttonStyle(.plain)
                        }
                    }

                    if server.transferLogs.isEmpty {
                        Text("暂无传输记录")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                            .frame(maxWidth: .infinity, alignment: .center)
                            .padding(.vertical, 16)
                    } else {
                        VStack(spacing: 0) {
                            ForEach(Array(server.transferLogs.prefix(30).enumerated()), id: \.element.id) { idx, log in
                                HStack(spacing: 10) {
                                    Image(systemName: directionIcon(log.direction))
                                        .font(.subheadline)
                                        .foregroundStyle(directionColor(log.direction))
                                        .frame(width: 24)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(log.summary)
                                            .font(.caption.bold())
                                            .foregroundStyle(.primary)
                                            .lineLimit(1)
                                        if !log.detail.isEmpty {
                                            Text(log.detail)
                                                .font(.caption2)
                                                .foregroundStyle(.secondary)
                                                .lineLimit(1)
                                        }
                                    }
                                    Spacer()
                                    Text(Self.timeFormatter.string(from: log.timestamp))
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(.tertiary)
                                }
                                .padding(.vertical, 9)

                                if idx < min(server.transferLogs.count, 30) - 1 {
                                    Divider()
                                }
                            }
                        }
                    }
                }
                .padding(16)
                .background(cardBackground)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 14)
        }
        .cloudGlassForm(theme: cloudTheme)
        .navigationTitle("电脑传文件")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if !embeddedInNavigation {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
        }
    }

    private var cardBackground: some View {
        DesignTokens.settingsRowBackground(for: cloudTheme)
            .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .stroke(DesignTokens.homeWidgetBorder(for: cloudTheme).opacity(0.65), lineWidth: 0.8)
            )
    }

    private func featureRow(icon: String, text: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
                .font(.caption)
                .foregroundStyle(cloudTheme.accentColor)
                .frame(width: 18)
            Text(text)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func directionIcon(_ dir: String) -> String {
        switch dir {
        case "upload": return "arrow.down.circle.fill"
        case "download": return "arrow.up.circle.fill"
        case "clip": return "doc.on.clipboard.fill"
        case "hotreload": return "shippingbox.fill"
        default: return "info.circle.fill"
        }
    }

    private func directionColor(_ dir: String) -> Color {
        switch dir {
        case "upload": return DesignTokens.runningMint
        case "download": return DesignTokens.auroraBlue
        case "clip": return DesignTokens.warningAmber
        case "hotreload": return DesignTokens.auroraViolet
        default: return .secondary
        }
    }

    private func generateQRCode(from string: String) -> UIImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(string.utf8)
        filter.correctionLevel = "M"
        guard let outputImage = filter.outputImage else { return nil }
        let scaled = outputImage.transformed(by: CGAffineTransform(scaleX: 10, y: 10))
        let context = CIContext()
        guard let cgImage = context.createCGImage(scaled, from: scaled.extent) else { return nil }
        return UIImage(cgImage: cgImage)
    }
}
