import SwiftUI

/// 全屏沉浸式子应用运行舞台（v2.1 性能优化 + 横屏自动收纳 + 局部观察版）
/// - 进度条、错误态、网页背景色与底部导航各自独立观察 `@Observable AppRuntimeState`，
///   彻底杜绝 `estimatedProgress` 高频刷新重绘整个桌面或外层容器！
/// - 横屏 (`verticalSizeClass == .compact`) 自动将底栏收纳为右下角半透明小云朵悬浮球，全屏视频/K线 100% 视口无遮挡。
/// - 长按或上滑居中 3D 云朵呼出「云翼快捷舱（CloudWingSheet）」。
struct AppStageView: View {
    let app: CloudApp
    let allApps: [CloudApp]
    @ObservedObject var pool: WebViewPoolManager
    @ObservedObject var settings: AppSettings

    let onSelectApp: (CloudApp) -> Void
    let onCloseRunningApp: (CloudApp) -> Void
    let onReorderDockApp: (CloudApp, CloudApp) -> Void
    let onGoHome: () -> Void
    let onEditApp: () -> Void
    var onOpenCloudWing: (() -> Void)? = nil

    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @State private var isLandscapeBarExpanded: Bool = false

    private var runtime: AppRuntimeState {
        pool.state(for: app.id)
    }

    private var isLandscapeCompact: Bool {
        verticalSizeClass == .compact
    }

    private var dockApps: [CloudApp] {
        let nonSystem = allApps.filter { !$0.isSystemApp && !$0.isHidden }
        let pinned = nonSystem
            .filter { $0.isPinned }
            .sorted { $0.sortOrder < $1.sortOrder }
        if pinned.count >= 4 {
            return Array(pinned.prefix(4))
        }
        let others = nonSystem
            .filter { !$0.isPinned }
            .sorted { $0.sortOrder < $1.sortOrder }
        return Array((pinned + others).prefix(4))
    }

    var body: some View {
        let st = runtime
        return StageSchemeContainer(runtime: st, fallbackScheme: settings.appearanceMode.colorScheme) {
            ZStack {
                StageBackgroundView(runtime: st)

                VStack(spacing: 0) {
                    ZStack(alignment: .top) {
                        if let webView = pool.existingWebView(for: app.id) {
                            WebViewHostContainer(webView: webView)
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                        } else {
                            ProgressView()
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                                .onAppear {
                                    _ = pool.webView(for: app)
                                }
                        }

                        StageErrorOverlayView(
                            app: app,
                            runtime: st,
                            accentColor: settings.appearanceMode.accentColor,
                            onReload: { pool.reload(app.id) },
                            onEditApp: onEditApp,
                            onGoHome: onGoHome
                        )

                        // 局部观察：仅该 2pt 视图订阅 estimatedProgress / isLoading
                        StageProgressBarView(runtime: st)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .clipped()

                    if !isLandscapeCompact {
                        BottomHomeBarView(
                            app: app,
                            dockApps: dockApps,
                            aliveAppIds: pool.aliveAppIds,
                            state: st,
                            settings: settings,
                            onSelectApp: onSelectApp,
                            onCloseRunningApp: onCloseRunningApp,
                            onReorderDockApp: onReorderDockApp,
                            onGoBack: { pool.goBack(app.id) },
                            onGoForward: { pool.goForward(app.id) },
                            onGoHome: onGoHome,
                            onOpenCloudWing: onOpenCloudWing
                        )
                    }
                }

                // 横屏模式右下角极简半透明小云朵悬浮球（100% 视口让给视频/横屏图表）
                if isLandscapeCompact {
                    VStack {
                        Spacer()
                        HStack {
                            Spacer()
                            LandscapeCloudOrbControl(
                                runtime: st,
                                isExpanded: $isLandscapeBarExpanded,
                                enableHaptics: settings.enableHaptics,
                                onGoBack: { pool.goBack(app.id) },
                                onGoForward: { pool.goForward(app.id) },
                                onOpenCloudWing: onOpenCloudWing,
                                onGoHome: onGoHome
                            )
                            .padding(.trailing, 14)
                            .padding(.bottom, 12)
                        }
                    }
                    .transition(.scale(scale: 0.85).combined(with: .opacity))
                }
            }
        }
        .onChange(of: isLandscapeCompact) { _, compact in
            if !compact {
                isLandscapeBarExpanded = false
            }
        }
    }
}

// MARK: - 精细化局部观察子视图（彻底隔离 @Observable AppRuntimeState 属性订阅）

private struct StageSchemeContainer<Content: View>: View {
    let runtime: AppRuntimeState
    let fallbackScheme: ColorScheme?
    @ViewBuilder let content: () -> Content

    private var preferredScheme: ColorScheme? {
        if let isLight = runtime.pageIsLight {
            return isLight ? .light : .dark
        }
        return fallbackScheme
    }

    var body: some View {
        content()
            .preferredColorScheme(preferredScheme)
    }
}

private struct StageBackgroundView: View {
    let runtime: AppRuntimeState

    private var bgColor: Color {
        if let hex = runtime.pageBackgroundHex, !hex.isEmpty {
            return Color(hex: hex)
        }
        return Color(uiColor: .systemBackground)
    }

