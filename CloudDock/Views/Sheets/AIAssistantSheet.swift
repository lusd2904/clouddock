import SwiftUI
import UIKit

/// AI 速读问答助手（流式打字机输出 · 预设分析指令 · 一键存云剪贴板）
struct AIAssistantSheet: View {
    @Environment(\.dismiss) private var dismiss

    let pageTitle: String
    let pageURL: String
    let initialContext: String
    var initialSelection: String = ""
    @ObservedObject var settings: AppSettings
    @ObservedObject var accountManager: CloudAccountManager
    let onSaveToClip: (String, String) -> Void

    private struct PresetPrompt: Identifiable {
        let id: String
        let title: String
        let icon: String
        let mode: String
        let prompt: String
    }

    private let presets: [PresetPrompt] = [
        PresetPrompt(
            id: "extract",
            title: "文档核心提炼",
            icon: "doc.text.magnifyingglass",
            mode: "key_extract",
            prompt: "请提炼本页文档/公告的核心信息：主题名称、关键指标、重要时间节点、核心条件与执行要求，用清晰条目列出。"
        ),
        PresetPrompt(
            id: "research",
            title: "研报逻辑与风险",
            icon: "chart.line.uptrend.xyaxis",
            mode: "research",
            prompt: "请梳理本页研报/文章的核心投资逻辑、关键财务或行业数据支撑，以及需要重点关注的风险点。"
        ),
        PresetPrompt(
            id: "summary",
            title: "全文精简摘要",
            icon: "text.alignleft",
            mode: "summary",
            prompt: "请用 3~5 条高度精炼的中文要点总结本页核心内容与结论。"
        ),
        PresetPrompt(
            id: "translate",
            title: "中英互译",
            icon: "globe",
            mode: "translate",
            prompt: "请将以下内容精准翻译（中文译为地道英文，英文译为流畅中文），保留专业术语与排版。"
        )
    ]

    @State private var chatMessages: [CloudAIChatMessage] = []
    @State private var inputText: String = ""
    @State private var isStreaming: Bool = false
    @State private var streamTask: Task<Void, Never>? = nil
    @State private var errorMessage: String? = nil
    @State private var copyFeedback: String? = nil

    private var theme: AppAppearanceMode { settings.appearanceMode }

