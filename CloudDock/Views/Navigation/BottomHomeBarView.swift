import Combine
import SwiftUI
import UIKit
import UniformTypeIdentifiers

// MARK: - 键盘显隐监听（键盘弹出时自动避让底部 Dock，杜绝挤压输入区与误触 3D 云朵）

@MainActor
final class KeyboardObserver: ObservableObject {
    @Published var isVisible: Bool = false

    private var cancellables = Set<AnyCancellable>()

    init() {
        NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                withAnimation(.easeOut(duration: 0.22)) {
                    self?.isVisible = true
                }
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                withAnimation(.easeOut(duration: 0.22)) {
                    self?.isVisible = false
                }
            }
            .store(in: &cancellables)
    }
}

// MARK: - 统一 Dock 几何规格（桌面 / 系统应用 / 网页子应用三处像素级齐平）

struct DockLayoutMetrics {
    let isCompactScreen: Bool

    var iconSize: CGFloat { isCompactScreen ? 38 : 40 }
    var iconCornerRadius: CGFloat { isCompactScreen ? 11 : 11.5 }
    var innerSpacing: CGFloat { isCompactScreen ? 6 : 8 }
    var capsuleHorizontalPadding: CGFloat { isCompactScreen ? 8 : 10 }
    var capsuleVerticalPadding: CGFloat { 6 }
    var cloudFrameWidth: CGFloat { isCompactScreen ? 56 : 62 }
    var cloudFrameHeight: CGFloat { 44 }
    var navButtonVisualSize: CGFloat { isCompactScreen ? 32 : 34 }
    var navButtonHitSize: CGFloat { 44 }
    var outerSpacing: CGFloat { isCompactScreen ? 4 : 6 }
    var outerHorizontalPadding: CGFloat { isCompactScreen ? 6 : 10 }
    var trayTopPadding: CGFloat { 8 }
    var trayBottomPadding: CGFloat { 6 }

    @MainActor
    static var current: DockLayoutMetrics {
        let width = currentScreenWidth()
        return DockLayoutMetrics(isCompactScreen: width < 390)
    }

    @MainActor
    private static func currentScreenWidth() -> CGFloat {
        if let scene = UIApplication.shared.connectedScenes.first(where: { $0.activationState == .foregroundActive }) as? UIWindowScene {
            return scene.screen.bounds.width
        }
        if let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene {
            return scene.screen.bounds.width
        }
        return UIScreen.main.bounds.width
    }
}

// MARK: - 底部正中常驻「无框真 3D 立体云朵」核心枢纽按钮
// - 轻点：返回云桌面（或桌面时滚回主屏顶部）
// - 长按 (0.35s) 或向上轻滑：触发云翼快捷舱（子应用内）或全局命令栏（桌面）

struct CenterCloudHomeButton: View {
    let isLightSurface: Bool
    var isOnDesktop: Bool = false
    var compact: Bool = false
    var enableHaptics: Bool = true
    var customWidth: CGFloat? = nil
    var hideAccessibility: Bool = false
    let action: () -> Void
    var onSecondaryAction: (() -> Void)? = nil

    @State private var isPressed: Bool = false
    @State private var dragOffsetY: CGFloat = 0
    @State private var lastSecondaryTriggerAt: Date = .distantPast

    var body: some View {
        let frameW: CGFloat = customWidth ?? (compact ? 62 : 74)
        let frameH: CGFloat = compact ? 44 : 48
        let imgW: CGFloat = frameW + 4
        let imgH: CGFloat = compact ? 50 : 58

        Image(isLightSurface ? "CloudHomeLight" : "CloudHomeDark")
            .resizable()
            .scaledToFit()
            .frame(width: imgW, height: imgH)
            .shadow(
                color: Color.black.opacity(isLightSurface ? 0.14 : 0.42),
                radius: 6,
                x: 0,
                y: 3
            )
            .frame(width: frameW, height: frameH)
            .offset(y: -3 + dragOffsetY)
            .scaleEffect(isPressed ? 0.90 : 1.0)
            .rotation3DEffect(.degrees(isPressed ? 10 : 0), axis: (x: 1, y: 0, z: 0))
            .animation(.spring(response: 0.24, dampingFraction: 0.62), value: isPressed)
            .animation(.interactiveSpring(response: 0.22, dampingFraction: 0.78), value: dragOffsetY)
            .contentShape(Rectangle())
            .onTapGesture {
                if enableHaptics {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                }
                action()
            }
            .onLongPressGesture(
                minimumDuration: 0.35,
                maximumDistance: 18,
                pressing: { pressing in
                    isPressed = pressing
                },
                perform: {
                    triggerSecondaryAction()
                }
            )
            .highPriorityGesture(
                DragGesture(minimumDistance: 18)
                    .onChanged { value in
                        guard onSecondaryAction != nil else { return }
                        if value.translation.height < 0 && abs(value.translation.height) > abs(value.translation.width) {
                            dragOffsetY = max(-14, value.translation.height * 0.28)
                        }
                    }
                    .onEnded { value in
                        dragOffsetY = 0
                        if value.translation.height < -24 && abs(value.translation.height) > abs(value.translation.width) {
                            triggerSecondaryAction()
                        }
                    }
            )
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(isOnDesktop ? "回到顶部，长按或上滑打开搜索" : "返回桌面，长按或上滑打开快捷菜单")
            .accessibilityIdentifier(hideAccessibility ? "" : "dock.homeCloud")
            .accessibilityAddTraits(.isButton)
            .accessibilityHidden(hideAccessibility)
    }

