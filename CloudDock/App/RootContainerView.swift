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

private struct AIContextPayload: Identifiable {
    let id = UUID()
    let pageTitle: String
    let pageURL: String
    let initialContext: String
    let initialSelection: String
    let sourceAppName: String
}

private struct OfflineFilePayload: Identifiable {
    let id = UUID()
    let filename: String
    let content: String
}

private struct ShareActivityPayload: Identifiable {
    let id = UUID()
    let items: [Any]
}

private struct QuickLookItemPayload: Identifiable {
    let id = UUID()
    let url: URL
}

private struct PendingWidgetActionConfirm: Identifiable {
    let id = UUID()
    let action: WidgetActionsPayload.ActionItem
    let widgetTitle: String
}

private enum ActiveOverlaySheet: Identifiable {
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
    @Environment(\.modelContext) private var modelContext
    @Environment(\.scenePhase) private var scenePhase

    @Query(sort: \CloudApp.sortOrder) private var apps: [CloudApp]
    @Query(sort: \CloudMessage.createdAt, order: .reverse) private var messages: [CloudMessage]
    @Query(sort: \AutoLoginRule.createdAt, order: .reverse) private var autoLoginRules: [AutoLoginRule]
    @Query(sort: \CloudWidget.sortOrder) private var widgets: [CloudWidget]
    @Query(sort: \CloudUserScript.updatedAt, order: .reverse) private var userScripts: [CloudUserScript]
    @Query(sort: \CloudWebhookAction.sortOrder) private var webhookActions: [CloudWebhookAction]
    @Query(sort: \CloudClipItem.updatedAt, order: .reverse) private var clips: [CloudClipItem]
    @Query(sort: \CloudReadLaterItem.savedAt, order: .reverse) private var readLaterItems: [CloudReadLaterItem]

    @StateObject private var settings = AppSettings()
    @StateObject private var pool = WebViewPoolManager()
    @StateObject private var accountManager = CloudAccountManager()
    @ObservedObject private var privacyLock = PrivacyLockManager.shared
    @ObservedObject private var downloadManager = DownloadManager.shared
    @ObservedObject private var permissionManager = AppPermissionManager.shared

    @State private var currentDesktopPage: Int = 0
    @State private var activeAppId: String? = nil
    @State private var activeSystemApp: ActiveSystemApp? = nil
    @State private var activeSheet: ActiveOverlaySheet? = nil

    @State private var registerPrefillURL: String = ""
    @State private var registerScannedCode: String? = nil
    @State private var showQuickScanner: Bool = false
    @State private var showBridgeScanner: Bool = false
    @State private var bridgeScanCompletion: ((String?) -> Void)? = nil
    @State private var showBridgeDocumentScanner: Bool = false
    @State private var bridgeDocScanCompletion: ((Result<[String: Any], Error>) -> Void)? = nil
    @State private var showBridgeBatchScanner: Bool = false
    @State private var bridgeBatchScanCompletion: ((Result<[String], Error>) -> Void)? = nil

    @State private var pendingInstallRelease: CloudServerRelease? = nil
    @State private var pendingInstallMessage: String = ""
    @State private var pendingWidgetAction: PendingWidgetActionConfirm? = nil
    @State private var toastMessage: String? = nil
    @State private var bridgeCoordinator: BridgeCoordinator? = nil
    @State private var hasBootstrappedAccount: Bool = false
    @State private var isSyncingCloud: Bool = false
    @State private var promptedReleaseId: Int = 0

    @AppStorage("clouddock.v200Migrated") private var hasMigratedV200: Bool = false
    @AppStorage("clouddock.legacyAutoLoginMigrated.v2") private var hasMigratedLegacyAutoLogin: Bool = false

    private static let isoFormatterWithFraction: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    private static let isoFormatterBasic: ISO8601DateFormatter = {
        ISO8601DateFormatter()
    }()

    private var activeApp: CloudApp? {
        guard let activeAppId else { return nil }
        return apps.first(where: { $0.id == activeAppId && !$0.isSystemApp })
    }

    private var isOnDesktop: Bool {
        activeApp == nil && activeSystemApp == nil
    }

    private var dockApps: [CloudApp] {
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
            .onOpenURL { handleIncomingURL($0) }
    }

    #if DEBUG
    /// 离线 UI 自动化测试模式：完全隔离云端账号与 Keychain，避免任何写操作触及线上真实数据
    private var isUITestOfflineMode: Bool {
        ProcessInfo.processInfo.arguments.contains("--uitest-offline")
    }
    #endif

