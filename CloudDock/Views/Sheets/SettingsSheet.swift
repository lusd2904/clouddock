import SwiftUI
import UIKit

/// 内置全屏系统应用「设置」（极简人话 5 组 · 统一半透明毛玻璃美学）
struct SettingsSheet: View {
    let apps: [CloudApp]
    let widgets: [CloudWidget]
    @ObservedObject var settings: AppSettings
    @ObservedObject var pool: WebViewPoolManager
    @ObservedObject var accountManager: CloudAccountManager

    let onSyncNow: () -> Void
    let onScanAddApp: () -> Void
    let onPullSyncNow: () async -> String
    let onAutoLoginChanged: () -> Void
    let onScriptsChanged: () -> Void
    let onAppSaved: () -> Void
    let onWidgetSaved: (CloudWidget) -> Void
    let onLayoutChanged: () -> Void
    let onOpenURL: (String) -> Void
    let onShowToast: (String) -> Void

    @ObservedObject private var downloadManager = DownloadManager.shared

    @State private var isCheckingUpdate: Bool = false
    @State private var updateNotice: String? = nil

    private var theme: AppAppearanceMode { settings.appearanceMode }

    private var enabledWidgetCount: Int {
        widgets.filter(\.isVisible).count
    }

    var body: some View {
        NavigationStack {
            Form {
                // 第 1 组：账号
                Section {
                    NavigationLink {
                        CloudAccountSheet(
                            accountManager: accountManager,
                            settings: settings,
                            apps: apps,
                            embeddedInNavigation: true,
                            onPullSyncNow: onPullSyncNow
                        )
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: accountManager.isLoggedIn ? "person.crop.circle.fill" : "person.crop.circle")
                                .font(.system(size: 36))
                                .foregroundStyle(accountManager.isLoggedIn ? theme.accentColor : .secondary)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(accountManager.isLoggedIn ? (accountManager.currentUser?.displayName ?? "已登录") : "未登录")
                                    .font(.headline)
                                    .foregroundStyle(.primary)
                                Text("账号与云同步")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .padding(.vertical, 3)
                    }
                    .accessibilityIdentifier("settings.account")

                    if accountManager.isLoggedIn && accountManager.isAdmin {
                        NavigationLink {
                            AdminUsersSheet(accountManager: accountManager, embeddedInNavigation: true)
                        } label: {
                            Label("成员管理", systemImage: "person.2.fill")
                        }
                        .accessibilityIdentifier("settings.members")
                    }
                }
                .cloudGlassRow(theme: theme)

                // 第 2 组：常用
                Section("常用") {
                    NavigationLink {
                        RegisterAppSheet(
                            existingApps: apps,
                            settings: settings,
                            embeddedInNavigation: true,
                            accountManager: accountManager,
                            onSaved: onAppSaved
                        )
                    } label: {
                        Label("添加应用", systemImage: "plus.app.fill")
                    }
                    .accessibilityIdentifier("settings.addApp")

                    NavigationLink {
                        WidgetManagerListView(
                            widgets: widgets,
                            apps: apps,
                            accountManager: accountManager,
                            onWidgetSaved: onWidgetSaved,
                            onShowToast: onShowToast
                        )
                    } label: {
                        HStack {
                            Label("桌面小组件", systemImage: "square.grid.2x2.fill")
                            Spacer()
                            if enabledWidgetCount > 0 {
                                Text("\(enabledWidgetCount)")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .accessibilityIdentifier("settings.widgets")

                    NavigationLink {
                        AutoLoginRulesSheet(
                            accountManager: accountManager,
                            embeddedInNavigation: true,
                            onChanged: onAutoLoginChanged
                        )
                    } label: {
                        Label("自动登录", systemImage: "key.fill")
                    }
                    .accessibilityIdentifier("settings.autoLogin")

                    NavigationLink {
                        DownloadsSheet(embeddedInNavigation: true)
                    } label: {
                        HStack {
                            Label("下载的文件", systemImage: "arrow.down.doc.fill")
                            Spacer()
                            if !downloadManager.downloadedFiles.isEmpty {
                                Text("\(downloadManager.downloadedFiles.count)")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .accessibilityIdentifier("settings.downloads")
                }
                .cloudGlassRow(theme: theme)

                // 第 3 组：外观与安全
                Section("外观与安全") {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 10) {
                            ForEach(AppAppearanceMode.allCases) { mode in
                                let selected = settings.appearanceMode == mode
                                Button {
                                    withAnimation(.easeInOut(duration: 0.25)) {
                                        settings.appearanceMode = mode
                                    }
                                    if settings.enableHaptics {
                                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                    }
                                } label: {
                                    VStack(spacing: 6) {
                                        ZStack {
                                            if let imgName = mode.wallpaperImageName {
                                                Image(imgName)
                                                    .resizable()
                                                    .scaledToFill()
                                                    .frame(width: 68, height: 52)
                                                    .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
                                            } else {
                                                RoundedRectangle(cornerRadius: 13, style: .continuous)
                                                    .fill(
                                                        LinearGradient(
                                                            colors: mode.previewColors,
                                                            startPoint: .topLeading,
                                                            endPoint: .bottomTrailing
                                                        )
                                                    )
                                                    .frame(width: 68, height: 52)
                                                Image(systemName: mode.iconName)
                                                    .font(.system(size: 19, weight: .bold))
                                                    .foregroundStyle(mode.isDarkTheme ? Color(hex: "#FEF3C7") : mode.accentColor)
                                            }
                                        }
                                        .overlay(alignment: .topTrailing) {
                                            if selected {
                                                Image(systemName: "checkmark.circle.fill")
                                                    .font(.system(size: 14, weight: .bold))
                                                    .foregroundStyle(.white, mode.accentColor)
                                                    .padding(4)
                                            }
                                        }
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 13, style: .continuous)
                                                .stroke(selected ? mode.accentColor : Color.secondary.opacity(0.22), lineWidth: selected ? 2.2 : 1)
                                        )

                                        Text(mode.shortName)
                                            .font(.caption2.weight(.semibold))
                                            .foregroundStyle(selected ? mode.accentColor : .primary)
                                    }
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.vertical, 4)
                    }

                    NavigationLink {
                        AppearanceStudioSheet(
                            settings: settings,
                            embeddedInNavigation: true,
                            onToast: onShowToast
                        )
                    } label: {
                        Label("壁纸与图标", systemImage: "photo.on.rectangle.angled")
                    }
                    .accessibilityIdentifier("settings.appearance")

                    NavigationLink {
                        PrivacySettingsSubView(settings: settings, onToast: onShowToast)
                    } label: {
                        HStack {
                            Label("应用锁", systemImage: "lock.shield.fill")
                            Spacer()
                            if settings.globalPrivacyLockEnabled {
                                Text("已开启")
                                    .font(.caption2.bold())
                                    .foregroundStyle(DesignTokens.runningMint)
                            }
                        }
                    }
                    .accessibilityIdentifier("settings.privacy")
                }
                .cloudGlassRow(theme: theme)

                // 第 4 组：实用工具
                Section("实用工具") {
                    NavigationLink {
                        CircleStoreSheet(
                            apps: apps,
                            widgets: widgets,
                            accountManager: accountManager,
                            embeddedInNavigation: true,
                            onInstalledSync: { _ = await onPullSyncNow() },
                            onToast: onShowToast
                        )
                    } label: {
                        Label("应用市场", systemImage: "bag.fill")
                    }
                    .accessibilityIdentifier("settings.store")

                    NavigationLink {
                        CloudFlowSheet(
                            accountManager: accountManager,
                            embeddedInNavigation: true,
                            onToast: onShowToast
                        )
                    } label: {
                        Label("自动任务", systemImage: "sparkles.rectangle.stack.fill")
                    }
                    .accessibilityIdentifier("settings.flows")

                    NavigationLink {
                        WiFiDropSheet(
                            embeddedInNavigation: true,
                            onToast: onShowToast
                        )
                    } label: {
                        Label("电脑传文件", systemImage: "laptopcomputer.and.iphone")
                    }
                    .accessibilityIdentifier("settings.wifiDrop")

                    NavigationLink {
                        DocumentScannerOCRView(
                            embeddedInNavigation: true,
                            onToast: onShowToast
                        )
                    } label: {
                        Label("扫描文档", systemImage: "doc.viewfinder.fill")
                    }
                    .accessibilityIdentifier("settings.scanner")
                }
                .cloudGlassRow(theme: theme)

                // 第 5 组：系统
                Section {
                    NavigationLink {
                        DeveloperOptionsSubView(
                            apps: apps,
                            settings: settings,
                            pool: pool,
                            accountManager: accountManager,
                            onSyncNow: onSyncNow,
                            onScriptsChanged: onScriptsChanged,
                            onLayoutChanged: onLayoutChanged,
                            onOpenURL: onOpenURL,
                            onShowToast: onShowToast
                        )
                    } label: {
                        Label("开发者选项", systemImage: "wrench.and.screwdriver.fill")
                    }
                    .accessibilityIdentifier("settings.developer")

                    Button {
                        Task { await checkAppUpdate() }
                    } label: {
                        HStack {
                            Label("检查更新", systemImage: "arrow.down.circle")
                                .foregroundStyle(.primary)
                            Spacer()
                            if isCheckingUpdate {
                                ProgressView().controlSize(.small)
                            } else {
                                Text("v\(accountManager.currentAppVersion)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .disabled(isCheckingUpdate)
                    .accessibilityIdentifier("settings.checkUpdate")

                    if let updateNotice {
                        Text(updateNotice)
                            .font(.caption2)
                            .foregroundStyle(theme.accentColor)
                    }
                } header: {
                    Text("系统")
                } footer: {
                    Text("云壳 v\(accountManager.currentAppVersion)")
                        .frame(maxWidth: .infinity, alignment: .center)
                        .padding(.top, 8)
                }
                .cloudGlassRow(theme: theme)
            }
            .cloudGlassForm(theme: theme)
            .navigationTitle("设置")
            .navigationBarTitleDisplayMode(.large)
            .onAppear {
                downloadManager.refreshDownloadedFiles()
            }
        }
    }

    private func checkAppUpdate() async {
        isCheckingUpdate = true
        updateNotice = nil
        defer { isCheckingUpdate = false }
        if accountManager.normalizedBaseURL.isEmpty {
            updateNotice = "请先在「云端账户」中配置服务器地址"
            return
        }
        do {
            if let rel = try await accountManager.checkLatestRelease() {
                if accountManager.isNewerRelease(rel) {
                    updateNotice = "发现新版本 v\(rel.version)"
                    if let urlStr = rel.autoInstallPageURL ?? rel.installPageURL, let url = URL(string: urlStr) {
                        _ = await UIApplication.shared.open(url)
                    }
                } else {
                    updateNotice = "已是最新版本"
                }
            } else {
                updateNotice = "暂无新版本"
            }
        } catch {
            updateNotice = "检查失败：\(error.localizedDescription)"
        }
    }
}

// MARK: - 二级页：开发者选项（集中收纳全部极客、脚本、AI 与高级参数，平时不打扰设置首页）

private struct DeveloperOptionsSubView: View {
    let apps: [CloudApp]
    @ObservedObject var settings: AppSettings
    @ObservedObject var pool: WebViewPoolManager
    @ObservedObject var accountManager: CloudAccountManager

    let onSyncNow: () -> Void
    let onScriptsChanged: () -> Void
    let onLayoutChanged: () -> Void
    let onOpenURL: (String) -> Void
    let onShowToast: (String) -> Void

    @State private var webdavPassword: String = ""
    @State private var showWebDAV: Bool = false
    @State private var isBackingUp: Bool = false
    @State private var cloudNotice: String? = nil
    @State private var cloudError: Bool = false

    private var theme: AppAppearanceMode { settings.appearanceMode }

    private var apiMarkdownURL: String {
        if let u = accountManager.endpoints?.apiMarkdownURL, !u.isEmpty { return u }
        let base = accountManager.normalizedBaseURL.isEmpty ? "https://dock.example.com" : accountManager.normalizedBaseURL
        return "\(base)/docs/api.md"
    }

    private var apiWebDocsURL: String {
        if let u = accountManager.endpoints?.docsURL, !u.isEmpty { return u }
        let base = accountManager.normalizedBaseURL.isEmpty ? "https://dock.example.com" : accountManager.normalizedBaseURL
        return "\(base)/docs"
    }

    var body: some View {
        Form {
            Group {
                // 1. 接口与扩展
                Section("接口与扩展") {
                    HStack(spacing: 12) {
                        Button {
                            if let url = URL(string: apiWebDocsURL) {
                                UIApplication.shared.open(url)
                            }
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: "doc.plaintext")
                                    .foregroundStyle(theme.accentColor)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("开放接口文档")
                                        .foregroundStyle(.primary)
                                    Text(apiWebDocsURL)
                                        .font(.caption2.monospaced())
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }
                            }
                        }
                        .buttonStyle(.plain)

                        Spacer(minLength: 6)

                        Button {
                            UIPasteboard.general.string = apiMarkdownURL
                            onShowToast("已复制接口文档链接")
                        } label: {
                            Text("复制给 AI")
                                .font(.caption2.bold())
                                .foregroundStyle(.white)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(theme.accentColor, in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }

                    NavigationLink {
                        UserscriptsSheet(
                            accountManager: accountManager,
                            embeddedInNavigation: true,
                            onChanged: onScriptsChanged
                        )
                    } label: {
                        Label("网页脚本与样式", systemImage: "chevron.left.forwardslash.chevron.right")
                    }

                    NavigationLink {
                        WebhookDeckSheet(
                            accountManager: accountManager,
                            embeddedInNavigation: true,
                            onToast: onShowToast
                        )
                    } label: {
                        Label("快捷指令按钮", systemImage: "bolt.horizontal.circle.fill")
                    }

                    NavigationLink {
                        CloudClipboardSheet(
                            accountManager: accountManager,
                            embeddedInNavigation: true,
                            onOpenURL: onOpenURL,
                            onToast: onShowToast
                        )
                    } label: {
                        Label("剪贴板历史", systemImage: "doc.on.clipboard.fill")
                    }

                    NavigationLink {
                        ReadLaterSheet(
                            embeddedInNavigation: true,
                            onToast: onShowToast
                        )
                    } label: {
                        Label("离线网页收藏", systemImage: "books.vertical.fill")
                    }
                }

                // 2. 调试与安全
                Section("调试与权限") {
                    NavigationLink {
                        PermissionCenterSheet(
                            embeddedInNavigation: true,
                            onToast: onShowToast
                        )
                    } label: {
                        Label("应用权限管理", systemImage: "hand.raised.fill")
                    }

                    NavigationLink {
                        DiagnosticsSheet(
                            apps: apps,
                            accountManager: accountManager,
                            embeddedInNavigation: true
                        )
                    } label: {
                        Label("网络检测", systemImage: "waveform.path.ecg")
                    }

                    NavigationLink {
                        RuntimeLogsSheet(
                            embeddedInNavigation: true,
                            onToast: onShowToast
                        )
                    } label: {
                        Label("运行日志", systemImage: "doc.text.magnifyingglass")
                    }
                    .accessibilityIdentifier("settings.runtimeLogs")

                    NavigationLink {
                        DevToolboxSheet(
                            embeddedInNavigation: true,
                            pool: pool
                        )
                    } label: {
                        Label("极客工具箱", systemImage: "hammer.fill")
                    }

                    NavigationLink {
                        AISettingsSubView(settings: settings)
                    } label: {
                        Label("AI 问答接口", systemImage: "sparkles")
                    }
                }

                // 3. 高级设置
                Section("高级设置") {
                    Stepper("后台保活数量：\(settings.maxAliveWebViews) 个", value: $settings.maxAliveWebViews, in: 2...15)

                    if !pool.aliveAppIds.isEmpty {
                        Button(role: .destructive) {
                            pool.closeAllInstances()
                            onShowToast("已释放全部后台实例")
                        } label: {
                            Label("释放 \(pool.aliveAppIds.count) 个后台实例", systemImage: "memorychip")
                        }
                    }

                    Toggle("云端同步排序", isOn: $settings.cloudLayoutSyncEnabled)
                    Toggle("局域网优先", isOn: $settings.preferLAN)
                    Toggle("触感反馈", isOn: $settings.enableHaptics)

                    Picker("默认底栏", selection: Binding(
                        get: { settings.defaultBottomBarStyle },
                        set: { settings.defaultBottomBarStyle = $0 }
                    )) {
                        ForEach(BottomBarStyle.allCases) { style in
                            Text(style.displayName).tag(style)
                        }
                    }
                }

                // 4. 主屏自带卡片开关
                Section("主屏自带卡片") {
                    Toggle("时钟卡片", isOn: $settings.widgetShowClock)
                        .onChange(of: settings.widgetShowClock) { _, _ in onLayoutChanged() }
                    Toggle("常用应用", isOn: $settings.widgetShowQuickApps)
                        .onChange(of: settings.widgetShowQuickApps) { _, _ in onLayoutChanged() }
                    Toggle("消息概览", isOn: $settings.widgetShowMessages)
                        .onChange(of: settings.widgetShowMessages) { _, _ in onLayoutChanged() }
                    Toggle("快捷工具", isOn: $settings.widgetShowSystemCard)
                        .onChange(of: settings.widgetShowSystemCard) { _, _ in onLayoutChanged() }
                }

                // 5. 数据备份
                Section("数据备份") {
                    NavigationLink {
                        LocalBackupSheet(
                            settings: settings,
                            onRestored: {
                                onScriptsChanged()
                                onLayoutChanged()
                            },
                            onShowToast: onShowToast
                        )
                    } label: {
                        Label("本地加密备份与恢复", systemImage: "lock.doc.fill")
                    }
                    .accessibilityIdentifier("settings.localBackup")

                    DisclosureGroup("远程目录备份（WebDAV）", isExpanded: $showWebDAV) {
                        TextField("目录地址", text: $settings.webdavURL)
                            .keyboardType(.URL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        TextField("用户名", text: $settings.webdavUsername)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        SecureField("密码", text: $webdavPassword)
                            .onChange(of: webdavPassword) { _, newValue in
                                WebDAVCredentialStore.savePassword(newValue)
                            }
                        Toggle("信任自签证书", isOn: $settings.webdavAllowInsecureTLS)

                        Button("拉取同步") {
                            WebDAVCredentialStore.savePassword(webdavPassword)
                            onSyncNow()
                        }
                        .disabled(settings.webdavURL.isEmpty && settings.registryURL.isEmpty && !accountManager.isLoggedIn)

                        Button {
                            Task { await backupToWebDAV() }
                        } label: {
                            HStack {
                                if isBackingUp { ProgressView().controlSize(.small) }
                                Text("上传备份")
                            }
                        }
                        .disabled(settings.webdavURL.isEmpty || isBackingUp)

                        if let cloudNotice {
                            Text(cloudNotice)
                                .font(.caption2)
                                .foregroundStyle(cloudError ? DesignTokens.dangerCoral : DesignTokens.runningMint)
                        }
                    }
                }
            }
            .cloudGlassRow(theme: theme)
        }
        .cloudGlassForm(theme: theme)
        .navigationTitle("开发者选项")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            webdavPassword = WebDAVCredentialStore.readPassword()
        }
    }

    private func backupToWebDAV() async {
        isBackingUp = true
        cloudNotice = nil
        WebDAVCredentialStore.savePassword(webdavPassword)
        do {
            let dest = try await WebDAVSyncService.uploadBackupRegistry(
                apps: apps,
                baseURLString: settings.webdavURL,
                username: settings.webdavUsername,
                password: webdavPassword,
                allowInsecureTLS: settings.webdavAllowInsecureTLS
            )
            cloudError = false
            cloudNotice = "已上传：\(dest)"
        } catch {
            cloudError = true
            cloudNotice = error.localizedDescription
        }
        isBackingUp = false
    }
}
