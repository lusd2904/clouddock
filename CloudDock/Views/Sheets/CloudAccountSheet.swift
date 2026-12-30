import SwiftUI
import UIKit

/// 云端账户登录、修改密码、个人唯一密钥生成与云端备份页面
struct CloudAccountSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.cloudDockTheme) private var cloudTheme
    @ObservedObject var accountManager: CloudAccountManager
    @ObservedObject var settings: AppSettings
    let apps: [CloudApp]
    var embeddedInNavigation: Bool = false
    let onPullSyncNow: () async -> String

    @State private var serverURLInput: String = ""
    @State private var usernameInput: String = ""
    @State private var passwordInput: String = ""
    @State private var barkUrlInput: String = ""
    @State private var newPasswordInput: String = ""
    @State private var confirmPasswordInput: String = ""
    @State private var isChangingPassword: Bool = false
    @State private var showFullKey: Bool = false
    @State private var noticeText: String? = nil
    @State private var isErrorNotice: Bool = false
    @State private var confirmRotateKey: Bool = false

    var body: some View {
        Group {
            if embeddedInNavigation {
                accountForm
            } else {
                NavigationStack {
                    accountForm
                }
            }
        }
    }

    private var accountForm: some View {
        Form {
            Group {
                if let user = accountManager.currentUser, accountManager.isLoggedIn {
                    loggedInSections(user: user)
                } else {
                    loginSections
                }

                if let noticeText {
                    Section {
                        Text(noticeText)
                            .font(.caption.bold())
                            .foregroundStyle(isErrorNotice ? DesignTokens.dangerCoral : DesignTokens.runningMint)
                    }
                }
            }
            .cloudGlassRow(theme: cloudTheme)
        }
        .cloudGlassForm(theme: cloudTheme)
        .navigationTitle(accountManager.isLoggedIn ? "云端账户与密钥" : "登录云壳")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if !embeddedInNavigation {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }.bold()
                }
            }
        }
        .onAppear {
            serverURLInput = accountManager.serverURL.isEmpty ? CloudAccountManager.defaultConfiguredServerURL : accountManager.serverURL
            barkUrlInput = accountManager.currentUser?.barkUrl ?? ""
        }
        .alert("确认重新生成你的唯一 Key？", isPresented: $confirmRotateKey) {
            Button("取消", role: .cancel) {}
            Button("确认重置", role: .destructive) {
                Task { await doRotateKey() }
            }
        } message: {
            Text("重置后旧密钥立即失效，外部应用调用开放接口时需同步更新此 Key。")
        }
    }

    @ViewBuilder
    private var loginSections: some View {
        Section("服务器") {
            TextField("https://dock.example.com", text: $serverURLInput)
                .keyboardType(.URL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
        }

        Section("登录") {
            TextField("用户名", text: $usernameInput)
                .textContentType(.username)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()

            SecureField("密码", text: $passwordInput)
                .textContentType(.password)

            Button {
                Task { await submitLogin() }
            } label: {
                HStack {
                    if accountManager.isBusy { ProgressView().controlSize(.small) }
                    Text("登录").bold()
                }
                .frame(maxWidth: .infinity)
            }
            .disabled(accountManager.isBusy || serverURLInput.isEmpty || usernameInput.isEmpty || passwordInput.isEmpty)
        }
    }

    @ViewBuilder
    private func loggedInSections(user: CloudServerUser) -> some View {
        let roleColor = CloudThemePalette.highContrastIndigo(for: cloudTheme)

        Section {
            HStack(spacing: 12) {
                ZStack {
                    Circle()
                        .fill(DesignTokens.nexusPrimaryGradient)
                        .frame(width: 46, height: 46)
                    Text(String(user.displayName.prefix(1)))
                        .font(.title3.bold())
                        .foregroundStyle(.white)
                }
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(user.displayName).font(.headline)
                        Text(user.role == "admin" ? "管理员" : "成员")
                            .font(.caption2.bold())
                            .padding(.horizontal, 7).padding(.vertical, 2)
                            .background(roleColor.opacity(0.18), in: Capsule())
                            .foregroundStyle(roleColor)
                    }
                    Text("@\(user.username) · \(accountManager.normalizedBaseURL)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                HStack(spacing: 4) {
                    Circle()
                        .fill(accountManager.isStreamConnected ? DesignTokens.runningMint : DesignTokens.warningAmber)
                        .frame(width: 8, height: 8)
                    Text(accountManager.isStreamConnected ? "在线" : "重连")
                        .font(.caption2.bold())
                        .foregroundStyle(accountManager.isStreamConnected ? DesignTokens.runningMint : DesignTokens.warningAmber)
                }
            }
            .padding(.vertical, 4)
        }

        Section("个人密钥") {
            let key = user.pushKey ?? ""
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("userKey")
                        .font(.subheadline.bold())
                    Spacer()
                    Button(showFullKey ? "隐藏" : "显示") {
                        showFullKey.toggle()
                    }
                    .font(.caption.bold())
                    .buttonStyle(.borderless)
                }
                Text(showFullKey ? key : maskedKey(key))
                    .font(.caption.monospaced())
                    .textSelection(.enabled)
            }

            Button {
                UIPasteboard.general.string = key
                showNotice("已复制 Key", isError: false)
            } label: {
                Label("复制 Key", systemImage: "doc.on.doc")
            }

            Button(role: .destructive) {
                confirmRotateKey = true
            } label: {
                Label("重新生成 Key", systemImage: "arrow.triangle.2.circlepath")
            }
        }

        Section("云同步") {
            Button {
                Task {
                    let msg = await onPullSyncNow()
                    showNotice(msg, isError: false)
                }
            } label: {
                Label("立即拉取同步", systemImage: "arrow.down.circle")
            }

            Button {
                Task { await doUploadDesktop() }
            } label: {
                Label("备份桌面到云端", systemImage: "icloud.and.arrow.up")
            }

            if !accountManager.lastSyncText.isEmpty {
                LabeledContent("最近同步", value: accountManager.lastSyncText)
            }

            if let source = accountManager.endpoints?.sidestoreSourceURL, !source.isEmpty {
                Button {
                    UIPasteboard.general.string = source
                    showNotice("已复制 SideStore 源地址", isError: false)
                } label: {
                    Label("复制 SideStore 源", systemImage: "link")
                }
            }
        }

        Section("修改登录密码") {
            SecureField("新密码（至少 6 位）", text: $newPasswordInput)
                .textContentType(.newPassword)
            SecureField("确认新密码", text: $confirmPasswordInput)
                .textContentType(.newPassword)
            Button {
                Task { await doChangePassword() }
            } label: {
                HStack {
                    if isChangingPassword { ProgressView().controlSize(.small) }
                    Label("保存新密码", systemImage: "lock.rotation")
                }
            }
            .disabled(isChangingPassword || newPasswordInput.count < 6 || confirmPasswordInput.isEmpty)
        }

        Section("Bark 锁屏转发（可选）") {
            TextField("https://api.day.app/你的Key", text: $barkUrlInput)
                .keyboardType(.URL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button("保存转发地址") {
                Task { await saveBark() }
            }
        }

        Section {
            Button(role: .destructive) {
                accountManager.logout()
                showNotice("已退出云端账户", isError: false)
            } label: {
                Text("退出登录").frame(maxWidth: .infinity)
            }
        }
    }

    private func maskedKey(_ key: String) -> String {
        guard key.count > 12 else { return key }
        return "\(key.prefix(8))••••••••••••\(key.suffix(4))"
    }

    private func submitLogin() async {
        noticeText = nil
        do {
            try await accountManager.login(serverURL: serverURLInput, username: usernameInput, password: passwordInput)
            barkUrlInput = accountManager.currentUser?.barkUrl ?? ""
            let msg = await onPullSyncNow()
            showNotice("登录成功！\(msg)", isError: false)
        } catch {
            showNotice(error.localizedDescription, isError: true)
        }
    }

    private func doRotateKey() async {
        do {
            let newKey = try await accountManager.rotatePushKey()
            showNotice("已生成新 Key：\(maskedKey(newKey))", isError: false)
        } catch {
            showNotice(error.localizedDescription, isError: true)
        }
    }

    private func doUploadDesktop() async {
        do {
            let count = try await accountManager.uploadDesktopBackup(apps: apps, widgets: settings.enabledWidgetKeys)
            showNotice("已备份 \(count) 个应用至云端", isError: false)
        } catch {
            showNotice("备份失败：\(error.localizedDescription)", isError: true)
        }
    }

    private func doChangePassword() async {
        guard let user = accountManager.currentUser else { return }
        guard newPasswordInput.count >= 6 else {
            showNotice("新密码至少需要 6 位字符", isError: true)
            return
        }
        guard newPasswordInput == confirmPasswordInput else {
            showNotice("两次输入的新密码不一致", isError: true)
            return
        }
        isChangingPassword = true
        defer { isChangingPassword = false }
        do {
            try await accountManager.updateProfile(
                displayName: user.displayName,
                barkUrl: barkUrlInput,
                newPassword: newPasswordInput
            )
            newPasswordInput = ""
            confirmPasswordInput = ""
            showNotice("登录密码已修改", isError: false)
        } catch {
            showNotice("修改密码失败：\(error.localizedDescription)", isError: true)
        }
    }

    private func saveBark() async {
        guard let user = accountManager.currentUser else { return }
        do {
            try await accountManager.updateProfile(displayName: user.displayName, barkUrl: barkUrlInput)
            showNotice("Bark 转发配置已保存", isError: false)
        } catch {
            showNotice(error.localizedDescription, isError: true)
        }
    }

    private func showNotice(_ text: String, isError: Bool) {
        isErrorNotice = isError
        noticeText = text
    }
}