    private func triggerSecondaryAction() {
        guard let onSecondaryAction else { return }
        let now = Date()
        guard now.timeIntervalSince(lastSecondaryTriggerAt) > 0.45 else { return }
        lastSecondaryTriggerAt = now
        isPressed = false
        dragOffsetY = 0
        if enableHaptics {
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        }
        onSecondaryAction()
    }
}

// MARK: - 统一 DockCapsuleView（桌面、系统应用、子应用三处共用，像素级齐平）

struct DockCapsuleView: View {
    let dockApps: [CloudApp]
    let aliveAppIds: [String]
    let currentAppId: String?
    let isLightSurface: Bool
    let isOnDesktop: Bool
    let enableHaptics: Bool
    var isDropHighlighted: Bool = false
    var metrics: DockLayoutMetrics = .current
    var draggingExternalApp: Binding<CloudApp?>? = nil
    var showEditMenu: Bool = false
    var showUnpinMenu: Bool = false
    var hideAccessibility: Bool = false

    let onSelectApp: (CloudApp) -> Void
    let onCloseRunningApp: (CloudApp) -> Void
    var onEditApp: ((CloudApp) -> Void)? = nil
    var onUnpinApp: ((CloudApp) -> Void)? = nil
    let onReorderOrReplaceDockApp: (CloudApp, CloudApp) -> Void
    var onCommitReorder: (() -> Void)? = nil
    let onCloudTap: () -> Void
    var onCloudSecondary: (() -> Void)? = nil

    @State private var localDraggingApp: CloudApp? = nil

    private var activeDraggingBinding: Binding<CloudApp?> {
        draggingExternalApp ?? $localDraggingApp
    }

    private var leftDockApps: [CloudApp] {
        Array(dockApps.prefix(2))
    }

    private var rightDockApps: [CloudApp] {
        guard dockApps.count > 2 else { return [] }
        return Array(dockApps.dropFirst(2).prefix(2))
    }

    private var capsuleFill: Color {
        if isLightSurface {
            return Color.white.opacity(0.94)
        }
        return Color(hex: "#1E293B").opacity(0.88)
    }

    private var capsuleBorder: Color {
        if isDropHighlighted {
            return DesignTokens.auroraCyan
        }
        return isLightSurface ? Color.black.opacity(0.07) : Color.white.opacity(0.16)
    }

    private var capsuleShadow: Color {
        isLightSurface ? Color.black.opacity(0.09) : Color.black.opacity(0.38)
    }

    var body: some View {
        HStack(spacing: metrics.innerSpacing) {
            ForEach(leftDockApps) { item in
                dockTile(item)
            }
            if leftDockApps.count < 2 {
                ForEach(0..<(2 - leftDockApps.count), id: \.self) { _ in
                    Color.clear.frame(width: metrics.iconSize, height: metrics.iconSize + 7.5)
                }
            }

            CenterCloudHomeButton(
                isLightSurface: isLightSurface,
                isOnDesktop: isOnDesktop,
                compact: true,
                enableHaptics: enableHaptics,
                customWidth: metrics.cloudFrameWidth,
                hideAccessibility: hideAccessibility,
                action: onCloudTap,
                onSecondaryAction: onCloudSecondary
            )

            ForEach(rightDockApps) { item in
                dockTile(item)
            }
            if rightDockApps.count < 2 {
                ForEach(0..<(2 - rightDockApps.count), id: \.self) { _ in
                    Color.clear.frame(width: metrics.iconSize, height: metrics.iconSize + 7.5)
                }
            }
        }
        .padding(.horizontal, metrics.capsuleHorizontalPadding)
        .padding(.vertical, metrics.capsuleVerticalPadding)
        .background(
            RoundedRectangle(cornerRadius: DesignTokens.dockCornerRadius, style: .continuous)
                .fill(capsuleFill)
        )
        .overlay(
            RoundedRectangle(cornerRadius: DesignTokens.dockCornerRadius, style: .continuous)
                .stroke(capsuleBorder, lineWidth: isDropHighlighted ? 2.0 : 0.8)
        )
        .shadow(color: capsuleShadow, radius: 10, x: 0, y: 4)
        .animation(.easeInOut(duration: 0.25), value: isLightSurface)
        .animation(.easeInOut(duration: 0.18), value: isDropHighlighted)
        .onChange(of: dockApps.count) { _, _ in
            localDraggingApp = nil
        }
    }