    private func handleRootAppear() {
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

    private func handleScenePhaseUpdate(_ newPhase: ScenePhase) {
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

    private var mainStageStack: some View {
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

    // MARK: - 统一模态 Sheet 路由器（精确对接 Wave 2B 全部视图契约）

    @ViewBuilder
    private func overlaySheetContent(for sheet: ActiveOverlaySheet) -> some View {
        switch sheet {
        case .cloudWing(let app):
            CloudWingSheet(
                app: app,
                runtime: pool.state(for: app.id),
                pool: pool,
                settings: settings,
                accountManager: accountManager,
                onRefresh: {
                    pool.reload(app.id)
                    showToast("正在刷新「\(app.name)」")
                },
                onCopyURL: {
                    let target = pool.state(for: app.id).currentURL.isEmpty ? app.entryURL : pool.state(for: app.id).currentURL
                    UIPasteboard.general.string = target
                    showToast("已复制当前链接")
                },
                onShareURL: {
                    let st = pool.state(for: app.id)
                    let urlStr = st.currentURL.isEmpty ? app.entryURL : st.currentURL
                    var shareItems: [Any] = []
                    if !st.pageTitle.isEmpty { shareItems.append(st.pageTitle) }
                    if let url = URL(string: urlStr) {
                        shareItems.append(url)
                    } else {
                        shareItems.append(urlStr)
                    }
                    switchSheet(to: .share(ShareActivityPayload(items: shareItems)))
                },
                onOpenDownloads: {
                    switchSheet(to: .downloads)
                },
                onOpenAI: {
                    Task {
                        let extracted = await pool.extractPageContent(for: app.id)
                        let payload = AIContextPayload(
                            pageTitle: extracted.title.isEmpty ? app.name : extracted.title,
                            pageURL: extracted.url.isEmpty ? app.entryURL : extracted.url,
                            initialContext: extracted.text,
                            initialSelection: extracted.selection,
                            sourceAppName: app.name
                        )
                        switchSheet(to: .ai(payload))
                    }
                },
                onOpenReadLater: {
                    switchSheet(to: .readLater)
                },
                onOpenClipboard: {
                    switchSheet(to: .clipboard)
                },
                onEditApp: {
                    switchSheet(to: .editApp(app))
                },
                onToast: showToast(_:)
            )
            .environment(\.cloudDockTheme, settings.appearanceMode)

        case .spotlight:
            CloudSpotlightSheet(
                apps: apps.filter { privacyLock.isHiddenSpaceUnlocked || !$0.isHidden },
                widgets: widgets,
                messages: messages,
                clips: clips,
                readLater: readLaterItems,
                actions: webhookActions,
                accountManager: accountManager,
                onOpenApp: { target in
                    activeSheet = nil
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) {
                        openApp(target)
                    }
                },
                onOpenURL: { raw in
                    activeSheet = nil
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) {
                        openMessageJumpURL(raw)
                    }
                },
                onOpenReadLater: { item in
                    switchSheet(to: .readLaterViewer(item))
                },
                onOpenDownloads: {
                    switchSheet(to: .downloads)
                },
                onToast: showToast(_:)
            )
            .environment(\.cloudDockTheme, settings.appearanceMode)

        case .downloads:
            DownloadsSheet(
                embeddedInNavigation: false,
                onOpenInOfflineViewer: { fileURL in
                    openLocalFileInOfflineViewer(fileURL)
                }
            )
            .environment(\.cloudDockTheme, settings.appearanceMode)

        case .ai(let payload):
            AIAssistantSheet(
                pageTitle: payload.pageTitle,
                pageURL: payload.pageURL,
                initialContext: payload.initialContext,
                initialSelection: payload.initialSelection,
                settings: settings,
                accountManager: accountManager,
                onSaveToClip: { title, content in
                    saveClipItem(title: title, content: content, sourceApp: payload.sourceAppName)
                }
            )
            .environment(\.cloudDockTheme, settings.appearanceMode)

        case .readLater:
            ReadLaterSheet(
                embeddedInNavigation: false,
                onToast: showToast(_:)
            )
            .environment(\.cloudDockTheme, settings.appearanceMode)

        case .clipboard:
            CloudClipboardSheet(
                accountManager: accountManager,
                embeddedInNavigation: false,
                onOpenURL: { raw in
                    activeSheet = nil
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) {
                        openMessageJumpURL(raw)
                    }
                },
                onToast: showToast(_:)
            )
            .environment(\.cloudDockTheme, settings.appearanceMode)

        case .offlineViewer(let payload):
            OfflineFileViewerSheet(filename: payload.filename, content: payload.content)
                .environment(\.cloudDockTheme, settings.appearanceMode)

        case .readLaterViewer(let item):
            ReadLaterArchiveViewerSheet(
                item: item,
                onOpenOnlineURL: {
                    activeSheet = nil
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                        openMessageJumpURL(item.url)
                    }
                }
            )
            .environment(\.cloudDockTheme, settings.appearanceMode)

        case .widgetEditor(let existing):
            WidgetEditorSheet(
                existingWidget: existing,
                apps: apps,
                accountManager: accountManager,
                onSaved: handleWidgetSaved(_:)
            )
            .environment(\.cloudDockTheme, settings.appearanceMode)

        case .editApp(let app):
            AppEditSheet(
                app: app,
                pool: pool,
                settings: settings,
                onSaved: syncLocalAppsToCloud
            )
            .environment(\.cloudDockTheme, settings.appearanceMode)

        case .registerApp:
            RegisterAppSheet(
                existingApps: apps,
                settings: settings,
                initialURL: registerPrefillURL,
                initialScannedCode: registerScannedCode,
                onSaved: syncLocalAppsToCloud
            )
            .environment(\.cloudDockTheme, settings.appearanceMode)

        case .cloudAccount:
            CloudAccountSheet(
                accountManager: accountManager,
                settings: settings,
                apps: apps,
                onPullSyncNow: {
                    await pullAllFromCloudAccount(showFeedbackToast: true)
                }
            )
            .environment(\.cloudDockTheme, settings.appearanceMode)

        case .autoLoginRules:
            AutoLoginRulesSheet(accountManager: accountManager) {
                bindAutoLoginRulesProvider()
            }
            .environment(\.cloudDockTheme, settings.appearanceMode)

        case .adminUsers:
            AdminUsersSheet(accountManager: accountManager)
                .environment(\.cloudDockTheme, settings.appearanceMode)

        case .quickLook(let item):
            QuickLookPreviewSheet(url: item.url)

        case .share(let payload):
            ActivityShareSheet(items: payload.items)
        }
    }

    private func presentSheet(_ sheet: ActiveOverlaySheet) {
        if activeSheet != nil {
            switchSheet(to: sheet)
        } else {
            activeSheet = sheet
        }
    }

    private func switchSheet(to next: ActiveOverlaySheet) {
        activeSheet = nil
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.24) {
            activeSheet = next
        }
    }

    // MARK: - 全局隐私锁 & 后台防偷窥遮罩

    private var globalPrivacyLockOverlay: some View {
        let theme = settings.appearanceMode
        return ZStack {
            CyberNexusBackground(
                theme: theme,
                showCyberParticles: false,
                isPaused: true,
                customWallpaperPath: settings.customWallpaperPath,
                wallpaperBlurRadius: max(12, settings.wallpaperBlurRadius),
                wallpaperDimOpacity: max(0.32, settings.wallpaperDimOpacity)
            )

            Rectangle()
                .fill(.ultraThinMaterial)
                .ignoresSafeArea()

            VStack(spacing: 22) {
                Image("BrandIcon")
                    .resizable()
                    .scaledToFill()
                    .frame(width: 78, height: 78)
                    .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 20, style: .continuous)
                            .stroke(.white.opacity(0.35), lineWidth: 1.2)
                    )
                    .shadow(color: theme.accentColor.opacity(0.35), radius: 16, y: 8)

                VStack(spacing: 6) {
                    Text("云壳已锁定")
                        .font(.title2.bold())
                        .foregroundStyle(.primary)
                    Text("验证 \(privacyLock.biometryDisplayName) 以继续使用")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }

                Button {
                    Task {
                        _ = await privacyLock.unlockGlobal()
                    }
                } label: {
                    Label("使用 \(privacyLock.biometryDisplayName) 解锁", systemImage: privacyLock.biometryIconName)
                        .font(.subheadline.bold())
                        .foregroundStyle(.white)
                        .padding(.horizontal, 24)
                        .padding(.vertical, 13)
                        .background(theme.primaryButtonGradient, in: Capsule())
                        .shadow(color: theme.accentColor.opacity(0.35), radius: 12, y: 5)
                }
                .buttonStyle(.plain)

                if let err = privacyLock.lastAuthError, !err.isEmpty {
                    Text(err)
                        .font(.caption2)
                        .foregroundStyle(DesignTokens.dangerCoral)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 32)
                }
            }
            .padding(28)
        }
        .task {
            if scenePhase == .active && privacyLock.isGlobalLocked {
                _ = await privacyLock.unlockGlobal()
            }
        }
    }

    private var privacyCurtainOverlay: some View {
        ZStack {
            Rectangle()
                .fill(.ultraThinMaterial)
                .ignoresSafeArea()

            VStack(spacing: 14) {
                Image("BrandIcon")
                    .resizable()
                    .scaledToFill()
                    .frame(width: 66, height: 66)
                    .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                    .shadow(color: .black.opacity(0.22), radius: 12, y: 6)

                Text("云壳已保护")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
        }
    }

    // MARK: - 初始化与迁移

    private func seedStarterAppsIfNeeded() {
        guard apps.isEmpty else { return }
        for starter in CloudApp.defaultStarterApps {
            modelContext.insert(starter)
        }
        try? modelContext.save()
    }

    private func ensureSystemAppsExist() {
        let existingIds = Set(apps.map(\.id))
        var inserted = false
        for sysApp in CloudApp.systemBuiltins where !existingIds.contains(sysApp.id) {
            modelContext.insert(sysApp)
            inserted = true
        }
        if inserted {
            try? modelContext.save()
        }
    }

    private func applyV200DefaultsIfNeeded() {
        guard !hasMigratedV200 else { return }
        settings.maxAliveWebViews = 10
        settings.showRunningStrip = false
        settings.defaultBottomBarStyle = .dock
        for item in apps where !item.isSystemApp && item.bottomBarStyle == .pill {
            item.bottomBarStyle = .dock
        }
        hasMigratedV200 = true
        try? modelContext.save()
    }

    private func migrateLegacyAutoLoginToGlobalRulesIfNeeded() {
        guard !hasMigratedLegacyAutoLogin else { return }
        let existingRules = (try? modelContext.fetch(FetchDescriptor<AutoLoginRule>())) ?? []
        let existingRuleURLs = Set(existingRules.map { $0.siteURL.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() })

        for app in apps where !app.isSystemApp && app.autoLoginEnabled {
            let username = (app.autoLoginUsername ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let urlKey = app.entryURL.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !username.isEmpty, !urlKey.isEmpty, !existingRuleURLs.contains(urlKey) else { continue }
            let rule = AutoLoginRule(
                siteName: app.name,
                siteURL: app.entryURL,
                username: username,
                autoSubmit: app.autoLoginAutoSubmit,
                requireBiometrics: app.autoLoginRequireBiometrics,
                userSelector: app.autoLoginUserSelector,
                passSelector: app.autoLoginPassSelector,
                submitSelector: app.autoLoginSubmitSelector
            )
            modelContext.insert(rule)
            let oldPassword = AutoLoginCredentialStore.readPassword(for: app.id)
            if !oldPassword.isEmpty {
                AutoLoginCredentialStore.savePassword(oldPassword, for: rule.keychainAccountKey)
            }
        }
        hasMigratedLegacyAutoLogin = true
        try? modelContext.save()
    }

    private func syncPoolConfiguration() {
        pool.maxAliveCount = settings.maxAliveWebViews
        pool.preferLAN = settings.preferLAN
    }

    private func bindAutoLoginRulesProvider() {
        pool.globalAutoLoginRulesProvider = { [modelContext] in
            (try? modelContext.fetch(FetchDescriptor<AutoLoginRule>())) ?? []
        }
    }

    private func bindUserScriptsProvider() {
        pool.userScriptsProvider = { [modelContext] in
            let list = (try? modelContext.fetch(FetchDescriptor<CloudUserScript>())) ?? []
            return list.map(CloudUserScriptSnapshot.init(from:))
        }
    }

    private func bindSSOTicketProvider() {
        pool.ssoTicketProvider = { [weak accountManager] appId in
            guard let accountManager, accountManager.isLoggedIn else { return nil }
            return (try? await accountManager.issueSSOTicket(appId: appId))?.ticket
        }
    }

    private func setupSystemIntegrations() {
        // 0. 绑定全局硬件能力权限管理器的默认 ModelContext
        AppPermissionManager.shared.defaultModelContext = modelContext

        // 1. 绑定 Wi-Fi Drop 拖包热重载回调
        WiFiDropServer.shared.onMiniAppHotReload = { zipURL, name in
            await handleWiFiDropMiniAppHotReload(zipURL: zipURL, name: name)
        }

        // 2. 通知横幅点击直达（严格校验 http / https / clouddock 白名单）
        LocalNotificationService.shared.onNotificationTapped = { rawTarget in
            let trimmed = rawTarget.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let url = URL(string: trimmed),
                  let scheme = url.scheme?.lowercased(),
                  scheme == "http" || scheme == "https" || scheme == "clouddock" else {
                return
            }
            if scheme == "clouddock" {
                handleIncomingURL(url)
            } else {
                openMessageJumpURL(trimmed)
            }
        }

        // 3. 下载事件轻量 Toast
        DownloadManager.shared.onDownloadEvent = { msg in
            showToast(msg)
        }
    }

    private func setupBridgeCoordinator() {
        let coordinator = BridgeCoordinator(
            onGoHome: { goHome() },
            onOpenApp: { id in
                if let target = fetchApp(byId: id) {
                    openApp(target)
                }
            },
            onSetThemeColor: { appId, hex in
                pool.updateThemeColor(appId: appId, hex: hex)
            },
            onSetBottomBarMode: { appId, mode in
                if let target = fetchApp(byId: appId) {
                    withAnimation(.spring(response: 0.25)) {
                        target.bottomBarStyle = mode
                    }
                }
            },
            onScanQR: { completion in
                bridgeScanCompletion = completion
                showBridgeScanner = true
            },
            onShare: { title, text, url in
                var items: [Any] = []
                if let title, !title.isEmpty { items.append(title) }
                if let text, !text.isEmpty { items.append(text) }
                if let url { items.append(url) }
                guard !items.isEmpty else { return }
                presentSheet(.share(ShareActivityPayload(items: items)))
            },
            onNotify: { title, body, delaySeconds, jumpUrl in
                LocalNotificationService.shared.presentNotification(
                    title: title,
                    body: body,
                    jumpUrl: jumpUrl,
                    delaySeconds: delaySeconds
                )
                if delaySeconds > 0 {
                    showToast("已设置 \(Int(delaySeconds)) 秒后提醒：\(title)")
                }
            },
            onSaveImage: { image, completion in
                PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
                    guard status == .authorized || status == .limited else {
                        DispatchQueue.main.async {
                            completion(.failure(NSError(domain: "CloudDock", code: 403, userInfo: [NSLocalizedDescriptionKey: "未授予相册写入权限"])))
                        }
                        return
                    }
                    PHPhotoLibrary.shared().performChanges({
                        PHAssetChangeRequest.creationRequestForAsset(from: image)
                    }) { success, error in
                        DispatchQueue.main.async {
                            if success {
                                showToast("图片已保存到系统相册")
                                completion(.success(()))
                            } else {
                                completion(.failure(error ?? NSError(domain: "CloudDock", code: 500, userInfo: [NSLocalizedDescriptionKey: "保存图片失败"])))
                            }
                        }
                    }
                }
            },
            onSetScreenKeepOn: { appId, enabled in
                pool.setScreenKeepOn(for: appId, enabled: enabled)
            },
            onUpdateWidget: { id, title, template, payloadJSON, appId in
                upsertWidgetFromBridge(id: id, title: title, templateRaw: template, payloadJSON: payloadJSON, sourceAppId: appId)
            },
            onOpenFile: { url, filename, appId in
                showToast("正在下载文件准备预览…")
                Task {
                    do {
                        _ = try await DownloadManager.shared.downloadFile(
                            from: url,
                            suggestedFilename: filename,
                            appId: appId,
                            openQuickLook: true
                        )
                    } catch {
                        showToast("文件下载失败：\(error.localizedDescription)")
                    }
                }
            },
            onDocumentScan: { _, completion in
                bridgeDocScanCompletion = completion
                showBridgeDocumentScanner = true
            },
            onBatchScanQR: { _, completion in
                bridgeBatchScanCompletion = completion
                showBridgeBatchScanner = true
            }
        )
        bridgeCoordinator = coordinator
        pool.bridgeHost = coordinator
        pool.onAutoLoginFeedback = { msg in showToast(msg) }
        pool.onElementBlockedFeedback = { msg in showToast(msg) }
    }

    // MARK: - 云端同步、SSE 实时推送与全模型双向协同

    private func setupCloudAccountCallbacks() {
        accountManager.onAppUpsert = { dto, message in
            _ = applyRemoteAppDTO(dto)
            try? modelContext.save()
            if settings.enableHaptics {
                UINotificationFeedbackGenerator().notificationOccurred(.success)
            }
            showToast(message?.isEmpty == false ? message! : "已同步应用「\(dto.name)」")
        }

        accountManager.onAppDelete = { appId, message in
            if fetchApp(byId: appId) != nil {
                deleteAppById(appId, syncRemote: false)
                if let message, !message.isEmpty { showToast(message) }
            }
        }

        accountManager.onIPAInstallPush = { release, message in
            if settings.enableHaptics {
                UINotificationFeedbackGenerator().notificationOccurred(.warning)
            }
            promptReleaseUpdateIfNeeded(release, message: message)
        }

        accountManager.onNewMessage = { dto in
            let inserted = upsertMessageDTO(dto)
            try? modelContext.save()
            if inserted {
                if settings.enableHaptics {
                    UINotificationFeedbackGenerator().notificationOccurred(.success)
                }
                LocalNotificationService.shared.presentNotification(
                    title: dto.title,
                    subtitle: dto.group,
                    body: dto.body,
                    jumpUrl: dto.jumpUrl ?? "",
                    group: dto.group,
                    level: dto.level
                )
                showToast("\(dto.title)：\(dto.body)")
            }
        }

        accountManager.onWidgetUpsert = { dto, message in
            upsertWidgetDTO(dto)
            try? modelContext.save()
            if let message, !message.isEmpty { showToast(message) }
        }

        accountManager.onWidgetDelete = { widgetId, _ in
            deleteLocalWidget(id: widgetId)
        }

        accountManager.onScriptUpsert = { dto, _ in
            upsertScriptDTO(dto)
            try? modelContext.save()
            bindUserScriptsProvider()
        }

        accountManager.onScriptDelete = { scriptId, _ in
            deleteLocalScript(id: scriptId)
            bindUserScriptsProvider()
        }

        accountManager.onClipUpsert = { dto, _ in
            upsertClipDTO(dto)
            try? modelContext.save()
        }

        accountManager.onClipDelete = { clipId, _ in
            deleteLocalClip(id: clipId)
        }

        accountManager.onStreamReconnected = {
            Task {
                _ = await pullAllFromCloudAccount(showFeedbackToast: false)
            }
        }

        accountManager.onFlowClientAction = { action in
            handleFlowClientAction(action)
        }

        accountManager.onMiniAppUpdate = { appId, version, zipUrl, sha256 in
            Task {
                await performSilentMiniAppOTAUpdate(
                    appId: appId,
                    version: version,
                    zipUrl: zipUrl,
                    sha256: sha256
                )
            }
        }
    }

    private func bootstrapCloudAccountIfNeeded() {
        guard !hasBootstrappedAccount else { return }
        hasBootstrappedAccount = true

        #if DEBUG
        if isUITestOfflineMode {
            return
        }
        let env = ProcessInfo.processInfo.environment
        if let autoServer = env["CLOUDDOCK_SERVER_URL"],
           let autoUser = env["CLOUDDOCK_AUTO_LOGIN_USER"],
           let autoPass = env["CLOUDDOCK_AUTO_LOGIN_PASS"],
           !autoServer.isEmpty, !autoUser.isEmpty, !autoPass.isEmpty {
            Task {
                do {
                    try await accountManager.login(serverURL: autoServer, username: autoUser, password: autoPass)
                    _ = await pullAllFromCloudAccount(showFeedbackToast: true)
                } catch {
                    showToast("连接失败：\(error.localizedDescription)")
                }
            }
            return
        }
        #endif

        Task {
            if await accountManager.restoreSessionIfPossible() {
                _ = await pullAllFromCloudAccount(showFeedbackToast: false)
            }
        }
    }

    /// 全量云端同步（严格互斥门闩防并发重入 + 先消费离线删除事件再增量补传防已删复活）
    @discardableResult
    private func pullAllFromCloudAccount(showFeedbackToast: Bool) async -> String {
        guard accountManager.isLoggedIn else { return "未登录云端账户" }
        guard !isSyncingCloud else { return "正在同步中，请稍候" }
        isSyncingCloud = true
        defer { isSyncingCloud = false }

        do {
            // 0. 必须先拉取并消费离线事件（app_delete / widget_delete / script_delete / clip_delete / ipa_install），
            //    彻底杜绝「云端已删除但本地尚未消费删除事件，反被当作本地新增回传复活」的 Bug！
            let missed = (try? await accountManager.pullMissedPushEvents()) ?? []
            var remotelyDeletedAppIds = Set<String>()
            for ev in missed {
                switch ev.eventType {
                case "app_delete":
                    remotelyDeletedAppIds.insert(ev.appId)
                    deleteAppById(ev.appId, syncRemote: false)
                case "widget_delete":
                    deleteLocalWidget(id: ev.appId)
                case "script_delete":
                    deleteLocalScript(id: ev.appId)
                case "clip_delete":
                    deleteLocalClip(id: ev.appId)
                case "ipa_install":
                    if let rel = ev.releasePayload {
                        promptReleaseUpdateIfNeeded(rel, message: ev.message)
                    }
                case "miniapp_update":
                    if let upd = ev.miniAppUpdatePayload, !upd.zipUrl.isEmpty {
                        let targetId = (upd.appId?.isEmpty == false) ? upd.appId! : ev.appId
                        await performSilentMiniAppOTAUpdate(
                            appId: targetId,
                            version: upd.version,
                            zipUrl: upd.zipUrl,
                            sha256: upd.sha256
                        )
                    }
                default:
                    break
                }
            }

            // 1. 拉取云端应用列表与布局
            let syncRes = try await accountManager.pullAppsAndLayout()
            let remoteIdSet = Set(syncRes.apps.map(\.id))

            // 2. 增量补传：仅上传本地已有、云端未收录、且不在刚消费删除集合中的用户应用
            let remoteURLSet = Set(syncRes.apps.map { Self.canonicalURLKey($0.entry) })
            let legacyStarterPlaceholders: Set<String> = ["builtin.clouddock.lab", "starter.github", "example.docs", "example.status"]
            let localSnapshotBefore = fetchAllAppsSnapshot()
            let localOnlyApps = localSnapshotBefore.filter { app in
                guard !app.isSystemApp && !app.isBuiltin
                        && !legacyStarterPlaceholders.contains(app.id)
                        && !remotelyDeletedAppIds.contains(app.id) else {
                    return false
                }
                let key = Self.canonicalURLKey(app.entryURL)
                return !remoteIdSet.contains(app.id) && !remoteURLSet.contains(key)
            }

            var uploadedLocalCount = 0
            if !localOnlyApps.isEmpty {
                uploadedLocalCount = (try? await accountManager.uploadDesktopBackup(
                    apps: localOnlyApps,
                    widgets: settings.enabledWidgetKeys,
                    includeLayout: false
                )) ?? 0
            }

            // 3. 合并云端应用到本地（含 v2.1 新字段）
            var added = 0
            var updated = 0
            for dto in syncRes.apps {
                let res = applyRemoteAppDTO(dto)
                if res.added { added += 1 } else if res.updated { updated += 1 }
            }

            // 4. 合并云端桌面顺序
            if let layout = syncRes.layout, settings.cloudLayoutSyncEnabled {
                applyCloudDesktopLayout(layout)
            }
            try? modelContext.save()

            if uploadedLocalCount > 0 {
                pushDesktopLayoutToCloud()
            }

            // 5. 同步自动登录规则、消息、小组件、Userscript、运维动作与剪贴板
            await syncAutoLoginRulesFromCloud()
            await syncMessagesFromCloud(triggerNotification: false)
            await syncWidgetsFromCloud()
            await syncScriptsFromCloud()
            await syncActionsFromCloud()
            await syncClipsFromCloud()

            // 6. 自动更新检测
            if let latest = try? await accountManager.checkLatestRelease(),
               accountManager.isNewerRelease(latest) {
                promptReleaseUpdateIfNeeded(
                    latest,
                    message: latest.changelog?.isEmpty == false ? latest.changelog : "检测到云端发布了新版本已签名安装包"
                )
            }

            let summary: String
            if uploadedLocalCount > 0 {
                summary = "已同步 \(uploadedLocalCount) 个本地应用，新增 \(added) 个"
            } else if added > 0 {
                summary = "已同步：新增 \(added) 个，更新 \(updated) 个"
            } else {
                summary = "已是最新"
            }
            if showFeedbackToast || added > 0 || uploadedLocalCount > 0 { showToast(summary) }
            return summary
        } catch {
            let errMsg = "云端同步失败：\(error.localizedDescription)"
            if showFeedbackToast { showToast(errMsg) }
            return errMsg
        }
    }

    private func syncAutoLoginRulesFromCloud() async {
        guard accountManager.isLoggedIn else { return }
        guard let remoteRules = try? await accountManager.pullAutoLoginRules() else { return }
        let localRules = (try? modelContext.fetch(FetchDescriptor<AutoLoginRule>())) ?? []
        var changed = false

        for dto in remoteRules {
            let canOverwritePassword = (dto.decryptFailed != true) && (dto.password?.isEmpty == false)
            if let existing = localRules.first(where: { $0.id == dto.id || (Self.canonicalURLKey($0.siteURL) == Self.canonicalURLKey(dto.siteURL) && $0.username == dto.username) }) {
                existing.siteName = dto.siteName
                existing.siteURL = dto.siteURL
                existing.username = dto.username
                existing.autoSubmit = dto.autoSubmit
                existing.requireBiometrics = dto.requireBiometrics
                existing.isEnabled = dto.isEnabled
                if let u = dto.userSelector, !u.isEmpty { existing.userSelector = u }
                if let p = dto.passSelector, !p.isEmpty { existing.passSelector = p }
                if let s = dto.submitSelector, !s.isEmpty { existing.submitSelector = s }
                // 严格校验 decryptFailed != true 才覆写 Keychain，防止服务端密钥异常冲掉本地正确密码
                if canOverwritePassword, let pwd = dto.password {
                    AutoLoginCredentialStore.savePassword(pwd, for: existing.keychainAccountKey)
                }
                changed = true
            } else {
                let rule = AutoLoginRule(
                    id: dto.id,
                    siteName: dto.siteName,
                    siteURL: dto.siteURL,
                    username: dto.username,
                    autoSubmit: dto.autoSubmit,
                    requireBiometrics: dto.requireBiometrics,
                    userSelector: dto.userSelector?.isEmpty == false ? dto.userSelector : nil,
                    passSelector: dto.passSelector?.isEmpty == false ? dto.passSelector : nil,
                    submitSelector: dto.submitSelector?.isEmpty == false ? dto.submitSelector : nil,
                    isEnabled: dto.isEnabled
                )
                modelContext.insert(rule)
                if canOverwritePassword, let pwd = dto.password {
                    AutoLoginCredentialStore.savePassword(pwd, for: rule.keychainAccountKey)
                }
                changed = true
            }
        }
        if changed {
            try? modelContext.save()
            bindAutoLoginRulesProvider()
        }
    }

    private func syncMessagesFromCloud(triggerNotification: Bool) async {
        guard accountManager.isLoggedIn else { return }
        guard let list = try? await accountManager.pullMessages() else { return }
        var newUnread = 0
        for dto in list {
            let inserted = upsertMessageDTO(dto)
            if inserted && !dto.isRead { newUnread += 1 }
        }
        try? modelContext.save()
        if triggerNotification && newUnread > 0, let first = list.first {
            LocalNotificationService.shared.presentNotification(
                title: first.title,
                subtitle: first.group,
                body: first.body,
                jumpUrl: first.jumpUrl ?? "",
                group: first.group,
                level: first.level
            )
        }
    }

    private func syncWidgetsFromCloud() async {
        guard accountManager.isLoggedIn else { return }
        guard let remoteWidgets = try? await accountManager.pullWidgets() else { return }
        for dto in remoteWidgets {
            upsertWidgetDTO(dto)
        }
        try? modelContext.save()
    }

    private func syncScriptsFromCloud() async {
        guard accountManager.isLoggedIn else { return }
        guard let remoteScripts = try? await accountManager.pullScripts() else { return }
        for dto in remoteScripts {
            upsertScriptDTO(dto)
        }
        try? modelContext.save()
        bindUserScriptsProvider()
    }

    private func syncActionsFromCloud() async {
        guard accountManager.isLoggedIn else { return }
        guard let remoteActions = try? await accountManager.pullActions() else { return }
        let locals = (try? modelContext.fetch(FetchDescriptor<CloudWebhookAction>())) ?? []
        for dto in remoteActions {
            if let existing = locals.first(where: { $0.id == dto.id }) {
                existing.name = dto.name
                existing.subtitle = dto.subtitle ?? ""
                if let icon = dto.icon, !icon.isEmpty { existing.iconSymbol = icon }
                if let hex = dto.accentHex, !hex.isEmpty { existing.accentHex = hex }
                existing.method = dto.method.uppercased()
                existing.url = dto.url
                existing.bodyTemplate = dto.bodyTemplate ?? ""
                existing.requireConfirm = dto.requireConfirm ?? true
                if let order = dto.sortOrder { existing.sortOrder = order }
                existing.updatedAt = parseISO8601(dto.updatedAt) ?? Date()
            } else {
                let item = CloudWebhookAction(
                    id: dto.id,
                    name: dto.name,
                    subtitle: dto.subtitle ?? "",
                    iconSymbol: dto.icon?.isEmpty == false ? dto.icon! : "bolt.circle.fill",
                    accentHex: dto.accentHex?.isEmpty == false ? dto.accentHex! : "#0284C7",
                    url: dto.url,
                    method: dto.method,
                    bodyTemplate: dto.bodyTemplate ?? "",
                    requireConfirm: dto.requireConfirm ?? true,
                    sortOrder: dto.sortOrder ?? 50,
                    updatedAt: parseISO8601(dto.updatedAt) ?? Date()
                )
                modelContext.insert(item)
            }
        }
        try? modelContext.save()
    }

    private func syncClipsFromCloud() async {
        guard accountManager.isLoggedIn else { return }
        guard let remoteClips = try? await accountManager.pullClips() else { return }
        for dto in remoteClips {
            upsertClipDTO(dto)
        }
        try? modelContext.save()
    }

    // MARK: - DTO -> SwiftData Upsert / Delete 辅助

    @discardableResult
    private func upsertMessageDTO(_ dto: CloudServerMessageDTO) -> Bool {
        let rid = dto.id
        let descriptor = FetchDescriptor<CloudMessage>(predicate: #Predicate { $0.remoteId == rid })
        if let existing = try? modelContext.fetch(descriptor).first {
            existing.isRead = dto.isRead
            if let actsJSON = dto.actionsJSONString {
                existing.actionsJSON = actsJSON
            }
            return false
        }
        let msg = CloudMessage(
            id: "remote.\(dto.id)",
            remoteId: dto.id,
            title: dto.title,
            body: dto.body,
            group: dto.group,
            level: dto.level,
            jumpUrl: dto.jumpUrl ?? "",
            iconUrl: dto.iconUrl ?? "",
            isRead: dto.isRead,
            actionsJSON: dto.actionsJSONString,
            createdAt: parseISO8601(dto.createdAt) ?? Date()
        )
        modelContext.insert(msg)
        return true
    }

    private func upsertWidgetDTO(_ dto: CloudServerWidgetDTO) {
        let wid = dto.id
        let descriptor = FetchDescriptor<CloudWidget>(predicate: #Predicate { $0.id == wid })
        let template = WidgetTemplate(rawValue: dto.template) ?? .metric
        let size = dto.size.flatMap(WidgetSize.init(rawValue:)) ?? .medium
        let updated = parseISO8601(dto.updatedAt) ?? Date()

        if let existing = try? modelContext.fetch(descriptor).first {
            existing.title = dto.title
            existing.subtitle = dto.subtitle ?? ""
            existing.template = template
            existing.size = size
            existing.payloadJSON = dto.payloadJSON
            if let hex = dto.accentHex, !hex.isEmpty { existing.accentHex = hex }
            if let order = dto.sortOrder { existing.sortOrder = order }
            if let enabled = dto.isEnabled { existing.isVisible = enabled }
            if let appId = dto.appId, !appId.isEmpty { existing.sourceAppId = appId }
            existing.updatedAt = updated
        } else {
            let created = CloudWidget(
                id: dto.id,
                title: dto.title,
                subtitle: dto.subtitle ?? "",
                template: template,
                size: size,
                payloadJSON: dto.payloadJSON,
                accentHex: dto.accentHex?.isEmpty == false ? dto.accentHex! : "#0284C7",
                iconSymbol: template.iconName,
                sortOrder: dto.sortOrder ?? widgets.count * 10,
                isVisible: dto.isEnabled ?? true,
                sourceAppId: dto.appId?.isEmpty == false ? dto.appId : nil,
                updatedAt: updated
            )
            modelContext.insert(created)
        }

        if let dataUrl = dto.dataUrl, !dataUrl.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            WidgetPullConfigStore.save(
                WidgetPullConfig(
                    sourceMode: dto.sourceMode ?? "pull",
                    dataURL: dataUrl,
                    refreshSeconds: dto.refreshSeconds ?? 300
                ),
                for: dto.id
            )
        }
    }

    private func upsertWidgetFromBridge(id: String, title: String, templateRaw: String, payloadJSON: String, sourceAppId: String) {
        let descriptor = FetchDescriptor<CloudWidget>(predicate: #Predicate { $0.id == id })
        let template = WidgetTemplate(rawValue: templateRaw) ?? .metric
        let target: CloudWidget
        if let existing = try? modelContext.fetch(descriptor).first {
            existing.title = title
            existing.template = template
            existing.payloadJSON = payloadJSON
            existing.sourceAppId = sourceAppId
            existing.updatedAt = Date()
            target = existing
        } else {
            let linkedApp = fetchApp(byId: sourceAppId)
            let created = CloudWidget(
                id: id,
                title: title,
                subtitle: linkedApp?.name ?? "",
                template: template,
                size: .medium,
                payloadJSON: payloadJSON,
                accentHex: linkedApp?.accentHex ?? "#0284C7",
                iconSymbol: linkedApp?.symbolName.hasPrefix("text:") == false ? (linkedApp?.symbolName ?? template.iconName) : template.iconName,
                jumpURL: linkedApp?.entryURL ?? "",
                sortOrder: widgets.count * 10,
                isVisible: true,
                sourceAppId: sourceAppId,
                updatedAt: Date()
            )
            modelContext.insert(created)
            target = created
        }
        try? modelContext.save()
        syncWidgetToCloud(target)
    }

    private func handleWidgetSaved(_ widget: CloudWidget) {
        try? modelContext.save()
        syncWidgetToCloud(widget)
    }

    private func syncWidgetToCloud(_ widget: CloudWidget) {
        guard accountManager.isLoggedIn else { return }
        let pullCfg = WidgetPullConfigStore.config(for: widget.id)
        let req = CloudWidgetUpsertRequest(
            id: widget.id,
            title: widget.title,
            subtitle: widget.subtitle,
            template: widget.template.rawValue,
            size: widget.size.rawValue,
            accentHex: widget.accentHex,
            appId: widget.sourceAppId,
            sourceMode: pullCfg?.sourceMode ?? "push",
            dataUrl: pullCfg?.dataURL ?? "",
            refreshSeconds: pullCfg?.refreshSeconds ?? 300,
            payloadJSON: widget.payloadJSON,
            sortOrder: widget.sortOrder,
            isEnabled: widget.isVisible
        )
        Task {
            _ = try? await accountManager.upsertWidget(req)
        }
    }

    private func deleteWidgetById(_ widgetId: String) {
        let descriptor = FetchDescriptor<CloudWidget>(predicate: #Predicate { $0.id == widgetId })
        guard let target = try? modelContext.fetch(descriptor).first else { return }
        let wid = target.id
        let title = target.title
        if case .widgetEditor(let editing) = activeSheet, editing?.id == wid {
            activeSheet = nil
        }
        WidgetPullConfigStore.remove(for: wid)
        modelContext.delete(target)
        try? modelContext.save()
        if accountManager.isLoggedIn {
            Task { try? await accountManager.deleteWidget(id: wid) }
        }
        showToast("已删除小组件「\(title)」")
    }

    private func deleteLocalWidget(id: String) {
        let descriptor = FetchDescriptor<CloudWidget>(predicate: #Predicate { $0.id == id })
        if let existing = try? modelContext.fetch(descriptor).first {
            if case .widgetEditor(let editing) = activeSheet, editing?.id == id {
                activeSheet = nil
            }
            WidgetPullConfigStore.remove(for: id)
            modelContext.delete(existing)
            try? modelContext.save()
        }
    }

    private func upsertScriptDTO(_ dto: CloudServerScriptDTO) {
        let sid = dto.id
        let descriptor = FetchDescriptor<CloudUserScript>(predicate: #Predicate { $0.id == sid })
        let timing: ScriptInjectionTiming = dto.runAt?.lowercased() == "start" ? .documentStart : .documentEnd
        let updated = parseISO8601(dto.updatedAt) ?? Date()

        if let existing = try? modelContext.fetch(descriptor).first {
            existing.name = dto.name
            existing.matchPattern = dto.matchPattern
            existing.jsCode = dto.jsCode ?? ""
            existing.cssCode = dto.cssCode ?? ""
            existing.injectionTime = timing
            if let enabled = dto.isEnabled { existing.isEnabled = enabled }
            existing.updatedAt = updated
        } else {
            let created = CloudUserScript(
                id: dto.id,
                name: dto.name,
                matchPattern: dto.matchPattern,
                jsCode: dto.jsCode ?? "",
                cssCode: dto.cssCode ?? "",
                injectionTime: timing,
                isEnabled: dto.isEnabled ?? true,
                updatedAt: updated
            )
            modelContext.insert(created)
        }
    }

    private func deleteLocalScript(id: String) {
        let descriptor = FetchDescriptor<CloudUserScript>(predicate: #Predicate { $0.id == id })
        if let existing = try? modelContext.fetch(descriptor).first {
            modelContext.delete(existing)
            try? modelContext.save()
        }
    }

    private func upsertClipDTO(_ dto: CloudServerClipDTO) {
        let cid = dto.id
        let descriptor = FetchDescriptor<CloudClipItem>(predicate: #Predicate { $0.id == cid })
        let kind = dto.kind.flatMap(CloudClipKind.init(rawValue:)) ?? .text
        let createdDate = parseISO8601(dto.createdAt) ?? Date()
        let updatedDate = parseISO8601(dto.updatedAt) ?? createdDate

        if let existing = try? modelContext.fetch(descriptor).first {
            existing.title = dto.title ?? ""
            existing.content = dto.content
            existing.kind = kind
            existing.sourceApp = dto.sourceApp ?? ""
            if let pinned = dto.isPinned { existing.isPinned = pinned }
            existing.updatedAt = updatedDate
        } else {
            let item = CloudClipItem(
                id: dto.id,
                title: dto.title ?? "",
                content: dto.content,
                kind: kind,
                sourceApp: dto.sourceApp ?? "",
                isPinned: dto.isPinned ?? false,
                createdAt: createdDate,
                updatedAt: updatedDate
            )
            modelContext.insert(item)
        }
    }

    private func deleteLocalClip(id: String) {
        let descriptor = FetchDescriptor<CloudClipItem>(predicate: #Predicate { $0.id == id })
        if let existing = try? modelContext.fetch(descriptor).first {
            modelContext.delete(existing)
            try? modelContext.save()
        }
    }

    private func saveClipItem(title: String, content: String, sourceApp: String) {
        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let kind: CloudClipKind = (URL(string: trimmed)?.scheme?.lowercased().hasPrefix("http") == true) ? .link : .note
        let clip = CloudClipItem(
            title: title.isEmpty ? String(trimmed.prefix(40)) : title,
            content: trimmed,
            kind: kind,
            sourceApp: sourceApp
        )
        modelContext.insert(clip)
        try? modelContext.save()
        showToast("已保存到剪贴板")

        if accountManager.isLoggedIn {
            let req = CloudClipUpsertRequest(
                id: clip.id,
                title: clip.title,
                content: clip.content,
                kind: clip.kind.rawValue,
                sourceApp: clip.sourceApp,
                isPinned: clip.isPinned
            )
            Task { _ = try? await accountManager.upsertClip(req) }
        }
    }

    // MARK: - 小组件快捷按钮执行

    private func handleWidgetAction(_ action: WidgetActionsPayload.ActionItem, widget: CloudWidget) {
        if action.confirm == true {
            pendingWidgetAction = PendingWidgetActionConfirm(action: action, widgetTitle: widget.title)
        } else {
            executeWidgetAction(action)
        }
    }

    private func executeWidgetAction(_ action: WidgetActionsPayload.ActionItem) {
        if let actionId = action.actionId, !actionId.isEmpty {
            guard accountManager.isLoggedIn else {
                showToast("请先登录账号")
                return
            }
            Task {
                do {
                    let res = try await accountManager.runAction(id: actionId)
                    showToast(res.summary?.isEmpty == false ? res.summary! : (res.ok ? "「\(action.label)」执行成功" : (res.error ?? "执行失败")))
                } catch {
                    showToast("执行失败：\(error.localizedDescription)")
                }
            }
            return
        }

        guard let rawURL = action.url?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawURL.isEmpty,
              let url = URL(string: rawURL),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            showToast("该按钮未配置有效动作或链接")
            return
        }

        let method = (action.method ?? "GET").uppercased()
        if method == "GET" {
            openMessageJumpURL(rawURL)
            return
        }

        Task {
            var req = URLRequest(url: url)
            req.httpMethod = method
            req.timeoutInterval = 15
            do {
                let (_, response) = try await URLSession.shared.data(for: req)
                let code = (response as? HTTPURLResponse)?.statusCode ?? 200
                if (200...299).contains(code) {
                    showToast("「\(action.label)」已触发 (HTTP \(code))")
                } else {
                    showToast("「\(action.label)」返回 HTTP \(code)")
                }
            } catch {
                showToast("触发失败：\(error.localizedDescription)")
            }
        }
    }

    // MARK: - AppIntents / Siri / 快捷指令消费桥

    private func consumePendingIntents() {
        if CloudDockIntentBridge.consumePendingCleanMemory() {
            cleanAllRunningApps()
        }

        let pendingClips = CloudDockIntentBridge.consumePendingClips()
        if !pendingClips.isEmpty {
            for payload in pendingClips {
                let cid = payload.id
                let descriptor = FetchDescriptor<CloudClipItem>(predicate: #Predicate { $0.id == cid })
                if (try? modelContext.fetch(descriptor).first) == nil {
                    let clip = CloudClipItem(
                        id: payload.id,
                        title: payload.title,
                        content: payload.content,
                        kind: CloudClipKind(rawValue: payload.kind) ?? .text,
                        sourceApp: payload.sourceApp,
                        createdAt: payload.createdAt,
                        updatedAt: payload.createdAt
                    )
                    modelContext.insert(clip)
                    if accountManager.isLoggedIn {
                        let req = CloudClipUpsertRequest(
                            id: clip.id,
                            title: clip.title,
                            content: clip.content,
                            kind: clip.kind.rawValue,
                            sourceApp: clip.sourceApp,
                            isPinned: false
                        )
                        Task { _ = try? await accountManager.upsertClip(req) }
                    }
                }
            }
            try? modelContext.save()
            showToast("已从快捷指令存入 \(pendingClips.count) 条剪贴板内容")
        }

        if let query = CloudDockIntentBridge.consumePendingOpenAppQuery() {
            let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let all = fetchAllAppsSnapshot()
            let matched = all.first(where: { $0.id.lowercased() == trimmed })
                ?? all.first(where: { $0.name.lowercased() == trimmed })
                ?? all.first(where: { $0.name.lowercased().contains(trimmed) })
            if let matched {
                openApp(matched)
            } else {
                showToast("未找到「\(query)」")
            }
        }
    }

    // MARK: - 离线文件查看器辅助

    private func openLocalFileInOfflineViewer(_ fileURL: URL) {
        guard let data = try? Data(contentsOf: fileURL) else {
            showToast("无法读取本地文件")
            return
        }
        let maxBytes = 2 * 1024 * 1024
        let slice = data.count > maxBytes ? data.prefix(maxBytes) : data
        if let text = String(data: slice, encoding: .utf8) ?? String(data: slice, encoding: .utf16) {
            let content = data.count > maxBytes ? (text + "\n\n[文件内容超过 2MB，已截断显示]") : text
            switchSheet(to: .offlineViewer(OfflineFilePayload(filename: fileURL.lastPathComponent, content: content)))
        } else {
            switchSheet(to: .quickLook(QuickLookItemPayload(url: fileURL)))
        }
    }

    // MARK: - 桌面布局 & 应用读写

    private func applyCloudDesktopLayout(_ layout: CloudDesktopLayoutDTO) {
        let snapshot = fetchAllAppsSnapshot()
        if let orderedIds = layout.orderedIds, !orderedIds.isEmpty {
            let rankMap = Dictionary(uniqueKeysWithValues: orderedIds.enumerated().map { ($1, $0) })
            for item in snapshot {
                if let r = rankMap[item.id] {
                    item.sortOrder = r
                }
            }
        }
        if let pinnedIds = layout.pinnedIds {
            let pinSet = Set(pinnedIds)
            for item in snapshot where !item.isSystemApp {
                item.isPinned = pinSet.contains(item.id)
            }
        }
        if let widgets = layout.widgets, !widgets.isEmpty {
            settings.applyEnabledWidgetKeys(widgets)
        }
    }

    private func pushDesktopLayoutToCloud() {
        guard accountManager.isLoggedIn, settings.cloudLayoutSyncEnabled else { return }
        let ordered = fetchAllAppsSnapshot().sorted { lhs, rhs in
            if lhs.sortOrder != rhs.sortOrder { return lhs.sortOrder < rhs.sortOrder }
            return lhs.createdAt < rhs.createdAt
        }
        let orderedIds = ordered.map(\.id)
        let pinnedIds = ordered.filter { $0.isPinned && !$0.isSystemApp }.map(\.id)
        let widgets = settings.enabledWidgetKeys
        Task {
            await accountManager.syncDesktopLayout(orderedIds: orderedIds, pinnedIds: pinnedIds, widgets: widgets)
        }
    }

    private func syncLocalAppsToCloud() {
        guard accountManager.isLoggedIn else { return }
        let snapshot = fetchAllAppsSnapshot().filter { !$0.isSystemApp }
        let widgets = settings.enabledWidgetKeys
        let includeLayout = settings.cloudLayoutSyncEnabled
        Task {
            _ = try? await accountManager.uploadDesktopBackup(
                apps: snapshot,
                widgets: widgets,
                includeLayout: includeLayout
            )
        }
    }

    private func applyRemoteAppDTO(_ dto: CloudServerAppDTO) -> (added: Bool, updated: Bool) {
        let snapshot = fetchAllAppsSnapshot()
        let normalizedURL = Self.canonicalURLKey(dto.entry)
        let existing = snapshot.first(where: { $0.id == dto.id })
            ?? snapshot.first(where: { Self.canonicalURLKey($0.entryURL) == normalizedURL })

        if let existing {
            existing.name = dto.name
            if let sub = dto.subtitle { existing.subtitle = sub }
            existing.entryURL = dto.entry
            if let lan = dto.lanEntry, !lan.isEmpty { existing.lanURL = lan }
            if let icon = dto.icon, !icon.isEmpty { existing.iconURL = icon }
            if let sym = dto.symbol, !sym.isEmpty { existing.symbolName = sym }
            if let hex = dto.themeColor, !hex.isEmpty { existing.accentHex = hex }
            if let cat = dto.category, !cat.isEmpty { existing.category = cat }
            if let sso = dto.ssoGroup, !sso.isEmpty { existing.ssoGroup = sso }
            if let bridge = dto.enableBridge { existing.enableBridge = bridge }
            if let tls = dto.allowInsecureTLS { existing.allowInsecureTLS = tls }
            if let lock = dto.requireLock { existing.requireLock = lock }
            if let hidden = dto.isHidden { existing.isHidden = hidden }
            if let ua = dto.userAgent { existing.userAgent = ua.isEmpty ? nil : ua }
            if let swipe = dto.edgeSwipeBack { existing.edgeSwipeBack = swipe }
            if let kindRaw = dto.appKind, !kindRaw.isEmpty, let kind = CloudAppKind(rawValue: kindRaw) {
                existing.appKind = kind
            }
            if let schemaJSON = dto.sduiSchemaJSON, !schemaJSON.isEmpty {
                existing.sduiSchemaJSON = schemaJSON
            }
            if let perms = dto.permissions {
                existing.declaredPermissions = perms
            }
            if let sha = dto.offlineSha256, !sha.isEmpty {
                existing.offlineSha256 = sha
            }
            if let ver = dto.offlineVersion, !ver.isEmpty {
                existing.offlineVersion = ver
            }
            if let zipUrl = dto.offlineZipUrl, !zipUrl.isEmpty {
                existing.offlineZipURL = zipUrl
            }
            return (false, true)
        }

        let maxOrder = (snapshot.map(\.sortOrder).max() ?? 0) + 1
        let style = dto.bottomBarMode.flatMap(BottomBarStyle.init(rawValue:)) ?? settings.defaultBottomBarStyle
        let newApp = CloudApp(
            id: dto.id,
            name: dto.name,
            subtitle: dto.subtitle ?? "",
            entryURL: dto.entry,
            lanURL: (dto.lanEntry?.isEmpty == false) ? dto.lanEntry : nil,
            iconURL: (dto.icon?.isEmpty == false) ? dto.icon : nil,
            symbolName: (dto.symbol?.isEmpty == false) ? dto.symbol! : "cloud.fill",
            accentHex: (dto.themeColor?.isEmpty == false) ? dto.themeColor! : "#0284C7",
            category: (dto.category?.isEmpty == false) ? dto.category! : "自有平台",
            sortOrder: dto.sortOrder ?? maxOrder,
            isPinned: dto.pinned ?? false,
            ssoGroup: (dto.ssoGroup?.isEmpty == false) ? dto.ssoGroup : nil,
            bottomBarStyle: style,
            enableBridge: dto.enableBridge ?? true,
            allowInsecureTLS: dto.allowInsecureTLS ?? false,
            keepAlive: dto.keepAlive ?? true,
            offlineZipURL: (dto.offlineZipUrl?.isEmpty == false) ? dto.offlineZipUrl : nil,
            offlineVersion: (dto.offlineVersion?.isEmpty == false) ? dto.offlineVersion : nil,
            requireLock: dto.requireLock ?? false,
            isHidden: dto.isHidden ?? false,
            userAgent: (dto.userAgent?.isEmpty == false) ? dto.userAgent : nil,
            edgeSwipeBack: dto.edgeSwipeBack ?? true,
            darkFilterMode: settings.defaultDarkFilterMode,
            adBlockEnabled: settings.defaultAdBlockEnabled,
            appKind: dto.appKind.flatMap(CloudAppKind.init(rawValue:)) ?? .web,
            sduiSchemaJSON: (dto.sduiSchemaJSON?.isEmpty == false) ? dto.sduiSchemaJSON : nil,
            declaredPermissions: dto.permissions ?? [],
            offlineSha256: (dto.offlineSha256?.isEmpty == false) ? dto.offlineSha256 : nil
        )
        modelContext.insert(newApp)
        return (true, false)
    }

    // MARK: - 应用打开（含单应用 FaceID 隐私锁校验）、清理与删除

    private func openApp(_ app: CloudApp) {
        if settings.enableHaptics {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
        }
        switch app.id {
        case CloudApp.systemSettingsId:
            activeAppId = nil
            activeSystemApp = .settings
            return
        case CloudApp.systemMessagesId:
            activeAppId = nil
            activeSystemApp = .messages
            return
        case CloudApp.systemCleanerId:
            cleanAllRunningApps()
            return
        default:
            break
        }

        if privacyLock.requiresUnlock(for: app) {
            Task {
                let unlocked = await privacyLock.unlockApp(app)
                if unlocked {
                    activateWebApp(app)
                } else {
                    showToast("身份验证未通过，无法打开「\(app.name)」")
                }
            }
            return
        }

        activateWebApp(app)
    }

    private func activateWebApp(_ app: CloudApp) {
        if app.appKind != .sdui {
            _ = pool.webView(for: app)
        }
        app.lastOpenedAt = Date()
        try? modelContext.save()
        activeSystemApp = nil
        activeAppId = app.id
    }

    private func closeRunningApp(_ app: CloudApp) {
        if activeAppId == app.id {
            activeAppId = nil
        }
        pool.closeInstance(app.id)
        if settings.enableHaptics {
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        }
        showToast("已关闭「\(app.name)」")
    }

    private func cleanAllRunningApps() {
        let count = pool.aliveAppIds.count
        activeAppId = nil
        pool.closeAllInstances()
        if settings.enableHaptics {
            UINotificationFeedbackGenerator().notificationOccurred(.success)
        }
        if count > 0 {
            showToast("已释放 \(count) 个后台应用")
        } else {
            showToast("后台已清空")
        }
    }

    private func openMessageJumpURL(_ rawURL: String) {
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased() else { return }

        if scheme == "clouddock" {
            handleIncomingURL(url)
            return
        }
        guard (scheme == "http" || scheme == "https"), let host = url.host?.lowercased() else { return }

        if let matched = apps.first(where: { !$0.isSystemApp && (URL(string: $0.entryURL)?.host?.lowercased() == host) }) {
            let launch: () -> Void = {
                let wv = pool.webView(for: matched)
                wv.load(URLRequest(url: url))
                matched.lastOpenedAt = Date()
                activeSystemApp = nil
                activeAppId = matched.id
            }
            if privacyLock.requiresUnlock(for: matched) {
                Task {
                    if await privacyLock.unlockApp(matched) {
                        launch()
                    }
                }
            } else {
                launch()
            }
            return
        }
        UIApplication.shared.open(url)
    }

    private func reorderApps(_ source: CloudApp, to target: CloudApp) {
        var ordered = apps.sorted { lhs, rhs in
            if lhs.sortOrder != rhs.sortOrder { return lhs.sortOrder < rhs.sortOrder }
            return lhs.createdAt < rhs.createdAt
        }
        guard let fromIdx = ordered.firstIndex(where: { $0.id == source.id }),
              let toIdx = ordered.firstIndex(where: { $0.id == target.id }),
              fromIdx != toIdx else { return }
        withAnimation(.spring(response: 0.28, dampingFraction: 0.84)) {
            let moved = ordered.remove(at: fromIdx)
            ordered.insert(moved, at: toIdx)
            for (idx, item) in ordered.enumerated() {
                item.sortOrder = idx
            }
            try? modelContext.save()
        }
        pushDesktopLayoutToCloud()
        if settings.enableHaptics {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
        }
    }

    private func goHome() {
        if settings.enableHaptics {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
        }
        activeAppId = nil
        activeSystemApp = nil
    }

    private func deleteAppById(_ appId: String, syncRemote: Bool = true) {
        guard let target = fetchApp(byId: appId), !target.isSystemApp else { return }
        let removedId = target.id
        let removedName = target.name
        let offlineKey = target.offlineBundleKey
        let sandboxUUIDs = WebViewPoolManager.sandboxUUIDsToRemove(for: target) // 删除前同步提取纯值 [UUID]
        if activeAppId == removedId { activeAppId = nil }
        if case .editApp(let editing) = activeSheet, editing.id == removedId {
            activeSheet = nil
        } else if case .cloudWing(let wingApp) = activeSheet, wingApp.id == removedId {
            activeSheet = nil
        }
        pool.closeInstance(removedId)
        #if DEBUG
        if !isUITestOfflineMode {
            AutoLoginCredentialStore.deletePassword(for: removedId)
        }
        #else
        AutoLoginCredentialStore.deletePassword(for: removedId)
        #endif
        if let offlineKey {
            OfflineBundleManager.removeBundle(bundleKey: offlineKey)
        }
        modelContext.delete(target)
        try? modelContext.save()
        AppPermissionManager.shared.revokeAllGrants(forAppId: removedId, in: modelContext)
        if !sandboxUUIDs.isEmpty {
            Task { await pool.removeSandboxData(identifiers: sandboxUUIDs) } // 只传纯值 [UUID]，绝不传 @Model
        }
        if syncRemote {
            pushDesktopLayoutToCloud()
            Task { await accountManager.deleteRemoteApp(id: removedId) }
        }
        showToast("已移除「\(removedName)」")
    }

    // MARK: - v3.0 Wi-Fi Drop 热重载、CloudFlow 端侧动作与静默 OTA 更新

    private func handleWiFiDropMiniAppHotReload(zipURL: URL, name: String) async -> String {
        let bundleKey = OfflineBundleManager.sanitizeKey(name)
        let fmt = DateFormatter()
        fmt.dateFormat = "HHmmss"
        let versionTag = "dev-\(fmt.string(from: Date()))"

        do {
            let result = try OfflineBundleManager.installFromLocalZip(
                at: zipURL,
                bundleKey: bundleKey,
                keepPreviousSlot: true
            )

            let snapshot = fetchAllAppsSnapshot()
            let stableId = "local.miniapp.\(result.bundleKey)"
            let targetApp: CloudApp

            if let existing = snapshot.first(where: {
                $0.id == stableId || $0.offlineBundleKey == result.bundleKey || $0.entryURL == result.entryURL
            }) {
                existing.previousOfflineBundleKey = existing.offlineBundleKey
                existing.previousOfflineVersion = existing.offlineVersion
                existing.name = name
                existing.entryURL = result.entryURL
                existing.appKind = .miniapp
                existing.offlineBundleKey = result.bundleKey
                existing.offlineVersion = versionTag
                existing.offlineSha256 = result.sha256
                targetApp = existing
            } else {
                let maxOrder = (snapshot.map(\.sortOrder).max() ?? 0) + 1
                let created = CloudApp(
                    id: stableId,
                    name: name,
                    subtitle: "本地小程序",
                    entryURL: result.entryURL,
                    symbolName: "shippingbox.fill",
                    accentHex: "#0284C7",
                    category: "小程序",
                    sortOrder: maxOrder,
                    isPinned: false,
                    bottomBarStyle: settings.defaultBottomBarStyle,
                    enableBridge: true,
                    keepAlive: true,
                    offlineBundleKey: result.bundleKey,
                    offlineVersion: versionTag,
                    appKind: .miniapp,
                    offlineSha256: result.sha256
                )
                modelContext.insert(created)
                targetApp = created
            }

            let release = OfflineReleaseRecord(
                appId: targetApp.id,
                bundleKey: result.bundleKey,
                version: versionTag,
                sha256: result.sha256,
                fileCount: result.fileCount,
                totalBytes: result.totalBytes,
                sourceURL: "wifidrop://\(name).zip"
            )
            modelContext.insert(release)
            try? modelContext.save()

            // 重建 WebView 以确保加载最新本地静态资源并立即打开预览
            pool.closeInstance(targetApp.id)
            openApp(targetApp)
            showToast("「\(name)」已更新并打开预览")
            return "已安装并打开「\(name)」（\(result.fileCount) 个文件，\(OfflineBundleManager.formattedSize(bytes: result.totalBytes))）"
        } catch {
            showToast("热重载失败：\(error.localizedDescription)")
            return "热重载失败：\(error.localizedDescription)"
        }
    }

    private func handleFlowClientAction(_ action: CloudFlowClientActionDTO) {
        let kind = action.actionType.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let payloadDict: [String: Any] = {
            guard let raw = action.payloadJSON,
                  let data = raw.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return [:]
            }
            return obj
        }()

        switch kind {
        case "tts_speak", "speak":
            let text = [action.text, payloadDict["text"] as? String, action.title]
                .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .first(where: { !$0.isEmpty }) ?? ""
            guard !text.isEmpty else { return }
            let rate = (payloadDict["rate"] as? Double).map(Float.init) ?? 0.5
            let language = (payloadDict["language"] as? String) ?? "zh-CN"
            NativeHardwareBridge.shared.speak(text: text, rate: rate, language: language)
            showToast("语音播报：\(String(text.prefix(28)))")

        case "add_calendar", "calendar", "add_reminder", "reminder":
            let title = [action.title, payloadDict["title"] as? String, action.flowName]
                .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .first(where: { !$0.isEmpty }) ?? "日程提醒"
            let notes = action.text ?? (payloadDict["notes"] as? String)
            let isReminder = kind == "add_reminder" || kind == "reminder"
                || (payloadDict["mode"] as? String)?.lowercased() == "reminder"

            if isReminder {
                let dueDate = parseFlexibleDate(payloadDict["dueDate"] ?? payloadDict["startDate"])
                Task {
                    do {
                        _ = try await NativeHardwareBridge.shared.addReminder(
                            title: title,
                            notes: notes,
                            dueDate: dueDate
                        )
                        showToast("已添加到提醒：\(title)")
                    } catch {
                        showToast("添加提醒失败：\(error.localizedDescription)")
                    }
                }
            } else {
                let startDate = parseFlexibleDate(payloadDict["startDate"]) ?? Date().addingTimeInterval(600)
                let endDate = parseFlexibleDate(payloadDict["endDate"]) ?? startDate.addingTimeInterval(1800)
                let alarm = payloadDict["alarmMinutesBefore"] as? Int ?? 15
                Task {
                    do {
                        _ = try await NativeHardwareBridge.shared.addCalendarEvent(
                            title: title,
                            notes: notes,
                            startDate: startDate,
                            endDate: endDate,
                            alarmMinutesBefore: alarm
                        )
                        showToast("已写入日历：\(title)")
                    } catch {
                        showToast("写入日历失败：\(error.localizedDescription)")
                    }
                }
            }

        case "open_app", "openapp":
            let targetId = action.appId ?? (payloadDict["appId"] as? String)
            if let targetId, !targetId.isEmpty, let target = fetchApp(byId: targetId) {
                openApp(target)
            } else if let rawURL = action.url ?? (payloadDict["url"] as? String), !rawURL.isEmpty {
                openMessageJumpURL(rawURL)
            }

        case "open_url", "openurl":
            if let rawURL = action.url ?? (payloadDict["url"] as? String), !rawURL.isEmpty {
                openMessageJumpURL(rawURL)
            }

        case "bus_emit", "busemit":
            let evName = action.event ?? (payloadDict["event"] as? String) ?? ""
            if !evName.isEmpty {
                CloudBus.emit(event: evName, payload: action.payloadJSON, fromAppId: action.appId ?? "cloudflow")
            }

        case "haptic":
            if settings.enableHaptics {
                UINotificationFeedbackGenerator().notificationOccurred(.warning)
            }

        case "notify":
            let title = action.title ?? action.flowName ?? "自动化提醒"
            let body = action.text ?? ""
            LocalNotificationService.shared.presentNotification(
                title: title,
                body: body,
                jumpUrl: action.url ?? ""
            )
            showToast(body.isEmpty ? title : "\(title)：\(body)")

        default:
            if let text = action.text ?? action.title, !text.isEmpty {
                showToast(text)
            }
        }
    }

    private func performSilentMiniAppOTAUpdate(
        appId: String,
        version: String,
        zipUrl: String,
        sha256: String?
    ) async {
        guard let target = fetchApp(byId: appId), !target.isSystemApp else { return }
        let targetId = target.id
        let targetName = target.name
        let bundleKey = (target.offlineBundleKey?.isEmpty == false) ? target.offlineBundleKey! : target.id
        let prevKey = target.offlineBundleKey
        let prevVersion = target.offlineVersion
        let allowInsecure = target.allowInsecureTLS

        if !version.isEmpty && target.offlineVersion == version,
           let expected = sha256, !expected.isEmpty,
           target.offlineSha256?.lowercased() == expected.lowercased(),
           OfflineBundleManager.isInstalled(bundleKey: bundleKey) {
            return
        }

        let trimmedZip = zipUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedZip.isEmpty else { return }
        let resolvedURL: String
        if trimmedZip.hasPrefix("/") && !accountManager.normalizedBaseURL.isEmpty {
            resolvedURL = accountManager.normalizedBaseURL + trimmedZip
        } else {
            resolvedURL = trimmedZip
        }

        var authHeader: String? = nil
        let token = CloudAccountTokenStore.readToken()
        if !token.isEmpty,
           !accountManager.normalizedBaseURL.isEmpty,
           resolvedURL.hasPrefix(accountManager.normalizedBaseURL) {
            authHeader = "Bearer \(token)"
        }

        do {
            let result = try await OfflineBundleManager.downloadAndInstall(
                from: resolvedURL,
                bundleKey: bundleKey,
                authHeader: authHeader,
                allowInsecureTLS: allowInsecure,
                expectedSha256: sha256,
                keepPreviousSlot: true
            )

            // 跨 await 重新拉取模型，防下载期间应用已被移除导致 Detached Fault
            guard let currentTarget = fetchApp(byId: targetId) else { return }
            currentTarget.previousOfflineBundleKey = prevKey
            currentTarget.previousOfflineVersion = prevVersion
            currentTarget.offlineBundleKey = result.bundleKey
            currentTarget.offlineVersion = version.isEmpty ? currentTarget.offlineVersion : version
            currentTarget.offlineSha256 = result.sha256
            currentTarget.offlineZipURL = resolvedURL
            currentTarget.entryURL = result.entryURL
            currentTarget.appKind = .miniapp

            let record = OfflineReleaseRecord(
                appId: targetId,
                bundleKey: result.bundleKey,
                version: version.isEmpty ? "latest" : version,
                sha256: result.sha256,
                fileCount: result.fileCount,
                totalBytes: result.totalBytes,
                sourceURL: resolvedURL
            )
            modelContext.insert(record)
            try? modelContext.save()

            if pool.isAlive(targetId) {
                pool.reload(targetId)
            }
            let verText = version.isEmpty ? "最新版" : "v\(version)"
            showToast("「\(targetName)」已更新至 \(verText)")
        } catch {
            // 静默热更新失败时不打断用户当前操作，仅在对应应用正处于前台时轻提示
            if activeAppId == targetId {
                showToast("「\(targetName)」更新失败：\(error.localizedDescription)")
            }
        }
    }

    private func parseFlexibleDate(_ raw: Any?) -> Date? {
        if let num = raw as? Double {
            return num > 10_000_000_000 ? Date(timeIntervalSince1970: num / 1000) : Date(timeIntervalSince1970: num)
        }
        if let num = raw as? Int {
            let d = Double(num)
            return d > 10_000_000_000 ? Date(timeIntervalSince1970: d / 1000) : Date(timeIntervalSince1970: d)
        }
        if let str = raw as? String {
            let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
            if let num = Double(trimmed) {
                return num > 10_000_000_000 ? Date(timeIntervalSince1970: num / 1000) : Date(timeIntervalSince1970: num)
            }
            if let iso = parseISO8601(trimmed) { return iso }
            let fmt = DateFormatter()
            fmt.locale = Locale(identifier: "en_US_POSIX")
            fmt.dateFormat = "yyyy-MM-dd HH:mm:ss"
            if let d = fmt.date(from: trimmed) { return d }
            fmt.dateFormat = "yyyy-MM-dd HH:mm"
            if let d = fmt.date(from: trimmed) { return d }
        }
        return nil
    }

    private func syncRegistryNow() {
        let webdavURL = settings.webdavURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let registryURL = settings.registryURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard accountManager.isLoggedIn || !webdavURL.isEmpty || !registryURL.isEmpty else {
            presentSheet(.cloudAccount)
            return
        }
        Task {
            if accountManager.isLoggedIn {
                _ = await pullAllFromCloudAccount(showFeedbackToast: true)
            }
            if !webdavURL.isEmpty {
                _ = try? await WebDAVSyncService.syncFromWebDAV(
                    baseURLString: webdavURL,
                    username: settings.webdavUsername,
                    password: WebDAVCredentialStore.readPassword(),
                    allowInsecureTLS: settings.webdavAllowInsecureTLS,
                    existingApps: apps,
                    context: modelContext
                )
            }
            if !registryURL.isEmpty, let reg = try? await RegistrySyncService.fetchRegistry(from: registryURL) {
                _ = RegistrySyncService.upsert(manifests: reg.apps, sourceURL: registryURL, existingApps: apps, context: modelContext)
            }
        }
    }

    #if DEBUG
    private func applyLaunchArgumentsIfNeeded() {
        let env = ProcessInfo.processInfo.environment
        if env["CLOUDDOCK_SEED_LEGACY_APP"] == "1" {
            let legacyId = "legacy.local.custom.app"
            if fetchApp(byId: legacyId) == nil {
                let legacy = CloudApp(
                    id: legacyId,
                    name: "老手机私有笔记",
                    subtitle: "升级前已在手机本地添加并登录的应用",
                    entryURL: "https://notes.example.com",
                    symbolName: "note.text",
                    accentHex: "#059669",
                    category: "私有云",
                    sortOrder: 5,
                    isPinned: false,
                    autoLoginEnabled: true,
                    autoLoginUsername: "legacy_user"
                )
                modelContext.insert(legacy)
                try? modelContext.save()
            }
        }
        if let themeStr = env["CLOUDDOCK_THEME"], let parsed = AppAppearanceMode(rawValue: themeStr) {
            settings.appearanceMode = parsed
        }
        if let pageStr = env["CLOUDDOCK_PAGE"], let p = Int(pageStr) {
            currentDesktopPage = p
        }
        if env["CLOUDDOCK_OPEN_SETTINGS"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.65) { activeAppId = nil; activeSystemApp = .settings }
        }
        if env["CLOUDDOCK_OPEN_MESSAGES"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.75) { activeAppId = nil; activeSystemApp = .messages }
        }
        if env["CLOUDDOCK_OPEN_ADMIN_USERS"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) { presentSheet(.adminUsers) }
        }
        if env["CLOUDDOCK_OPEN_AUTOLOGIN"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.75) { presentSheet(.autoLoginRules) }
        }
        if env["CLOUDDOCK_OPEN_SPOTLIGHT"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.65) { presentSheet(.spotlight) }
        }
        if let openId = env["CLOUDDOCK_OPEN_APP"], !openId.isEmpty {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                if let target = fetchApp(byId: openId) { openApp(target) }
            }
        }
    }
    #endif

    private func handleIncomingURL(_ url: URL) {
        guard url.scheme?.lowercased() == "clouddock",
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return }
        let query = Dictionary(uniqueKeysWithValues: (components.queryItems ?? []).compactMap { item in
            item.value.map { (item.name, $0) }
        })
        switch url.host {
        case "open":
            if let appId = query["app"], let target = apps.first(where: { $0.id == appId }) {
                openApp(target)
            }
        case "register":
            if let targetURL = query["url"] {
                registerPrefillURL = targetURL
                registerScannedCode = nil
                presentSheet(.registerApp)
            }
        case "sync":
            syncRegistryNow()
        case "messages":
            activeAppId = nil
            activeSystemApp = .messages
        case "settings":
            activeAppId = nil
            activeSystemApp = .settings
        case "spotlight":
            presentSheet(.spotlight)
        case "downloads":
            presentSheet(.downloads)
        case "clipboard":
            presentSheet(.clipboard)
        case "readlater":
            presentSheet(.readLater)
        default:
            break
        }
    }

    private func promptReleaseUpdateIfNeeded(_ release: CloudServerRelease, message: String?) {
        guard release.id != promptedReleaseId else { return }
        promptedReleaseId = release.id
        pendingInstallMessage = message?.isEmpty == false ? message! : "发现新版本，点击前往安装。"
        pendingInstallRelease = release
    }

    private static func canonicalURLKey(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }

    private func parseISO8601(_ raw: String?) -> Date? {
        guard let raw, !raw.isEmpty else { return nil }
        return Self.isoFormatterWithFraction.date(from: raw) ?? Self.isoFormatterBasic.date(from: raw)
    }

    private func fetchApp(byId id: String) -> CloudApp? {
        let descriptor = FetchDescriptor<CloudApp>(predicate: #Predicate { $0.id == id })
        return try? modelContext.fetch(descriptor).first
    }

    private func fetchAllAppsSnapshot() -> [CloudApp] {
        (try? modelContext.fetch(FetchDescriptor<CloudApp>())) ?? apps
    }

    private func showToast(_ text: String) {
        withAnimation(.spring(response: 0.25)) {
            toastMessage = text
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.6) {
            if toastMessage == text {
                withAnimation(.easeOut(duration: 0.25)) { toastMessage = nil }
            }
        }
    }
}

// MARK: - JSBridge v3.0 完整宿主协调器

@MainActor
private final class BridgeCoordinator: CloudShellBridgeHost {
    let onGoHome: () -> Void
    let onOpenApp: (String) -> Void
    let onSetThemeColor: (String, String) -> Void
    let onSetBottomBarMode: (String, BottomBarStyle) -> Void
    let onScanQR: (@escaping (String?) -> Void) -> Void
    let onShare: (String?, String?, URL?) -> Void
    let onNotify: (String, String, TimeInterval, String) -> Void
    let onSaveImage: (UIImage, @escaping (Result<Void, Error>) -> Void) -> Void
    let onSetScreenKeepOn: (String, Bool) -> Void
    let onUpdateWidget: (String, String, String, String, String) -> Void
    let onOpenFile: (URL, String?, String) -> Void
    let onDocumentScan: (String, @escaping (Result<[String: Any], Error>) -> Void) -> Void
    let onBatchScanQR: (String, @escaping (Result<[String], Error>) -> Void) -> Void

    init(
        onGoHome: @escaping () -> Void,
        onOpenApp: @escaping (String) -> Void,
        onSetThemeColor: @escaping (String, String) -> Void,
        onSetBottomBarMode: @escaping (String, BottomBarStyle) -> Void,
        onScanQR: @escaping (@escaping (String?) -> Void) -> Void,
        onShare: @escaping (String?, String?, URL?) -> Void,
        onNotify: @escaping (String, String, TimeInterval, String) -> Void,
        onSaveImage: @escaping (UIImage, @escaping (Result<Void, Error>) -> Void) -> Void,
        onSetScreenKeepOn: @escaping (String, Bool) -> Void,
        onUpdateWidget: @escaping (String, String, String, String, String) -> Void,
        onOpenFile: @escaping (URL, String?, String) -> Void,
        onDocumentScan: @escaping (String, @escaping (Result<[String: Any], Error>) -> Void) -> Void,
        onBatchScanQR: @escaping (String, @escaping (Result<[String], Error>) -> Void) -> Void
    ) {
        self.onGoHome = onGoHome
        self.onOpenApp = onOpenApp
        self.onSetThemeColor = onSetThemeColor
        self.onSetBottomBarMode = onSetBottomBarMode
        self.onScanQR = onScanQR
        self.onShare = onShare
        self.onNotify = onNotify
        self.onSaveImage = onSaveImage
        self.onSetScreenKeepOn = onSetScreenKeepOn
        self.onUpdateWidget = onUpdateWidget
        self.onOpenFile = onOpenFile
        self.onDocumentScan = onDocumentScan
        self.onBatchScanQR = onBatchScanQR
    }

    func bridgeRequestGoHome() { onGoHome() }
    func bridgeRequestOpenApp(id: String) { onOpenApp(id) }
    func bridgeRequestSetThemeColor(appId: String, hex: String) { onSetThemeColor(appId, hex) }
    func bridgeRequestSetBottomBarMode(appId: String, mode: BottomBarStyle) { onSetBottomBarMode(appId, mode) }
    func bridgeRequestScanQR(completion: @escaping (String?) -> Void) { onScanQR(completion) }
    func bridgeRequestShare(title: String?, text: String?, url: URL?) { onShare(title, text, url) }
    func bridgeRequestNotify(title: String, body: String, delaySeconds: TimeInterval, jumpUrl: String) {
        onNotify(title, body, delaySeconds, jumpUrl)
    }
    func bridgeRequestSaveImage(image: UIImage, completion: @escaping (Result<Void, Error>) -> Void) {
        onSaveImage(image, completion)
    }
    func bridgeRequestSetScreenKeepOn(appId: String, enabled: Bool) { onSetScreenKeepOn(appId, enabled) }
    func bridgeRequestUpdateWidget(id: String, title: String, template: String, payloadJSON: String, appId: String) {
        onUpdateWidget(id, title, template, payloadJSON, appId)
    }
    func bridgeRequestOpenFile(url: URL, filename: String?, appId: String) {
        onOpenFile(url, filename, appId)
    }
    func bridgeRequestDocumentScan(appId: String, completion: @escaping (Result<[String: Any], Error>) -> Void) {
        onDocumentScan(appId, completion)
    }
    func bridgeRequestBatchScanQR(appId: String, completion: @escaping (Result<[String], Error>) -> Void) {
        onBatchScanQR(appId, completion)
    }
}

// MARK: - 原生 QuickLook 预览、系统分享与离线 WebArchive 阅读器封装

private struct QuickLookPreviewSheet: UIViewControllerRepresentable {
    let url: URL

    func makeCoordinator() -> Coordinator {
        Coordinator(url: url)
    }

    func makeUIViewController(context: Context) -> UINavigationController {
        let controller = QLPreviewController()
        controller.dataSource = context.coordinator
        let nav = UINavigationController(rootViewController: controller)
        return nav
    }

    func updateUIViewController(_ uiViewController: UINavigationController, context: Context) {}

    final class Coordinator: NSObject, QLPreviewControllerDataSource {
        let url: URL
        init(url: URL) { self.url = url }

        func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }
        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem {
            url as NSURL
        }
    }
}

