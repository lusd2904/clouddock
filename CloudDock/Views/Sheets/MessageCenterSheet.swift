import SwiftUI
import SwiftData

/// 内置固定全屏应用「消息中心」（支持交互式 Webhook 动作胶囊 + 勿扰与分组静音）
struct MessageCenterSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    @Query(sort: \CloudMessage.createdAt, order: .reverse) private var messages: [CloudMessage]

    @ObservedObject var accountManager: CloudAccountManager
    @ObservedObject var settings: AppSettings
    var theme: AppAppearanceMode = .light
    var embeddedAsApp: Bool = true
    let onOpenJumpURL: (String) -> Void
    let onRefreshMessages: () async -> Void
    var onShowToast: ((String) -> Void)? = nil

    @State private var selectedGroup: String = "全部"
    @State private var isRefreshing: Bool = false
    @State private var showDNDSettings: Bool = false
    @State private var runningActionKey: String? = nil
    @State private var pendingActionConfirm: PendingMessageAction? = nil
    @State private var inlineBanner: String? = nil

    private struct PendingMessageAction: Identifiable {
        let id = UUID()
        let message: CloudMessage
        let actionIndex: Int
        let action: MessageActionItem
    }

    private static let messageDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm:ss"
        return f
    }()

    private var groups: [String] {
        var list = ["全部"]
        let dynamic = Set(messages.map(\.group)).sorted()
        list.append(contentsOf: dynamic)
        return list
    }

    private var allDynamicGroups: [String] {
        Array(Set(messages.map(\.group)).union(settings.mutedMessageGroups)).sorted()
    }

    private var filtered: [CloudMessage] {
        if selectedGroup == "全部" { return messages }
        return messages.filter { $0.group == selectedGroup }
    }

    private var unreadCount: Int {
        messages.filter { !$0.isRead }.count
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if let inlineBanner {
                    Text(inlineBanner)
                        .font(.caption.bold())
                        .foregroundStyle(.white)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(theme.accentColor, in: Capsule())
                        .padding(.top, 6)
                }

                if groups.count > 1 {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(groups, id: \.self) { g in
                                let active = selectedGroup == g
                                let muted = g != "全部" && settings.isGroupMuted(g)
                                Button {
                                    withAnimation(.snappy) { selectedGroup = g }
                                } label: {
                                    HStack(spacing: 4) {
                                        if muted {
                                            Image(systemName: "bell.slash.fill")
                                                .font(.system(size: 10))
                                        }
                                        Text(g)
                                            .font(.caption.bold())
                                    }
                                    .foregroundStyle(active ? .white : .primary)
                                    .padding(.horizontal, 12)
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
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                    }
                }

                if filtered.isEmpty {
                    Spacer()
                    VStack(spacing: 10) {
                        Image(systemName: "bell.slash")
                            .font(.system(size: 36, weight: .light))
                            .foregroundStyle(.secondary)
                        Text("暂无消息")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                } else {
                    List {
                        ForEach(filtered) { msg in
                            messageCard(msg)
                                .listRowBackground(Color.clear)
                                .listRowSeparator(.hidden)
                                .listRowInsets(EdgeInsets(top: 5, leading: 14, bottom: 5, trailing: 14))
                                .swipeActions(edge: .trailing) {
                                    Button(role: .destructive) {
                                        deleteMessage(msg)
                                    } label: {
                                        Label("删除", systemImage: "trash")
                                    }
                                    if !msg.isRead {
                                        Button {
                                            markRead(msg)
                                        } label: {
                                            Label("标已读", systemImage: "checkmark.circle")
                                        }
                                        .tint(DesignTokens.runningMint)
                                    }
                                }
                        }
                    }
                    .listStyle(.plain)
                    .scrollContentBackground(.hidden)
                    .refreshable {
                        await onRefreshMessages()
                    }
                }
            }
            .cloudGlassForm(theme: theme)
            .navigationTitle(unreadCount > 0 ? "消息中心 (\(unreadCount))" : "消息中心")
            .navigationBarTitleDisplayMode(embeddedAsApp ? .large : .inline)
            .toolbar {
                if !embeddedAsApp {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("关闭") { dismiss() }
                    }
                }
                ToolbarItemGroup(placement: .primaryAction) {
                    if unreadCount > 0 {
                        Button("全部已读") {
                            markAllRead()
                        }
                        .font(.caption.bold())
                    }
                    Menu {
                        Button {
                            showDNDSettings = true
                        } label: {
                            Label("勿扰与分组静音", systemImage: settings.dndEnabled ? "moon.fill" : "moon")
                        }
                        Button {
                            Task {
                                isRefreshing = true
                                await onRefreshMessages()
                                isRefreshing = false
                            }
                        } label: {
                            Label("刷新云端消息", systemImage: "arrow.clockwise")
                        }
                        Divider()
                        Button(role: .destructive) {
                            clearReadMessages()
                        } label: {
                            Label("清空已读消息", systemImage: "trash")
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                }
            }
            .sheet(isPresented: $showDNDSettings) {
                NotificationDNDSettingsSheet(
                    settings: settings,
                    groups: allDynamicGroups,
                    theme: theme
                )
            }
            .alert(
                "确认执行操作？",
                isPresented: Binding(
                    get: { pendingActionConfirm != nil },
                    set: { if !$0 { pendingActionConfirm = nil } }
                ),
                presenting: pendingActionConfirm
            ) { item in
                Button("取消", role: .cancel) {}
                Button(item.action.label, role: item.action.style == "destructive" ? .destructive : nil) {
                    Task { await executeMessageAction(item.message, index: item.actionIndex, action: item.action) }
                }
            } message: { item in
                Text("将通过云端服务端安全触发「\(item.action.label)」(\(item.action.method))。")
            }
            .task {
                if accountManager.isLoggedIn {
                    await onRefreshMessages()
                }
            }
        }
    }

    private func messageCard(_ msg: CloudMessage) -> some View {
        let levelColor: Color = {
            switch msg.level {
            case "critical": return DesignTokens.dangerCoral
            case "warn": return DesignTokens.warningAmber
            default: return DesignTokens.auroraBlue
            }
        }()
        let actions = msg.actions

        return VStack(alignment: .leading, spacing: 8) {
            Button {
                markRead(msg)
                if !msg.jumpUrl.isEmpty {
                    if embeddedAsApp {
                        onOpenJumpURL(msg.jumpUrl)
                    } else {
                        dismiss()
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                            onOpenJumpURL(msg.jumpUrl)
                        }
                    }
                }
            } label: {
                VStack(alignment: .leading, spacing: 7) {
                    HStack(spacing: 8) {
                        Circle()
                            .fill(msg.isRead ? Color.secondary.opacity(0.28) : levelColor)
                            .frame(width: 8, height: 8)
                        Text(msg.title)
                            .font(.subheadline.bold())
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        Spacer()
                        Text(msg.group)
                            .font(.caption2.bold())
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(levelColor.opacity(0.16), in: Capsule())
                            .foregroundStyle(levelColor)
                    }

                    Text(msg.body)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(4)
                        .fixedSize(horizontal: false, vertical: true)

                    HStack {
                        Text(Self.messageDateFormatter.string(from: msg.createdAt))
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                        Spacer()
                        if !msg.jumpUrl.isEmpty {
                            Image(systemName: "arrow.up.right")
                                .font(.caption2.bold())
                                .foregroundStyle(DesignTokens.auroraBlue)
                        }
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            // 交互式 Webhook 动作胶囊按钮
            if !actions.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(Array(actions.enumerated()), id: \.offset) { idx, action in
                            let key = "\(msg.id)#\(idx)"
                            let isRunning = runningActionKey == key
                            let tint: Color = {
                                switch action.style.lowercased() {
                                case "destructive", "danger": return DesignTokens.dangerCoral
                                case "primary": return theme.accentColor
                                case "success": return DesignTokens.runningMint
                                default: return DesignTokens.auroraBlue
                                }
                            }()

                            Button {
                                markRead(msg)
                                if action.confirm {
                                    pendingActionConfirm = PendingMessageAction(message: msg, actionIndex: idx, action: action)
                                } else {
                                    Task { await executeMessageAction(msg, index: idx, action: action) }
                                }
                            } label: {
                                HStack(spacing: 5) {
                                    if isRunning {
                                        ProgressView().controlSize(.mini)
                                    } else {
                                        Image(systemName: action.style == "destructive" ? "exclamationmark.triangle.fill" : "bolt.fill")
                                            .font(.system(size: 10, weight: .bold))
                                    }
                                    Text(action.label)
                                        .font(.caption2.bold())
                                }
                                .foregroundStyle(action.style == "primary" || action.style == "destructive" ? .white : tint)
                                .padding(.horizontal, 11)
                                .padding(.vertical, 6)
                                .background(
                                    action.style == "primary" || action.style == "destructive"
                                        ? AnyShapeStyle(tint)
                                        : AnyShapeStyle(tint.opacity(0.15)),
                                    in: Capsule()
                                )
                            }
                            .buttonStyle(.plain)
                            .disabled(runningActionKey != nil)
                        }
                    }
                    .padding(.top, 2)
                }
            }
        }
        .padding(14)
        .background {
            DesignTokens.settingsRowBackground(for: theme)
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(
                    msg.isRead
                        ? (theme.isDarkTheme ? Color.white.opacity(0.12) : Color.black.opacity(0.07))
                        : levelColor.opacity(0.48),
                    lineWidth: 1
                )
        )
    }

    private func executeMessageAction(_ msg: CloudMessage, index: Int, action: MessageActionItem) async {
        guard msg.remoteId > 0 else {
            notifyToast("本地消息未关联远端 ID，无法触发回调")
            return
        }
        let key = "\(msg.id)#\(index)"
        runningActionKey = key
        defer { runningActionKey = nil }

        do {
            let res = try await accountManager.runMessageAction(messageId: msg.remoteId, actionIndex: index)
            if res.ok {
                let summary = (res.summary ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                notifyToast(summary.isEmpty ? "「\(action.label)」执行成功 (HTTP \(res.statusCode ?? 200))" : "\(action.label)：\(summary)")
            } else {
                notifyToast("「\(action.label)」失败：\(res.error ?? "HTTP \(res.statusCode ?? 500)")")
            }
        } catch {
            notifyToast("执行失败：\(error.localizedDescription)")
        }
    }

    private func notifyToast(_ text: String) {
        if let onShowToast {
            onShowToast(text)
        } else {
            withAnimation { inlineBanner = text }
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.6) {
                if inlineBanner == text {
                    withAnimation { inlineBanner = nil }
                }
            }
        }
    }

    private func markRead(_ msg: CloudMessage) {
        guard !msg.isRead else { return }
        msg.isRead = true
        try? modelContext.save()
        if msg.remoteId > 0 {
            Task { await accountManager.markMessageRead(remoteId: msg.remoteId) }
        }
    }

    private func markAllRead() {
        for m in messages where !m.isRead { m.isRead = true }
        try? modelContext.save()
        Task { await accountManager.markAllMessagesRead() }
    }

    private func deleteMessage(_ msg: CloudMessage) {
        let rid = msg.remoteId
        modelContext.delete(msg)
        try? modelContext.save()
        if rid > 0 {
            Task { await accountManager.deleteRemoteMessage(remoteId: rid) }
        }
    }

    private func clearReadMessages() {
        let readItems = messages.filter(\.isRead)
        for m in readItems {
            modelContext.delete(m)
        }
        try? modelContext.save()
        Task { await accountManager.clearReadRemoteMessages() }
    }
}

