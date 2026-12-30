import PhotosUI
import SwiftUI
import UIKit

/// 自定义壁纸工作室 + 6 套高定动态桌面 AppIcon 切换中心
struct AppearanceStudioSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var settings: AppSettings
    var embeddedInNavigation: Bool = false
    let onToast: (String) -> Void

    @State private var selectedPhotoItem: PhotosPickerItem? = nil
    @State private var previewImage: UIImage? = nil
    @State private var isLoadingPhoto: Bool = false
    @State private var activeIconName: String? = nil

    private var theme: AppAppearanceMode { settings.appearanceMode }

    private struct AlternateIconOption: Identifiable {
        let id: String
        let title: String
        let iconName: String?
        let previewAsset: String
    }

    private static let iconOptions: [AlternateIconOption] = [
        AlternateIconOption(id: "default", title: "默认极夜", iconName: nil, previewAsset: "BrandIcon"),
        AlternateIconOption(id: "sky", title: "晴空云蓝", iconName: "AppIconSky", previewAsset: "IconPreviewSky"),
        AlternateIconOption(id: "sunset", title: "落日熔金", iconName: "AppIconSunset", previewAsset: "IconPreviewSunset"),
        AlternateIconOption(id: "crimson", title: "赤霞朱红", iconName: "AppIconCrimson", previewAsset: "IconPreviewCrimson"),
        AlternateIconOption(id: "titanium", title: "液态钛银", iconName: "AppIconTitanium", previewAsset: "IconPreviewTitanium"),
        AlternateIconOption(id: "obsidian", title: "极简暗曜", iconName: "AppIconObsidian", previewAsset: "IconPreviewObsidian")
    ]

    private let iconColumns = [
        GridItem(.flexible(), spacing: 12),
        GridItem(.flexible(), spacing: 12),
        GridItem(.flexible(), spacing: 12)
    ]

    var body: some View {
        Group {
            if embeddedInNavigation {
                studioForm
            } else {
                NavigationStack {
                    studioForm
                }
            }
        }
    }

    private var studioForm: some View {
        Form {
            Group {
                // 1. 自定义壁纸工作室
                Section("自定义桌面壁纸") {
                    wallpaperPreviewCard
                        .listRowInsets(EdgeInsets(top: 10, leading: 12, bottom: 10, trailing: 12))

                    PhotosPicker(selection: $selectedPhotoItem, matching: .images, photoLibrary: .shared()) {
                        HStack {
                            Label("从相册选择照片作为壁纸", systemImage: "photo.on.rectangle.angled")
                                .foregroundStyle(theme.accentColor)
                            Spacer()
                            if isLoadingPhoto {
                                ProgressView().controlSize(.small)
                            }
                        }
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("背景模糊度")
                                .font(.subheadline)
                            Spacer()
                            Text("\(Int(settings.wallpaperBlurRadius))")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        Slider(value: $settings.wallpaperBlurRadius, in: 0...24, step: 1)
                            .tint(theme.accentColor)
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("背景压暗度")
                                .font(.subheadline)
                            Spacer()
                            Text("\(Int(settings.wallpaperDimOpacity * 100))%")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        Slider(value: $settings.wallpaperDimOpacity, in: 0...0.65, step: 0.05)
                            .tint(theme.accentColor)
                    }

                    if !settings.customWallpaperPath.isEmpty {
                        Button(role: .destructive) {
                            settings.clearCustomWallpaper()
                            previewImage = nil
                            onToast("已恢复默认主题壁纸")
                        } label: {
                            Label("恢复默认主题壁纸", systemImage: "arrow.counterclockwise")
                        }
                    }
                }

                // 2. 6 套高定动态桌面 App Icon
                Section {
                    LazyVGrid(columns: iconColumns, spacing: 14) {
                        ForEach(Self.iconOptions) { option in
                            let selected = (activeIconName ?? "") == (option.iconName ?? "")
                            Button {
                                switchAppIcon(to: option)
                            } label: {
                                VStack(spacing: 6) {
                                    ZStack(alignment: .topTrailing) {
                                        Image(option.previewAsset)
                                            .resizable()
                                            .scaledToFill()
                                            .frame(width: 64, height: 64)
                                            .clipShape(RoundedRectangle(cornerRadius: 15, style: .continuous))
                                            .overlay(
                                                RoundedRectangle(cornerRadius: 15, style: .continuous)
                                                    .stroke(selected ? theme.accentColor : Color.primary.opacity(0.12), lineWidth: selected ? 2.5 : 0.8)
                                            )
                                            .shadow(color: Color.black.opacity(0.16), radius: 5, y: 3)

                                        if selected {
                                            Image(systemName: "checkmark.circle.fill")
                                                .font(.system(size: 16, weight: .bold))
                                                .foregroundStyle(.white, theme.accentColor)
                                                .offset(x: 4, y: -4)
                                        }
                                    }

                                    Text(option.title)
                                        .font(.caption2.bold())
                                        .foregroundStyle(selected ? theme.accentColor : .primary)
                                        .lineLimit(1)
                                }
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 4)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.vertical, 6)
                } header: {
                    Text("高定桌面图标（6 套）")
                } footer: {
                    Text("点击任意图标即可即时切换 iOS 主屏幕上的云壳 App 图标。")
                }
            }
            .cloudGlassRow(theme: theme)
        }
        .cloudGlassForm(theme: theme)
        .navigationTitle("壁纸与图标")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if !embeddedInNavigation {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }.bold()
                }
            }
        }
        .onAppear {
            loadCurrentWallpaperPreview()
            activeIconName = UIApplication.shared.alternateIconName
                ?? (settings.currentAppIconName.isEmpty ? nil : settings.currentAppIconName)
        }
        .onChange(of: selectedPhotoItem) { _, newItem in
            guard let newItem else { return }
            Task { await handlePickedPhoto(newItem) }
        }
    }

    private var wallpaperPreviewCard: some View {
        ZStack {
            if let previewImage {
                Image(uiImage: previewImage)
                    .resizable()
                    .scaledToFill()
                    .frame(height: 168)
                    .clipped()
                    .blur(radius: settings.wallpaperBlurRadius * 0.5)
                    .scaleEffect(settings.wallpaperBlurRadius > 0 ? 1.06 : 1.0)
            } else {
                CyberNexusBackground(theme: theme, showCyberParticles: false)
                    .frame(height: 168)
                    .blur(radius: settings.wallpaperBlurRadius * 0.4)
            }

            Color.black.opacity(settings.wallpaperDimOpacity)

            VStack(spacing: 6) {
                Text("09:41")
                    .font(.system(size: 32, weight: .bold, design: .rounded))
                    .foregroundStyle(.white)
                    .shadow(color: .black.opacity(0.35), radius: 6, y: 2)
                Text(previewImage == nil ? "当前使用「\(theme.displayName)」主题壁纸" : "自定义相册壁纸实时预览")
                    .font(.caption.bold())
                    .foregroundStyle(.white.opacity(0.92))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 4)
                    .background(.ultraThinMaterial, in: Capsule())
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: 168)
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .stroke(Color.white.opacity(0.28), lineWidth: 1)
        )
    }

    private func loadCurrentWallpaperPreview() {
        if let url = settings.customWallpaperURL,
           let data = try? Data(contentsOf: url),
           let img = UIImage(data: data) {
            previewImage = img
        } else {
            previewImage = nil
        }
    }

    private func handlePickedPhoto(_ item: PhotosPickerItem) async {
        isLoadingPhoto = true
        defer { isLoadingPhoto = false }
        do {
            guard let data = try await item.loadTransferable(type: Data.self),
                  let uiImage = UIImage(data: data) else {
                onToast("读取相册图片失败")
                return
            }
            // 适度压缩至高清 JPEG，兼顾桌面清晰度与首屏解码流畅度
            let jpegData = uiImage.jpegData(compressionQuality: 0.86) ?? data
            _ = try settings.saveCustomWallpaperData(jpegData, ext: "jpg")
            previewImage = uiImage
            onToast("自定义壁纸已生效")
        } catch {
            onToast("保存壁纸失败：\(error.localizedDescription)")
        }
    }

    private func switchAppIcon(to option: AlternateIconOption) {
        guard UIApplication.shared.supportsAlternateIcons else {
            onToast("当前设备不支持动态切换桌面图标")
            return
        }
        UIApplication.shared.setAlternateIconName(option.iconName) { error in
            Task { @MainActor in
                if let error {
                    onToast("切换图标失败：\(error.localizedDescription)")
                } else {
                    activeIconName = option.iconName
                    settings.currentAppIconName = option.iconName ?? ""
                    if settings.enableHaptics {
                        UINotificationFeedbackGenerator().notificationOccurred(.success)
                    }
                    onToast("已切换桌面图标为「\(option.title)」")
                }
            }
        }
    }
}