private struct ActivityShareSheet: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

private struct ReadLaterArchiveViewerSheet: View {
    @Environment(\.dismiss) private var dismiss
    let item: CloudReadLaterItem
    let onOpenOnlineURL: () -> Void

    private var archiveData: Data? {
        let fileURL = WebArchiveStore.shared.fileURL(forFilename: item.archiveFilename)
        return try? Data(contentsOf: fileURL)
    }

    var body: some View {
        NavigationStack {
            Group {
                if let data = archiveData {
                    WebArchiveWebView(data: data, baseURL: URL(string: item.url))
                        .ignoresSafeArea(edges: .bottom)
                } else {
                    VStack(spacing: 14) {
                        Image(systemName: "doc.text.magnifyingglass")
                            .font(.system(size: 36, weight: .light))
                            .foregroundStyle(.secondary)
                        Text("离线快照文件不存在")
                            .font(.headline)
                        Text(item.url)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 24)
                        Button("在线打开原网页", action: onOpenOnlineURL)
                            .buttonStyle(.borderedProminent)
                    }
                    .padding()
                }
            }
            .navigationTitle(item.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("在线打开", action: onOpenOnlineURL)
                }
            }
        }
    }
}

private struct WebArchiveWebView: UIViewRepresentable {
    let data: Data
    let baseURL: URL?

    func makeUIView(context: Context) -> WKWebView {
        let wv = WKWebView()
        wv.load(data, mimeType: "application/x-webarchive", characterEncodingName: "utf-8", baseURL: baseURL ?? URL(string: "about:blank")!)
        return wv
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}
}
