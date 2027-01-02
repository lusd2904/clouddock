import Photos
import QuickLook
import SwiftData
import SwiftUI
import UIKit
import WebKit

enum ActiveSystemApp: String, Equatable {
    case settings
    case messages
}

struct AIContextPayload: Identifiable {
    let id = UUID()
    let pageTitle: String
    let pageURL: String
    let initialContext: String
    let initialSelection: String
    let sourceAppName: String
}

struct OfflineFilePayload: Identifiable {
    let id = UUID()
    let filename: String
    let content: String
}

struct ShareActivityPayload: Identifiable {
    let id = UUID()
    let items: [Any]
}

struct QuickLookItemPayload: Identifiable {
    let id = UUID()
    let url: URL
}

struct PendingWidgetActionConfirm: Identifiable {
    let id = UUID()
    let action: WidgetActionsPayload.ActionItem
    let widgetTitle: String
}

enum ActiveOverlaySheet: Identifiable {
    case cloudWing(CloudApp)
    case spotlight
    case downloads
    case ai(AIContextPayload)
    case readLater
    case clipboard
    case offlineViewer(OfflineFilePayload)
    case readLaterViewer(CloudReadLaterItem)
    case widgetEditor(CloudWidget?)
    case editApp(CloudApp)
    case registerApp
    case cloudAccount
    case autoLoginRules
    case adminUsers
    case quickLook(QuickLookItemPayload)
    case share(ShareActivityPayload)

    var id: String {
        switch self {
        case .cloudWing(let app): return "wing-\(app.id)"
        case .spotlight: return "spotlight"
        case .downloads: return "downloads"
        case .ai(let p): return "ai-\(p.id.uuidString)"
        case .readLater: return "readLater"
        case .clipboard: return "clipboard"
        case .offlineViewer(let p): return "offline-\(p.id.uuidString)"
        case .readLaterViewer(let item): return "archive-\(item.id)"
        case .widgetEditor(let w): return "widget-\(w?.id ?? "new")"
        case .editApp(let app): return "edit-\(app.id)"
        case .registerApp: return "register"
        case .cloudAccount: return "account"
        case .autoLoginRules: return "autologin"
        case .adminUsers: return "adminUsers"
        case .quickLook(let p): return "ql-\(p.id.uuidString)"
        case .share(let p): return "share-\(p.id.uuidString)"
        }
    }
}

struct RootContainerView: View {
    @Environment(\.modelContext) var modelContext
    @Environment(\.scenePhase) var scenePhase

    @Query(sort: \CloudApp.sortOrder) var apps: [CloudApp]
    @Query(sort: \CloudMessage.createdAt, order: .reverse) var messages: [CloudMessage]
    @Query(sort: \AutoLoginRule.createdAt, order: .reverse) var autoLoginRules: [AutoLoginRule]
    @Query(sort: \CloudWidget.sortOrder) var widgets: [CloudWidget]
    @Query(sort: \CloudUserScript.updatedAt, order: .reverse) var userScripts: [CloudUserScript]
    @Query(sort: \CloudWebhookAction.sortOrder) var webhookActions: [CloudWebhookAction]
    @Query(sort: \CloudClipItem.updatedAt, order: .reverse) var clips: [CloudClipItem]
    @Query(sort: \CloudReadLaterItem.savedAt, order: .reverse) var readLaterItems: [CloudReadLaterItem]

    @StateObject var settings = AppSettings()
    @StateObject var pool = WebViewPoolManager()
    @StateObject var accountManager = CloudAccountManager()
    @ObservedObject var privacyLock = PrivacyLockManager.shared
    @ObservedObject var downloadManager = DownloadManager.shared
    @ObservedObject var permissionManager = AppPermissionManager.shared

    @State var currentDesktopPage: Int = 0
    @State var activeAppId: String? = nil
    @State var activeSystemApp: ActiveSystemApp? = nil
    @State var activeSheet: ActiveOverlaySheet? = nil

