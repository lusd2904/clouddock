import SwiftUI
import UIKit

/// 圈子共享应用市场（浏览分类 · 权限审查 · 一键安装到桌面 · 分享自己的应用/小组件给成员）
struct CircleStoreSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.cloudDockTheme) private var cloudTheme

    let apps: [CloudApp]
    let widgets: [CloudWidget]
    @ObservedObject var accountManager: CloudAccountManager
    var embeddedInNavigation: Bool = false
    let onInstalledSync: () async -> Void
    let onToast: (String) -> Void

    @State private var packages: [StorePackageDTO] = []
    @State private var searchText: String = ""
    @State private var selectedCategory: String = "全部"
    @State private var isLoading: Bool = false
    @State private var loadError: String? = nil
    @State private var selectedPackage: StorePackageDTO? = nil
    @State private var installingId: String? = nil
    @State private var showPublishSheet: Bool = false

    private var categories: [String] {
        var list = ["全部", "原生页面", "离线应用", "网页应用"]
        let dynamic = Set(packages.compactMap(\.category).filter { !$0.isEmpty }).sorted()
        for c in dynamic where !list.contains(c) {
            list.append(c)
        }
        return list
    }

    private var filteredPackages: [StorePackageDTO] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return packages.filter { pkg in
            let catMatch: Bool = {
                switch selectedCategory {
                case "全部": return true
                case "原生页面": return pkg.appKind == CloudAppKind.sdui.rawValue
                case "离线应用": return pkg.appKind == CloudAppKind.miniapp.rawValue
                case "网页应用": return pkg.appKind == CloudAppKind.web.rawValue
                default: return pkg.category == selectedCategory
                }
            }()
            guard catMatch else { return false }
            guard !q.isEmpty else { return true }
            return pkg.name.lowercased().contains(q)
                || (pkg.subtitle ?? "").lowercased().contains(q)
                || (pkg.description ?? "").lowercased().contains(q)
                || (pkg.author ?? "").lowercased().contains(q)
        }
    }

    var body: some View {
        Group {
            if embeddedInNavigation {
                storeBody
            } else {
                NavigationStack {
                    storeBody
                }
            }
        }
    }

    private var storeBody: some View {
        VStack(spacing: 0) {
            // 搜索栏 + 分类筛选
            VStack(spacing: 10) {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(.secondary)
                    TextField("搜索应用名称或简介...", text: $searchText)
                        .font(.subheadline)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    if !searchText.isEmpty {
                        Button { searchText = "" } label: {
                            Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(Color.primary.opacity(0.08), lineWidth: 0.8)
                )

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(categories, id: \.self) { cat in
                            let active = selectedCategory == cat
                            Button {
                                withAnimation(.snappy) { selectedCategory = cat }
                            } label: {
                                Text(cat)
                                    .font(.caption.bold())
                                    .foregroundStyle(active ? .white : .primary)
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 6)
                                    .background {
                                        if active {
                                            Capsule().fill(cloudTheme.primaryButtonGradient)
                                        } else {
                                            Capsule().fill(.ultraThinMaterial)
                                        }
                                    }
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 10)
            .padding(.bottom, 8)

            if isLoading && packages.isEmpty {
                Spacer()
                ProgressView("正在加载应用市场...")
                Spacer()
            } else if !accountManager.isLoggedIn {
                Spacer()
                VStack(spacing: 10) {
                    Image(systemName: "bag.fill")
                        .font(.system(size: 38, weight: .light))
                        .foregroundStyle(cloudTheme.accentColor)
                    Text("登录后浏览成员分享的应用")
                        .font(.subheadline.bold())
                    Text("请先在设置顶部登录你的账号，即可浏览、安装或分享应用。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 28)
                }
                Spacer()
            } else if filteredPackages.isEmpty {
                Spacer()
                VStack(spacing: 10) {
                    Image(systemName: "square.stack.3d.up")
                        .font(.system(size: 38, weight: .light))
                        .foregroundStyle(.secondary)
                    Text(loadError ?? (searchText.isEmpty ? "市场暂无共享应用" : "没有找到匹配的应用"))
                        .font(.subheadline.bold())
                        .foregroundStyle(.secondary)
                    if searchText.isEmpty {
                        Button("分享我的第一个应用") {
                            showPublishSheet = true
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(cloudTheme.accentColor)
                        .controlSize(.small)
                    }
                }
                .padding(.horizontal, 24)
                Spacer()
            } else {
                ScrollView {
                    LazyVStack(spacing: 10) {
                        ForEach(filteredPackages) { pkg in
                            packageCard(pkg)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                }
                .refreshable {
                    await reloadPackages()
                }
            }
        }
        .cloudGlassForm(theme: cloudTheme)
        .navigationTitle("应用市场")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if !embeddedInNavigation {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
            if accountManager.isLoggedIn {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        showPublishSheet = true
                    } label: {
                        Image(systemName: "plus")
                    }
                    .accessibilityLabel("发布应用到市场")
                }
            }
        }
        .task {
            await reloadPackages()
        }
        .sheet(item: $selectedPackage) { pkg in
            StorePackageDetailSheet(
                package: pkg,
                isInstalling: installingId == pkg.id,
                onInstall: {
                    Task { await installPackage(pkg) }
                }
            )
        }
        .sheet(isPresented: $showPublishSheet) {
            PublishStorePackageSheet(
                apps: apps.filter { !$0.isSystemApp },
                widgets: widgets,
                accountManager: accountManager
            ) { msg in
                onToast(msg)
                Task { await reloadPackages() }
            }
        }
    }

    private func packageCard(_ pkg: StorePackageDTO) -> some View {
        let hex = pkg.accentHex ?? "#0284C7"
        let isInstalling = installingId == pkg.id
        return HStack(spacing: 12) {
            Button {
                selectedPackage = pkg
            } label: {
                HStack(spacing: 12) {
                    AppGlyphBox(
                        iconURL: pkg.iconUrl,
                        symbolName: pkg.symbol ?? kindDefaultIcon(pkg.appKind),
                        accentHex: hex,
                        size: 48,
                        cornerRadius: 13
                    )

                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Text(pkg.name)
                                .font(.subheadline.bold())
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            Text("v\(pkg.version)")
                                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                        Text(pkg.subtitle?.isEmpty == false ? pkg.subtitle! : (pkg.description ?? kindLabel(pkg.appKind)))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                        HStack(spacing: 6) {
                            Text(kindLabel(pkg.appKind))
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(Color(hex: hex))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1.5)
                                .background(Color(hex: hex).opacity(0.14), in: Capsule())
                            if let author = pkg.author, !author.isEmpty {
                                Text(author)
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                            }
                            Text("· \(pkg.installCount) 次安装")
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Button {
                Task { await installPackage(pkg) }
            } label: {
                if isInstalling {
                    ProgressView()
                        .controlSize(.small)
                        .frame(width: 54, height: 30)
                } else {
                    Text("安装")
                        .font(.caption.bold())
                        .foregroundStyle(.white)
                        .frame(width: 54, height: 30)
                        .background(cloudTheme.accentColor, in: Capsule())
                }
            }
            .buttonStyle(.plain)
            .disabled(installingId != nil)
        }
        .padding(12)
        .background {
            DesignTokens.settingsRowBackground(for: cloudTheme)
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(DesignTokens.homeWidgetBorder(for: cloudTheme).opacity(0.65), lineWidth: 0.8)
        )
    }

    private func kindLabel(_ kind: String) -> String {
        switch kind {
        case CloudAppKind.sdui.rawValue: return "原生页面"
        case CloudAppKind.miniapp.rawValue: return "离线应用"
        default: return "网页应用"
        }
    }

    private func kindDefaultIcon(_ kind: String) -> String {
        switch kind {
        case CloudAppKind.sdui.rawValue: return "rectangle.3.group.fill"
        case CloudAppKind.miniapp.rawValue: return "shippingbox.fill"
        default: return "globe"
        }
    }

    private func reloadPackages() async {
        guard accountManager.isLoggedIn else { return }
        isLoading = true
        loadError = nil
        defer { isLoading = false }
        do {
            packages = try await accountManager.pullStorePackages()
        } catch {
            loadError = "加载失败：\(error.localizedDescription)"
        }
    }

    private func installPackage(_ pkg: StorePackageDTO) async {
        installingId = pkg.id
        defer { installingId = nil }
        do {
            _ = try await accountManager.installStorePackage(id: pkg.id)
            await onInstalledSync()
            selectedPackage = nil
            onToast("已安装「\(pkg.name)」到桌面")
            await reloadPackages()
        } catch {
            onToast("安装失败：\(error.localizedDescription)")
        }
    }
}

// MARK: - 应用详情与权限审查弹窗

private struct StorePackageDetailSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.cloudDockTheme) private var cloudTheme

    let package: StorePackageDTO
    let isInstalling: Bool
    let onInstall: () -> Void

    var body: some View {
        NavigationStack {
            List {
                Group {
                    Section {
                        HStack(spacing: 14) {
                            AppGlyphBox(
                                iconURL: package.iconUrl,
                                symbolName: package.symbol ?? "shippingbox.fill",
                                accentHex: package.accentHex ?? "#0284C7",
                                size: 60,
                                cornerRadius: 16
                            )
                            VStack(alignment: .leading, spacing: 4) {
                                Text(package.name)
                                    .font(.headline)
                                if let sub = package.subtitle, !sub.isEmpty {
                                    Text(sub)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                HStack(spacing: 8) {
                                    Text("版本 \(package.version)")
                                    if let author = package.author, !author.isEmpty {
                                        Text("· 分享者 \(author)")
                                    }
                                    if let bytes = package.sizeBytes, bytes > 0 {
                                        Text("· \(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))")
                                    }
                                }
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                            }
                        }
                        .padding(.vertical, 4)

                        Button {
                            onInstall()
                        } label: {
                            HStack {
                                Spacer()
                                if isInstalling { ProgressView().controlSize(.small) }
                                Text(isInstalling ? "正在安装..." : "安装到桌面")
                                    .bold()
                                Spacer()
                            }
                        }
                        .disabled(isInstalling)
                    }

                    if let desc = package.description, !desc.isEmpty {
                        Section("应用简介") {
                            Text(desc)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                    }

                    if let log = package.changelog, !log.isEmpty {
                        Section("版本说明") {
                            Text(log)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    Section("所需设备权限") {
                        if package.permissions.isEmpty {
                            Label("无需额外设备权限", systemImage: "checkmark.shield.fill")
                                .font(.subheadline)
                                .foregroundStyle(DesignTokens.runningMint)
                        } else {
                            ForEach(package.permissions, id: \.self) { permRaw in
                                let perm = CapabilityPermission(rawValue: permRaw)
                                HStack(spacing: 10) {
                                    Image(systemName: perm?.iconName ?? "lock.shield")
                                        .foregroundStyle(cloudTheme.accentColor)
                                        .frame(width: 22)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(perm?.title ?? permRaw)
                                            .font(.subheadline.weight(.medium))
                                        if let risk = perm?.riskDescription {
                                            Text(risk)
                                                .font(.caption2)
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                }
                                .padding(.vertical, 2)
                            }
                        }
                    }
                }
                .cloudGlassRow(theme: cloudTheme)
            }
            .cloudGlassForm(theme: cloudTheme)
            .navigationTitle("应用详情")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}

// MARK: - 发布已有应用 / 小组件到应用市场

private struct PublishStorePackageSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.cloudDockTheme) private var cloudTheme

    let apps: [CloudApp]
    let widgets: [CloudWidget]
    @ObservedObject var accountManager: CloudAccountManager
    let onPublished: (String) -> Void

    enum SourceType: String, CaseIterable {
        case app = "我的应用"
        case widget = "我的小组件"
    }

    @State private var sourceType: SourceType = .app
    @State private var selectedAppId: String = ""
    @State private var selectedWidgetId: String = ""
    @State private var name: String = ""
    @State private var subtitle: String = ""
    @State private var version: String = "1.0.0"
    @State private var category: String = "效率工具"
    @State private var changelog: String = "首次分享"
    @State private var isPublishing: Bool = false
    @State private var errorMsg: String? = nil

    var body: some View {
        NavigationStack {
            Form {
                Group {
                    Section {
                        Picker("分享来源", selection: $sourceType) {
                            ForEach(SourceType.allCases, id: \.self) { t in
                                Text(t.rawValue).tag(t)
                            }
                        }
                        .pickerStyle(.segmented)
                    }

                    Section("选择要分享的内容") {
                        if sourceType == .app {
                            if apps.isEmpty {
                                Text("暂无可分享的应用")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            } else {
                                Picker("选择应用", selection: $selectedAppId) {
                                    ForEach(apps) { app in
                                        Text(app.name).tag(app.id)
                                    }
                                }
                                .onChange(of: selectedAppId) { _, _ in prefillFromSelectedApp() }
                            }
                        } else {
                            if widgets.isEmpty {
                                Text("暂无可分享的小组件")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            } else {
                                Picker("选择小组件", selection: $selectedWidgetId) {
                                    ForEach(widgets) { w in
                                        Text(w.title).tag(w.id)
                                    }
                                }
                                .onChange(of: selectedWidgetId) { _, _ in prefillFromSelectedWidget() }
                            }
                        }
                    }

                    Section("展示信息") {
                        TextField("名称", text: $name)
                        TextField("简介", text: $subtitle)
                        TextField("版本号", text: $version)
                        TextField("分类", text: $category)
                        TextField("更新说明", text: $changelog)
                    }

                    if let errorMsg {
                        Section {
                            Text(errorMsg)
                                .font(.caption)
                                .foregroundStyle(DesignTokens.dangerCoral)
                        }
                    }
                }
                .cloudGlassRow(theme: cloudTheme)
            }
            .cloudGlassForm(theme: cloudTheme)
            .navigationTitle("分享到应用市场")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("发布") { Task { await publish() } }
                        .bold()
                        .disabled(isPublishing || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .onAppear {
                if let firstApp = apps.first {
                    selectedAppId = firstApp.id
                    prefillFromSelectedApp()
                }
                if let firstWidget = widgets.first {
                    selectedWidgetId = firstWidget.id
                }
            }
            .onChange(of: sourceType) { _, newType in
                if newType == .app {
                    prefillFromSelectedApp()
                } else {
                    prefillFromSelectedWidget()
                }
            }
        }
    }

    private func prefillFromSelectedApp() {
        guard let app = apps.first(where: { $0.id == selectedAppId }) else { return }
        name = app.name
        subtitle = app.subtitle
        category = app.category.isEmpty ? "效率工具" : app.category
    }

    private func prefillFromSelectedWidget() {
        guard let w = widgets.first(where: { $0.id == selectedWidgetId }) else { return }
        name = w.title
        subtitle = w.subtitle.isEmpty ? "共享桌面小组件" : w.subtitle
        category = "桌面小组件"
    }

    private func publish() async {
        isPublishing = true
        errorMsg = nil
        defer { isPublishing = false }

        var req = StorePackagePublishRequest(
            name: name.trimmingCharacters(in: .whitespacesAndNewlines),
            subtitle: subtitle.trimmingCharacters(in: .whitespacesAndNewlines),
            description: subtitle.trimmingCharacters(in: .whitespacesAndNewlines),
            version: version.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "1.0.0" : version.trimmingCharacters(in: .whitespacesAndNewlines),
            category: category.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "效率工具" : category,
            changelog: changelog.trimmingCharacters(in: .whitespacesAndNewlines)
        )

        if sourceType == .app, let app = apps.first(where: { $0.id == selectedAppId }) {
            req.appKind = app.appKind.rawValue
            req.symbol = app.symbolName
            req.accentHex = app.accentHex
            req.entryUrl = app.entryURL
            req.zipUrl = app.offlineZipURL
            req.sha256 = app.offlineSha256
            req.sduiSchemaJSON = app.sduiSchemaJSON
            req.permissions = app.declaredPermissions
        } else if sourceType == .widget, let w = widgets.first(where: { $0.id == selectedWidgetId }) {
            // 将小组件包装为可一键安装的原生页面卡片
            let wrapped = SDUIPageSchema(
                title: w.title,
                subtitle: w.subtitle,
                accentHex: w.accentHex,
                components: [
                    SDUIComponent(type: "header", title: w.title, subtitle: w.subtitle, accentHex: w.accentHex, icon: w.iconSymbol),
                    SDUIComponent(type: "markdown", text: "由成员分享的桌面卡片模板。\n\n```json\n\(w.payloadJSON)\n```")
                ]
            )
            req.appKind = CloudAppKind.sdui.rawValue
            req.symbol = w.iconSymbol
            req.accentHex = w.accentHex
            req.sduiSchemaJSON = wrapped.toJSONString()
        }

        do {
            _ = try await accountManager.publishStorePackage(req)
            onPublished("已将「\(req.name)」分享到应用市场")
            dismiss()
        } catch {
            errorMsg = "发布失败：\(error.localizedDescription)"
        }
    }
}