    var body: some View {
        bgColor
            .ignoresSafeArea()
            .animation(.easeInOut(duration: 0.25), value: runtime.pageBackgroundHex)
    }
}

private struct StageProgressBarView: View {
    let runtime: AppRuntimeState

    var body: some View {
        if runtime.isLoading && runtime.estimatedProgress < 1.0 {
            GeometryReader { proxy in
                Rectangle()
                    .fill(
                        LinearGradient(
                            colors: [DesignTokens.auroraCyan, DesignTokens.auroraIndigo, DesignTokens.runningMint],
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                    )
                    .frame(width: max(24, proxy.size.width * runtime.estimatedProgress), height: 2)
                    .animation(.easeOut(duration: 0.2), value: runtime.estimatedProgress)
            }
            .frame(height: 2)
            .allowsHitTesting(false)
        }
    }
}

private struct StageErrorOverlayView: View {
    let app: CloudApp
    let runtime: AppRuntimeState
    let accentColor: Color
    let onReload: () -> Void
    let onEditApp: () -> Void
    let onGoHome: () -> Void

    var body: some View {
        if let message = runtime.errorMessage {
            VStack(spacing: 14) {
                Image(systemName: "wifi.exclamationmark")
                    .font(.system(size: 38, weight: .light))
                    .foregroundStyle(DesignTokens.warningAmber)

                Text("无法打开 \(app.name)")
                    .font(.headline)

                Text(message)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)

                Text(app.entryURL)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.tertiary)
                    .lineLimit(2)

                HStack(spacing: 10) {
                    Button("重新加载", action: onReload)
                        .buttonStyle(.borderedProminent)
                        .tint(accentColor)

                    Button("编辑地址", action: onEditApp)
                        .buttonStyle(.bordered)

                    Button("返回桌面", action: onGoHome)
                        .buttonStyle(.bordered)
                }
            }
            .padding(24)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(.ultraThinMaterial)
        }
    }
}

/// 横屏模式右下角极简半透明小云朵悬浮球（轻点展开快捷胶囊或回桌面，长按呼出云翼快捷舱）
private struct LandscapeCloudOrbControl: View {
    let runtime: AppRuntimeState
    @Binding var isExpanded: Bool
    let enableHaptics: Bool
    let onGoBack: () -> Void
    let onGoForward: () -> Void
    let onOpenCloudWing: (() -> Void)?
    let onGoHome: () -> Void

    private var isLight: Bool {
        runtime.pageIsLight ?? false
    }

    var body: some View {
        HStack(spacing: 6) {
            if isExpanded {
                orbIconButton("chevron.left", enabled: runtime.canGoBack, label: "后退", action: onGoBack)
                orbIconButton("chevron.right", enabled: runtime.canGoForward, label: "前进", action: onGoForward)

                if let onOpenCloudWing {
                    orbIconButton("sparkles.rectangle.stack.fill", enabled: true, label: "快捷菜单") {
                        isExpanded = false
                        onOpenCloudWing()
                    }
                }

                orbIconButton("house.fill", enabled: true, label: "返回桌面") {
                    isExpanded = false
                    onGoHome()
                }

                orbIconButton("xmark", enabled: true, label: "收起") {
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.82)) {
                        isExpanded = false
                    }
                }
            } else {
                Image(isLight ? "CloudHomeLight" : "CloudHomeDark")
                    .resizable()
                    .scaledToFit()
                    .frame(width: 30, height: 24)
                    .frame(width: 44, height: 44)
                    .contentShape(Circle())
                    .onTapGesture {
                        if enableHaptics {
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        }
                        withAnimation(.spring(response: 0.28, dampingFraction: 0.82)) {
                            isExpanded = true
                        }
                    }
                    .onLongPressGesture(minimumDuration: 0.35) {
                        if enableHaptics {
                            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                        }
                        onOpenCloudWing?()
                    }
                    .accessibilityLabel("展开控制栏，长按打开快捷菜单")
            }
        }
        .padding(.horizontal, isExpanded ? 8 : 0)
        .padding(.vertical, isExpanded ? 4 : 0)
        .background(.ultraThinMaterial, in: Capsule())
        .background(
            Capsule().fill(isLight ? Color.white.opacity(0.55) : Color.black.opacity(0.45))
        )
        .overlay(
            Capsule().stroke(isLight ? Color.black.opacity(0.10) : Color.white.opacity(0.22), lineWidth: 0.8)
        )
        .shadow(color: Color.black.opacity(0.24), radius: 10, y: 4)
        .opacity(isExpanded ? 0.96 : 0.72)
    }

    private func orbIconButton(_ icon: String, enabled: Bool, label: String, action: @escaping () -> Void) -> some View {
        Button {
            if enableHaptics {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
            }
            action()
        } label: {
            Image(systemName: icon)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(enabled ? (isLight ? Color(hex: "#0F172A") : .white) : Color.secondary.opacity(0.4))
                .frame(width: 38, height: 38)
                .contentShape(Rectangle())
        }
        .disabled(!enabled)
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }
}