    @State var registerPrefillURL: String = ""
    @State var registerScannedCode: String? = nil
    @State var showQuickScanner: Bool = false
    @State var showBridgeScanner: Bool = false
    @State var bridgeScanCompletion: ((String?) -> Void)? = nil
    @State var showBridgeDocumentScanner: Bool = false
    @State var bridgeDocScanCompletion: ((Result<[String: Any], Error>) -> Void)? = nil
    @State var showBridgeBatchScanner: Bool = false
    @State var bridgeBatchScanCompletion: ((Result<[String], Error>) -> Void)? = nil

    @State var pendingInstallRelease: CloudServerRelease? = nil
    @State var pendingInstallMessage: String = ""
    @State var pendingWidgetAction: PendingWidgetActionConfirm? = nil
    @State var toastMessage: String? = nil
    @State var bridgeCoordinator: BridgeCoordinator? = nil
    @State var hasBootstrappedAccount: Bool = false
    @State var isSyncingCloud: Bool = false
    @State var promptedReleaseId: Int = 0

    @AppStorage("clouddock.v200Migrated") var hasMigratedV200: Bool = false
    @AppStorage("clouddock.legacyAutoLoginMigrated.v2") var hasMigratedLegacyAutoLogin: Bool = false

    static let isoFormatterWithFraction: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    static let isoFormatterBasic: ISO8601DateFormatter = {
        ISO8601DateFormatter()
    }()

    var activeApp: CloudApp? {
        guard let activeAppId else { return nil }
        return apps.first(where: { $0.id == activeAppId && !$0.isSystemApp })
    }

    var isOnDesktop: Bool {
        activeApp == nil && activeSystemApp == nil
    }

