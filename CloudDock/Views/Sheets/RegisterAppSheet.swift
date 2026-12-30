import SwiftData
import SwiftUI

struct RegisterAppSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    @Environment(\.cloudDockTheme) private var cloudTheme

    let existingApps: [CloudApp]
    @ObservedObject var settings: AppSettings
    var initialURL: String = ""
    var initialScannedCode: String? = nil
    var embeddedInNavigation: Bool = false
    var accountManager: CloudAccountManager? = nil
    var onSaved: (() -> Void)? = nil

    enum Mode: String, CaseIterable {
        case url = "网页"
        case nativePage = "原生页面"
        case zip = "离线包"
    }

    @State private var mode: Mode = .url

    // 1. 网页模式
    @State private var urlInput: String = ""
    @State private var lanURLInput: String = ""
    @State private var nameInput: String = ""
    @State private var subtitleInput: String = ""
    @State private var categoryInput: String = "工作台"
    @State private var iconURLInput: String = ""
    @State private var selectedSymbol: String = "cloud.fill"
    @State private var selectedHex: String = "#0284C7"
    @State private var bottomBarStyle: BottomBarStyle = .dock
    @State private var isPinned: Bool = false
    @State private var enableBridge: Bool = true
    @State private var allowInsecureTLS: Bool = false
    @State private var ssoGroup: String = ""
    @State private var showWebAdvanced: Bool = false

    // 自动登录字段
    @State private var autoLoginEnabled: Bool = false
    @State private var autoLoginUsername: String = ""
    @State private var autoLoginPassword: String = ""
    @State private var autoLoginAutoSubmit: Bool = true
    @State private var autoLoginRequireBiometrics: Bool = false

    // 2. 原生页面（可视化模板）
    @State private var selectedPresetIndex: Int = 0
    @State private var nativeNameInput: String = ""
    @State private var nativeSubtitleInput: String = ""
    @State private var nativeSubmitURL: String = ""
    @State private var nativePinned: Bool = false

    // 3. 离线包模式
    @State private var zipURLInput: String = ""
    @State private var zipAppName: String = ""
    @State private var zipUseWebDAVAuth: Bool = false
    @State private var zipAllowInsecureTLS: Bool = true

    @State private var showScanner: Bool = false
    @State private var showIconPicker: Bool = false
    @State private var isLoading: Bool = false
    @State private var feedbackMessage: String?
    @State private var isError: Bool = false

    private let categorySuggestions = ["工作台", "效率工具", "金融", "私有云", "离线应用"]
    private let nativePresets: [SDUIPageSchema] = SDUIPageSchema.presetSamples()

    private var selectedNativePreset: SDUIPageSchema {
        let idx = min(max(selectedPresetIndex, 0), max(nativePresets.count - 1, 0))
        return nativePresets[idx]
    }

    var body: some View {
        Group {
            if embeddedInNavigation {
                registerForm
            } else {
                NavigationStack {
                    registerForm
                }
            }
        }
    }

    private var registerForm: some View {
        Form {
            Group {
                Section {
                    Picker("添加方式", selection: $mode) {
                        ForEach(Mode.allCases, id: \.self) { m in
                            Text(m.rawValue).tag(m)
                        }
                    }
                    .pickerStyle(.segmented)
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
                }

                switch mode {
                case .url:
                    urlRegistrationSections
                case .nativePage:
                    nativePageSections
                case .zip:
                    zipRegistrationSections
                }

                if let msg = feedbackMessage {
                    Section {
                        Label(msg, systemImage: isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(isError ? DesignTokens.dangerCoral : DesignTokens.runningMint)
                    }
                }
            }
            .cloudGlassRow(theme: cloudTheme)
        }
        .cloudGlassForm(theme: cloudTheme)
        .navigationTitle("添加应用")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if !embeddedInNavigation {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
            }
            ToolbarItemGroup(placement: .confirmationAction) {
                Button {
                    showScanner = true
                } label: {
                    Image(systemName: "qrcode.viewfinder")
                }
                .accessibilityLabel("扫码添加")

                if mode == .url {
                    Button("保存") { saveDirectURLApp() }
                        .bold()
                        .disabled(urlInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                } else if mode == .nativePage {
                    Button("创建") {
                        Task { await createNativePageApp() }
                    }
                    .bold()
                    .disabled(isLoading)
                }
            }
        }
        .fullScreenCover(isPresented: $showScanner) {
            QRScannerSheet(title: "扫码添加应用") { code in
                handleScannedPayload(code)
            }
        }
        .sheet(isPresented: $showIconPicker) {
            IconPickerSheet(
                symbolName: $selectedSymbol,
                accentHex: $selectedHex,
                iconURL: $iconURLInput
            )
        }
        .onAppear {
            bottomBarStyle = settings.defaultBottomBarStyle
            applyNativePresetDefaults(index: 0)
            if !initialURL.isEmpty {
                urlInput = initialURL
            }
            if let scanned = initialScannedCode, !scanned.isEmpty {
                handleScannedPayload(scanned)
            }
        }
    }

    // MARK: - 1. 网页应用

    @ViewBuilder
    private var urlRegistrationSections: some View {
        Section("预览") {
            HStack(spacing: 14) {
                AppGlyphBox(
                    iconURL: iconURLInput.isEmpty ? nil : iconURLInput,
                    symbolName: selectedSymbol,
                    accentHex: selectedHex,
                    size: 54,
                    cornerRadius: 15
                )

                VStack(alignment: .leading, spacing: 3) {
                    Text(nameInput.isEmpty ? "新建网页应用" : nameInput)
                        .font(.headline)
                    Text(urlInput.isEmpty ? "输入网址，或点右上角扫码填充" : MetadataFetcher.normalizeURLString(urlInput))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .padding(.vertical, 4)
        }

        Section("网址与名称") {
            HStack {
                TextField("https://example.com", text: $urlInput)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()

                Button {
                    Task { await autoDetectMetadata() }
                } label: {
                    if isLoading {
                        ProgressView().controlSize(.small)
                    } else {
                        Text("识别")
                            .font(.caption.bold())
                    }
                }
                .buttonStyle(.bordered)
                .tint(cloudTheme.accentColor)
                .disabled(urlInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isLoading)
            }

            TextField("应用名称", text: $nameInput)
            TextField("简介（可选）", text: $subtitleInput)
        }

        Section("图标与外观") {
            Button {
                showIconPicker = true
            } label: {
                HStack {
                    Label("图标库", systemImage: "square.grid.3x3.fill")
                        .foregroundStyle(.primary)
                    Spacer()
                    Circle()
                        .fill(DesignTokens.gradient(for: selectedHex))
                        .frame(width: 20, height: 20)
                    Image(systemName: "chevron.right")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
            }

            colorPickerStrip
            Toggle("固定到底栏", isOn: $isPinned)
        }

        Section {
            DisclosureGroup("更多设置（自动登录与高级）", isExpanded: $showWebAdvanced) {
                categoryPickerStrip

                TextField("局域网备用地址（可选）", text: $lanURLInput)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()

                Picker("底部栏样式", selection: $bottomBarStyle) {
                    ForEach(BottomBarStyle.allCases) { style in
                        Text(style.displayName).tag(style)
                    }
                }

                Toggle("启用自动登录", isOn: $autoLoginEnabled)
                if autoLoginEnabled {
                    TextField("账号", text: $autoLoginUsername)
                        .textContentType(.username)
                        .keyboardType(.emailAddress)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    SecureField("密码", text: $autoLoginPassword)
                        .textContentType(.password)
                    Toggle("自动提交", isOn: $autoLoginAutoSubmit)
                    Toggle("填充前验证身份", isOn: $autoLoginRequireBiometrics)
                }

                Toggle("信任自签证书", isOn: $allowInsecureTLS)
                TextField("共享登录分组（可选）", text: $ssoGroup)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            }
        }
    }

    // MARK: - 2. 原生页面（可视化模板一键创建）

    @ViewBuilder
    private var nativePageSections: some View {
        Section("选择页面模板") {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    ForEach(Array(nativePresets.enumerated()), id: \.offset) { idx, preset in
                        let active = selectedPresetIndex == idx
                        let hex = preset.accentHex ?? "#0284C7"
                        let icon = preset.components.first(where: { $0.type == "header" })?.icon ?? "rectangle.3.group.fill"
                        Button {
                            withAnimation(.snappy(duration: 0.2)) {
                                selectedPresetIndex = idx
                                applyNativePresetDefaults(index: idx)
                            }
                        } label: {
                            VStack(alignment: .leading, spacing: 6) {
                                HStack {
                                    Image(systemName: icon)
                                        .font(.system(size: 16, weight: .bold))
                                        .foregroundStyle(active ? .white : Color(hex: hex))
                                    Spacer()
                                    if active {
                                        Image(systemName: "checkmark.circle.fill")
                                            .font(.caption)
                                            .foregroundStyle(.white)
                                    }
                                }
                                Text(preset.title ?? "原生页面")
                                    .font(.caption.bold())
                                    .foregroundStyle(active ? .white : .primary)
                                    .lineLimit(1)
                                Text(preset.subtitle ?? "开箱即用原生表单与图表")
                                    .font(.system(size: 10))
                                    .foregroundStyle(active ? .white.opacity(0.85) : .secondary)
                                    .lineLimit(2)
                            }
                            .padding(11)
                            .frame(width: 152, height: 92, alignment: .topLeading)
                            .background {
                                if active {
                                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                                        .fill(DesignTokens.gradient(for: hex))
                                } else {
                                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                                        .fill(.ultraThinMaterial)
                                }
                            }
                            .overlay(
                                RoundedRectangle(cornerRadius: 14, style: .continuous)
                                    .stroke(active ? Color.white.opacity(0.4) : Color.primary.opacity(0.08), lineWidth: 1)
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.vertical, 4)
            }
            .listRowInsets(EdgeInsets(top: 6, leading: 12, bottom: 6, trailing: 12))
        }

        Section("页面配置") {
            TextField("页面名称", text: $nativeNameInput)
            TextField("简介（可选）", text: $nativeSubtitleInput)
            TextField("表单提交接口（可选，留空本地记录）", text: $nativeSubmitURL)
                .keyboardType(.URL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            colorPickerStrip
            Toggle("固定到底栏", isOn: $nativePinned)
        }

        Section {
            Button {
                Task { await createNativePageApp() }
            } label: {
                HStack {
                    Spacer()
                    if isLoading { ProgressView().controlSize(.small) }
                    Text(isLoading ? "正在创建..." : "一键创建原生页面")
                        .bold()
                    Spacer()
                }
            }
            .disabled(isLoading)
        } footer: {
            Text("无需编写前端网页，打开即享原生图表、指标卡片与表单提交体验。")
        }
    }

    // MARK: - 3. 离线包

    @ViewBuilder
    private var zipRegistrationSections: some View {
        Section("离线压缩包") {
            TextField("https://example.com/app.zip", text: $zipURLInput)
                .keyboardType(.URL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            TextField("应用名称（留空自动取名）", text: $zipAppName)
            Toggle("使用备份账号鉴权", isOn: $zipUseWebDAVAuth)
            Toggle("信任自签证书", isOn: $zipAllowInsecureTLS)
        }

        Section("图标与颜色") {
            colorPickerStrip
            symbolPickerStrip
        }

        Section {
            Button {
                Task { await downloadAndRegisterZip() }
            } label: {
                HStack {
                    Spacer()
                    if isLoading { ProgressView().controlSize(.small) }
                    Text(isLoading ? "正在下载安装..." : "下载并安装离线应用")
                        .bold()
                    Spacer()
                }
            }
            .disabled(zipURLInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isLoading)
        }
    }

    // MARK: - 通用选择器条

    private var colorPickerStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(spacing: 10) {
                ForEach(DesignTokens.iconPresets, id: \.startHex) { preset in
                    Button {
                        selectedHex = preset.startHex
                    } label: {
                        Circle()
                            .fill(DesignTokens.gradient(for: preset.startHex))
                            .frame(width: 28, height: 28)
                            .overlay {
                                if selectedHex.lowercased() == preset.startHex.lowercased() {
                                    Image(systemName: "checkmark")
                                        .font(.system(size: 11, weight: .bold))
                                        .foregroundStyle(.white)
                                }
                            }
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.vertical, 4)
        }
    }

    private var symbolPickerStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(spacing: 10) {
                ForEach(DesignTokens.symbolPresets.prefix(36), id: \.self) { sym in
                    Button {
                        selectedSymbol = sym
                        iconURLInput = ""
                    } label: {
                        Image(systemName: sym)
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(selectedSymbol == sym ? .white : .primary)
                            .frame(width: 34, height: 34)
                            .background(
                                selectedSymbol == sym ? Color(hex: selectedHex) : Color.secondary.opacity(0.14),
                                in: RoundedRectangle(cornerRadius: 9, style: .continuous)
                            )
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.vertical, 4)
        }
    }

    private var categoryPickerStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(categorySuggestions, id: \.self) { cat in
                    Button(cat) { categoryInput = cat }
                        .font(.caption.bold())
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(
                            categoryInput == cat ? cloudTheme.accentColor : Color.secondary.opacity(0.14),
                            in: Capsule()
                        )
                        .foregroundStyle(categoryInput == cat ? .white : .primary)
                        .buttonStyle(.plain)
                }
            }
            .padding(.vertical, 2)
        }
    }

    // MARK: - 逻辑处理

    private func applyNativePresetDefaults(index: Int) {
        guard nativePresets.indices.contains(index) else { return }
        let preset = nativePresets[index]
        nativeNameInput = preset.title ?? "原生页面"
        nativeSubtitleInput = preset.subtitle ?? ""
        selectedHex = preset.accentHex ?? "#0284C7"
        selectedSymbol = preset.components.first(where: { $0.type == "header" })?.icon ?? "rectangle.3.group.fill"
    }

    private func handleScannedPayload(_ raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        if let url = URL(string: trimmed), url.scheme?.lowercased() == "clouddock",
           let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
           let target = components.queryItems?.first(where: { $0.name == "url" })?.value {
            handleScannedPayload(target)
            return
        }

        if trimmed.hasPrefix("{") || trimmed.hasPrefix("["), let data = trimmed.data(using: .utf8) {
            let decoder = JSONDecoder()
            if let single = try? decoder.decode(CloudAppManifest.self, from: data) {
                _ = RegistrySyncService.upsert(manifests: [single], sourceURL: nil, existingApps: existingApps, context: modelContext)
                onSaved?()
                dismiss()
                return
            }
            if let registry = try? decoder.decode(CloudRegistryManifest.self, from: data) {
                _ = RegistrySyncService.upsert(manifests: registry.apps, sourceURL: nil, existingApps: existingApps, context: modelContext)
                onSaved?()
                dismiss()
                return
            }
        }

        let lower = trimmed.lowercased()
        if lower.hasSuffix(".zip") {
            mode = .zip
            zipURLInput = trimmed
            zipAppName = (URL(string: trimmed)?.deletingPathExtension().lastPathComponent) ?? "离线应用"
            feedbackMessage = "已识别离线包地址"
            isError = false
        } else {
            mode = .url
            urlInput = trimmed
            Task { await autoDetectMetadata() }
        }
    }

    private func autoDetectMetadata() async {
        isLoading = true
        feedbackMessage = nil
        let meta = await MetadataFetcher.fetch(from: urlInput)
        if nameInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            nameInput = meta.title
        }
        if let icon = meta.iconURL {
            iconURLInput = icon
        }
        if let hex = meta.themeColor, hex.hasPrefix("#") {
            selectedHex = hex
        }
        isLoading = false
        isError = false
        feedbackMessage = "已识别「\(meta.title)」"
    }

    private func saveDirectURLApp() {
        let normalized = MetadataFetcher.normalizeURLString(urlInput)
        let finalName = nameInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let hostFallback = URL(string: normalized)?.host ?? "网页应用"
        let nextOrder = (existingApps.map(\.sortOrder).max() ?? -1) + 1

        let app = CloudApp(
            name: finalName.isEmpty ? hostFallback : finalName,
            subtitle: subtitleInput.trimmingCharacters(in: .whitespacesAndNewlines),
            entryURL: normalized,
            lanURL: lanURLInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : MetadataFetcher.normalizeURLString(lanURLInput),
            iconURL: iconURLInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : iconURLInput.trimmingCharacters(in: .whitespacesAndNewlines),
            symbolName: selectedSymbol,
            accentHex: selectedHex,
            category: categoryInput.isEmpty ? "工作台" : categoryInput,
            sortOrder: nextOrder,
            isPinned: isPinned,
            ssoGroup: ssoGroup.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : ssoGroup.trimmingCharacters(in: .whitespacesAndNewlines),
            bottomBarStyle: bottomBarStyle,
            enableBridge: enableBridge,
            allowInsecureTLS: allowInsecureTLS,
            autoLoginEnabled: autoLoginEnabled,
            autoLoginUsername: autoLoginUsername.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : autoLoginUsername.trimmingCharacters(in: .whitespacesAndNewlines),
            autoLoginAutoSubmit: autoLoginAutoSubmit,
            autoLoginRequireBiometrics: autoLoginRequireBiometrics
        )

        if autoLoginEnabled && !autoLoginPassword.isEmpty {
            AutoLoginCredentialStore.savePassword(autoLoginPassword, for: app.id)
        }

        modelContext.insert(app)
        try? modelContext.save()
        onSaved?()
        dismiss()
    }

    private func createNativePageApp() async {
        isLoading = true
        feedbackMessage = nil
        defer { isLoading = false }

        var page = selectedNativePreset
        let cleanName = nativeNameInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalName = cleanName.isEmpty ? (page.title ?? "原生页面") : cleanName
        let cleanSub = nativeSubtitleInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanSubmit = nativeSubmitURL.trimmingCharacters(in: .whitespacesAndNewlines)

        page.title = finalName
        page.subtitle = cleanSub
        page.accentHex = selectedHex
        if !cleanSubmit.isEmpty {
            page.submitUrl = MetadataFetcher.normalizeURLString(cleanSubmit)
        }

        let schemaJSON = page.toJSONString(pretty: false)
        let appId = "sdui.\(UUID().uuidString.prefix(8).lowercased())"
        let nextOrder = (existingApps.map(\.sortOrder).max() ?? -1) + 1

        let app = CloudApp(
            id: appId,
            name: finalName,
            subtitle: cleanSub,
            entryURL: "clouddock-sdui://\(appId)",
            symbolName: selectedSymbol,
            accentHex: selectedHex,
            category: "原生页面",
            sortOrder: nextOrder,
            isPinned: nativePinned,
            bottomBarStyle: bottomBarStyle,
            appKind: .sdui,
            sduiSchemaJSON: schemaJSON
        )

        modelContext.insert(app)
        try? modelContext.save()

        if let accountManager, accountManager.isLoggedIn {
            _ = try? await accountManager.saveSDUIApp(
                id: app.id,
                name: app.name,
                subtitle: app.subtitle,
                symbol: app.symbolName,
                themeColor: app.accentHex,
                category: app.category,
                pinned: app.isPinned,
                sduiSchemaJSON: schemaJSON
            )
        }

        onSaved?()
        isError = false
        feedbackMessage = "已创建「\(finalName)」"
        dismiss()
    }

    private func downloadAndRegisterZip() async {
        isLoading = true
        feedbackMessage = nil
        let normalized = MetadataFetcher.normalizeURLString(zipURLInput)
        let inferredName = URL(string: normalized)?.deletingPathExtension().lastPathComponent.removingPercentEncoding ?? "离线应用"
        let finalName = zipAppName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? inferredName : zipAppName.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = OfflineBundleManager.sanitizeKey(finalName)

        let authHeader: String? = zipUseWebDAVAuth
            ? WebDAVSyncService.basicAuthHeader(username: settings.webdavUsername, password: WebDAVCredentialStore.readPassword())
            : nil

        do {
            let result = try await OfflineBundleManager.downloadAndInstall(
                from: normalized,
                bundleKey: key,
                authHeader: authHeader,
                allowInsecureTLS: zipAllowInsecureTLS
            )

            let nextOrder = (existingApps.map(\.sortOrder).max() ?? -1) + 1
            let appId = "offline.\(result.bundleKey)"
            if let existing = existingApps.first(where: { $0.id == appId || $0.offlineBundleKey == result.bundleKey }) {
                existing.name = finalName
                existing.entryURL = result.entryURL
                existing.offlineZipURL = normalized
                existing.offlineBundleKey = result.bundleKey
                existing.offlineSha256 = result.sha256
                existing.offlineVersion = ISO8601DateFormatter().string(from: Date())
                existing.appKind = .miniapp
            } else {
                let app = CloudApp(
                    id: appId,
                    name: finalName,
                    subtitle: "离线应用 · \(result.fileCount) 个文件",
                    entryURL: result.entryURL,
                    symbolName: selectedSymbol == "cloud.fill" ? "shippingbox.fill" : selectedSymbol,
                    accentHex: selectedHex,
                    category: "离线应用",
                    sortOrder: nextOrder,
                    isPinned: false,
                    bottomBarStyle: bottomBarStyle,
                    enableBridge: true,
                    allowInsecureTLS: zipAllowInsecureTLS,
                    offlineZipURL: normalized,
                    offlineBundleKey: result.bundleKey,
                    offlineVersion: "1.0",
                    appKind: .miniapp,
                    offlineSha256: result.sha256
                )
                modelContext.insert(app)
            }
            try? modelContext.save()
            onSaved?()
            isLoading = false
            isError = false
            feedbackMessage = "安装完成：\(result.fileCount) 个文件"
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { dismiss() }
        } catch {
            isLoading = false
            isError = true
            feedbackMessage = error.localizedDescription
        }
    }
}
