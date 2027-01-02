import SwiftData
import SwiftUI
import UIKit

extension RootContainerView {
    // MARK: - 统一模态 Sheet 路由器（精确对接 Wave 2B 全部视图契约）

    @ViewBuilder
    func overlaySheetContent(for sheet: ActiveOverlaySheet) -> some View {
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

    func presentSheet(_ sheet: ActiveOverlaySheet) {
        if activeSheet != nil {
            switchSheet(to: sheet)
        } else {
            activeSheet = sheet
        }
    }

    func switchSheet(to next: ActiveOverlaySheet) {
        activeSheet = nil
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.24) {
            activeSheet = next
        }
    }

    // MARK: - 全局隐私锁 & 后台防偷窥遮罩

    var globalPrivacyLockOverlay: some View {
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

    var privacyCurtainOverlay: some View {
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
}
