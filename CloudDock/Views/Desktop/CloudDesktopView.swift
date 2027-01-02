import SwiftData
import SwiftUI
import UniformTypeIdentifiers

/// 云壳 v2.1 双屏桌面：
/// - 顶栏极简：品牌图标 + 云壳（长按触发 FaceID 隐藏空间） + 全局命令栏放大镜 + 5 主题快切胶囊
/// - 主屏（Page 0）：实时时钟、自定义小组件引擎（6 大模板 + 下拉刷新 + Pull 自动拉取）、常用直达（去重不与底栏重复）、消息速览、快捷清理/设置
/// - 副屏（Page 1）：模糊搜索（含暗码解锁隐藏空间 + 滑动自动收键盘）+ 主题配套分类胶囊 + 固定 4 列应用网格
/// - 底部统一 `DockCapsuleView`（与子应用/系统应用像素级齐平 + 整条 Dock 响应拖放 + 键盘弹出自动隐藏 + 3D 云朵长按/上滑呼出全局命令栏）
struct CloudDesktopView: View {
    @Environment(\.modelContext) private var modelContext
    let apps: [CloudApp]
    let widgets: [CloudWidget]
    let messages: [CloudMessage]
    @ObservedObject var pool: WebViewPoolManager
    @ObservedObject var settings: AppSettings
    @ObservedObject var accountManager: CloudAccountManager
    @Binding var currentPage: Int
    var isVisible: Bool = true

    let onOpenApp: (CloudApp) -> Void
    let onCloseRunningApp: (CloudApp) -> Void
    let onEditApp: (CloudApp) -> Void
    let onDeleteApp: (String) -> Void
    let onOpenSettings: () -> Void
    let onOpenMessages: () -> Void
    let onOpenMessageJumpURL: (String) -> Void
    let onCleanAllRunning: () -> Void
    let onLayoutChanged: () -> Void
    let onOpenSpotlight: () -> Void
    let onAddWidget: () -> Void
    let onEditWidget: (CloudWidget) -> Void
    let onDeleteWidget: (String) -> Void
    let onRefreshAllWidgets: () async -> Void
    let onRunWidgetAction: (WidgetActionsPayload.ActionItem, CloudWidget) -> Void
    let onShowToast: (String) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @ObservedObject private var privacyLock = PrivacyLockManager.shared
    @StateObject private var keyboard = KeyboardObserver()
    @FocusState private var isSearchFocused: Bool

    @State private var searchText: String = ""
    @State private var selectedCategory: String = "全部"
    @State private var draggingApp: CloudApp? = nil
    @State private var isDockDropTargeted: Bool = false
    @State private var scrollToTopToken: Int = 0
    @State private var pendingDeleteApp: (id: String, name: String)? = nil
    @State private var pendingDeleteWidget: (id: String, title: String)? = nil

