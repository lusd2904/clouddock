import SwiftData
import SwiftUI

/// 按站点 Userscript 与自定义 CSS 脚本工坊（内置 4 套实用模板 + 云同步实时生效）
struct UserscriptsSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    @Environment(\.cloudDockTheme) private var cloudTheme
    @Query(sort: \CloudUserScript.updatedAt, order: .reverse) private var scripts: [CloudUserScript]

    @ObservedObject var accountManager: CloudAccountManager
    var embeddedInNavigation: Bool = false
    let onChanged: () -> Void

    @State private var showAddSheet: Bool = false
    @State private var editingScript: CloudUserScript? = nil
    @State private var noticeText: String? = nil

    private struct BuiltinTemplate: Identifiable {
        let id: String
        let name: String
        let matchPattern: String
        let timing: ScriptInjectionTiming
        let css: String
        let js: String
    }

    private static let templates: [BuiltinTemplate] = [
        BuiltinTemplate(
            id: "tpl.unlock_copy",
            name: "解除网页复制限制",
            matchPattern: "*",
            timing: .documentEnd,
            css: "* { -webkit-user-select: text !important; user-select: text !important; }",
            js: """
            ['copy','cut','contextmenu','selectstart'].forEach(ev => {
              document.addEventListener(ev, e => e.stopPropagation(), true);
            });
            """
        ),
        BuiltinTemplate(
            id: "tpl.wide_table",
            name: "移动端宽表横向滚动优化",
            matchPattern: "*",
            timing: .documentEnd,
            css: """
            table { display: block !important; max-width: 100% !important; overflow-x: auto !important; -webkit-overflow-scrolling: touch !important; }
            """,
            js: ""
        ),
        BuiltinTemplate(
            id: "tpl.large_reading",
            name: "大字号舒适阅读",
            matchPattern: "*",
            timing: .documentEnd,
            css: """
            article, main, .article-content, .post-content {
              font-size: 17px !important;
              line-height: 1.8 !important;
              letter-spacing: 0.02em !important;
            }
            """,
            js: ""
        ),
        BuiltinTemplate(
            id: "tpl.hide_bottom_bar",
            name: "强制隐藏底部浮层",
            matchPattern: "*",
            timing: .documentEnd,
            css: """
            [class*="download-bar"], [class*="open-app"], [class*="app-banner"], .fixed-bottom-banner {
              display: none !important;
            }
            """,
            js: ""
        )
    ]

    var body: some View {
        Group {
            if embeddedInNavigation {
                scriptsList
            } else {
                NavigationStack {
                    scriptsList
                }
            }
        }
    }

    private var scriptsList: some View {
        List {
            Group {
                if let noticeText {
                    Section {
                        Text(noticeText)
                            .font(.caption.bold())
                            .foregroundStyle(DesignTokens.runningMint)
                    }
                }

                Section("一键导入实用模板") {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(Self.templates) { tpl in
                                Button {
                                    importTemplate(tpl)
                                } label: {
                                    HStack(spacing: 5) {
                                        Image(systemName: "plus.circle.fill")
                                            .font(.caption2)
                                        Text(tpl.name)
                                            .font(.caption.bold())
                                    }
                                    .foregroundStyle(cloudTheme.accentColor)
                                    .padding(.horizontal, 11)
                                    .padding(.vertical, 7)
                                    .background(cloudTheme.accentColor.opacity(0.14), in: Capsule())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.vertical, 3)
                    }
                }

                Section("我的脚本与样式（\(scripts.count)）") {
                    if scripts.isEmpty {
                        VStack(spacing: 8) {
                            Image(systemName: "chevron.left.forwardslash.chevron.right")
                                .font(.title2)
                                .foregroundStyle(.secondary)
                            Text("暂无自定义脚本")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                            Text("支持按精确域名、*.通配域名或全局 * 注入 JS 与 CSS。")
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                                .multilineTextAlignment(.center)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 16)
                    } else {
                        ForEach(scripts) { script in
                            HStack(spacing: 12) {
                                Image(systemName: script.jsCode.isEmpty ? "paintbrush.fill" : "curlybraces")
                                    .foregroundStyle(script.isEnabled ? cloudTheme.accentColor : .secondary)
                                    .frame(width: 24)

                                VStack(alignment: .leading, spacing: 3) {
                                    Text(script.name)
                                        .font(.subheadline.bold())
                                        .lineLimit(1)
                                    HStack(spacing: 6) {
                                        Text(script.matchPattern)
                                            .font(.caption2.monospaced())
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                        if !script.cssCode.isEmpty {
                                            tagBadge("CSS", color: DesignTokens.auroraViolet)
                                        }
                                        if !script.jsCode.isEmpty {
                                            tagBadge("JS", color: DesignTokens.warningAmber)
                                        }
                                    }
                                }

                                Spacer()

                                Toggle("", isOn: Binding(
                                    get: { script.isEnabled },
                                    set: { val in
                                        script.isEnabled = val
                                        script.updatedAt = Date()
                                        try? modelContext.save()
                                        onChanged()
                                        syncUpsertToCloud(script)
                                    }
                                ))
                                .labelsHidden()
                            }
                            .contentShape(Rectangle())
                            .onTapGesture { editingScript = script }
                            .swipeActions(edge: .trailing) {
                                Button(role: .destructive) {
                                    deleteScript(script)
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
        .navigationTitle("网页脚本与样式")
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
        .refreshable {
            await pullFromCloud()
        }
        .sheet(isPresented: $showAddSheet) {
            UserScriptEditorSheet(existing: nil, accountManager: accountManager) {
                onChanged()
            }
        }
        .sheet(item: $editingScript) { item in
            UserScriptEditorSheet(existing: item, accountManager: accountManager) {
                onChanged()
            }
        }
    }

    private func tagBadge(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.system(size: 9, weight: .bold, design: .monospaced))
            .foregroundStyle(color)
            .padding(.horizontal, 5)
            .padding(.vertical, 1.5)
            .background(color.opacity(0.16), in: Capsule())
    }

    private func importTemplate(_ tpl: BuiltinTemplate) {
        if let existing = scripts.first(where: { $0.name == tpl.name }) {
            existing.isEnabled = true
            existing.cssCode = tpl.css
            existing.jsCode = tpl.js
            existing.updatedAt = Date()
            try? modelContext.save()
            onChanged()
            syncUpsertToCloud(existing)
            flashNotice("已更新模板「\(tpl.name)」")
            return
        }
        let item = CloudUserScript(
            name: tpl.name,
            matchPattern: tpl.matchPattern,
            jsCode: tpl.js,
            cssCode: tpl.css,
            injectionTime: tpl.timing,
            isEnabled: true
        )
        modelContext.insert(item)
        try? modelContext.save()
        onChanged()
        syncUpsertToCloud(item)
        flashNotice("已导入并启用「\(tpl.name)」")
    }

    private func deleteScript(_ script: CloudUserScript) {
        let sid = script.id
        let sname = script.name
        modelContext.delete(script)
        try? modelContext.save()
        onChanged()
        flashNotice("已删除「\(sname)」")
        if accountManager.isLoggedIn {
            Task { try? await accountManager.deleteScript(id: sid) }
        }
    }

    private func syncUpsertToCloud(_ script: CloudUserScript) {
        guard accountManager.isLoggedIn else { return }
        let req = CloudScriptUpsertRequest(
            id: script.id,
            name: script.name,
            matchPattern: script.matchPattern,
            jsCode: script.jsCode,
            cssCode: script.cssCode,
            runAt: script.injectionTime == .documentStart ? "start" : "end",
            isEnabled: script.isEnabled
        )
        Task { _ = try? await accountManager.upsertScript(req) }
    }

    private func pullFromCloud() async {
        guard accountManager.isLoggedIn else { return }
        guard let remote = try? await accountManager.pullScripts() else { return }
        for dto in remote {
            let timing: ScriptInjectionTiming = (dto.runAt == "start") ? .documentStart : .documentEnd
            if let existing = scripts.first(where: { $0.id == dto.id }) {
                existing.name = dto.name
                existing.matchPattern = dto.matchPattern
                existing.jsCode = dto.jsCode ?? ""
                existing.cssCode = dto.cssCode ?? ""
                existing.injectionTime = timing
                existing.isEnabled = dto.isEnabled ?? true
                existing.updatedAt = Date()
            } else {
                let created = CloudUserScript(
                    id: dto.id,
                    name: dto.name,
                    matchPattern: dto.matchPattern,
                    jsCode: dto.jsCode ?? "",
                    cssCode: dto.cssCode ?? "",
                    injectionTime: timing,
                    isEnabled: dto.isEnabled ?? true
                )
                modelContext.insert(created)
            }
        }
        try? modelContext.save()
        onChanged()
        flashNotice("已同步 \(remote.count) 条云端脚本")
    }

    private func flashNotice(_ text: String) {
        withAnimation { noticeText = text }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.2) {
            if noticeText == text {
                withAnimation { noticeText = nil }
            }
        }
    }
}

private struct UserScriptEditorSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    @Environment(\.cloudDockTheme) private var cloudTheme

    let existing: CloudUserScript?
    @ObservedObject var accountManager: CloudAccountManager
    let onSaved: () -> Void

    @State private var name: String = ""
    @State private var matchPattern: String = "*"
    @State private var timing: ScriptInjectionTiming = .documentEnd
    @State private var isEnabled: Bool = true
    @State private var cssCode: String = ""
    @State private var jsCode: String = ""

    var body: some View {
        NavigationStack {
            Form {
                Group {
                    Section("匹配规则") {
                        TextField("脚本名称", text: $name)
                        TextField("匹配域名（* / app.example.com / *.example.com）", text: $matchPattern)
                            .font(.caption.monospaced())
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        Picker("注入时机", selection: $timing) {
                            ForEach(ScriptInjectionTiming.allCases) { t in
                                Text(t.displayName).tag(t)
                            }
                        }
                        Toggle("启用规则", isOn: $isEnabled)
                    }

                    Section("自定义 CSS") {
                        TextEditor(text: $cssCode)
                            .font(.system(size: 12, design: .monospaced))
                            .scrollContentBackground(.hidden)
                            .frame(minHeight: 110)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }

                    Section("自定义 JavaScript") {
                        TextEditor(text: $jsCode)
                            .font(.system(size: 12, design: .monospaced))
                            .scrollContentBackground(.hidden)
                            .frame(minHeight: 130)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }
                }
                .cloudGlassRow(theme: cloudTheme)
            }
            .cloudGlassForm(theme: cloudTheme)
            .navigationTitle(existing == nil ? "新建脚本" : "编辑脚本")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { save() }
                        .bold()
                        .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || matchPattern.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .onAppear {
                if let existing {
                    name = existing.name
                    matchPattern = existing.matchPattern
                    timing = existing.injectionTime
                    isEnabled = existing.isEnabled
                    cssCode = existing.cssCode
                    jsCode = existing.jsCode
                }
            }
        }
    }

    private func save() {
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanPattern = matchPattern.trimmingCharacters(in: .whitespacesAndNewlines)

        let saved: CloudUserScript
        if let existing {
            existing.name = cleanName
            existing.matchPattern = cleanPattern
            existing.injectionTime = timing
            existing.isEnabled = isEnabled
            existing.cssCode = cssCode
            existing.jsCode = jsCode
            existing.updatedAt = Date()
            saved = existing
        } else {
            let item = CloudUserScript(
                name: cleanName,
                matchPattern: cleanPattern,
                jsCode: jsCode,
                cssCode: cssCode,
                injectionTime: timing,
                isEnabled: isEnabled
            )
            modelContext.insert(item)
            saved = item
        }
        try? modelContext.save()
        onSaved()

        if accountManager.isLoggedIn {
            let req = CloudScriptUpsertRequest(
                id: saved.id,
                name: saved.name,
                matchPattern: saved.matchPattern,
                jsCode: saved.jsCode,
                cssCode: saved.cssCode,
                runAt: saved.injectionTime == .documentStart ? "start" : "end",
                isEnabled: saved.isEnabled
            )
            Task { _ = try? await accountManager.upsertScript(req) }
        }
        dismiss()
    }
}
