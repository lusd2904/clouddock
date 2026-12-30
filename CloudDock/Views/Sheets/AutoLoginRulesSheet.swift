import SwiftUI
import SwiftData

/// 在「设置 → 自动登录」集中维护多个网站的账号密码（加密云同步 + 本地 Keychain）
struct AutoLoginRulesSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    @Environment(\.cloudDockTheme) private var cloudTheme
    @Query(sort: \AutoLoginRule.createdAt, order: .reverse) private var rules: [AutoLoginRule]
    @ObservedObject var accountManager: CloudAccountManager
    var embeddedInNavigation: Bool = false
    let onChanged: () -> Void

    @State private var showAddForm: Bool = false
    @State private var editingRule: AutoLoginRule? = nil

    var body: some View {
        Group {
            if embeddedInNavigation {
                rulesList
            } else {
                NavigationStack {
                    rulesList
                }
            }
        }
    }

    private var rulesList: some View {
        List {
            Group {
                Section("已配置（\(rules.count)）") {
                    if rules.isEmpty {
                        VStack(spacing: 10) {
                            Text("暂无自动登录网站")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                            Button("添加网站") { showAddForm = true }
                                .buttonStyle(.borderedProminent)
                                .tint(cloudTheme.accentColor)
                                .controlSize(.small)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 16)
                    } else {
                        ForEach(rules) { rule in
                            let hasPwd = !AutoLoginCredentialStore.readPassword(for: rule.keychainAccountKey).isEmpty
                            HStack(spacing: 12) {
                                Image(systemName: rule.isEnabled ? "key.fill" : "key.slash")
                                    .foregroundStyle(rule.isEnabled ? CloudThemePalette.highContrastIndigo(for: cloudTheme) : .secondary)
                                    .frame(width: 24)
                                VStack(alignment: .leading, spacing: 3) {
                                    HStack(spacing: 6) {
                                        Text(rule.siteName)
                                            .font(.subheadline.bold())
                                        if !hasPwd {
                                            Text("待填密码")
                                                .font(.system(size: 10, weight: .bold))
                                                .padding(.horizontal, 6)
                                                .padding(.vertical, 1.5)
                                                .background(DesignTokens.warningAmber.opacity(0.18), in: Capsule())
                                                .foregroundStyle(DesignTokens.warningAmber)
                                        }
                                    }
                                    Text(rule.siteURL)
                                        .font(.caption.monospaced())
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                    Text(rule.username)
                                        .font(.caption2)
                                        .foregroundStyle(.tertiary)
                                }
                                Spacer()
                                Toggle("", isOn: Binding(
                                    get: { rule.isEnabled },
                                    set: { val in
                                        rule.isEnabled = val
                                        try? modelContext.save()
                                        onChanged()
                                        let pwd = AutoLoginCredentialStore.readPassword(for: rule.keychainAccountKey)
                                        Task {
                                            await accountManager.syncAutoLoginRule(
                                                id: rule.id,
                                                siteName: rule.siteName,
                                                siteURL: rule.siteURL,
                                                username: rule.username,
                                                password: pwd,
                                                autoSubmit: rule.autoSubmit,
                                                requireBiometrics: rule.requireBiometrics,
                                                isEnabled: val,
                                                userSelector: rule.userSelector,
                                                passSelector: rule.passSelector,
                                                submitSelector: rule.submitSelector
                                            )
                                        }
                                    }
                                ))
                                .labelsHidden()
                            }
                            .contentShape(Rectangle())
                            .onTapGesture { editingRule = rule }
                            .swipeActions(edge: .trailing) {
                                Button(role: .destructive) {
                                    let rid = rule.id
                                    let keyAccount = rule.keychainAccountKey
                                    AutoLoginCredentialStore.deletePassword(for: keyAccount)
                                    modelContext.delete(rule)
                                    try? modelContext.save()
                                    onChanged()
                                    Task { await accountManager.deleteAutoLoginRule(id: rid) }
                                } label: {
                                    Label("删除", systemImage: "trash")
                                }
                            }
                        }
                    }
                }
            }
            .cloudGlassRow(theme: cloudTheme)
        }
        .cloudGlassForm(theme: cloudTheme)
        .navigationTitle("自动登录")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if !embeddedInNavigation {
                ToolbarItem(placement: .cancellationAction) {
                    Button("完成") { dismiss() }.bold()
                }
            }
            ToolbarItem(placement: .primaryAction) {
                Button { showAddForm = true } label: {
                    Image(systemName: "plus")
                }
            }
        }
        .sheet(isPresented: $showAddForm) {
            AutoLoginRuleEditorSheet(existing: nil, accountManager: accountManager) {
                onChanged()
            }
        }
        .sheet(item: $editingRule) { rule in
            AutoLoginRuleEditorSheet(existing: rule, accountManager: accountManager) {
                onChanged()
            }
        }
    }
}

private struct AutoLoginRuleEditorSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    @Environment(\.cloudDockTheme) private var cloudTheme

    let existing: AutoLoginRule?
    @ObservedObject var accountManager: CloudAccountManager
    let onSaved: () -> Void

    @State private var siteName: String = ""
    @State private var siteURL: String = ""
    @State private var username: String = ""
    @State private var password: String = ""
    @State private var autoSubmit: Bool = true
    @State private var requireBiometrics: Bool = false
    @State private var showSelectors: Bool = false
    @State private var userSelector: String = ""
    @State private var passSelector: String = ""
    @State private var submitSelector: String = ""

    var body: some View {
        NavigationStack {
            Form {
                Group {
                    Section("网站") {
                        TextField("备注名", text: $siteName)
                        TextField("网址", text: $siteURL)
                            .keyboardType(.URL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }

                    Section("账号密码") {
                        TextField("账号", text: $username)
                            .textContentType(.username)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        SecureField("密码", text: $password)
                            .textContentType(.password)
                        Toggle("自动提交", isOn: $autoSubmit)
                        Toggle("面容验证", isOn: $requireBiometrics)
                    }

                    Section {
                        DisclosureGroup("选择器（可选）", isExpanded: $showSelectors) {
                            TextField("账号框", text: $userSelector)
                                .font(.caption.monospaced())
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                            TextField("密码框", text: $passSelector)
                                .font(.caption.monospaced())
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                            TextField("提交按钮", text: $submitSelector)
                                .font(.caption.monospaced())
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                        }
                        .font(.caption)
                    }
                }
                .cloudGlassRow(theme: cloudTheme)
            }
            .cloudGlassForm(theme: cloudTheme)
            .navigationTitle(existing == nil ? "添加网站" : "编辑网站")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { save() }
                        .bold()
                        .disabled(siteURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .onAppear {
                if let existing {
                    siteName = existing.siteName
                    siteURL = existing.siteURL
                    username = existing.username
                    password = AutoLoginCredentialStore.readPassword(for: existing.keychainAccountKey)
                    autoSubmit = existing.autoSubmit
                    requireBiometrics = existing.requireBiometrics
                    userSelector = existing.userSelector ?? ""
                    passSelector = existing.passSelector ?? ""
                    submitSelector = existing.submitSelector ?? ""
                }
            }
        }
    }

    private func save() {
        let normURL = MetadataFetcher.normalizeURLString(siteURL)
        let finalName = siteName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? (URL(string: normURL)?.host ?? normURL)
            : siteName.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalUser = username.trimmingCharacters(in: .whitespacesAndNewlines)
        let savedRuleId: String
        let savedEnabled: Bool

        if let existing {
            existing.siteName = finalName
            existing.siteURL = normURL
            existing.username = finalUser
            existing.autoSubmit = autoSubmit
            existing.requireBiometrics = requireBiometrics
            existing.userSelector = userSelector.isEmpty ? nil : userSelector
            existing.passSelector = passSelector.isEmpty ? nil : passSelector
            existing.submitSelector = submitSelector.isEmpty ? nil : submitSelector
            if !password.isEmpty {
                AutoLoginCredentialStore.savePassword(password, for: existing.keychainAccountKey)
            }
            savedRuleId = existing.id
            savedEnabled = existing.isEnabled
        } else {
            let rule = AutoLoginRule(
                siteName: finalName,
                siteURL: normURL,
                username: finalUser,
                autoSubmit: autoSubmit,
                requireBiometrics: requireBiometrics,
                userSelector: userSelector.isEmpty ? nil : userSelector,
                passSelector: passSelector.isEmpty ? nil : passSelector,
                submitSelector: submitSelector.isEmpty ? nil : submitSelector
            )
            modelContext.insert(rule)
            if !password.isEmpty {
                AutoLoginCredentialStore.savePassword(password, for: rule.keychainAccountKey)
            }
            savedRuleId = rule.id
            savedEnabled = rule.isEnabled
        }
        try? modelContext.save()
        onSaved()
        let pwdToSync = password
        let uSel = userSelector.isEmpty ? nil : userSelector
        let pSel = passSelector.isEmpty ? nil : passSelector
        let sSel = submitSelector.isEmpty ? nil : submitSelector
        Task {
            await accountManager.syncAutoLoginRule(
                id: savedRuleId,
                siteName: finalName,
                siteURL: normURL,
                username: finalUser,
                password: pwdToSync,
                autoSubmit: autoSubmit,
                requireBiometrics: requireBiometrics,
                isEnabled: savedEnabled,
                userSelector: uSel,
                passSelector: pSel,
                submitSelector: sSel
            )
        }
        dismiss()
    }
}