    // 静态复用 DateFormatter，避免 TimelineView 每次刷新重复分配
    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f
    }()

    private static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "M月d日 EEEE"
        return f
    }()

    // iPhone 固定 4 列让 5-6 字中文应用名完整显示；iPad 宽屏自适应 6 列
    private var columns: [GridItem] {
        let count = horizontalSizeClass == .regular ? 6 : 4
        return Array(repeating: GridItem(.flexible(), spacing: 10), count: count)
    }

    private var adaptiveContentMaxWidth: CGFloat {
        horizontalSizeClass == .regular ? 820 : .infinity
    }

    private var isDark: Bool { colorScheme == .dark }

    private var unreadMessagesCount: Int {
        messages.filter { !$0.isRead }.count
    }

    /// 按隐藏空间解锁态过滤可见应用
    private var visibleApps: [CloudApp] {
        if privacyLock.isHiddenSpaceUnlocked {
            return apps
        }
        return apps.filter { !$0.isHidden }
    }

    private var hasHiddenApps: Bool {
        apps.contains { $0.isHidden }
    }

    private var isDragReorderEnabled: Bool {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && selectedCategory == "全部"
    }

    private var categories: [String] {
        var list = ["全部"]
        let dynamic = Set(visibleApps.map(\.category)).sorted { lhs, rhs in
            if lhs == "系统" { return true }
            if rhs == "系统" { return false }
            if lhs == "自有平台" { return true }
            if rhs == "自有平台" { return false }
            return lhs < rhs
        }
        list.append(contentsOf: dynamic)
        return list
    }

    private var filteredApps: [CloudApp] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        return visibleApps
            .filter { app in
                if !q.isEmpty {
                    return fuzzyMatches(text: app.name, query: q)
                }
                return selectedCategory == "全部" || app.category == selectedCategory
            }
            .sorted { lhs, rhs in
                if lhs.sortOrder != rhs.sortOrder { return lhs.sortOrder < rhs.sortOrder }
                return lhs.createdAt < rhs.createdAt
            }
    }

    private var dockPinnedApps: [CloudApp] {
        let userApps = visibleApps.filter { !$0.isSystemApp }
        let pinned = userApps
            .filter { $0.isPinned }
            .sorted { $0.sortOrder < $1.sortOrder }
        if pinned.count >= 4 {
            return Array(pinned.prefix(4))
        }
        let others = userApps
            .filter { !$0.isPinned }
            .sorted { $0.sortOrder < $1.sortOrder }
        return Array((pinned + others).prefix(4))
    }

    /// 主屏「常用应用」：按最近打开优先，并排除已在底部 Dock 的应用（避免和底栏完全重复两排）
    private var quickLaunchApps: [CloudApp] {
        let dockIds = Set(dockPinnedApps.map(\.id))
        let candidates = visibleApps
            .filter { !$0.isSystemApp && !dockIds.contains($0.id) }
            .sorted { lhs, rhs in
                if let lDate = lhs.lastOpenedAt, let rDate = rhs.lastOpenedAt, lDate != rDate {
                    return lDate > rDate
                }
                if (lhs.lastOpenedAt != nil) != (rhs.lastOpenedAt != nil) {
                    return lhs.lastOpenedAt != nil
                }
                if lhs.sortOrder != rhs.sortOrder { return lhs.sortOrder < rhs.sortOrder }
                return lhs.createdAt < rhs.createdAt
            }
        return Array(candidates.prefix(4))
    }

    var body: some View {
        ZStack {
            CyberNexusBackground(
                theme: settings.appearanceMode,
                showCyberParticles: true,
                isPaused: !isVisible,
                customWallpaperPath: settings.customWallpaperPath,
                wallpaperBlurRadius: settings.wallpaperBlurRadius,
                wallpaperDimOpacity: settings.wallpaperDimOpacity
            )

            VStack(spacing: 0) {
                nexusHeaderBar
                    .padding(.horizontal, 16)
                    .padding(.top, 10)
                    .padding(.bottom, 6)
                    .frame(maxWidth: adaptiveContentMaxWidth)

                TabView(selection: $currentPage) {
                    homeWidgetsPage
                        .tag(0)
                    appsLibraryPage
                        .tag(1)
                }
                .tabViewStyle(.page(indexDisplayMode: .never))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipped()

                if !keyboard.isVisible {
                    pageDotsIndicator
                        .padding(.top, 2)

                    desktopIOSDockTray
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
        }
        .onChange(of: currentPage) { _, newPage in
            if newPage != 1 {
                isSearchFocused = false
            }
        }
        .onChange(of: searchText) { _, newValue in
            checkHiddenSpaceKeywordTrigger(newValue)
        }
        .onChange(of: apps.count) { _, _ in
            draggingApp = nil
            isDockDropTargeted = false
        }
        .onDisappear {
            draggingApp = nil
            isDockDropTargeted = false
            isSearchFocused = false
        }
        .onDrop(of: [UTType.text], isTargeted: nil) { _ in
            draggingApp = nil
            isDockDropTargeted = false
            return true
        }
        .alert(
            "移除「\(pendingDeleteApp?.name ?? "")」？",
            isPresented: Binding(
                get: { pendingDeleteApp != nil },
                set: { if !$0 { pendingDeleteApp = nil } }
            )
        ) {
            Button("确认移除", role: .destructive) {
                if let item = pendingDeleteApp {
                    let targetId = item.id
                    pendingDeleteApp = nil
                    draggingApp = nil
                    onDeleteApp(targetId)
                }
            }
            .accessibilityIdentifier("confirm.deleteApp")
            Button("取消", role: .cancel) {
                pendingDeleteApp = nil
            }
        } message: {
            Text("移除后将清理该应用的本地缓存，可在设置中重新添加。")
        }
        .alert(
            "删除「\(pendingDeleteWidget?.title ?? "")」？",
            isPresented: Binding(
                get: { pendingDeleteWidget != nil },
                set: { if !$0 { pendingDeleteWidget = nil } }
            )
        ) {
            Button("确认删除", role: .destructive) {
                if let item = pendingDeleteWidget {
                    let targetId = item.id
                    pendingDeleteWidget = nil
                    onDeleteWidget(targetId)
                }
            }
            .accessibilityIdentifier("confirm.deleteWidget")
            Button("取消", role: .cancel) {
                pendingDeleteWidget = nil
            }
        } message: {
            Text("删除后将从主屏移除该小组件。")
        }
    }

    // MARK: - 极简顶栏（品牌 Logo 长按解锁隐藏空间 + 全局搜索放大镜 + 5 主题快切胶囊）

    private var nexusHeaderBar: some View {
        let theme = settings.appearanceMode
        return HStack(spacing: 9) {
            HStack(spacing: 9) {
                AppBrandMiniBadge()
                    .scaleEffect(0.84)

                Text("云壳")
                    .font(.system(size: 20, weight: .bold, design: .rounded))
                    .foregroundStyle(theme.titleGradient)
                    .lineLimit(1)
                    .layoutPriority(1)
            }
            .contentShape(Rectangle())
            .onLongPressGesture(minimumDuration: 0.45) {
                triggerHiddenSpaceUnlock()
            }

            if privacyLock.isHiddenSpaceUnlocked {
                Button {
                    privacyLock.lockHiddenSpace()
                    onShowToast("已锁定隐藏空间")
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "eye.slash.fill")
                            .font(.system(size: 10, weight: .bold))
                        Text("锁定隐藏")
                            .font(.system(size: 10.5, weight: .semibold))
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(theme.primaryButtonGradient, in: Capsule())
                }
                .buttonStyle(.plain)
            }

            Spacer(minLength: 6)

            // 克制的全局命令栏放大镜按钮（打开 CloudSpotlightSheet）
            Button {
                if settings.enableHaptics {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                }
                onOpenSpotlight()
            } label: {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(.primary)
                    .frame(width: 34, height: 32)
                    .background(theme.widgetGlassMaterial, in: Circle())
                    .background(Circle().fill(DesignTokens.homeWidgetFill(for: theme)))
                    .overlay(Circle().stroke(DesignTokens.homeWidgetBorder(for: theme), lineWidth: 0.9))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("全局搜索")
            .accessibilityIdentifier(isVisible ? "desktop.spotlightButton" : "")
            .accessibilityHidden(!isVisible)

            Menu {
                ForEach(AppAppearanceMode.allCases) { mode in
                    Button {
                        withAnimation(.easeInOut(duration: 0.30)) {
                            settings.appearanceMode = mode
                        }
                        if settings.enableHaptics {
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        }
                    } label: {
                        if settings.appearanceMode == mode {
                            Label("\(mode.displayName)  ✓", systemImage: mode.iconName)
                        } else {
                            Label(mode.displayName, systemImage: mode.iconName)
                        }
                    }
                }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: theme.iconName)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(theme.accentColor)
                    Text(theme.shortName)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.primary)
                }
                .padding(.horizontal, 11)
                .padding(.vertical, 6)
                .background(theme.widgetGlassMaterial, in: Capsule())
                .background(Capsule().fill(DesignTokens.homeWidgetFill(for: theme)))
                .overlay(Capsule().stroke(DesignTokens.homeWidgetBorder(for: theme), lineWidth: 0.9))
            }
            .accessibilityLabel("切换主题")
        }
    }

    // MARK: - 主屏（Page 0：通用小组件 + 自定义小组件引擎）

    private var homeWidgetsPage: some View {
        ScrollViewReader { proxy in
            ScrollView(showsIndicators: false) {
                VStack(spacing: 14) {
                    Color.clear
                        .frame(height: 0)
                        .id("homeTopAnchor")

                    if settings.widgetShowClock {
                        clockAndGreetingWidget
                    }

                    // 自定义动态小组件引擎（6 大模板 + 自适应小/中/大尺寸 + 添加/编辑/刷新/隐藏/删除）
                    HomeWidgetGridSection(
                        widgets: widgets,
                        apps: visibleApps,
                        theme: settings.appearanceMode,
                        isDark: isDark,
                        onOpenApp: onOpenApp,
                        onOpenURL: onOpenMessageJumpURL,
                        onAddWidget: onAddWidget,
                        onEditWidget: onEditWidget,
                        onRefreshWidget: { widget in
                            let widgetId = widget.id
                            let widgetTitle = widget.title
                            Task {
                                let descriptor = FetchDescriptor<CloudWidget>(predicate: #Predicate { $0.id == widgetId })
                                guard let target = try? modelContext.fetch(descriptor).first else { return }
                                let pulled = await WidgetPullFetcher.refreshWidget(target, modelContext: modelContext)
                                if pulled {
                                    onShowToast("已刷新「\(widgetTitle)」")
                                } else {
                                    await onRefreshAllWidgets()
                                    onShowToast("小组件已更新")
                                }
                            }
                        },
                        onHideWidget: { widgetId, widgetTitle in
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                                let descriptor = FetchDescriptor<CloudWidget>(predicate: #Predicate { $0.id == widgetId })
                                if let target = try? modelContext.fetch(descriptor).first {
                                    withAnimation(.snappy(duration: 0.25)) {
                                        target.isVisible = false
                                        try? modelContext.save()
                                    }
                                    onShowToast("已隐藏「\(widgetTitle)」，可在设置中恢复")
                                }
                            }
                        },
                        onDeleteWidget: { widgetId, widgetTitle in
                            pendingDeleteWidget = (id: widgetId, title: widgetTitle)
                        },
                        onRunWidgetAction: onRunWidgetAction
                    )

                    if settings.widgetShowQuickApps && !quickLaunchApps.isEmpty {
                        quickAppsWidget
                    }

                    if settings.widgetShowMessages {
                        messagesPreviewWidget
                    }

                    if settings.widgetShowSystemCard {
                        systemStatusWidget
                    }
                }
                .frame(maxWidth: adaptiveContentMaxWidth)
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 16)
            }
            .refreshable {
                await refreshHomeWidgetsAndPullData()
            }
            .onChange(of: scrollToTopToken) { _, _ in
                withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
                    proxy.scrollTo("homeTopAnchor", anchor: .top)
                }
            }
            .task {
                // 主屏首次加载时静默刷新 Pull 型自定义小组件
                await refreshPullWidgetsOnly()
            }
        }
    }

    private var clockAndGreetingWidget: some View {
        let theme = settings.appearanceMode
        return TimelineView(.periodic(from: .now, by: 30)) { context in
            let now = context.date
            HStack(alignment: .center, spacing: 14) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(Self.timeFormatter.string(from: now))
                        .font(.system(size: 40, weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(.primary)

                    Text(Self.dateFormatter.string(from: now))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                if let user = accountManager.currentUser, accountManager.isLoggedIn {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(accountManager.isStreamConnected ? DesignTokens.runningMint : Color.secondary.opacity(0.45))
                            .frame(width: 6.5, height: 6.5)
                        Text(user.displayName)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 16)
            .background(theme.widgetGlassMaterial, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
            .background(
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .fill(DesignTokens.homeWidgetFill(for: theme))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .stroke(DesignTokens.homeWidgetBorder(for: theme), lineWidth: 1)
            )
            .shadow(color: DesignTokens.glassPanelShadow(for: colorScheme).opacity(0.45), radius: 14, y: 6)
        }
    }

    private var quickAppsWidget: some View {
        let theme = settings.appearanceMode
        return VStack(alignment: .leading, spacing: 12) {
            Text("最近常用")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)

            HStack(spacing: 12) {
                ForEach(quickLaunchApps) { item in
                    Button {
                        onOpenApp(item)
                    } label: {
                        AppIconTileView(
                            app: item,
                            isRunning: pool.isAlive(item.id),
                            size: 52
                        )
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.plain)
                    .contextMenu {
                        if pool.isAlive(item.id) {
                            Button(role: .destructive) {
                                onCloseRunningApp(item)
                            } label: {
                                Label("关闭", systemImage: "xmark.circle")
                            }
                        }
                        Button { onOpenApp(item) } label: {
                            Label("打开", systemImage: "arrow.up.forward.app")
                        }
                    }
                }
                if quickLaunchApps.count < 4 {
                    ForEach(0..<(4 - quickLaunchApps.count), id: \.self) { _ in
                        Color.clear.frame(maxWidth: .infinity)
                    }
                }
            }
        }
        .padding(16)
        .background(theme.widgetGlassMaterial, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .background(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .fill(DesignTokens.homeWidgetFill(for: theme))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .stroke(DesignTokens.homeWidgetBorder(for: theme), lineWidth: 1)
        )
        .shadow(color: DesignTokens.glassPanelShadow(for: colorScheme).opacity(0.45), radius: 14, y: 6)
    }

    private var messagesPreviewWidget: some View {
        let theme = settings.appearanceMode
        let recent = Array(messages.prefix(3))
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                HStack(spacing: 6) {
                    Text("消息")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    if unreadMessagesCount > 0 {
                        Text("\(unreadMessagesCount)")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(DesignTokens.dangerCoral, in: Capsule())
                    }
                }
                Spacer()
                Button(action: onOpenMessages) {
                    Image(systemName: "chevron.right")
                        .font(.caption2.bold())
                        .foregroundStyle(.secondary)
                        .frame(width: 28, height: 24, alignment: .trailing)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }

            if recent.isEmpty {
                Text("暂无消息")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 4)
            } else {
                VStack(spacing: 8) {
                    ForEach(recent) { msg in
                        Button {
                            if !msg.jumpUrl.isEmpty {
                                onOpenMessageJumpURL(msg.jumpUrl)
                            } else {
                                onOpenMessages()
                            }
                        } label: {
                            HStack(spacing: 10) {
                                Circle()
                                    .fill(msg.isRead ? Color.secondary.opacity(0.3) : (msg.level == "critical" ? DesignTokens.dangerCoral : theme.accentColor))
                                    .frame(width: 6.5, height: 6.5)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(msg.title)
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                    Text(msg.body)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                                Spacer()
                                Text(msg.group)
                                    .font(.system(size: 10))
                                    .foregroundStyle(.secondary)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 8)
                            .background(isDark ? Color.white.opacity(0.08) : Color.white.opacity(0.34), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .padding(16)
        .background(theme.widgetGlassMaterial, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .background(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .fill(DesignTokens.homeWidgetFill(for: theme))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .stroke(DesignTokens.homeWidgetBorder(for: theme), lineWidth: 1)
        )
        .shadow(color: DesignTokens.glassPanelShadow(for: colorScheme).opacity(0.45), radius: 14, y: 6)
    }

    private var systemStatusWidget: some View {
        let theme = settings.appearanceMode
        return HStack(spacing: 12) {
            Button(action: onCleanAllRunning) {
                HStack(spacing: 10) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 11, style: .continuous)
                            .fill(DesignTokens.gradient(for: "#059669"))
                            .frame(width: 36, height: 36)
                        Image(systemName: "memorychip.fill")
                            .font(.system(size: 15, weight: .bold))
                            .foregroundStyle(.white)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text("一键清理")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                        Text(pool.aliveAppIds.isEmpty ? "后台已清空" : "\(pool.aliveAppIds.count) 个运行中")
                            .font(.caption2)
                            .foregroundStyle(pool.aliveAppIds.isEmpty ? .secondary : DesignTokens.runningMint)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 12)
                .frame(maxWidth: .infinity, minHeight: 62)
                .background(theme.widgetGlassMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                .background(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .fill(DesignTokens.homeWidgetFill(for: theme))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .stroke(DesignTokens.homeWidgetBorder(for: theme), lineWidth: 1)
                )
            }
            .buttonStyle(.plain)
            .accessibilityLabel("一键清理后台，\(pool.aliveAppIds.isEmpty ? "后台已清空" : "\(pool.aliveAppIds.count) 个运行中")")
            .accessibilityHint("释放全部后台保活的网页容器以回收内存")

            Button(action: onOpenSettings) {
                HStack(spacing: 10) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 11, style: .continuous)
                            .fill(DesignTokens.gradient(for: "#1E293B"))
                            .frame(width: 36, height: 36)
                        Image(systemName: "gearshape.fill")
                            .font(.system(size: 15, weight: .bold))
                            .foregroundStyle(.white)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text("系统设置")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                        Text("应用 · 账号 · 外观")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 12)
                .frame(maxWidth: .infinity, minHeight: 62)
                .background(theme.widgetGlassMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                .background(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .fill(DesignTokens.homeWidgetFill(for: theme))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .stroke(DesignTokens.homeWidgetBorder(for: theme), lineWidth: 1)
                )
            }
            .buttonStyle(.plain)
        }
    }

    // MARK: - 副屏（Page 1：极简搜索 + 分类 + 固定 4 列应用网格）

    private var appsLibraryPage: some View {
        let theme = settings.appearanceMode
        return ScrollView(showsIndicators: false) {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(.secondary)
                    TextField("搜索应用", text: $searchText)
                        .font(.subheadline)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .focused($isSearchFocused)
                        .submitLabel(.search)
                    if !searchText.isEmpty {
                        Button {
                            searchText = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("清除搜索词")
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(theme.widgetGlassMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .background(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(DesignTokens.homeWidgetFill(for: theme))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .stroke(DesignTokens.homeWidgetBorder(for: theme), lineWidth: 0.9)
                )

                if searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && categories.count > 2 {
                    categoryBar
                }

                appGridSection
                    .padding(.top, 4)
            }
            .frame(maxWidth: adaptiveContentMaxWidth)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 18)
        }
        .scrollDismissesKeyboard(.interactively)
    }

    private var categoryBar: some View {
        let theme = settings.appearanceMode
        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(categories, id: \.self) { category in
                    let isSelected = selectedCategory == category
                    Button {
                        withAnimation(.snappy(duration: 0.22)) {
                            selectedCategory = category
                        }
                    } label: {
                        Text(category)
                            .font(.system(size: 12.5, weight: isSelected ? .bold : .medium))
                            .foregroundStyle(isSelected ? .white : .primary)
                            .padding(.horizontal, 13)
                            .padding(.vertical, 6.5)
                            .background {
                                if isSelected {
                                    Capsule().fill(theme.primaryButtonGradient)
                                } else {
                                    Capsule().fill(isDark ? Color.white.opacity(0.10) : Color.white.opacity(0.42))
                                }
                            }
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
                }
            }
        }
    }

    private var appGridSection: some View {
        LazyVGrid(columns: columns, spacing: 18) {
            ForEach(filteredApps) { app in
                let badge = badgeInfo(for: app)
                let tile = AppIconTileView(
                    app: app,
                    isRunning: pool.isAlive(app.id),
                    size: 56,
                    badgeCount: badge.count,
                    badgeColor: badge.color
                )
                .contentShape(.dragPreview, RoundedRectangle(cornerRadius: 17, style: .continuous))
                .contentShape(Rectangle())
                .accessibilityElement(children: .combine)
                .accessibilityLabel(app.name)
                .accessibilityValue(
                    [
                        pool.isAlive(app.id) ? "运行中" : nil,
                        app.requireLock ? "已加锁" : nil,
                        badge.count > 0 ? "\(badge.count) 条提醒" : nil
                    ].compactMap { $0 }.joined(separator: "，")
                )
                .accessibilityAddTraits(.isButton)
                .accessibilityIdentifier("app.tile.\(app.id)")
                .onTapGesture {
                    draggingApp = nil
                    isSearchFocused = false
                    onOpenApp(app)
                }
                .contextMenu {
                    appContextMenu(for: app)
                }

                // 仅在无搜索词且处于「全部」分类时开启拖拽排序，彻底规避搜索/筛选下拖拽与长按冲突
                if isDragReorderEnabled {
                    tile
                        .onDrag {
                            draggingApp = app
                            if settings.enableHaptics {
                                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                            }
                            return NSItemProvider(object: app.id as NSString)
                        }
                        .onDrop(
                            of: [UTType.text],
                            delegate: AppReorderDropDelegate(
                                targetApp: app,
                                allApps: apps,
                                draggingApp: $draggingApp,
                                onReorder: { source, target in
                                    reorderApp(source, to: target)
                                },
                                onCommit: {
                                    try? modelContext.save()
                                    onLayoutChanged()
                                }
                            )
                        )
                } else {
                    tile
                }
            }
        }
        .padding(.top, 2)
        .overlay {
            if filteredApps.isEmpty {
                let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
                VStack(spacing: 10) {
                    Image(systemName: query.isEmpty ? "square.grid.2x2" : "magnifyingglass")
                        .font(.title2)
                        .foregroundStyle(.secondary)
                    if query.isEmpty {
                        Text("当前分类暂无应用")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.secondary)
                    } else {
                        Text("未找到匹配「\(query)」的应用")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.secondary)
                        Button("清除搜索") {
                            searchText = ""
                        }
                        .font(.caption.weight(.semibold))
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
                .padding(.vertical, 32)
            }
        }
    }

    @ViewBuilder
    private func appContextMenu(for app: CloudApp) -> some View {
        if app.isSystemApp {
            Button {
                onOpenApp(app)
            } label: {
                Label("打开\(app.name)", systemImage: "arrow.up.forward.app")
            }
            if app.id == CloudApp.systemCleanerId && !pool.aliveAppIds.isEmpty {
                Button(role: .destructive, action: onCleanAllRunning) {
                    Label("清理全部后台（\(pool.aliveAppIds.count)）", systemImage: "trash")
                }
            }
        } else {
            if pool.isAlive(app.id) {
                Button(role: .destructive) {
                    onCloseRunningApp(app)
                } label: {
                    Label("关闭", systemImage: "xmark.circle")
                }
            }

            Button {
                onOpenApp(app)
            } label: {
                Label("打开", systemImage: "arrow.up.forward.app")
            }

            Button {
                onEditApp(app)
            } label: {
                Label("编辑", systemImage: "slider.horizontal.3")
            }

            Button {
                app.isPinned.toggle()
                try? modelContext.save()
                onLayoutChanged()
            } label: {
                Label(app.isPinned ? "移出 Dock" : "固定到 Dock", systemImage: app.isPinned ? "pin.slash" : "pin")
            }

            if pool.isAlive(app.id) {
                Button {
                    pool.reload(app.id)
                    onOpenApp(app)
                } label: {
                    Label("刷新", systemImage: "arrow.clockwise")
                }
            }

            Button {
                Task { await pool.clearSandboxData(for: app) }
            } label: {
                Label("清除缓存", systemImage: "trash.slash")
            }

            Divider()

            Button(role: .destructive) {
                let targetId = app.id
                let targetName = app.name
                draggingApp = nil
                pendingDeleteApp = (id: targetId, name: targetName)
            } label: {
                Label("移除", systemImage: "trash")
            }
        }
    }

    // MARK: - 极简双圆点指示器（热区扩至 44pt）

    private var pageDotsIndicator: some View {
        HStack(spacing: 0) {
            ForEach(0..<2, id: \.self) { idx in
                let active = currentPage == idx
                Button {
                    withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) {
                        currentPage = idx
                    }
                } label: {
                    Circle()
                        .fill(active ? Color.primary.opacity(0.88) : Color.primary.opacity(0.28))
                        .frame(width: 6.5, height: 6.5)
                        .frame(width: 44, height: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(idx == 0 ? "主屏" : "应用列表")
                .accessibilityIdentifier(isVisible ? "desktop.pageDot.\(idx)" : "")
                .accessibilityHidden(!isVisible)
            }
        }
    }

    /// 底部统一固定底托 + 统一 `DockCapsuleView`（与子应用 / 系统设置像素级齐平）
    private var desktopIOSDockTray: some View {
        let theme = settings.appearanceMode
        let metrics = DockLayoutMetrics.current
        return VStack(spacing: 0) {
            Rectangle()
                .fill(theme.dockTrayDivider)
                .frame(height: 0.5)

            DockCapsuleView(
                dockApps: dockPinnedApps,
                aliveAppIds: pool.aliveAppIds,
                currentAppId: nil,
                isLightSurface: !theme.isDarkTheme,
                isOnDesktop: true,
                enableHaptics: settings.enableHaptics,
                isDropHighlighted: isDockDropTargeted,
                metrics: metrics,
                draggingExternalApp: $draggingApp,
                showEditMenu: true,
                showUnpinMenu: true,
                hideAccessibility: !isVisible,
                onSelectApp: onOpenApp,
                onCloseRunningApp: onCloseRunningApp,
                onEditApp: onEditApp,
                onUnpinApp: { item in
                    withAnimation(.spring(response: 0.25)) {
                        item.isPinned = false
                        try? modelContext.save()
                        onLayoutChanged()
                    }
                },
                onReorderOrReplaceDockApp: { source, target in
                    guard !source.isSystemApp else { return }
                    if !source.isPinned {
                        replaceDockPin(source, replacing: target)
                    } else {
                        reorderApp(source, to: target)
                    }
                },
                onCommitReorder: {
                    try? modelContext.save()
                    onLayoutChanged()
                },
                onCloudTap: {
                    if currentPage == 1 {
                        withAnimation(.spring(response: 0.3, dampingFraction: 0.84)) {
                            currentPage = 0
                        }
                    } else {
                        scrollToTopToken &+= 1
                    }
                },
                onCloudSecondary: onOpenSpotlight
            )
            // 整条 Dock 胶囊响应拖放并同步维护 isPinned，防松手弹回
            .onDrop(of: [UTType.text], isTargeted: $isDockDropTargeted) { _ in
                if let source = draggingApp, !source.isSystemApp {
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.82)) {
                        pinToDockIfNeeded(source)
                        try? modelContext.save()
                        onLayoutChanged()
                    }
                    draggingApp = nil
                    if settings.enableHaptics {
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    }
                    return true
                }
                return false
            }
            .padding(.horizontal, 16)
            .padding(.top, metrics.trayTopPadding)
            .padding(.bottom, metrics.trayBottomPadding)
        }
        .frame(maxWidth: .infinity)
        .background(theme.dockTrayBackground.ignoresSafeArea(edges: .bottom))
    }

    // MARK: - 隐藏空间解锁与小组件刷新逻辑

    private func checkHiddenSpaceKeywordTrigger(_ raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let configured = settings.hiddenSpaceTriggerKeyword.trimmingCharacters(in: .whitespacesAndNewlines)
        let matched = (!configured.isEmpty && trimmed == configured) || trimmed == "##"
        guard matched else { return }
        searchText = ""
        isSearchFocused = false
        triggerHiddenSpaceUnlock()
    }

    private func triggerHiddenSpaceUnlock() {
        guard hasHiddenApps || !privacyLock.isHiddenSpaceUnlocked else {
            privacyLock.lockHiddenSpace()
            onShowToast("已锁定隐藏空间")
            return
        }
        if settings.enableHaptics {
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        }
        Task {
            let ok = await privacyLock.unlockHiddenSpace()
            if ok {
                onShowToast(hasHiddenApps ? "已解锁隐藏应用" : "暂无隐藏应用")
            } else if let err = privacyLock.lastAuthError {
                onShowToast("验证未通过：\(err)")
            }
        }
    }

    private func refreshHomeWidgetsAndPullData() async {
        await onRefreshAllWidgets()
        await refreshPullWidgetsOnly()
    }

    private func refreshPullWidgetsOnly() async {
        let visibleIds = widgets.filter(\.isVisible).map(\.id)
        for wid in visibleIds {
            let descriptor = FetchDescriptor<CloudWidget>(predicate: #Predicate { $0.id == wid })
            if let widget = try? modelContext.fetch(descriptor).first {
                _ = await WidgetPullFetcher.refreshWidget(widget, modelContext: modelContext)
            }
        }
    }

    // MARK: - 辅助计算与拖拽排序

    private func badgeInfo(for app: CloudApp) -> (count: Int, color: Color) {
        if app.id == CloudApp.systemMessagesId {
            return (unreadMessagesCount, DesignTokens.dangerCoral)
        }
        if app.id == CloudApp.systemCleanerId {
            return (pool.aliveAppIds.count, DesignTokens.runningMint)
        }
        return (0, DesignTokens.dangerCoral)
    }

    private func fuzzyMatches(text: String, query: String) -> Bool {
        let t = text.lowercased()
        let q = query.lowercased()
        if t.contains(q) { return true }
        var idx = t.startIndex
        for ch in q {
            guard let found = t[idx...].firstIndex(of: ch) else { return false }
            idx = t.index(after: found)
        }
        return true
    }

    private func replaceDockPin(_ source: CloudApp, replacing target: CloudApp) {
        withAnimation(.spring(response: 0.28, dampingFraction: 0.84)) {
            let currentPinned = visibleApps.filter { $0.isPinned && !$0.isSystemApp }
            if currentPinned.count >= 4 {
                target.isPinned = false
            }
            source.isPinned = true
            source.sortOrder = target.sortOrder - 1
            normalizeSortOrders()
        }
        if settings.enableHaptics {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
        }
    }

    private func normalizeSortOrders() {
        let ordered = apps.sorted { lhs, rhs in
            if lhs.sortOrder != rhs.sortOrder { return lhs.sortOrder < rhs.sortOrder }
            return lhs.createdAt < rhs.createdAt
        }
        for (idx, item) in ordered.enumerated() {
            item.sortOrder = idx
        }
    }

    private func reorderApp(_ source: CloudApp, to target: CloudApp) {
        var ordered = apps.sorted { lhs, rhs in
            if lhs.sortOrder != rhs.sortOrder { return lhs.sortOrder < rhs.sortOrder }
            return lhs.createdAt < rhs.createdAt
        }
        guard let fromIndex = ordered.firstIndex(where: { $0.id == source.id }),
              let toIndex = ordered.firstIndex(where: { $0.id == target.id }),
              fromIndex != toIndex else {
            return
        }
        withAnimation(.spring(response: 0.28, dampingFraction: 0.84)) {
            let moved = ordered.remove(at: fromIndex)
            ordered.insert(moved, at: toIndex)
            for (idx, item) in ordered.enumerated() {
                item.sortOrder = idx
            }
        }
        if settings.enableHaptics {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
        }
    }

    private func pinToDockIfNeeded(_ app: CloudApp) {
        guard !app.isPinned, !app.isSystemApp else { return }
        let currentPinned = visibleApps.filter { $0.isPinned && !$0.isSystemApp }.sorted { $0.sortOrder < $1.sortOrder }
        if currentPinned.count >= 4, let oldest = currentPinned.last {
            oldest.isPinned = false
        }
        app.isPinned = true
    }
}

private struct AppReorderDropDelegate: DropDelegate {
    let targetApp: CloudApp
    let allApps: [CloudApp]
    @Binding var draggingApp: CloudApp?
    let onReorder: (CloudApp, CloudApp) -> Void
    let onCommit: () -> Void

    func dropEntered(info: DropInfo) {
        guard let source = draggingApp, source.id != targetApp.id else { return }
        onReorder(source, targetApp)
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        DropProposal(operation: .move)
    }

    func performDrop(info: DropInfo) -> Bool {
        draggingApp = nil
        onCommit()
        return true
    }
}

struct AppBrandMiniBadge: View {
    var body: some View {
        Image("BrandIcon")
            .resizable()
            .scaledToFill()
            .frame(width: 40, height: 40)
            .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .stroke(.white.opacity(0.36), lineWidth: 1)
            )
            .shadow(color: DesignTokens.auroraIndigo.opacity(0.28), radius: 7, y: 3)
    }
}