    private var effectiveContext: String {
        let sel = initialSelection.trimmingCharacters(in: .whitespacesAndNewlines)
        if !sel.isEmpty {
            return "【选中片段】\n\(sel)\n\n【页面上下文】\n\(initialContext)"
        }
        return initialContext
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                // 顶部来源摘要 + 预设快捷指令胶囊
                VStack(alignment: .leading, spacing: 8) {
                    if !pageTitle.isEmpty || !pageURL.isEmpty {
                        HStack(spacing: 6) {
                            Image(systemName: "doc.text")
                                .font(.caption2)
                                .foregroundStyle(theme.accentColor)
                            Text(pageTitle.isEmpty ? pageURL : pageTitle)
                                .font(.caption.bold())
                                .lineLimit(1)
                            Spacer()
                            if !initialSelection.isEmpty {
                                Text("已带选中文本")
                                    .font(.system(size: 10, weight: .bold))
                                    .foregroundStyle(DesignTokens.runningMint)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(DesignTokens.runningMint.opacity(0.15), in: Capsule())
                            }
                        }
                        .padding(.horizontal, 16)
                    }

                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(presets) { preset in
                                Button {
                                    sendPrompt(preset.prompt, displayPrompt: preset.title, mode: preset.mode)
                                } label: {
                                    HStack(spacing: 5) {
                                        Image(systemName: preset.icon)
                                            .font(.caption2.bold())
                                        Text(preset.title)
                                            .font(.caption.bold())
                                    }
                                    .foregroundStyle(.primary)
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 7)
                                    .background(.ultraThinMaterial, in: Capsule())
                                    .overlay(
                                        Capsule().stroke(theme.accentColor.opacity(0.32), lineWidth: 1)
                                    )
                                }
                                .buttonStyle(.plain)
                                .disabled(isStreaming)
                            }
                        }
                        .padding(.horizontal, 16)
                    }
                }
                .padding(.top, 8)
                .padding(.bottom, 10)

                Divider()

                // 对话消息流
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 12) {
                            if chatMessages.isEmpty {
                                emptyPlaceholder
                            } else {
                                ForEach(chatMessages) { msg in
                                    messageBubble(msg)
                                        .id(msg.id)
                                }
                            }

                            if let errorMessage {
                                Text(errorMessage)
                                    .font(.caption)
                                    .foregroundStyle(DesignTokens.dangerCoral)
                                    .padding(10)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .background(DesignTokens.dangerCoral.opacity(0.12), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                            }

                            Color.clear.frame(height: 8).id("__bottom__")
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 12)
                    }
                    .scrollDismissesKeyboard(.interactively)
                    .onChange(of: chatMessages.last?.content) { _, _ in
                        withAnimation(.easeOut(duration: 0.15)) {
                            proxy.scrollTo("__bottom__", anchor: .bottom)
                        }
                    }
                }

                if let copyFeedback {
                    Text(copyFeedback)
                        .font(.caption2.bold())
                        .foregroundStyle(.white)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 5)
                        .background(DesignTokens.runningMint, in: Capsule())
                        .padding(.bottom, 4)
                }

                Divider()

                // 底部追问输入条
                HStack(spacing: 10) {
                    TextField("针对本页继续追问...", text: $inputText, axis: .vertical)
                        .lineLimit(1...4)
                        .font(.subheadline)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 9)
                        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .stroke(Color.primary.opacity(0.1), lineWidth: 0.8)
                        )

                    if isStreaming {
                        Button {
                            stopStreaming()
                        } label: {
                            Image(systemName: "stop.circle.fill")
                                .font(.system(size: 30))
                                .foregroundStyle(DesignTokens.dangerCoral)
                        }
                        .buttonStyle(.plain)
                    } else {
                        Button {
                            let q = inputText.trimmingCharacters(in: .whitespacesAndNewlines)
                            guard !q.isEmpty else { return }
                            inputText = ""
                            sendPrompt(q, displayPrompt: q, mode: "qa")
                        } label: {
                            Image(systemName: "arrow.up.circle.fill")
                                .font(.system(size: 30))
                                .foregroundStyle(
                                    inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                        ? Color.secondary.opacity(0.45)
                                        : theme.accentColor
                                )
                        }
                        .buttonStyle(.plain)
                        .disabled(inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(.ultraThinMaterial)
            }
            .cloudGlassForm(theme: theme)
            .navigationTitle("AI 速读助手")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") {
                        stopStreaming()
                        dismiss()
                    }
                }
                if !chatMessages.isEmpty {
                    ToolbarItem(placement: .primaryAction) {
                        Button("清空") {
                            stopStreaming()
                            chatMessages.removeAll()
                            errorMessage = nil
                        }
                        .font(.caption.bold())
                    }
                }
            }
            .onDisappear {
                stopStreaming()
            }
        }
    }

    private var emptyPlaceholder: some View {
        VStack(spacing: 10) {
            Image(systemName: "sparkles")
                .font(.system(size: 34))
                .foregroundStyle(theme.accentColor)
                .padding(.top, 30)
            Text("轻点上方快捷指令，或直接输入问题")
                .font(.subheadline.bold())
            Text("已自动读取当前网页正文（\(effectiveContext.count) 字），回复支持流式输出并一键存入剪贴板历史。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 20)
        }
        .frame(maxWidth: .infinity)
    }

    private func messageBubble(_ msg: CloudAIChatMessage) -> some View {
        let isUser = msg.role == "user"
        return VStack(alignment: isUser ? .trailing : .leading, spacing: 6) {
            HStack {
                if isUser { Spacer(minLength: 40) }
                VStack(alignment: .leading, spacing: 8) {
                    if msg.content.isEmpty && !isUser && isStreaming {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.small)
                            Text("正在思考与提炼...")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        Text(LocalizedStringKey(msg.content))
                            .font(.subheadline)
                            .foregroundStyle(isUser ? .white : .primary)
                            .textSelection(.enabled)
                    }

                    if !isUser && !msg.content.isEmpty {
                        HStack(spacing: 12) {
                            Button {
                                UIPasteboard.general.string = msg.content
                                flashCopyFeedback("已复制 AI 回复")
                            } label: {
                                Label("复制", systemImage: "doc.on.doc")
                                    .font(.caption2.bold())
                            }
                            .buttonStyle(.borderless)
                            .foregroundStyle(theme.accentColor)

                            Button {
                                let clipTitle = pageTitle.isEmpty ? "AI 速读笔记" : "AI 速读：\(pageTitle)"
                                onSaveToClip(clipTitle, msg.content)
                                flashCopyFeedback("已存入剪贴板历史")
                            } label: {
                                Label("存入剪贴板", systemImage: "tray.and.arrow.down")
                                    .font(.caption2.bold())
                            }
                            .buttonStyle(.borderless)
                            .foregroundStyle(DesignTokens.runningMint)
                        }
                        .padding(.top, 2)
                    }
                }
                .padding(12)
                .background {
                    if isUser {
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .fill(DesignTokens.nexusPrimaryGradient)
                    } else {
                        DesignTokens.settingsRowBackground(for: theme)
                            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                    }
                }
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .stroke(isUser ? Color.clear : Color.primary.opacity(0.08), lineWidth: 0.8)
                )
                if !isUser { Spacer(minLength: 24) }
            }
        }
    }

    private func sendPrompt(_ prompt: String, displayPrompt: String, mode: String) {
        errorMessage = nil
        let userMsg = CloudAIChatMessage(role: "user", content: displayPrompt)
        let assistantMsg = CloudAIChatMessage(role: "assistant", content: "")
        chatMessages.append(userMsg)
        chatMessages.append(assistantMsg)
        let assistantId = assistantMsg.id

        // 构造发给服务端的历史对话（将最后一条替换为完整提示词）
        var requestHistory = chatMessages.dropLast().map { CloudAIChatMessage(role: $0.role, content: $0.content) }
        if !requestHistory.isEmpty {
            requestHistory[requestHistory.count - 1].content = prompt
        }

        let useCustom = settings.aiUseCustomEndpoint
        let customBase = useCustom ? settings.aiCustomBaseURL.trimmingCharacters(in: .whitespacesAndNewlines) : nil
        let customModel = useCustom ? settings.aiCustomModel.trimmingCharacters(in: .whitespacesAndNewlines) : nil
        let customKey = useCustom ? SecurePreferencesStore.readAICustomApiKey() : nil

        isStreaming = true
        streamTask = Task {
            defer {
                isStreaming = false
                streamTask = nil
            }
            do {
                _ = try await accountManager.streamAIChat(
                    messages: requestHistory,
                    contextText: effectiveContext,
                    mode: mode,
                    model: (customModel?.isEmpty == false) ? customModel : nil,
                    customBaseURL: (customBase?.isEmpty == false) ? customBase : nil,
                    customApiKey: (customKey?.isEmpty == false) ? customKey : nil
                ) { delta in
                    if let idx = chatMessages.firstIndex(where: { $0.id == assistantId }) {
                        chatMessages[idx].content.append(delta)
                    }
                }
            } catch is CancellationError {
                // 用户手动停止
            } catch {
                errorMessage = error.localizedDescription
                if let idx = chatMessages.firstIndex(where: { $0.id == assistantId }),
                   chatMessages[idx].content.isEmpty {
                    chatMessages.remove(at: idx)
                }
            }
        }
    }

    private func stopStreaming() {
        streamTask?.cancel()
        streamTask = nil
        isStreaming = false
    }

    private func flashCopyFeedback(_ text: String) {
        withAnimation { copyFeedback = text }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
            if copyFeedback == text {
                withAnimation { copyFeedback = nil }
            }
        }
    }
}