    private func dockTile(_ item: CloudApp) -> some View {
        let isCurrent = currentAppId == item.id
        let isRunning = aliveAppIds.contains(item.id)
        return VStack(spacing: 3) {
            AppGlyphBox(
                iconURL: item.iconURL,
                symbolName: item.symbolName,
                accentHex: item.accentHex,
                size: metrics.iconSize,
                cornerRadius: metrics.iconCornerRadius
            )
            .scaleEffect(isCurrent ? 1.04 : 0.98)

            Circle()
                .fill(isCurrent ? DesignTokens.auroraBlue : (isRunning ? DesignTokens.runningMint : Color.clear))
                .frame(width: 4.5, height: 4.5)
        }
        .frame(width: metrics.iconSize, height: metrics.iconSize + 7.5)
        .contentShape(.dragPreview, RoundedRectangle(cornerRadius: metrics.iconCornerRadius, style: .continuous))
        .contentShape(Rectangle())
        .onTapGesture {
            activeDraggingBinding.wrappedValue = nil
            if !isCurrent {
                onSelectApp(item)
            }
        }
        .contextMenu {
            if isRunning {
                Button(role: .destructive) {
                    onCloseRunningApp(item)
                } label: {
                    Label("关闭后台", systemImage: "xmark.circle.fill")
                }
            }
            if !isCurrent {
                Button {
                    onSelectApp(item)
                } label: {
                    Label("打开", systemImage: "arrow.up.forward.app")
                }
            }
            if showEditMenu, let onEditApp {
                Button {
                    onEditApp(item)
                } label: {
                    Label("编辑", systemImage: "slider.horizontal.3")
                }
            }
            if showUnpinMenu, let onUnpinApp {
                Button {
                    onUnpinApp(item)
                } label: {
                    Label("移出底栏", systemImage: "pin.slash")
                }
            }
        }
        .onDrag {
            activeDraggingBinding.wrappedValue = item
            if enableHaptics {
                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            }
            return NSItemProvider(object: item.id as NSString)
        }
        .onDrop(
            of: [UTType.text],
            delegate: UnifiedDockItemDropDelegate(
                targetApp: item,
                draggingApp: activeDraggingBinding,
                onReorder: onReorderOrReplaceDockApp,
                onCommit: onCommitReorder
            )
        )
        .accessibilityElement(children: .combine)
        .accessibilityLabel(item.name)
        .accessibilityValue(isCurrent ? "当前打开" : (isRunning ? "后台运行中" : ""))
        .accessibilityAddTraits(.isButton)
        .accessibilityIdentifier(hideAccessibility ? "" : "dock.app.\(item.id)")
        .accessibilityHidden(hideAccessibility)
    }
}

private struct UnifiedDockItemDropDelegate: DropDelegate {
    let targetApp: CloudApp
    @Binding var draggingApp: CloudApp?
    let onReorder: (CloudApp, CloudApp) -> Void
    let onCommit: (() -> Void)?

    func dropEntered(info: DropInfo) {
        guard let source = draggingApp, source.id != targetApp.id else { return }
        onReorder(source, targetApp)
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        DropProposal(operation: .move)
    }

    func performDrop(info: DropInfo) -> Bool {
        draggingApp = nil
        onCommit?()
        return true
    }
}

// MARK: - 子应用底部控制区（局部观察 @Observable AppRuntimeState，支持键盘避让与 44pt 热区）

struct BottomHomeBarView: View {
    let app: CloudApp
    let dockApps: [CloudApp]
    let aliveAppIds: [String]
    let state: AppRuntimeState
    @ObservedObject var settings: AppSettings

    let onSelectApp: (CloudApp) -> Void
    let onCloseRunningApp: (CloudApp) -> Void
    let onReorderDockApp: (CloudApp, CloudApp) -> Void
    let onGoBack: () -> Void
    let onGoForward: () -> Void
    let onGoHome: () -> Void
    var onOpenCloudWing: (() -> Void)? = nil