// MARK: - 设置页推入的「FaceID 隐私锁与隐藏空间」配置子页

struct PrivacySettingsSubView: View {
    @ObservedObject var settings: AppSettings
    let onToast: (String) -> Void

    @ObservedObject private var privacyLock = PrivacyLockManager.shared
    @State private var passcodeInput: String = ""
    @State private var hasPasscode: Bool = false

    private var theme: AppAppearanceMode { settings.appearanceMode }

    private let timeoutOptions: [(label: String, seconds: Int)] = [
        ("立即锁定", 0),
        ("30 秒后", 30),
        ("1 分钟后", 60),
        ("5 分钟后", 300),
        ("15 分钟后", 900)
    ]

    var body: some View {
        Form {
            Group {
                Section {
                    Toggle("启动与返回时启用 \(privacyLock.biometryDisplayName) 隐私锁", isOn: $settings.globalPrivacyLockEnabled)

                    Picker("退后台自动重锁超时", selection: $settings.privacyLockTimeoutSeconds) {
                        ForEach(timeoutOptions, id: \.seconds) { opt in
                            Text(opt.label).tag(opt.seconds)
                        }
                    }

                    Toggle("多任务切换后台防偷窥遮罩", isOn: $settings.privacyCurtainEnabled)
                } header: {
                    Text("应用锁与防偷窥")
                } footer: {
                    Text("开启后退回多任务预览界面自动覆盖毛玻璃隐私遮罩；单应用也可在编辑页单独开启 FaceID 锁。")
                }

                Section {
                    TextField("搜索框唤起暗码（默认 #secret）", text: $settings.hiddenSpaceTriggerKeyword)
                        .font(.subheadline.monospaced())
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()

                    SecureField(hasPasscode ? "修改独立暗码（留空保持不变）" : "可选：独立二次校验暗码", text: $passcodeInput)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()

                    HStack(spacing: 10) {
                        Button("保存暗码") {
                            let clean = passcodeInput.trimmingCharacters(in: .whitespacesAndNewlines)
                            guard !clean.isEmpty else { return }
                            _ = SecurePreferencesStore.saveHiddenSpacePasscode(clean)
                            hasPasscode = true
                            passcodeInput = ""
                            onToast("已加密保存隐藏空间独立暗码")
                        }
                        .disabled(passcodeInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                        if hasPasscode {
                            Spacer()
                            Button("清除独立暗码", role: .destructive) {
                                _ = SecurePreferencesStore.saveHiddenSpacePasscode("")
                                hasPasscode = false
                                passcodeInput = ""
                                onToast("已清除独立暗码，将改用 \(privacyLock.biometryDisplayName) 解锁")
                            }
                            .buttonStyle(.borderless)
                        }
                    }

                    if privacyLock.isHiddenSpaceUnlocked {
                        Button(role: .destructive) {
                            privacyLock.lockHiddenSpace()
                            onToast("已立即锁定隐藏空间")
                        } label: {
                            Label("立即锁定隐藏空间", systemImage: "lock.fill")
                        }
                    } else {
                        Button {
                            Task {
                                let ok = await privacyLock.unlockHiddenSpace()
                                onToast(ok ? "隐藏空间已解锁" : (privacyLock.lastAuthError ?? "验证未通过"))
                            }
                        } label: {
                            Label("通过 \(privacyLock.biometryDisplayName) 临时解锁隐藏空间", systemImage: privacyLock.biometryIconName)
                        }
                    }
                } header: {
                    Text("私密隐藏空间")
                } footer: {
                    Text("被设为「隐藏到私密空间」的应用不会出现在桌面和普通搜索中；在桌面搜索框输入唤起暗码即可触发身份验证进入。")
                }
            }
            .cloudGlassRow(theme: theme)
        }
        .cloudGlassForm(theme: theme)
        .navigationTitle("应用锁")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            hasPasscode = !SecurePreferencesStore.readHiddenSpacePasscode().isEmpty
        }
    }
}
