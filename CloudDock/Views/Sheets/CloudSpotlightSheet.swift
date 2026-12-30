import SwiftUI
import UIKit

/// 全局统一命令栏（模糊聚合搜索 7 大数据源 + 数学/Base64/时间戳内联极客工具）
struct CloudSpotlightSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.cloudDockTheme) private var cloudTheme

    let apps: [CloudApp]
    let widgets: [CloudWidget]
    let messages: [CloudMessage]
    let clips: [CloudClipItem]
    let readLater: [CloudReadLaterItem]
    let actions: [CloudWebhookAction]
    @ObservedObject var accountManager: CloudAccountManager

    let onOpenApp: (CloudApp) -> Void
    let onOpenURL: (String) -> Void
    let onOpenReadLater: (CloudReadLaterItem) -> Void
    let onOpenDownloads: () -> Void
    let onToast: (String) -> Void

    @ObservedObject private var downloadManager = DownloadManager.shared
    @ObservedObject private var privacyLock = PrivacyLockManager.shared

    @State private var query: String = ""
    @State private var runningActionId: String? = nil
    @FocusState private var isSearchFocused: Bool

    private var trimmedQuery: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var lowerQuery: String {
        trimmedQuery.lowercased()
    }

    // MARK: - 7 大聚合检索结果

    private var matchedApps: [CloudApp] {
        let visible = apps.filter { app in
            if app.isSystemApp { return false }
            if app.isHidden && !privacyLock.isHiddenSpaceUnlocked { return false }
            return true
        }
        guard !lowerQuery.isEmpty else { return Array(visible.prefix(6)) }
        return visible.filter {
            $0.name.lowercased().contains(lowerQuery)
                || $0.subtitle.lowercased().contains(lowerQuery)
                || $0.entryURL.lowercased().contains(lowerQuery)
                || $0.category.lowercased().contains(lowerQuery)
        }
    }

    private var matchedWidgets: [CloudWidget] {
        guard !lowerQuery.isEmpty else { return [] }
        return widgets.filter {
            $0.title.lowercased().contains(lowerQuery)
                || $0.subtitle.lowercased().contains(lowerQuery)
                || $0.payloadJSON.lowercased().contains(lowerQuery)
        }
    }

    private var matchedActions: [CloudWebhookAction] {
        guard !lowerQuery.isEmpty else { return Array(actions.prefix(3)) }
        return actions.filter {
            $0.name.lowercased().contains(lowerQuery)
                || $0.subtitle.lowercased().contains(lowerQuery)
                || $0.url.lowercased().contains(lowerQuery)
        }
    }

    private var matchedMessages: [CloudMessage] {
        guard !lowerQuery.isEmpty else { return [] }
        return Array(messages.filter {
            $0.title.lowercased().contains(lowerQuery)
                || $0.body.lowercased().contains(lowerQuery)
                || $0.group.lowercased().contains(lowerQuery)
        }.prefix(8))
    }

    private var matchedClips: [CloudClipItem] {
        guard !lowerQuery.isEmpty else { return [] }
        return Array(clips.filter {
            $0.title.lowercased().contains(lowerQuery)
                || $0.content.lowercased().contains(lowerQuery)
                || $0.sourceApp.lowercased().contains(lowerQuery)
        }.prefix(8))
    }

    private var matchedReadLater: [CloudReadLaterItem] {
        guard !lowerQuery.isEmpty else { return [] }
        return Array(readLater.filter {
            $0.title.lowercased().contains(lowerQuery)
                || $0.host.lowercased().contains(lowerQuery)
                || $0.excerpt.lowercased().contains(lowerQuery)
        }.prefix(8))
    }

    private var matchedDownloads: [DownloadedFileItem] {
        guard !lowerQuery.isEmpty else { return [] }
        return Array(downloadManager.downloadedFiles.filter {
            $0.filename.lowercased().contains(lowerQuery)
                || $0.appId.lowercased().contains(lowerQuery)
        }.prefix(8))
    }

    // MARK: - 内联极客工具

    private var geekResult: GeekToolResult? {
        GeekToolEvaluator.evaluate(trimmedQuery)
    }

    private var hasAnyResult: Bool {
        geekResult != nil
            || !matchedApps.isEmpty
            || !matchedWidgets.isEmpty
            || !matchedActions.isEmpty
            || !matchedMessages.isEmpty
            || !matchedClips.isEmpty
            || !matchedReadLater.isEmpty
            || !matchedDownloads.isEmpty
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                searchBar
                    .padding(.horizontal, 16)
                    .padding(.top, 10)
                    .padding(.bottom, 8)

                List {
                    Group {
                        // 极客内联工具结果卡
                        if let geek = geekResult {
                            Section(geek.category) {
                                Button {
                                    UIPasteboard.general.string = geek.copyValue
                                    onToast("已复制：\(geek.copyValue)")
                                } label: {
                                    HStack(spacing: 12) {
                                        Image(systemName: geek.icon)
                                            .font(.title3.bold())
                                            .foregroundStyle(cloudTheme.accentColor)
                                            .frame(width: 34, height: 34)
                                            .background(cloudTheme.accentColor.opacity(0.14), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                                        VStack(alignment: .leading, spacing: 3) {
                                            Text(geek.primaryText)
                                                .font(.headline.monospaced())
                                                .foregroundStyle(.primary)
                                            if let sub = geek.secondaryText, !sub.isEmpty {
                                                Text(sub)
                                                    .font(.caption)
                                                    .foregroundStyle(.secondary)
                                            }
                                        }
                                        Spacer()
                                        Text("轻点复制")
                                            .font(.caption2.bold())
                                            .foregroundStyle(cloudTheme.accentColor)
                                    }
                                    .padding(.vertical, 4)
                                }
                                .buttonStyle(.plain)
                            }
                        }

                        if !matchedApps.isEmpty {
                            Section(lowerQuery.isEmpty ? "常用云应用" : "云应用（\(matchedApps.count)）") {
                                ForEach(matchedApps) { app in
                                    Button {
                                        dismiss()
                                        onOpenApp(app)
                                    } label: {
                                        HStack(spacing: 12) {
                                            AppGlyphBox(
                                                iconURL: app.iconURL,
                                                symbolName: app.symbolName,
                                                accentHex: app.accentHex,
                                                size: 36,
                                                cornerRadius: 9
                                            )
                                            VStack(alignment: .leading, spacing: 2) {
                                                Text(app.name).font(.subheadline.bold()).foregroundStyle(.primary)
                                                Text(app.displayHost).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                                            }
                                            Spacer()
                                            Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.tertiary)
                                        }
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }

                        if !matchedActions.isEmpty {
                            Section("快捷按钮") {
                                ForEach(matchedActions) { action in
                                    Button {
                                        Task { await runWebhookAction(action) }
                                    } label: {
                                        HStack(spacing: 12) {
                                            Image(systemName: action.iconSymbol)
                                                .foregroundStyle(.white)
                                                .frame(width: 32, height: 32)
                                                .background(DesignTokens.gradient(for: action.accentHex), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                                            VStack(alignment: .leading, spacing: 2) {
                                                Text(action.name).font(.subheadline.bold()).foregroundStyle(.primary)
                                                Text(action.subtitle.isEmpty ? "\(action.method) · 轻点立即执行" : action.subtitle)
                                                    .font(.caption2)
                                                    .foregroundStyle(.secondary)
                                                    .lineLimit(1)
                                            }
                                            Spacer()
                                            if runningActionId == action.id {
                                                ProgressView().controlSize(.small)
                                            } else {
                                                Text("执行")
                                                    .font(.caption2.bold())
                                                    .foregroundStyle(.white)
                                                    .padding(.horizontal, 9)
                                                    .padding(.vertical, 4)
                                                    .background(cloudTheme.accentColor, in: Capsule())
                                            }
                                        }
                                    }
                                    .buttonStyle(.plain)
                                    .disabled(runningActionId != nil)
                                }
                            }
                        }

                        if !matchedWidgets.isEmpty {
                            Section("桌面小组件") {
                                ForEach(matchedWidgets) { widget in
                                    Button {
                                        if !widget.jumpURL.isEmpty {
                                            dismiss()
                                            onOpenURL(widget.jumpURL)
                                        } else {
                                            UIPasteboard.general.string = widget.payloadJSON
                                            onToast("已复制「\(widget.title)」数据")
                                        }
                                    } label: {
                                        HStack(spacing: 10) {
                                            Image(systemName: widget.iconSymbol.hasPrefix("text:") ? "square.grid.2x2.fill" : widget.iconSymbol)
                                                .foregroundStyle(Color(hex: widget.accentHex))
                                                .frame(width: 24)
                                            VStack(alignment: .leading, spacing: 2) {
                                                Text(widget.title).font(.subheadline.bold()).foregroundStyle(.primary)
                                                Text(widget.template.displayName).font(.caption2).foregroundStyle(.secondary)
                                            }
                                            Spacer()
                                        }
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }

                        if !matchedMessages.isEmpty {
                            Section("历史消息") {
                                ForEach(matchedMessages) { msg in
                                    Button {
                                        if !msg.jumpUrl.isEmpty {
                                            dismiss()
                                            onOpenURL(msg.jumpUrl)
                                        } else {
                                            UIPasteboard.general.string = "\(msg.title)\n\(msg.body)"
                                            onToast("已复制消息内容")
                                        }
                                    } label: {
                                        VStack(alignment: .leading, spacing: 2) {
                                            HStack {
                                                Text(msg.title).font(.subheadline.bold()).foregroundStyle(.primary).lineLimit(1)
                                                Spacer()
                                                Text(msg.group).font(.caption2).foregroundStyle(.secondary)
                                            }
                                            Text(msg.body).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                                        }
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }

                        if !matchedClips.isEmpty {
                            Section("剪贴板历史") {
                                ForEach(matchedClips) { clip in
                                    Button {
                                        if clip.kind == .link, clip.content.hasPrefix("http") {
                                            dismiss()
                                            onOpenURL(clip.content)
                                        } else {
                                            UIPasteboard.general.string = clip.content
                                            onToast("已复制剪贴板内容")
                                        }
                                    } label: {
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(clip.title.isEmpty ? clip.kind.displayName : clip.title)
                                                .font(.subheadline.bold())
                                                .foregroundStyle(.primary)
                                            Text(clip.content)
                                                .font(.caption.monospaced())
                                                .foregroundStyle(.secondary)
                                                .lineLimit(2)
                                        }
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }

                        if !matchedReadLater.isEmpty {
                            Section("离线网页收藏") {
                                ForEach(matchedReadLater) { item in
                                    Button {
                                        dismiss()
                                        onOpenReadLater(item)
                                    } label: {
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(item.title).font(.subheadline.bold()).foregroundStyle(.primary).lineLimit(1)
                                            Text(item.host).font(.caption2).foregroundStyle(.secondary)
                                        }
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }

                        if !matchedDownloads.isEmpty {
                            Section("已下载文件") {
                                ForEach(matchedDownloads) { file in
                                    Button {
                                        dismiss()
                                        onOpenDownloads()
                                    } label: {
                                        HStack {
                                            Image(systemName: "doc.fill").foregroundStyle(cloudTheme.accentColor)
                                            VStack(alignment: .leading, spacing: 2) {
                                                Text(file.filename).font(.subheadline.bold()).foregroundStyle(.primary).lineLimit(1)
                                                Text(file.formattedSize).font(.caption2).foregroundStyle(.secondary)
                                            }
                                            Spacer()
                                        }
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }

                        if !lowerQuery.isEmpty && !hasAnyResult {
                            Section {
                                VStack(spacing: 8) {
                                    Image(systemName: "magnifyingglass")
                                        .font(.title2)
                                        .foregroundStyle(.secondary)
                                    Text("未找到与「\(trimmedQuery)」相关的内容")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 20)
                            }
                        }

                        if lowerQuery.isEmpty {
                            Section("极客快捷语法") {
                                Text("算式计算：128*36   ·   Base64：b64 hello   ·   时间戳：1735524000")
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .cloudGlassRow(theme: cloudTheme)
                }
                .listStyle(.insetGrouped)
                .scrollDismissesKeyboard(.interactively)
            }
            .cloudGlassForm(theme: cloudTheme)
            .navigationTitle("全局搜索")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
            .onAppear {
                downloadManager.refreshDownloadedFiles()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                    isSearchFocused = true
                }
            }
        }
    }

    private var searchBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
            TextField("搜应用、消息、剪贴板、文件，或输入算式 / b64 / 时间戳", text: $query)
                .font(.subheadline)
                .focused($isSearchFocused)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.search)
            if !query.isEmpty {
                Button { query = "" } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(Color.primary.opacity(0.08), lineWidth: 0.8)
        )
    }

    private func runWebhookAction(_ action: CloudWebhookAction) async {
        runningActionId = action.id
        defer { runningActionId = nil }
        do {
            let res = try await accountManager.runAction(id: action.id)
            if res.ok {
                onToast(res.summary?.isEmpty == false ? "\(action.name)：\(res.summary!)" : "已执行「\(action.name)」")
            } else {
                onToast("执行失败：\(res.error ?? "HTTP \(res.statusCode ?? 500)")")
            }
        } catch {
            onToast("执行失败：\(error.localizedDescription)")
        }
    }
}

// MARK: - 内联极客工具求值器（安全防崩）

private struct GeekToolResult {
    let category: String
    let icon: String
    let primaryText: String
    let secondaryText: String?
    let copyValue: String
}

private enum GeekToolEvaluator {
    private static let beijingFormatter: DateFormatter = {
        let f = DateFormatter()
        f.timeZone = TimeZone(identifier: "Asia/Shanghai")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f
    }()

    static func evaluate(_ raw: String) -> GeekToolResult? {
        guard !raw.isEmpty else { return nil }

        // 1. Base64 编解码：b64 <text>
        if raw.lowercased().hasPrefix("b64 ") {
            let payload = String(raw.dropFirst(4))
            guard !payload.isEmpty else { return nil }
            let encoded = Data(payload.utf8).base64EncodedString()
            if let decodedData = Data(base64Encoded: payload.trimmingCharacters(in: .whitespacesAndNewlines)),
               let decodedText = String(data: decodedData, encoding: .utf8),
               !decodedText.isEmpty,
               payload.count >= 4,
               payload.count % 4 == 0 {
                return GeekToolResult(
                    category: "Base64 解码",
                    icon: "text.badge.checkmark",
                    primaryText: decodedText,
                    secondaryText: "编码结果：\(encoded)",
                    copyValue: decodedText
                )
            }
            return GeekToolResult(
                category: "Base64 编码",
                icon: "number.square.fill",
                primaryText: encoded,
                secondaryText: "原文：\(payload)",
                copyValue: encoded
            )
        }

        // 2. Unix 10 位 / 13 位时间戳转北京时间
        if (raw.count == 10 || raw.count == 13), raw.allSatisfy(\.isNumber), let num = Double(raw) {
            let seconds = raw.count == 13 ? num / 1000.0 : num
            let date = Date(timeIntervalSince1970: seconds)
            let formatted = beijingFormatter.string(from: date)
            return GeekToolResult(
                category: "时间戳转换（北京时间）",
                icon: "clock.arrow.circlepath",
                primaryText: formatted,
                secondaryText: raw.count == 13 ? "毫秒级时间戳 (UTC+8)" : "秒级时间戳 (UTC+8)",
                copyValue: formatted
            )
        }

        // 3. 纯算术表达式（经严格词法与语法校验后调用 NSExpression，杜绝异常崩溃）
        if let value = evaluateSafeMath(raw) {
            let formatted = formatNumber(value)
            return GeekToolResult(
                category: "实时计算",
                icon: "equal.circle.fill",
                primaryText: "= \(formatted)",
                secondaryText: raw,
                copyValue: formatted
            )
        }

        return nil
    }

    private static func evaluateSafeMath(_ input: String) -> Double? {
        let compact = input
            .replacingOccurrences(of: "×", with: "*")
            .replacingOccurrences(of: "÷", with: "/")
            .replacingOccurrences(of: " ", with: "")
        guard compact.count >= 3, compact.count <= 80 else { return nil }

        let allowed = CharacterSet(charactersIn: "0123456789.+-*/()")
        guard compact.unicodeScalars.allSatisfy({ allowed.contains($0) }) else { return nil }
        guard compact.contains(where: { "+-*/".contains($0) }) else { return nil }

        // 词法 + 括号平衡校验，确保 NSExpression 绝不抛出 Objective-C NSException
        enum Tok { case num, op, lparen, rparen }
        var tokens: [Tok] = []
        var depth = 0
        let chars = Array(compact)
        var i = 0
        while i < chars.count {
            let c = chars[i]
            if c.isNumber || c == "." {
                var dotCount = 0
                var len = 0
                while i < chars.count && (chars[i].isNumber || chars[i] == ".") {
                    if chars[i] == "." { dotCount += 1 }
                    len += 1
                    i += 1
                }
                guard dotCount <= 1, len > 0 else { return nil }
                if let last = tokens.last, last == .num || last == .rparen { return nil }
                tokens.append(.num)
                continue
            } else if c == "(" {
                if let last = tokens.last, last == .num || last == .rparen { return nil }
                depth += 1
                tokens.append(.lparen)
            } else if c == ")" {
                depth -= 1
                guard depth >= 0 else { return nil }
                guard let last = tokens.last, last == .num || last == .rparen else { return nil }
                tokens.append(.rparen)
            } else if "+-*/".contains(c) {
                if tokens.isEmpty || tokens.last == .lparen {
                    guard c == "-" || c == "+" else { return nil }
                } else if tokens.last == .op {
                    return nil
                }
                tokens.append(.op)
            } else {
                return nil
            }
            i += 1
        }
        guard depth == 0, let last = tokens.last, last == .num || last == .rparen else { return nil }

        // 将整数转为浮点字面量避免 NSExpression 整除截断（如 5/2 -> 2.5）
        let floatNormalized = normalizeIntegersToDoubles(compact)
        let expr = NSExpression(format: floatNormalized)
        guard let result = expr.expressionValue(with: nil, context: nil) as? NSNumber else { return nil }
        let dbl = result.doubleValue
        guard dbl.isFinite else { return nil }
        return dbl
    }

    private static func normalizeIntegersToDoubles(_ s: String) -> String {
        var out = ""
        let chars = Array(s)
        var i = 0
        while i < chars.count {
            if chars[i].isNumber || chars[i] == "." {
                var token = ""
                while i < chars.count && (chars[i].isNumber || chars[i] == ".") {
                    token.append(chars[i])
                    i += 1
                }
                if !token.contains(".") {
                    out.append(token + ".0")
                } else {
                    out.append(token)
                }
            } else {
                out.append(chars[i])
                i += 1
            }
        }
        return out
    }

    private static func formatNumber(_ value: Double) -> String {
        if abs(value.rounded() - value) < 1e-9 && abs(value) < 1e15 {
            return String(format: "%.0f", value)
        }
        let formatter = NumberFormatter()
        formatter.maximumFractionDigits = 6
        formatter.minimumFractionDigits = 0
        formatter.numberStyle = .decimal
        formatter.usesGroupingSeparator = false
        return formatter.string(from: NSNumber(value: value)) ?? "\(value)"
    }
}
