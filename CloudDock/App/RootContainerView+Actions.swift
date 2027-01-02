import Foundation
import SwiftData
import SwiftUI
import UIKit

extension RootContainerView {
    // MARK: - 小组件快捷按钮执行

    func handleWidgetAction(_ action: WidgetActionsPayload.ActionItem, widget: CloudWidget) {
        if action.confirm == true {
            pendingWidgetAction = PendingWidgetActionConfirm(action: action, widgetTitle: widget.title)
        } else {
            executeWidgetAction(action)
        }
    }

    func executeWidgetAction(_ action: WidgetActionsPayload.ActionItem) {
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

    func consumePendingIntents() {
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

        if let shared = CloudDockIntentBridge.consumePendingSharedURL() {
            switch shared.action {
            case .openInApp:
                openMessageJumpURL(shared.urlString)
            case .saveToClipboard:
                saveClipItem(
                    title: shared.title ?? (URL(string: shared.urlString)?.host ?? "分享链接"),
                    content: shared.urlString,
                    sourceApp: "系统分享"
                )
                showToast("已将分享链接存入剪贴板")
            case .registerNewApp:
                registerScannedCode = nil
                registerPrefillURL = shared.urlString
                presentSheet(.registerApp)
            }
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

    func handleKeyboardCommand(_ action: CloudDockKeyboardCommand.Action) {
        guard !privacyLock.isGlobalLocked else { return }
        switch action {
        case .spotlight:
            presentSheet(.spotlight)
        case .goHome:
            goHome()
        case .reloadActiveWebView:
            if let app = activeApp {
                pool.reload(app.id)
            }
        case .goBack:
            if let app = activeApp {
                pool.goBack(app.id)
            }
        case .goForward:
            if let app = activeApp {
                pool.goForward(app.id)
            }
        case .openSettings:
            activeAppId = nil
            activeSystemApp = .settings
        case .openMessages:
            activeAppId = nil
            activeSystemApp = .messages
        case .openDockSlot1:
            if dockApps.indices.contains(0) { openApp(dockApps[0]) }
        case .openDockSlot2:
            if dockApps.indices.contains(1) { openApp(dockApps[1]) }
        case .openDockSlot3:
            if dockApps.indices.contains(2) { openApp(dockApps[2]) }
        case .openDockSlot4:
            if dockApps.indices.contains(3) { openApp(dockApps[3]) }
        }
    }

    // MARK: - 离线文件查看器辅助

    func openLocalFileInOfflineViewer(_ fileURL: URL) {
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

    func applyCloudDesktopLayout(_ layout: CloudDesktopLayoutDTO) {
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

    func pushDesktopLayoutToCloud() {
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

    func syncLocalAppsToCloud() {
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

    func applyRemoteAppDTO(_ dto: CloudServerAppDTO) -> (added: Bool, updated: Bool) {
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

    func openApp(_ app: CloudApp) {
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

    func activateWebApp(_ app: CloudApp) {
        if app.appKind != .sdui {
            _ = pool.webView(for: app)
        }
        app.lastOpenedAt = Date()
        try? modelContext.save()
        activeSystemApp = nil
        activeAppId = app.id
    }

    func closeRunningApp(_ app: CloudApp) {
        if activeAppId == app.id {
            activeAppId = nil
        }
        pool.closeInstance(app.id)
        if settings.enableHaptics {
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        }
        showToast("已关闭「\(app.name)」")
    }

    func cleanAllRunningApps() {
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

    func openMessageJumpURL(_ rawURL: String) {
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

    func reorderApps(_ source: CloudApp, to target: CloudApp) {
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

    func goHome() {
        if settings.enableHaptics {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
        }
        activeAppId = nil
        activeSystemApp = nil
    }

    func deleteAppById(_ appId: String, syncRemote: Bool = true) {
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
}
