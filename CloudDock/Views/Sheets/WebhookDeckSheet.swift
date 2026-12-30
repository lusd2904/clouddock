import SwiftData
import SwiftUI

/// 运维快捷指令面板（苹果「家庭」风格双列大磁贴 · 二次确认与 FaceID 防误触 · 服务端安全代发）
struct WebhookDeckSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    @Environment(\.cloudDockTheme) private var cloudTheme
    @Query(sort: \CloudWebhookAction.sortOrder) private var actions: [CloudWebhookAction]

    @ObservedObject var accountManager: CloudAccountManager
    var embeddedInNavigation: Bool = false
    let onToast: (String) -> Void

    @State private var showAddSheet: Bool = false
    @State private var editingAction: CloudWebhookAction? = nil
    @State private var confirmRunTarget: CloudWebhookAction? = nil
    @State private var pendingDeleteAction: CloudWebhookAction? = nil
    @State private var runningActionId: String? = nil
    @State private var lastResultPopup: ActionRunOutcome? = nil
    /// 存储服务端扩展元数据（生物识别开关、JSON 提取路径等）
    @State private var biometricsMap: [String: Bool] = [:]
    @State private var extractPathMap: [String: String] = [:]

    private struct ActionRunOutcome: Identifiable {
        let id = UUID()
        let actionName: String
        let ok: Bool
        let statusCode: Int?
        let summary: String
    }

    private let gridColumns = [
        GridItem(.flexible(), spacing: 12),
        GridItem(.flexible(), spacing: 12)
    ]

    var body: some View {
        Group {
            if embeddedInNavigation {
                deckBody
            } else {
                NavigationStack {
                    deckBody
                }
            }
        }
    }

    private var deckBody: some View {
        ScrollView {
            VStack(spacing: 14) {
                if let result = lastResultPopup {
                    resultBannerCard(result)
                }

                if actions.isEmpty {
                    VStack(spacing: 12) {
                        Image(systemName: "bolt.horizontal.circle.fill")
                            .font(.system(size: 42))
                            .foregroundStyle(cloudTheme.accentColor)
                            .padding(.top, 36)
                        Text("暂无快捷按钮")
                            .font(.headline)
                        Text("把常用接口操作封装成桌面磁贴，轻点即可安全触发执行。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 28)
                        Button("新增快捷按钮") { showAddSheet = true }
                            .buttonStyle(.borderedProminent)
                            .tint(cloudTheme.accentColor)
                            .padding(.top, 4)
                    }
                    .frame(maxWidth: .infinity)
                } else {
                    LazyVGrid(columns: gridColumns, spacing: 12) {
                        ForEach(actions) { action in
                            actionTile(action)
                        }
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
        .refreshable {
            await pullActionsFromCloud()
        }
        .cloudGlassForm(theme: cloudTheme)
        .navigationTitle("快捷按钮")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if !embeddedInNavigation {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
            ToolbarItem(placement: .primaryAction) {
                Button { showAddSheet = true } label: {
                    Image(systemName: "plus")
                }
            }
        }
        .task {
            await pullActionsFromCloud()
        }
        .sheet(isPresented: $showAddSheet) {
            WebhookActionEditorSheet(
                existing: nil,
                initialRequireBiometrics: false,
                initialExtractPath: "",
                accountManager: accountManager
            ) { savedId, reqBio, extPath in
                biometricsMap[savedId] = reqBio
                extractPathMap[savedId] = extPath
                onToast("已保存快捷指令")
            }
        }
        .sheet(item: $editingAction) { action in
            WebhookActionEditorSheet(
                existing: action,
                initialRequireBiometrics: biometricsMap[action.id] ?? false,
                initialExtractPath: extractPathMap[action.id] ?? "",
                accountManager: accountManager
            ) { savedId, reqBio, extPath in
                biometricsMap[savedId] = reqBio
                extractPathMap[savedId] = extPath
                onToast("已更新「\(action.name)」")
            }
        }
        .alert(
            "确认执行操作？",
            isPresented: Binding(
                get: { confirmRunTarget != nil },
                set: { if !$0 { confirmRunTarget = nil } }
            ),
            presenting: confirmRunTarget
        ) { action in
            Button("取消", role: .cancel) {}
            Button("立即执行") {
                Task { await executeAction(action) }
            }
        } message: { action in
            Text("将通过云端服务触发「\(action.name)」。")
        }
        .alert(
            "确认删除快捷按钮？",
            isPresented: Binding(
                get: { pendingDeleteAction != nil },
                set: { if !$0 { pendingDeleteAction = nil } }
            ),
            presenting: pendingDeleteAction
        ) { target in
            Button("取消", role: .cancel) {}
            Button("删除", role: .destructive) {
                deleteAction(target)
            }
        } message: { target in
            Text("删除后将移除「\(target.name)」。")
        }
    }

    private func actionTile(_ action: CloudWebhookAction) -> some View {
        let isRunning = runningActionId == action.id
        let needBio = biometricsMap[action.id] ?? false
        let accent = Color(hex: action.accentHex)

        return Button {
            if action.requireConfirm {
                confirmRunTarget = action
            } else {
                Task { await executeAction(action) }
            }
        } label: {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(DesignTokens.gradient(for: action.accentHex))
                            .frame(width: 40, height: 40)
                        if isRunning {
                            ProgressView()
                                .tint(.white)
                                .controlSize(.small)
                        } else {
                            Image(systemName: action.iconSymbol)
                                .font(.system(size: 18, weight: .bold))
                                .foregroundStyle(.white)
                        }
                    }

                    Spacer()

                    HStack(spacing: 4) {
                        if needBio {
                            Image(systemName: "faceid")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        Text(action.method)
                            .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                            .foregroundStyle(accent)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(accent.opacity(0.15), in: Capsule())
                    }
                }

                VStack(alignment: .leading, spacing: 3) {
                    Text(action.name)
                        .font(.subheadline.bold())
                        .foregroundStyle(.primary)
                        .lineLimit(1)

                    if !action.lastResultSummary.isEmpty {
                        Text(action.lastResultSummary)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    } else if !action.subtitle.isEmpty {
                        Text(action.subtitle)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    } else {
                        Text(URL(string: action.url)?.host ?? action.url)
                            .font(.caption2.monospaced())
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                    }
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, minHeight: 118, alignment: .topLeading)
            .background {
                DesignTokens.settingsRowBackground(for: cloudTheme)
                    .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
            }
            .overlay(
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .stroke(isRunning ? accent : DesignTokens.homeWidgetBorder(for: cloudTheme), lineWidth: isRunning ? 1.8 : 1)
            )
        }
        .buttonStyle(.plain)
        .disabled(runningActionId != nil)
        .contextMenu {
            Button {
                Task { await executeAction(action) }
            } label: {
                Label("立即执行", systemImage: "play.fill")
            }
            Button {
                editingAction = action
            } label: {
                Label("编辑指令", systemImage: "pencil")
            }
            Divider()
            Button(role: .destructive) {
                pendingDeleteAction = action
            } label: {
                Label("删除", systemImage: "trash")
            }
        }
    }

    private func resultBannerCard(_ result: ActionRunOutcome) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: result.ok ? "checkmark.circle.fill" : "xmark.octagon.fill")
                .font(.title3)
                .foregroundStyle(result.ok ? DesignTokens.runningMint : DesignTokens.dangerCoral)
            VStack(alignment: .leading, spacing: 3) {
                HStack {
                    Text(result.actionName).font(.subheadline.bold())
                    if let code = result.statusCode {
                        Text("HTTP \(code)")
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                    }
                }
                Text(result.summary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            Spacer()
            Button {
                withAnimation { lastResultPopup = nil }
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
        }
        .padding(12)
        .background {
            DesignTokens.settingsRowBackground(for: cloudTheme)
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke((result.ok ? DesignTokens.runningMint : DesignTokens.dangerCoral).opacity(0.45), lineWidth: 1)
        )
    }

    private func executeAction(_ action: CloudWebhookAction) async {
        if biometricsMap[action.id] == true {
            let passed = await PrivacyLockManager.shared.authenticateSensitiveAction(
                reason: "验证身份以执行快捷指令「\(action.name)」"
            )
            guard passed else {
                onToast("身份验证未通过，已取消执行")
                return
            }
        }

        runningActionId = action.id
        defer { runningActionId = nil }

        do {
            let res = try await accountManager.runAction(id: action.id)
            let summaryText = (res.summary?.isEmpty == false ? res.summary! : (res.error ?? (res.ok ? "执行成功" : "执行失败")))
            action.lastRunAt = Date()
            action.lastResultSummary = summaryText
            try? modelContext.save()

            withAnimation(.snappy) {
                lastResultPopup = ActionRunOutcome(
                    actionName: action.name,
                    ok: res.ok,
                    statusCode: res.statusCode,
                    summary: summaryText
                )
            }
            onToast(res.ok ? "「\(action.name)」：\(summaryText)" : "执行失败：\(summaryText)")
        } catch {
            let msg = error.localizedDescription
            action.lastRunAt = Date()
            action.lastResultSummary = msg
            try? modelContext.save()
            withAnimation(.snappy) {
                lastResultPopup = ActionRunOutcome(
                    actionName: action.name,
                    ok: false,
                    statusCode: nil,
                    summary: msg
                )
            }
            onToast("执行失败：\(msg)")
        }
    }

    private func deleteAction(_ action: CloudWebhookAction) {
        let aid = action.id
        let actionName = action.name
        modelContext.delete(action)
        try? modelContext.save()
        onToast("已删除「\(actionName)」")
        if accountManager.isLoggedIn {
            Task { try? await accountManager.deleteAction(id: aid) }
        }
    }

    private func pullActionsFromCloud() async {
        guard accountManager.isLoggedIn else { return }
        guard let remote = try? await accountManager.pullActions() else { return }
        for dto in remote {
            biometricsMap[dto.id] = dto.requireBiometrics ?? false
            extractPathMap[dto.id] = dto.extractPath ?? ""
            if let existing = actions.first(where: { $0.id == dto.id }) {
                existing.name = dto.name
                existing.subtitle = dto.subtitle ?? ""
                existing.iconSymbol = dto.icon ?? "bolt.circle.fill"
                existing.accentHex = dto.accentHex ?? "#0284C7"
                existing.url = dto.url
                existing.method = dto.method.uppercased()
                existing.bodyTemplate = dto.bodyTemplate ?? ""
                existing.requireConfirm = dto.requireConfirm ?? true
                existing.sortOrder = dto.sortOrder ?? 50
                existing.updatedAt = Date()
            } else {
                let created = CloudWebhookAction(
                    id: dto.id,
                    name: dto.name,
                    subtitle: dto.subtitle ?? "",
                    iconSymbol: dto.icon ?? "bolt.circle.fill",
                    accentHex: dto.accentHex ?? "#0284C7",
                    url: dto.url,
                    method: dto.method,
                    bodyTemplate: dto.bodyTemplate ?? "",
                    requireConfirm: dto.requireConfirm ?? true,
                    sortOrder: dto.sortOrder ?? 50
                )
                modelContext.insert(created)
            }
        }
        try? modelContext.save()
    }
}

private struct WebhookActionEditorSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    @Environment(\.cloudDockTheme) private var cloudTheme

    let existing: CloudWebhookAction?
    let initialRequireBiometrics: Bool
    let initialExtractPath: String
    @ObservedObject var accountManager: CloudAccountManager
    let onSaved: (String, Bool, String) -> Void

    @State private var name: String = ""
    @State private var subtitle: String = ""
    @State private var iconSymbol: String = "bolt.circle.fill"
    @State private var accentHex: String = "#0284C7"
    @State private var method: String = "POST"
    @State private var url: String = ""
    @State private var headersJSON: String = "{}"
    @State private var bodyTemplate: String = ""
    @State private var requireConfirm: Bool = true
    @State private var requireBiometrics: Bool = false
    @State private var extractPath: String = ""
    @State private var isSaving: Bool = false
    @State private var showIconPicker: Bool = false

    private let methods = ["POST", "GET", "PUT", "DELETE"]

    var body: some View {
        NavigationStack {
            Form {
                Group {
                    Section("磁贴外观") {
                        TextField("指令名称（如：触发采集 / 清理缓存）", text: $name)
                        TextField("简短说明（可选）", text: $subtitle)

                        Button {
                            showIconPicker = true
                        } label: {
                            HStack {
                                Label("磁贴图标与颜色", systemImage: iconSymbol.hasPrefix("text:") ? "bolt.fill" : iconSymbol)
                                    .foregroundStyle(.primary)
                                Spacer()
                                Circle()
                                    .fill(DesignTokens.gradient(for: accentHex))
                                    .frame(width: 22, height: 22)
                                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
                            }
                        }
                    }

                    Section("接口请求") {
                        Picker("HTTP 方法", selection: $method) {
                            ForEach(methods, id: \.self) { m in
                                Text(m).tag(m)
                            }
                        }
                        .pickerStyle(.segmented)

                        TextField("目标接口 URL", text: $url)
                            .keyboardType(.URL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()

                        TextField("结果提取路径（可选，如 data.message）", text: $extractPath)
                            .font(.caption.monospaced())
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }

                    Section("Headers JSON（可选，将加密托管在服务端）") {
                        TextEditor(text: $headersJSON)
                            .font(.system(size: 12, design: .monospaced))
                            .scrollContentBackground(.hidden)
                            .frame(minHeight: 72)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }

                    Section("Body 模板（可选）") {
                        TextEditor(text: $bodyTemplate)
                            .font(.system(size: 12, design: .monospaced))
                            .scrollContentBackground(.hidden)
                            .frame(minHeight: 80)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }

                    Section("安全防护") {
                        Toggle("执行前弹出二次确认", isOn: $requireConfirm)
                        Toggle("执行前验证 FaceID / 锁屏密码", isOn: $requireBiometrics)
                    }
                }
                .cloudGlassRow(theme: cloudTheme)
            }
            .cloudGlassForm(theme: cloudTheme)
            .navigationTitle(existing == nil ? "新增快捷按钮" : "编辑快捷按钮")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { Task { await save() } }
                        .bold()
                        .disabled(isSaving || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .sheet(isPresented: $showIconPicker) {
                IconPickerSheet(symbolName: $iconSymbol, accentHex: $accentHex, iconURL: .constant(""))
            }
            .onAppear {
                if let existing {
                    name = existing.name
                    subtitle = existing.subtitle
                    iconSymbol = existing.iconSymbol
                    accentHex = existing.accentHex
                    method = existing.method
                    url = existing.url
                    headersJSON = existing.headersJSON
                    bodyTemplate = existing.bodyTemplate
                    requireConfirm = existing.requireConfirm
                }
                requireBiometrics = initialRequireBiometrics
                extractPath = initialExtractPath
            }
        }
    }

    private func save() async {
        isSaving = true
        defer { isSaving = false }

        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanURL = MetadataFetcher.normalizeURLString(url)
        let parsedHeaders: [String: String]? = {
            guard let data = headersJSON.data(using: .utf8),
                  let dict = try? JSONDecoder().decode([String: String].self, from: data),
                  !dict.isEmpty else { return nil }
            return dict
        }()

        let saved: CloudWebhookAction
        if let existing {
            existing.name = cleanName
            existing.subtitle = subtitle.trimmingCharacters(in: .whitespacesAndNewlines)
            existing.iconSymbol = iconSymbol
            existing.accentHex = accentHex
            existing.method = method
            existing.url = cleanURL
            existing.headersJSON = headersJSON
            existing.bodyTemplate = bodyTemplate
            existing.requireConfirm = requireConfirm
            existing.updatedAt = Date()
            saved = existing
        } else {
            let created = CloudWebhookAction(
                name: cleanName,
                subtitle: subtitle.trimmingCharacters(in: .whitespacesAndNewlines),
                iconSymbol: iconSymbol,
                accentHex: accentHex,
                url: cleanURL,
                method: method,
                headersJSON: headersJSON,
                bodyTemplate: bodyTemplate,
                requireConfirm: requireConfirm
            )
            modelContext.insert(created)
            saved = created
        }
        try? modelContext.save()

        if accountManager.isLoggedIn {
            let req = CloudActionUpsertRequest(
                id: saved.id,
                name: saved.name,
                subtitle: saved.subtitle,
                icon: saved.iconSymbol,
                accentHex: saved.accentHex,
                method: saved.method,
                url: saved.url,
                headers: parsedHeaders,
                bodyTemplate: saved.bodyTemplate,
                requireConfirm: saved.requireConfirm,
                requireBiometrics: requireBiometrics,
                extractPath: extractPath.trimmingCharacters(in: .whitespacesAndNewlines),
                sortOrder: saved.sortOrder
            )
            _ = try? await accountManager.upsertAction(req)
        }

        onSaved(saved.id, requireBiometrics, extractPath)
        dismiss()
    }
}
