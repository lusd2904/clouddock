import Foundation
import Photos
import SwiftData
import SwiftUI
import UIKit

extension RootContainerView {
    // MARK: - 初始化与迁移

    func seedStarterAppsIfNeeded() {
        guard apps.isEmpty else { return }
        for starter in CloudApp.defaultStarterApps {
            modelContext.insert(starter)
        }
        try? modelContext.save()
    }

    func ensureSystemAppsExist() {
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

    func applyV200DefaultsIfNeeded() {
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

    func migrateLegacyAutoLoginToGlobalRulesIfNeeded() {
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

    func syncPoolConfiguration() {
        pool.maxAliveCount = settings.maxAliveWebViews
        pool.preferLAN = settings.preferLAN
    }

    func bindAutoLoginRulesProvider() {
        pool.globalAutoLoginRulesProvider = { [modelContext] in
            (try? modelContext.fetch(FetchDescriptor<AutoLoginRule>())) ?? []
        }
    }

    func bindUserScriptsProvider() {
        pool.userScriptsProvider = { [modelContext] in
            let list = (try? modelContext.fetch(FetchDescriptor<CloudUserScript>())) ?? []
            return list.map(CloudUserScriptSnapshot.init(from:))
        }
    }

    func bindSSOTicketProvider() {
        pool.ssoTicketProvider = { [weak accountManager] appId in
            guard let accountManager, accountManager.isLoggedIn else { return nil }
            return (try? await accountManager.issueSSOTicket(appId: appId))?.ticket
        }
    }

    func setupSystemIntegrations() {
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

    func setupBridgeCoordinator() {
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

    func setupCloudAccountCallbacks() {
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

    func bootstrapCloudAccountIfNeeded() {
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
    func pullAllFromCloudAccount(showFeedbackToast: Bool) async -> String {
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

    func syncAutoLoginRulesFromCloud() async {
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

    func syncMessagesFromCloud(triggerNotification: Bool) async {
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

    func syncWidgetsFromCloud() async {
        guard accountManager.isLoggedIn else { return }
        guard let remoteWidgets = try? await accountManager.pullWidgets() else { return }
        for dto in remoteWidgets {
            upsertWidgetDTO(dto)
        }
        try? modelContext.save()
    }

    func syncScriptsFromCloud() async {
        guard accountManager.isLoggedIn else { return }
        guard let remoteScripts = try? await accountManager.pullScripts() else { return }
        for dto in remoteScripts {
            upsertScriptDTO(dto)
        }
        try? modelContext.save()
        bindUserScriptsProvider()
    }

    func syncActionsFromCloud() async {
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

    func syncClipsFromCloud() async {
        guard accountManager.isLoggedIn else { return }
        guard let remoteClips = try? await accountManager.pullClips() else { return }
        for dto in remoteClips {
            upsertClipDTO(dto)
        }
        try? modelContext.save()
    }

    // MARK: - DTO -> SwiftData Upsert / Delete 辅助

    @discardableResult
    func upsertMessageDTO(_ dto: CloudServerMessageDTO) -> Bool {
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

    func upsertWidgetDTO(_ dto: CloudServerWidgetDTO) {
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

    func upsertWidgetFromBridge(id: String, title: String, templateRaw: String, payloadJSON: String, sourceAppId: String) {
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

    func handleWidgetSaved(_ widget: CloudWidget) {
        try? modelContext.save()
        syncWidgetToCloud(widget)
    }

    func syncWidgetToCloud(_ widget: CloudWidget) {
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

    func deleteWidgetById(_ widgetId: String) {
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

    func deleteLocalWidget(id: String) {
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

    func upsertScriptDTO(_ dto: CloudServerScriptDTO) {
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

    func deleteLocalScript(id: String) {
        let descriptor = FetchDescriptor<CloudUserScript>(predicate: #Predicate { $0.id == id })
        if let existing = try? modelContext.fetch(descriptor).first {
            modelContext.delete(existing)
            try? modelContext.save()
        }
    }

    func upsertClipDTO(_ dto: CloudServerClipDTO) {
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

    func deleteLocalClip(id: String) {
        let descriptor = FetchDescriptor<CloudClipItem>(predicate: #Predicate { $0.id == id })
        if let existing = try? modelContext.fetch(descriptor).first {
            modelContext.delete(existing)
            try? modelContext.save()
        }
    }

    func saveClipItem(title: String, content: String, sourceApp: String) {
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
}