    var dockApps: [CloudApp] {
        let nonSystem = apps.filter { !$0.isSystemApp && (privacyLock.isHiddenSpaceUnlocked || !$0.isHidden) }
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
        mainStageStack
            .preferredColorScheme((activeApp == nil || activeApp?.appKind == .sdui) ? settings.appearanceMode.colorScheme : nil)
            .environment(\.cloudDockTheme, settings.appearanceMode)
            .animation(.spring(response: 0.3, dampingFraction: 0.86), value: activeAppId)
            .animation(.spring(response: 0.3, dampingFraction: 0.86), value: activeSystemApp)
            .animation(.spring(response: 0.28, dampingFraction: 0.86), value: permissionManager.pendingRequest?.id)
            .animation(.easeInOut(duration: 0.22), value: privacyLock.isGlobalLocked)
            .animation(.easeInOut(duration: 0.18), value: privacyLock.showPrivacyCurtain)
            .sheet(item: $activeSheet) { sheet in
                overlaySheetContent(for: sheet)
            }
            .fullScreenCover(isPresented: $showQuickScanner) {
                QRScannerSheet(title: "扫码添加应用") { code in
                    registerPrefillURL = ""
                    registerScannedCode = code
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                        presentSheet(.registerApp)
                    }
                }
            }
            .fullScreenCover(isPresented: $showBridgeScanner, onDismiss: {
                if let pending = bridgeScanCompletion {
                    bridgeScanCompletion = nil
                    pending(nil)
                }
            }) {
                QRScannerSheet(
                    title: "扫描二维码 / 条形码",
                    subtitle: "识别结果将传回当前应用"
                ) { code in
                    let cb = bridgeScanCompletion
                    bridgeScanCompletion = nil
                    cb?(code)
                }
            }
            .fullScreenCover(isPresented: $showBridgeDocumentScanner, onDismiss: {
                if let pending = bridgeDocScanCompletion {
                    bridgeDocScanCompletion = nil
                    pending(.failure(NSError(
                        domain: "CloudShellBridge",
                        code: 499,
                        userInfo: [NSLocalizedDescriptionKey: "已取消文档扫描"]
                    )))
                }
            }) {
                DocumentScannerOCRView(
                    embeddedInNavigation: false,
                    onBridgeResult: { result in
                        let cb = bridgeDocScanCompletion
                        bridgeDocScanCompletion = nil
                        cb?(.success(result))
                        showBridgeDocumentScanner = false
                    },
                    onToast: showToast(_:)
                )
                .environment(\.cloudDockTheme, settings.appearanceMode)
            }
            .fullScreenCover(isPresented: $showBridgeBatchScanner, onDismiss: {
                if let pending = bridgeBatchScanCompletion {
                    bridgeBatchScanCompletion = nil
                    pending(.failure(NSError(
                        domain: "CloudShellBridge",
                        code: 499,
                        userInfo: [NSLocalizedDescriptionKey: "已取消扫码"]
                    )))
                }
            }) {
                QRScannerSheet(
                    title: "扫描二维码 / 条形码",
                    subtitle: "识别结果将传回当前应用"
                ) { code in
                    let cb = bridgeBatchScanCompletion
                    bridgeBatchScanCompletion = nil
                    cb?(.success([code]))
                }
            }
            .alert(
                "发现新版本",
                isPresented: Binding(
                    get: { pendingInstallRelease != nil },
                    set: { if !$0 { pendingInstallRelease = nil } }
                ),
                presenting: pendingInstallRelease
            ) { release in
                Button("打开安装页") {
                    if let urlStr = release.installPageURL,
                       let url = URL(string: urlStr) {
                        UIApplication.shared.open(url)
                    }
                    pendingInstallRelease = nil
                }
                Button("稍后", role: .cancel) {
                    pendingInstallRelease = nil
                }
            } message: { release in
                Text("\(pendingInstallMessage)\n\n版本：\(release.appName) v\(release.version) (Build \(release.buildNumber))")
            }
            .alert(
                "确认执行操作",
                isPresented: Binding(
                    get: { pendingWidgetAction != nil },
                    set: { if !$0 { pendingWidgetAction = nil } }
                ),
                presenting: pendingWidgetAction
            ) { item in
                Button("确认执行", role: item.action.style?.lowercased() == "destructive" ? .destructive : nil) {
                    let action = item.action
                    pendingWidgetAction = nil
                    executeWidgetAction(action)
                }
                Button("取消", role: .cancel) {
                    pendingWidgetAction = nil
                }
            } message: { item in
                Text("确定要执行「\(item.widgetTitle)」中的「\(item.action.label)」吗？")
            }
            .onAppear(perform: handleRootAppear)
            .onChange(of: activeAppId) { _, newId in
                pool.setActiveApp(newId)
            }
            .onChange(of: scenePhase) { _, newPhase in
                handleScenePhaseUpdate(newPhase)
            }
            .onChange(of: settings.maxAliveWebViews) { _, _ in syncPoolConfiguration() }
            .onChange(of: settings.preferLAN) { _, _ in syncPoolConfiguration() }
            .onChange(of: downloadManager.pendingQuickLookURL) { _, newURL in
                guard let url = newURL else { return }
                downloadManager.pendingQuickLookURL = nil
                presentSheet(.quickLook(QuickLookItemPayload(url: url)))
            }
            .onReceive(NotificationCenter.default.publisher(for: CloudDockIntentBridge.openAppNotification)) { _ in
                consumePendingIntents()
            }
            .onReceive(NotificationCenter.default.publisher(for: CloudDockIntentBridge.cleanMemoryNotification)) { _ in
                consumePendingIntents()
            }
            .onReceive(NotificationCenter.default.publisher(for: CloudDockIntentBridge.savedClipNotification)) { _ in
                consumePendingIntents()
            }
            .onReceive(NotificationCenter.default.publisher(for: CloudDockIntentBridge.importSharedURLNotification)) { _ in
                consumePendingIntents()
            }
            .onReceive(NotificationCenter.default.publisher(for: CloudDockKeyboardCommand.notification)) { note in
                guard let action = CloudDockKeyboardCommand.action(from: note) else { return }
                handleKeyboardCommand(action)
            }
            .onOpenURL { handleIncomingURL($0) }
    }

    #if DEBUG
    /// 离线 UI 自动化测试模式：完全隔离云端账号与 Keychain，避免任何写操作触及线上真实数据
    var isUITestOfflineMode: Bool {
        ProcessInfo.processInfo.arguments.contains("--uitest-offline")
    }
    #endif

    func handleRootAppear() {
        #if DEBUG
        if !isUITestOfflineMode {
            privacyLock.configureOnLaunch(settings: settings)
        }
        #else
        privacyLock.configureOnLaunch(settings: settings)
        #endif
        seedStarterAppsIfNeeded()
        ensureSystemAppsExist()
        applyV200DefaultsIfNeeded()
        #if DEBUG
        applyLaunchArgumentsIfNeeded()
        #endif
        migrateLegacyAutoLoginToGlobalRulesIfNeeded()
        syncPoolConfiguration()
        setupBridgeCoordinator()
        bindAutoLoginRulesProvider()
        bindUserScriptsProvider()
        bindSSOTicketProvider()
        setupCloudAccountCallbacks()
        setupSystemIntegrations()
        bootstrapCloudAccountIfNeeded()
        consumePendingIntents()
    }

    func handleScenePhaseUpdate(_ newPhase: ScenePhase) {
        privacyLock.handleScenePhaseChange(newPhase, settings: settings) {
            pool.autoLoginEngine.clearBiometricUnlockCache()
        }
        if newPhase == .active {
            consumePendingIntents()
            if accountManager.isLoggedIn {
                Task {
                    _ = await pullAllFromCloudAccount(showFeedbackToast: false)
                    if !accountManager.isStreamConnected {
                        accountManager.startRealtimeStream()
                    }
                }
            }
        }
    }

    var mainStageStack: some View {
        ZStack {
            CloudDesktopView(
                apps: apps,
                widgets: widgets,
                messages: messages,
                pool: pool,
                settings: settings,
                accountManager: accountManager,
                currentPage: $currentDesktopPage,
                isVisible: isOnDesktop && !privacyLock.isGlobalLocked && !privacyLock.showPrivacyCurtain,
                onOpenApp: openApp(_:),
                onCloseRunningApp: closeRunningApp(_:),
                onEditApp: { presentSheet(.editApp($0)) },
                onDeleteApp: { deleteAppById($0) },
                onOpenSettings: {
                    activeAppId = nil
                    activeSystemApp = .settings
                },
                onOpenMessages: {
                    activeAppId = nil
                    activeSystemApp = .messages
                },
                onOpenMessageJumpURL: openMessageJumpURL(_:),
                onCleanAllRunning: cleanAllRunningApps,
                onLayoutChanged: pushDesktopLayoutToCloud,
                onOpenSpotlight: { presentSheet(.spotlight) },
                onAddWidget: { presentSheet(.widgetEditor(nil)) },
                onEditWidget: { presentSheet(.widgetEditor($0)) },
                onDeleteWidget: { deleteWidgetById($0) },
                onRefreshAllWidgets: {
                    await syncWidgetsFromCloud()
                },
                onRunWidgetAction: handleWidgetAction(_:widget:),
                onShowToast: showToast(_:)
            )
            .opacity(isOnDesktop ? 1 : 0)
            .allowsHitTesting(isOnDesktop)
            .accessibilityHidden(!isOnDesktop)

            if let currentApp = activeApp {
                if currentApp.appKind == .sdui {
                    VStack(spacing: 0) {
                        SDUIRendererView(
                            app: currentApp,
                            accountManager: accountManager,
                            onOpenURL: { openMessageJumpURL($0) },
                            onOpenAppId: { id in if let t = fetchApp(byId: id) { openApp(t) } },
                            onEditApp: { presentSheet(.editApp(currentApp)) },
                            onToast: showToast(_:)
                        )
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .clipped()

                        SystemAppBottomDockView(
                            dockApps: dockApps,
                            aliveAppIds: pool.aliveAppIds,
                            settings: settings,
                            onSelectApp: openApp(_:),
                            onCloseRunningApp: closeRunningApp(_:),
                            onReorderDockApp: reorderApps(_:to:),
                            onGoHome: goHome,
                            onOpenSpotlight: { presentSheet(.spotlight) }
                        )
                    }
                    .transition(.opacity.combined(with: .scale(scale: 0.985)))
                } else {
                    AppStageView(
                        app: currentApp,
                        allApps: apps,
                        pool: pool,
                        settings: settings,
                        onSelectApp: openApp(_:),
                        onCloseRunningApp: closeRunningApp(_:),
                        onReorderDockApp: reorderApps(_:to:),
                        onGoHome: goHome,
                        onEditApp: { presentSheet(.editApp(currentApp)) },
                        onOpenCloudWing: { presentSheet(.cloudWing(currentApp)) }
                    )
                    .transition(.opacity.combined(with: .scale(scale: 0.985)))
                }
            } else if let sysApp = activeSystemApp {
                VStack(spacing: 0) {
                    Group {
                        switch sysApp {
                        case .settings:
                            SettingsSheet(
                                apps: apps,
                                widgets: widgets,
                                settings: settings,
                                pool: pool,
                                accountManager: accountManager,
                                onSyncNow: syncRegistryNow,
                                onScanAddApp: { showQuickScanner = true },
                                onPullSyncNow: {
                                    await pullAllFromCloudAccount(showFeedbackToast: true)
                                },
                                onAutoLoginChanged: {
                                    bindAutoLoginRulesProvider()
                                },
                                onScriptsChanged: {
                                    bindUserScriptsProvider()
                                },
                                onAppSaved: syncLocalAppsToCloud,
                                onWidgetSaved: handleWidgetSaved(_:),
                                onLayoutChanged: pushDesktopLayoutToCloud,
                                onOpenURL: openMessageJumpURL(_:),
                                onShowToast: showToast(_:)
                            )
                        case .messages:
                            MessageCenterSheet(
                                accountManager: accountManager,
                                settings: settings,
                                theme: settings.appearanceMode,
                                embeddedAsApp: true,
                                onOpenJumpURL: openMessageJumpURL(_:),
                                onRefreshMessages: {
                                    await syncMessagesFromCloud(triggerNotification: false)
                                },
                                onShowToast: showToast(_:)
                            )
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .clipped()

                    SystemAppBottomDockView(
                        dockApps: dockApps,
                        aliveAppIds: pool.aliveAppIds,
                        settings: settings,
                        onSelectApp: openApp(_:),
                        onCloseRunningApp: closeRunningApp(_:),
                        onReorderDockApp: reorderApps(_:to:),
                        onGoHome: goHome,
                        onOpenSpotlight: { presentSheet(.spotlight) }
                    )
                }
                .transition(.opacity.combined(with: .scale(scale: 0.985)))
            }

            // 全局硬件能力权限确认卡片
            if let req = permissionManager.pendingRequest {
                PermissionPromptOverlay(request: req) { decision in
                    permissionManager.resolvePending(decision: decision)
                }
                .transition(.opacity.combined(with: .scale(scale: 0.96)))
                .zIndex(80)
            }

            // 全局隐私锁覆盖层
            if privacyLock.isGlobalLocked {
                globalPrivacyLockOverlay
                    .transition(.opacity)
                    .zIndex(85)
            } else if privacyLock.showPrivacyCurtain {
                // 切后台防偷窥品牌毛玻璃遮罩
                privacyCurtainOverlay
                    .transition(.opacity)
                    .zIndex(75)
            }

            if let toastMessage {
                VStack {
                    Text(toastMessage)
                        .font(.caption.bold())
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 9)
                        .background(Color.black.opacity(0.84), in: Capsule())
                        .shadow(radius: 10)
                        .padding(.top, 10)
                    Spacer()
                }
                .frame(maxWidth: .infinity)
                .allowsHitTesting(false)
                .transition(.move(edge: .top).combined(with: .opacity))
                .zIndex(90)
            }
        }
    }
}
