import SwiftUI
import UIKit

/// 管理员专属控制台（仅 role == "admin" 可见）
struct AdminUsersSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.cloudDockTheme) private var cloudTheme
    @ObservedObject var accountManager: CloudAccountManager
    var embeddedInNavigation: Bool = false

    @State private var users: [CloudServerUser] = []
    @State private var devices: [CloudServerDeviceDTO] = []
    @State private var serverCode: String = ""
    @State private var customCodeInput: String = ""
    @State private var showServerCode: Bool = false
    @State private var isLoading: Bool = false
    @State private var noticeText: String? = nil
    @State private var isErrorNotice: Bool = false
    @State private var showCreateSheet: Bool = false
    @State private var passwordResetTarget: CloudServerUser? = nil
    @State private var newPasswordInput: String = ""
    @State private var revealedUserIds: Set<String> = []
    @State private var confirmResetCode: Bool = false
    @State private var rotateKeyTarget: CloudServerUser? = nil
    @State private var deleteTarget: CloudServerUser? = nil

    private var highlightColor: Color {
        CloudThemePalette.highContrastIndigo(for: cloudTheme)
    }

    var body: some View {
        Group {
            if embeddedInNavigation {
                adminList
            } else {
                NavigationStack {
                    adminList
                }
            }
        }
    }

    private var adminList: some View {
        List {
            Group {
                if let noticeText {
                    Section {
                        Text(noticeText)
                            .font(.caption.bold())
                            .foregroundStyle(isErrorNotice ? DesignTokens.dangerCoral : DesignTokens.runningMint)
                    }
                }

                // 1. 服务端固定加密 Code
                Section {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("固定加密 Code")
                                .font(.subheadline.bold())
                            Spacer()
                            Button(showServerCode ? "隐藏" : "显示") {
                                showServerCode.toggle()
                            }
                            .font(.caption.bold())
                            .buttonStyle(.borderless)
                        }
                        Text(serverCode.isEmpty ? "加载中..." : (showServerCode ? serverCode : masked(serverCode)))
                            .font(.caption.monospaced())
                            .foregroundStyle(highlightColor)
                            .textSelection(.enabled)

                        HStack(spacing: 10) {
                            Button {
                                UIPasteboard.general.string = serverCode
                                showNotice("已复制服务端固定 Code", isError: false)
                            } label: {
                                Label("复制 Code", systemImage: "doc.on.doc")
                                    .font(.caption.bold())
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(serverCode.isEmpty)

                            Button {
                                confirmResetCode = true
                            } label: {
                                Label("随机重置", systemImage: "dice.fill")
                                    .font(.caption.bold())
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(DesignTokens.warningAmber)
                            .controlSize(.small)
                        }
                    }
                    .padding(.vertical, 4)

                    HStack(spacing: 8) {
                        TextField("自定义新 Code（至少 12 位）", text: $customCodeInput)
                            .font(.caption.monospaced())
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        Button("保存") {
                            Task { await saveCustomServerCode() }
                        }
                        .font(.caption.bold())
                        .buttonStyle(.bordered)
                        .disabled(customCodeInput.trimmingCharacters(in: .whitespaces).count < 12)
                    }
                } header: {
                    Text("服务端加密 Code")
                } footer: {
                    Text("外部应用推送消息或小组件时，结合此 Code 与用户 Key 做 AES-256-GCM 加密。")
                }

                // 2. 用户管理
                Section {
                    if isLoading && users.isEmpty {
                        HStack {
                            Spacer(); ProgressView("加载用户..."); Spacer()
                        }
                    } else {
                        ForEach(users) { user in
                            userRow(user)
                        }
                    }
                } header: {
                    Text("用户管理（\(users.count)）")
                }

                // 3. UDID 采集与已上报设备
                Section {
                    if let udidUrl = accountManager.endpoints?.udidPageURL {
                        Button {
                            UIPasteboard.general.string = udidUrl
                            showNotice("已复制 UDID 采集链接", isError: false)
                        } label: {
                            Label("复制 UDID 获取链接", systemImage: "iphone.gen3.radiowaves.left.and.right")
                        }
                    }
                    let udidDevices = devices.filter { !($0.udid ?? "").isEmpty }
                    if udidDevices.isEmpty {
                        Text("暂未收到成员上报的 UDID。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(udidDevices) { dev in
                            VStack(alignment: .leading, spacing: 4) {
                                HStack {
                                    Text(dev.deviceName).font(.subheadline.bold())
                                    Spacer()
                                    Text(dev.model ?? "").font(.caption2).foregroundStyle(.secondary)
                                }
                                HStack {
                                    Text(dev.udid ?? "")
                                        .font(.caption2.monospaced())
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                    Spacer()
                                    Button("复制") {
                                        UIPasteboard.general.string = dev.udid ?? ""
                                        showNotice("已复制 \(dev.deviceName) 的 UDID", isError: false)
                                    }
                                    .font(.caption2.bold())
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                }
                            }
                            .padding(.vertical, 2)
                        }
                    }
                } header: {
                    Text("签名 UDID 汇总（\(devices.filter { !($0.udid ?? "").isEmpty }.count)）")
                }
            }
            .cloudGlassRow(theme: cloudTheme)
        }
        .cloudGlassForm(theme: cloudTheme)
        .navigationTitle("管理员控制台")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if !embeddedInNavigation {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
            ToolbarItem(placement: .primaryAction) {
                Button { showCreateSheet = true } label: {
                    Label("新建用户", systemImage: "person.badge.plus")
                }
            }
        }
        .refreshable { await reloadAll() }
        .task { await reloadAll() }
        .sheet(isPresented: $showCreateSheet) {
            CreateUserFormSheet(accountManager: accountManager) { created in
                showNotice("已创建用户 @\(created.username)", isError: false)
                Task { await reloadAll() }
            }
        }
        .alert("确认随机重置服务端固定 Code？", isPresented: $confirmResetCode) {
            Button("取消", role: .cancel) {}
            Button("确认重置", role: .destructive) {
                Task { await randomResetServerCode() }
            }
        } message: {
            Text("重置后旧 Code 立即失效，外部系统须同步更新。")
        }
        .alert("确认重置用户 Key？", isPresented: Binding(
            get: { rotateKeyTarget != nil },
            set: { if !$0 { rotateKeyTarget = nil } }
        ), presenting: rotateKeyTarget) { user in
            Button("取消", role: .cancel) {}
            Button("确认重置", role: .destructive) {
                Task { await doRotateKey(for: user) }
            }
        } message: { user in
            Text("为用户 @\(user.username) 生成新的 userKey 后，旧密钥立即失效。")
        }
        .alert("重置用户登录密码", isPresented: Binding(
            get: { passwordResetTarget != nil },
            set: { if !$0 { passwordResetTarget = nil; newPasswordInput = "" } }
        ), presenting: passwordResetTarget) { user in
            SecureField("新密码（至少 6 位）", text: $newPasswordInput)
            Button("取消", role: .cancel) {}
            Button("确认修改") {
                let pwd = newPasswordInput
                Task { await doResetPassword(for: user, newPwd: pwd) }
            }
        } message: { user in
            Text("为用户 @\(user.username) 设置新密码")
        }
        .alert("确认删除用户？", isPresented: Binding(
            get: { deleteTarget != nil },
            set: { if !$0 { deleteTarget = nil } }
        ), presenting: deleteTarget) { user in
            Button("取消", role: .cancel) {}
            Button("彻底删除", role: .destructive) {
                Task { await doDeleteUser(user) }
            }
        } message: { user in
            Text("将删除账号 @\(user.username) 及名下私有配置，操作不可撤销。")
        }
    }

    private func userRow(_ user: CloudServerUser) -> some View {
        let key = user.pushKey ?? ""
        let isRevealed = revealedUserIds.contains(user.id)
        let isSelf = user.id == accountManager.currentUser?.id

        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(user.displayName).font(.subheadline.bold())
                        Text(user.role == "admin" ? "管理员" : "成员")
                            .font(.caption2.bold())
                            .padding(.horizontal, 6).padding(.vertical, 1.5)
                            .background(highlightColor.opacity(0.18), in: Capsule())
                            .foregroundStyle(highlightColor)
                        Text(user.isActive ? "正常" : "已禁用")
                            .font(.caption2.bold())
                            .padding(.horizontal, 6).padding(.vertical, 1.5)
                            .background((user.isActive ? DesignTokens.runningMint : DesignTokens.dangerCoral).opacity(0.18), in: Capsule())
                            .foregroundStyle(user.isActive ? DesignTokens.runningMint : DesignTokens.dangerCoral)
                    }
                    Text("@\(user.username)").font(.caption).foregroundStyle(.secondary)
                }

                Spacer()

                // 高危操作统一收纳进右上角 Menu，杜绝误触
                Menu {
                    if !key.isEmpty {
                        Button {
                            if isRevealed { revealedUserIds.remove(user.id) } else { revealedUserIds.insert(user.id) }
                        } label: {
                            Label(isRevealed ? "隐藏 Key" : "显示 Key", systemImage: isRevealed ? "eye.slash" : "eye")
                        }
                        Button {
                            UIPasteboard.general.string = key
                            showNotice("已复制 @\(user.username) 的 Key", isError: false)
                        } label: {
                            Label("复制 Key", systemImage: "doc.on.doc")
                        }
                        Divider()
                    }

                    Button {
                        newPasswordInput = ""
                        passwordResetTarget = user
                    } label: {
                        Label("修改登录密码", systemImage: "key.fill")
                    }

                    Button {
                        rotateKeyTarget = user
                    } label: {
                        Label("重置用户 Key", systemImage: "arrow.triangle.2.circlepath")
                    }

                    if !isSelf {
                        Divider()
                        Button(role: user.isActive ? .destructive : nil) {
                            Task { await doToggleStatus(for: user) }
                        } label: {
                            Label(user.isActive ? "禁用账号" : "启用账号", systemImage: user.isActive ? "person.slash" : "person.badge.shield.checkmark")
                        }

                        Button(role: .destructive) {
                            deleteTarget = user
                        } label: {
                            Label("删除账号", systemImage: "trash")
                        }
                    }
                } label: {
                    Image(systemName: "ellipsis.circle.fill")
                        .font(.title3)
                        .foregroundStyle(highlightColor)
                        .padding(4)
                }
                .buttonStyle(.borderless)
            }

            if !key.isEmpty {
                HStack(spacing: 8) {
                    Text(isRevealed ? key : masked(key))
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                    Spacer()
                    Button("复制 Key") {
                        UIPasteboard.general.string = key
                        showNotice("已复制 @\(user.username) 的 Key", isError: false)
                    }
                    .font(.caption2.bold())
                    .buttonStyle(.borderless)
                    .foregroundStyle(highlightColor)
                }
            }
        }
        .padding(.vertical, 4)
    }

    private func masked(_ s: String) -> String {
        guard s.count > 12 else { return s }
        return "\(s.prefix(8))••••••••••••\(s.suffix(4))"
    }

    private func reloadAll() async {
        isLoading = true
        defer { isLoading = false }
        do {
            async let c = accountManager.fetchServerCode()
            async let u = accountManager.fetchAllUsers()
            async let d = accountManager.fetchAdminDevices()
            let (codeRes, usersRes, devRes) = try await (c, u, d)
            serverCode = codeRes.serverCode
            users = usersRes
            devices = devRes
        } catch {
            showNotice("加载失败：\(error.localizedDescription)", isError: true)
        }
    }

    private func randomResetServerCode() async {
        do {
            let res = try await accountManager.updateServerCode(random: true)
            serverCode = res.serverCode
            showServerCode = true
            UIPasteboard.general.string = res.serverCode
            showNotice("已重置固定 Code 并复制", isError: false)
        } catch {
            showNotice(error.localizedDescription, isError: true)
        }
    }

    private func saveCustomServerCode() async {
        do {
            let res = try await accountManager.updateServerCode(random: false, customCode: customCodeInput)
            serverCode = res.serverCode
            customCodeInput = ""
            showNotice("自定义 Code 已生效", isError: false)
        } catch {
            showNotice(error.localizedDescription, isError: true)
        }
    }

    private func doRotateKey(for user: CloudServerUser) async {
        do {
            let k = try await accountManager.rotateUserPushKey(userId: user.id)
            UIPasteboard.general.string = k
            revealedUserIds.insert(user.id)
            showNotice("已为 @\(user.username) 重置 Key 并复制", isError: false)
            await reloadAll()
        } catch {
            showNotice(error.localizedDescription, isError: true)
        }
    }

    private func doToggleStatus(for user: CloudServerUser) async {
        let next = user.isActive ? "disabled" : "active"
        do {
            _ = try await accountManager.updateUser(userId: user.id, status: next)
            showNotice(next == "disabled" ? "已禁用 @\(user.username)" : "已启用 @\(user.username)", isError: false)
            await reloadAll()
        } catch {
            showNotice(error.localizedDescription, isError: true)
        }
    }

    private func doResetPassword(for user: CloudServerUser, newPwd: String) async {
        guard newPwd.count >= 6 else { showNotice("密码至少 6 位", isError: true); return }
        do {
            _ = try await accountManager.updateUser(userId: user.id, newPassword: newPwd)
            showNotice("已重置 @\(user.username) 的密码", isError: false)
        } catch {
            showNotice(error.localizedDescription, isError: true)
        }
    }

    private func doDeleteUser(_ user: CloudServerUser) async {
        do {
            try await accountManager.deleteUser(userId: user.id)
            showNotice("已删除用户 @\(user.username)", isError: false)
            await reloadAll()
        } catch {
            showNotice(error.localizedDescription, isError: true)
        }
    }

    private func showNotice(_ text: String, isError: Bool) {
        isErrorNotice = isError
        noticeText = text
    }
}