// MARK: - 设置页推入的 AI 速读自定义端点配置子页

struct AISettingsSubView: View {
    @ObservedObject var settings: AppSettings

    @State private var apiKeyInput: String = ""
    @State private var savedNotice: String? = nil

    private var theme: AppAppearanceMode { settings.appearanceMode }

    var body: some View {
        Form {
            Group {
                Section {
                    Toggle("使用自定义 OpenAI 兼容端点", isOn: $settings.aiUseCustomEndpoint)
                } footer: {
                    Text("关闭时默认使用云壳服务端内置的 AI 速读代理；开启后将通过你的自定义端点与 API Key 请求。")
                }

                if settings.aiUseCustomEndpoint {
                    Section("自定义端点参数") {
                        TextField("Base URL（如 https://api.openai.com/v1）", text: $settings.aiCustomBaseURL)
                            .keyboardType(.URL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()

                        TextField("模型名（如 gpt-4o-mini / deepseek-chat）", text: $settings.aiCustomModel)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()

                        SecureField("API Key（本地加密保存）", text: $apiKeyInput)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .onChange(of: apiKeyInput) { _, val in
                                _ = SecurePreferencesStore.saveAICustomApiKey(val.trimmingCharacters(in: .whitespacesAndNewlines))
                            }

                        Button {
                            _ = SecurePreferencesStore.saveAICustomApiKey(apiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines))
                            savedNotice = "AI 端点配置已加密保存"
                        } label: {
                            Label("保存配置", systemImage: "checkmark.shield.fill")
                        }

                        if !apiKeyInput.isEmpty {
                            Button(role: .destructive) {
                                apiKeyInput = ""
                                _ = SecurePreferencesStore.saveAICustomApiKey("")
                                savedNotice = "已清除本地保存的 API Key"
                            } label: {
                                Label("清除 API Key", systemImage: "trash")
                            }
                        }

                        if let savedNotice {
                            Text(savedNotice)
                                .font(.caption)
                                .foregroundStyle(DesignTokens.runningMint)
                        }
                    }
                }
            }
            .cloudGlassRow(theme: theme)
        }
        .cloudGlassForm(theme: theme)
        .navigationTitle("AI 问答接口")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            apiKeyInput = SecurePreferencesStore.readAICustomApiKey()
        }
    }
}
