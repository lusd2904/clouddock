import Foundation
import Photos
import QuickLook
import SwiftData
import SwiftUI
import UIKit
import WebKit

extension RootContainerView {
    // MARK: - v3.0 Wi-Fi Drop 热重载、CloudFlow 端侧动作与静默 OTA 更新

    func handleWiFiDropMiniAppHotReload(zipURL: URL, name: String) async -> String {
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

    func handleFlowClientAction(_ action: CloudFlowClientActionDTO) {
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

    func performSilentMiniAppOTAUpdate(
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

    func parseFlexibleDate(_ raw: Any?) -> Date? {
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

    func syncRegistryNow() {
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
    func applyLaunchArgumentsIfNeeded() {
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

    func handleIncomingURL(_ url: URL) {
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

    func promptReleaseUpdateIfNeeded(_ release: CloudServerRelease, message: String?) {
        guard release.id != promptedReleaseId else { return }
        promptedReleaseId = release.id
        pendingInstallMessage = message?.isEmpty == false ? message! : "发现新版本，点击前往安装。"
        pendingInstallRelease = release
    }

    static func canonicalURLKey(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }

    func parseISO8601(_ raw: String?) -> Date? {
        guard let raw, !raw.isEmpty else { return nil }
        return Self.isoFormatterWithFraction.date(from: raw) ?? Self.isoFormatterBasic.date(from: raw)
    }

    func fetchApp(byId id: String) -> CloudApp? {
        let descriptor = FetchDescriptor<CloudApp>(predicate: #Predicate { $0.id == id })
        return try? modelContext.fetch(descriptor).first
    }

    func fetchAllAppsSnapshot() -> [CloudApp] {
        (try? modelContext.fetch(FetchDescriptor<CloudApp>())) ?? apps
    }

    func showToast(_ text: String) {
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
final class BridgeCoordinator: CloudShellBridgeHost {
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

struct QuickLookPreviewSheet: UIViewControllerRepresentable {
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

struct ActivityShareSheet: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

struct ReadLaterArchiveViewerSheet: View {
    @Environment(\.dismiss) var dismiss
    let item: CloudReadLaterItem
    let onOpenOnlineURL: () -> Void

    var archiveData: Data? {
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

struct WebArchiveWebView: UIViewRepresentable {
    let data: Data
    let baseURL: URL?

    func makeUIView(context: Context) -> WKWebView {
        let wv = WKWebView()
        wv.load(data, mimeType: "application/x-webarchive", characterEncodingName: "utf-8", baseURL: baseURL ?? URL(string: "about:blank")!)
        return wv
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}
}