    @Environment(\.colorScheme) private var systemScheme
    @StateObject private var keyboard = KeyboardObserver()

    private var adaptiveScheme: ColorScheme {
        if let isLight = state.pageIsLight {
            return isLight ? .light : .dark
        }
        return systemScheme
    }

    private var isLightSurface: Bool {
        adaptiveScheme == .light
    }

    private var iconPrimary: Color {
        isLightSurface ? Color(hex: "#1E293B") : Color.white.opacity(0.92)
    }

    private var dockBorder: Color {
        isLightSurface ? Color.white.opacity(0.88) : Color.white.opacity(0.18)
    }

    private var dockShadow: Color {
        isLightSurface ? Color.black.opacity(0.13) : Color.black.opacity(0.42)
    }

    private var trayBackground: Color {
        if let isLight = state.pageIsLight {
            return isLight ? Color(hex: "#F1F5F9") : Color(hex: "#0F172A")
        }
        return settings.appearanceMode.dockTrayBackground
    }

    private var trayDivider: Color {
        isLightSurface ? Color.black.opacity(0.08) : Color.white.opacity(0.12)
    }

    var body: some View {
        Group {
            if !keyboard.isVisible {
                Group {
                    switch app.bottomBarStyle {
                    case .dock:
                        dockWithSideNavButtons
                    case .pill:
                        floatingLiquidCapsule
                    case .minimal:
                        minimalHandlePill
                    }
                }
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .environment(\.colorScheme, adaptiveScheme)
        .animation(.easeInOut(duration: 0.25), value: isLightSurface)
    }

    /// 核心布局：统一底托 + 左右 44×44pt 热区「后退 / 前进」圆钮 + 统一 DockCapsuleView
    private var dockWithSideNavButtons: some View {
        let metrics = DockLayoutMetrics.current
        return VStack(spacing: 0) {
            Rectangle()
                .fill(trayDivider)
                .frame(height: 0.5)

            HStack(spacing: metrics.outerSpacing) {
                sideNavCircleButton(
                    icon: "chevron.left",
                    enabled: state.canGoBack,
                    label: "后退",
                    metrics: metrics,
                    action: onGoBack
                )

                DockCapsuleView(
                    dockApps: dockApps,
                    aliveAppIds: aliveAppIds,
                    currentAppId: app.id,
                    isLightSurface: isLightSurface,
                    isOnDesktop: false,
                    enableHaptics: settings.enableHaptics,
                    metrics: metrics,
                    onSelectApp: onSelectApp,
                    onCloseRunningApp: onCloseRunningApp,
                    onReorderOrReplaceDockApp: onReorderDockApp,
                    onCloudTap: onGoHome,
                    onCloudSecondary: onOpenCloudWing
                )

                sideNavCircleButton(
                    icon: "chevron.right",
                    enabled: state.canGoForward,
                    label: "前进",
                    metrics: metrics,
                    action: onGoForward
                )
            }
            .padding(.horizontal, metrics.outerHorizontalPadding)
            .padding(.top, metrics.trayTopPadding)
            .padding(.bottom, metrics.trayBottomPadding)
        }
        .frame(maxWidth: .infinity)
        .background(trayBackground.ignoresSafeArea(edges: .bottom))
    }

    /// 视觉精致 (32-34pt) 但触控热区严格 >= 44×44pt 的独立前进/后退圆钮
    private func sideNavCircleButton(
        icon: String,
        enabled: Bool,
        label: String,
        metrics: DockLayoutMetrics,
        action: @escaping () -> Void
    ) -> some View {
        let disabledColor: Color = isLightSurface ? Color.black.opacity(0.32) : Color.white.opacity(0.38)
        let fgColor: Color = enabled ? iconPrimary : disabledColor
        let circleFill: Color = isLightSurface ? Color.white.opacity(0.72) : Color(hex: "#1E293B").opacity(0.76)
        let circleStroke: Color = isLightSurface ? Color.white.opacity(0.92) : Color.white.opacity(0.24)
        let visualSize = metrics.navButtonVisualSize
        let hitSize = metrics.navButtonHitSize

        return Button {
            if settings.enableHaptics {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
            }
            action()
        } label: {
            Image(systemName: icon)
                .font(.system(size: 14, weight: .bold))
                .foregroundStyle(fgColor)
                .frame(width: visualSize, height: visualSize)
                .background(.ultraThinMaterial, in: Circle())
                .background(Circle().fill(circleFill))
                .overlay(Circle().stroke(circleStroke, lineWidth: 0.9))
                .shadow(color: dockShadow.opacity(0.7), radius: 8, x: 0, y: 3)
                .frame(width: hitSize, height: hitSize)
                .contentShape(Rectangle())
        }
        .disabled(!enabled)
        .opacity(enabled ? 1.0 : 0.30)
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    private var floatingLiquidCapsule: some View {
        let metrics = DockLayoutMetrics.current
        return VStack(spacing: 0) {
            Rectangle().fill(trayDivider).frame(height: 0.5)
            HStack(spacing: 12) {
                sideNavCircleButton(icon: "chevron.left", enabled: state.canGoBack, label: "后退", metrics: metrics, action: onGoBack)

                CenterCloudHomeButton(
                    isLightSurface: isLightSurface,
                    compact: true,
                    enableHaptics: settings.enableHaptics,
                    customWidth: 58,
                    action: onGoHome,
                    onSecondaryAction: onOpenCloudWing
                )
                .padding(.horizontal, 12)
                .padding(.vertical, 4)
                .background(isLightSurface ? Color.white : Color(hex: "#1E293B"), in: Capsule())
                .overlay(Capsule().stroke(dockBorder, lineWidth: 0.8))

                sideNavCircleButton(icon: "chevron.right", enabled: state.canGoForward, label: "前进", metrics: metrics, action: onGoForward)
            }
            .padding(.top, metrics.trayTopPadding)
            .padding(.bottom, metrics.trayBottomPadding)
        }
        .frame(maxWidth: .infinity)
        .background(trayBackground.ignoresSafeArea(edges: .bottom))
    }

    private var minimalHandlePill: some View {
        VStack(spacing: 0) {
            Rectangle().fill(trayDivider).frame(height: 0.5)
            Image(systemName: "cloud.fill")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 60, height: 32)
                .background(settings.appearanceMode.primaryButtonGradient, in: Capsule())
                .shadow(color: settings.appearanceMode.accentColor.opacity(0.35), radius: 8, y: 3)
                .frame(minWidth: 72, minHeight: 44)
                .contentShape(Rectangle())
                .onTapGesture {
                    if settings.enableHaptics {
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    }
                    onGoHome()
                }
                .onLongPressGesture(minimumDuration: 0.35) {
                    if settings.enableHaptics {
                        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                    }
                    onOpenCloudWing?()
                }
                .accessibilityIdentifier("dock.homeCloud")
                .padding(.top, 4)
                .padding(.bottom, 2)
        }
        .frame(maxWidth: .infinity)
        .background(trayBackground.ignoresSafeArea(edges: .bottom))
    }
}

// MARK: - 固定内置系统应用（系统设置 / 消息中心）专用底部 Dock（与桌面 & 子应用像素级齐平）

struct SystemAppBottomDockView: View {
    let dockApps: [CloudApp]
    let aliveAppIds: [String]
    @ObservedObject var settings: AppSettings

    let onSelectApp: (CloudApp) -> Void
    let onCloseRunningApp: (CloudApp) -> Void
    let onReorderDockApp: (CloudApp, CloudApp) -> Void
    let onGoHome: () -> Void
    var onOpenSpotlight: (() -> Void)? = nil

    @StateObject private var keyboard = KeyboardObserver()

    private var isLightSurface: Bool {
        !settings.appearanceMode.isDarkTheme
    }

    var body: some View {
        let metrics = DockLayoutMetrics.current
        Group {
            if !keyboard.isVisible {
                VStack(spacing: 0) {
                    Rectangle()
                        .fill(settings.appearanceMode.dockTrayDivider)
                        .frame(height: 0.5)

                    DockCapsuleView(
                        dockApps: dockApps,
                        aliveAppIds: aliveAppIds,
                        currentAppId: nil,
                        isLightSurface: isLightSurface,
                        isOnDesktop: false,
                        enableHaptics: settings.enableHaptics,
                        metrics: metrics,
                        onSelectApp: onSelectApp,
                        onCloseRunningApp: onCloseRunningApp,
                        onReorderOrReplaceDockApp: onReorderDockApp,
                        onCloudTap: onGoHome,
                        onCloudSecondary: onOpenSpotlight
                    )
                    .padding(.horizontal, 16)
                    .padding(.top, metrics.trayTopPadding)
                    .padding(.bottom, metrics.trayBottomPadding)
                }
                .frame(maxWidth: .infinity)
                .background(settings.appearanceMode.dockTrayBackground.ignoresSafeArea(edges: .bottom))
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.25), value: isLightSurface)
    }
}