// MARK: - 轻量「勿扰与分组静音」配置面板

private struct NotificationDNDSettingsSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var settings: AppSettings
    let groups: [String]
    let theme: AppAppearanceMode

    private var startTimeBinding: Binding<Date> {
        Binding(
            get: {
                Calendar.current.date(from: DateComponents(hour: settings.dndStartHour, minute: settings.dndStartMinute)) ?? Date()
            },
            set: { date in
                let c = Calendar.current.dateComponents([.hour, .minute], from: date)
                settings.dndStartHour = c.hour ?? 23
                settings.dndStartMinute = c.minute ?? 0
            }
        )
    }

    private var endTimeBinding: Binding<Date> {
        Binding(
            get: {
                Calendar.current.date(from: DateComponents(hour: settings.dndEndHour, minute: settings.dndEndMinute)) ?? Date()
            },
            set: { date in
                let c = Calendar.current.dateComponents([.hour, .minute], from: date)
                settings.dndEndHour = c.hour ?? 7
                settings.dndEndMinute = c.minute ?? 30
            }
        )
    }

    var body: some View {
        NavigationStack {
            Form {
                Group {
                    Section {
                        Toggle("夜间勿扰时段", isOn: $settings.dndEnabled)
                        if settings.dndEnabled {
                            DatePicker("开始时间", selection: startTimeBinding, displayedComponents: .hourAndMinute)
                            DatePicker("结束时间", selection: endTimeBinding, displayedComponents: .hourAndMinute)
                        }
                    } header: {
                        Text("勿扰时段")
                    } footer: {
                        Text("勿扰期间自动静默普通通知，高优先级（critical）告警仍会强制穿透。")
                    }

                    Section("分组静音") {
                        if groups.isEmpty {
                            Text("收到消息后可按分组单独静音")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        } else {
                            ForEach(groups, id: \.self) { group in
                                Toggle(group, isOn: Binding(
                                    get: { settings.isGroupMuted(group) },
                                    set: { _ in settings.toggleMutedGroup(group) }
                                ))
                            }
                        }
                    }
                }
                .cloudGlassRow(theme: theme)
            }
            .cloudGlassForm(theme: theme)
            .navigationTitle("勿扰与静音")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }.bold()
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}