private struct CreateUserFormSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.cloudDockTheme) private var cloudTheme
    @ObservedObject var accountManager: CloudAccountManager
    let onCreated: (CloudServerUser) -> Void

    @State private var username: String = ""
    @State private var displayName: String = ""
    @State private var password: String = ""
    @State private var role: String = "member"
    @State private var isSubmitting: Bool = false
    @State private var errorMsg: String? = nil

    var body: some View {
        NavigationStack {
            Form {
                Group {
                    Section("新建账号") {
                        TextField("用户名（至少 2 位）", text: $username)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        TextField("昵称（可选）", text: $displayName)
                        SecureField("初始密码（至少 6 位）", text: $password)
                        Picker("角色权限", selection: $role) {
                            Text("普通成员").tag("member")
                            Text("管理员").tag("admin")
                        }
                        .pickerStyle(.segmented)
                    }
                    if let errorMsg {
                        Section { Text(errorMsg).font(.caption).foregroundStyle(DesignTokens.dangerCoral) }
                    }
                }
                .cloudGlassRow(theme: cloudTheme)
            }
            .cloudGlassForm(theme: cloudTheme)
            .navigationTitle("新建用户")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("创建") { Task { await submit() } }
                        .bold()
                        .disabled(isSubmitting || username.trimmingCharacters(in: .whitespaces).count < 2 || password.count < 6)
                }
            }
        }
    }

    private func submit() async {
        isSubmitting = true
        errorMsg = nil
        defer { isSubmitting = false }
        do {
            let created = try await accountManager.createUser(
                username: username,
                displayName: displayName.isEmpty ? username : displayName,
                password: password,
                role: role
            )
            onCreated(created)
            dismiss()
        } catch {
            errorMsg = error.localizedDescription
        }
    }
}
