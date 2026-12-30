import SwiftUI

struct AppEditSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Bindable var app: CloudApp
    @ObservedObject var pool: WebViewPoolManager
    @ObservedObject var settings: AppSettings
    var onSaved: (() -> Void)? = nil

    @State private var clearedNotice = false
    @State private var confirmClearSandbox = false
    @State private var isDownloadingZip = false
    @State private var zipNotice: String? = nil
    @State private var zipNoticeError = false
    @State private var autoLoginPassword: String = ""
    @State private var showAdvanced: Bool = false
    @State private var showAdvancedSelectors: Bool = false
    @State private var showIconPicker: Bool = false

    private var theme: AppAppearanceMode { settings.appearanceMode }

    private var normalizedSSOGroup: String {
        (app.ssoGroup ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var canRollbackOfflineBundle: Bool {
        OfflineBundleManager.hasRollbackSlot(bundleKey: app.offlineBundleKey)
    }

    var body: some View {
        NavigationStack {
            Form {
                Group {
                    // 1. 预览
                    Section("预览") {
                        HStack(spacing: 14) {
                            AppGlyphBox(
                                iconURL: app.iconURL,
                                symbolName: app.symbolName,
                                accentHex: app.accentHex,
                                size: 54,
                                cornerRadius: 15
                            )
                            VStack(alignment: .leading, spacing: 3) {
                                Text(app.name.isEmpty ? "未命名应用" : app.name)
                                    .font(.headline)
                                Text(app.appKind == .sdui ? "原生页面" : app.displayHost)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                        .padding(.vertical, 4)
                    }

                    // 2. 名称、网址与图标
                    Section("基本信息") {
                        TextField("名称", text: $app.name)
                        TextField("简介（可选）", text: $app.subtitle)
                        if app.appKind != .sdui {
                            TextField("网址", text: $app.entryURL)
                                .keyboardType(.URL)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                        }

                        Button {
                            showIconPicker = true
                        } label: {
                            HStack {
                                Label("图标与颜色", systemImage: "square.grid.3x3.fill")
                                    .foregroundStyle(.primary)
                                Spacer()
                                Circle()
                                    .fill(DesignTokens.gradient(for: app.accentHex))
                                    .frame(width: 20, height: 20)
                                Image(systemName: "chevron.right")
                                    .font(.caption)
                                    .foregroundStyle(.tertiary)
                            }
                        }

                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 10) {
                                ForEach(DesignTokens.iconPresets, id: \.startHex) { preset in
                                    Button {
                                        app.accentHex = preset.startHex
                                    } label: {
                                        Circle()
                                            .fill(DesignTokens.gradient(for: preset.startHex))
                                            .frame(width: 26, height: 26)
                                            .overlay {
                                                if app.accentHex.lowercased() == preset.startHex.lowercased() {
                                                    Image(systemName: "checkmark")
                                                        .font(.system(size: 10, weight: .bold))
                                                        .foregroundStyle(.white)
                                                }
                                            }
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                            .padding(.vertical, 3)
                        }

                        Toggle("固定到底栏", isOn: $app.isPinned)
                    }

                    // 3. 应用锁与自动登录
                    Section("安全与登录") {
                        Toggle("应用锁", isOn: $app.requireLock)
                        Toggle("自动登录", isOn: $app.autoLoginEnabled)

                        if app.autoLoginEnabled {
                            TextField("账号", text: Binding(
                                get: { app.autoLoginUsername ?? "" },
                                set: { app.autoLoginUsername = $0.isEmpty ? nil : $0 }
                            ))
                            .textContentType(.username)
                            .keyboardType(.emailAddress)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()

                            SecureField("密码", text: $autoLoginPassword)
                                .textContentType(.password)
                                .onChange(of: autoLoginPassword) { _, newValue in
                                    AutoLoginCredentialStore.savePassword(newValue, for: app.id)
                                }

                            Toggle("填表后自动提交", isOn: $app.autoLoginAutoSubmit)
                            Toggle("填充前验证身份", isOn: $app.autoLoginRequireBiometrics)
                        }
                    }

                    // 4. 高级设置（全部技术项折叠收纳）
                    Section {
                        DisclosureGroup("高级设置", isExpanded: $showAdvanced) {
                            TextField("分类", text: $app.category)

                            TextField("局域网备用地址（可选）", text: Binding(
                                get: { app.lanURL ?? "" },
                                set: { app.lanURL = $0.isEmpty ? nil : $0 }
                            ))
                            .keyboardType(.URL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()

                            TextField("网络图标地址（可选）", text: Binding(
                                get: { app.iconURL ?? "" },
                                set: { app.iconURL = $0.isEmpty ? nil : $0 }
                            ))
                            .keyboardType(.URL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()

                            Picker("底部栏样式", selection: Binding(
                                get: { app.bottomBarStyle },
                                set: { app.bottomBarStyle = $0 }
                            )) {
                                ForEach(BottomBarStyle.allCases) { style in
                                    Text(style.displayName).tag(style)
                                }
                            }

                            Toggle("隐藏应用", isOn: $app.isHidden)
                            Toggle("边缘滑动返回", isOn: $app.edgeSwipeBack)
                            Toggle("免密直达", isOn: $app.enableSSOTicket)

                            Picker("页面主题", selection: Binding(
                                get: { app.darkFilterMode },
                                set: { app.darkFilterMode = $0 }
                            )) {
                                Text("原样").tag(WebDarkFilterMode.off)
                                Text("深色").tag(WebDarkFilterMode.smartDark)
                                Text("护眼").tag(WebDarkFilterMode.warmEyeCare)
                            }

                            Toggle("拦截广告", isOn: $app.adBlockEnabled)

                            TextField("自定义浏览器标识（留空默认）", text: Binding(
                                get: { app.userAgent ?? "" },
                                set: { app.userAgent = $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
                            ))
                            .font(.caption.monospaced())
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()

                            Toggle("网页能力桥", isOn: $app.enableBridge)
                            Toggle("信任自签证书", isOn: $app.allowInsecureTLS)

                            TextField("共享登录分组（可选）", text: Binding(
                                get: { app.ssoGroup ?? "" },
                                set: { app.ssoGroup = $0.isEmpty ? nil : $0 }
                            ))
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()

                            if app.autoLoginEnabled {
                                DisclosureGroup("自动登录页面元素选择器", isExpanded: $showAdvancedSelectors) {
                                    TextField("账号框选择器", text: Binding(
                                        get: { app.autoLoginUserSelector ?? "" },
                                        set: { app.autoLoginUserSelector = $0.isEmpty ? nil : $0 }
                                    ))
                                    .font(.caption.monospaced())
                                    .textInputAutocapitalization(.never)
                                    .autocorrectionDisabled()

                                    TextField("密码框选择器", text: Binding(
                                        get: { app.autoLoginPassSelector ?? "" },
                                        set: { app.autoLoginPassSelector = $0.isEmpty ? nil : $0 }
                                    ))
                                    .font(.caption.monospaced())
                                    .textInputAutocapitalization(.never)
                                    .autocorrectionDisabled()

                                    TextField("提交按钮选择器", text: Binding(
                                        get: { app.autoLoginSubmitSelector ?? "" },
                                        set: { app.autoLoginSubmitSelector = $0.isEmpty ? nil : $0 }
                                    ))
                                    .font(.caption.monospaced())
                                    .textInputAutocapitalization(.never)
                                    .autocorrectionDisabled()
                                }
                                .font(.caption)
                            }

                            // 离线包管理与回退
                            TextField("离线包下载地址（可选）", text: Binding(
                                get: { app.offlineZipURL ?? "" },
                                set: { app.offlineZipURL = $0.isEmpty ? nil : $0 }
                            ))
                            .keyboardType(.URL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()

                            if app.isOfflineInstalled, let key = app.offlineBundleKey {
                                let bytes = OfflineBundleManager.installedSizeBytes(bundleKey: key)
                                HStack {
                                    Label("已安装离线包", systemImage: "checkmark.seal.fill")
                                        .foregroundStyle(DesignTokens.runningMint)
                                        .font(.caption.bold())
                                    Spacer()
                                    Text(OfflineBundleManager.formattedSize(bytes: bytes))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }

                            if let zipURL = app.offlineZipURL, !zipURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                Button {
                                    Task { await updateOfflineBundle(from: zipURL) }
                                } label: {
                                    HStack {
                                        if isDownloadingZip { ProgressView().controlSize(.small) }
                                        Text(app.isOfflineInstalled ? "更新离线包" : "下载并安装离线包")
                                    }
                                }
                                .disabled(isDownloadingZip)
                            }

                            if canRollbackOfflineBundle, let key = app.offlineBundleKey {
                                Button {
                                    rollbackOfflineBundle(bundleKey: key)
                                } label: {
                                    Label("回退上一版本", systemImage: "arrow.uturn.backward.circle")
                                        .foregroundStyle(DesignTokens.warningAmber)
                                }
                            }

                            if let key = app.offlineBundleKey, app.isOfflineInstalled {
                                Button(role: .destructive) {
                                    OfflineBundleManager.removeBundle(bundleKey: key)
                                    app.offlineBundleKey = nil
                                    pool.closeInstance(app.id)
                                    zipNoticeError = false
                                    zipNotice = "已移除本地离线包"
                                } label: {
                                    Label("移除离线包", systemImage: "trash")
                                }
                            }

                            if let zipNotice {
                                Text(zipNotice)
                                    .font(.caption)
                                    .foregroundStyle(zipNoticeError ? DesignTokens.dangerCoral : DesignTokens.runningMint)
                            }

                            Button(role: .destructive) {
                                if !normalizedSSOGroup.isEmpty {
                                    confirmClearSandbox = true
                                } else {
                                    Task {
                                        await pool.clearSandboxData(for: app)
                                        clearedNotice = true
                                    }
                                }
                            } label: {
                                Label(
                                    normalizedSSOGroup.isEmpty ? "清空登录状态与缓存" : "清空「\(normalizedSSOGroup)」分组登录状态",
                                    systemImage: "trash.slash"
                                )
                            }

                            if clearedNotice {
                                Text("已清空登录状态与缓存")
                                    .font(.caption)
                                    .foregroundStyle(DesignTokens.runningMint)
                            }
                        }
                    }
                }
                .cloudGlassRow(theme: theme)
            }
            .cloudGlassForm(theme: theme)
            .navigationTitle("编辑应用")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") {
                        if app.autoLoginEnabled {
                            AutoLoginCredentialStore.savePassword(autoLoginPassword, for: app.id)
                        }
                        pool.autoLoginEngine.resetCooldown(for: app.id)
                        pool.closeInstance(app.id)
                        onSaved?()
                        dismiss()
                    }
                    .bold()
                }
            }
            .alert("确认清空共享登录状态？", isPresented: $confirmClearSandbox) {
                Button("取消", role: .cancel) {}
                Button("确认清空", role: .destructive) {
                    Task {
                        await pool.clearSandboxData(for: app)
                        clearedNotice = true
                    }
                }
            } message: {
                Text("当前应用属于「\(normalizedSSOGroup)」共享登录组，清空后将同步退出同组全部应用的登录状态。")
            }
            .onAppear {
                autoLoginPassword = AutoLoginCredentialStore.readPassword(for: app.id)
            }
            .sheet(isPresented: $showIconPicker) {
                IconPickerSheet(
                    symbolName: $app.symbolName,
                    accentHex: $app.accentHex,
                    iconURL: Binding(
                        get: { app.iconURL ?? "" },
                        set: { app.iconURL = $0.isEmpty ? nil : $0 }
                    )
                )
            }
        }
    }

    private func updateOfflineBundle(from zipURL: String) async {
        isDownloadingZip = true
        zipNotice = nil
        let key = app.offlineBundleKey ?? OfflineBundleManager.sanitizeKey(app.id)
        let auth = settings.webdavURL.isEmpty
            ? nil
            : WebDAVSyncService.basicAuthHeader(username: settings.webdavUsername, password: WebDAVCredentialStore.readPassword())

        do {
            let result = try await OfflineBundleManager.downloadAndInstall(
                from: zipURL,
                bundleKey: key,
                authHeader: auth,
                allowInsecureTLS: app.allowInsecureTLS || settings.webdavAllowInsecureTLS
            )
            app.offlineBundleKey = result.bundleKey
            app.entryURL = result.entryURL
            app.offlineSha256 = result.sha256
            pool.closeInstance(app.id)
            zipNoticeError = false
            zipNotice = "离线包已更新：\(result.fileCount) 个文件（\(OfflineBundleManager.formattedSize(bytes: result.totalBytes))）"
        } catch {
            zipNoticeError = true
            zipNotice = error.localizedDescription
        }
        isDownloadingZip = false
    }

    private func rollbackOfflineBundle(bundleKey: String) {
        do {
            let res = try OfflineBundleManager.rollbackBundle(bundleKey: bundleKey)
            app.entryURL = res.entryURL
            let currentVer = app.offlineVersion
            app.offlineVersion = app.previousOfflineVersion
            app.previousOfflineVersion = currentVer
            pool.closeInstance(app.id)
            zipNoticeError = false
            zipNotice = "已回退至上一版本（\(res.fileCount) 个文件）"
        } catch {
            zipNoticeError = true
            zipNotice = error.localizedDescription
        }
    }
}
