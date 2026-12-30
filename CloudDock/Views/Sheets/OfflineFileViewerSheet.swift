import SwiftUI
import UIKit
import WebKit

/// 离线代码 / Markdown / JSON 语法树高颜值查看器（托管 `clouddock-tool://viewer/index.html`）
struct OfflineFileViewerSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.cloudDockTheme) private var cloudTheme

    let filename: String
    let content: String

    @State private var copiedFeedback: Bool = false
    @State private var shareFileURL: URL? = nil

    private var fileExtension: String {
        (filename as NSString).pathExtension.lowercased()
    }

    var body: some View {
        NavigationStack {
            ZStack(alignment: .bottom) {
                OfflineToolWebView(
                    filename: filename,
                    ext: fileExtension,
                    content: content,
                    isDark: cloudTheme.isDarkTheme
                )
                .ignoresSafeArea(edges: .bottom)

                if copiedFeedback {
                    Text("已复制文件源码")
                        .font(.caption.bold())
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(Color.black.opacity(0.82), in: Capsule())
                        .padding(.bottom, 22)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .navigationTitle(filename)
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.ultraThinMaterial, for: .navigationBar)
            .preferredColorScheme(cloudTheme.colorScheme)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItemGroup(placement: .primaryAction) {
                    Button {
                        UIPasteboard.general.string = content
                        withAnimation { copiedFeedback = true }
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) {
                            withAnimation { copiedFeedback = false }
                        }
                    } label: {
                        Image(systemName: "doc.on.doc")
                    }
                    .accessibilityLabel("复制源码")

                    Button {
                        prepareShareFile()
                    } label: {
                        Image(systemName: "square.and.arrow.up")
                    }
                    .accessibilityLabel("系统分享")
                }
            }
            .sheet(isPresented: Binding(
                get: { shareFileURL != nil },
                set: { if !$0 { shareFileURL = nil } }
            )) {
                if let url = shareFileURL {
                    SystemShareSheet(activityItems: [url])
                }
            }
        }
    }

    private func prepareShareFile() {
        let safeName = filename
            .replacingOccurrences(of: "/", with: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let finalName = safeName.isEmpty ? "export.txt" : safeName
        let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent(finalName)
        do {
            try content.write(to: tempURL, atomically: true, encoding: .utf8)
            shareFileURL = tempURL
        } catch {
            // 兜底直接复制
            UIPasteboard.general.string = content
        }
    }
}

private struct OfflineToolWebView: UIViewRepresentable {
    let filename: String
    let ext: String
    let content: String
    let isDark: Bool

    func makeCoordinator() -> Coordinator {
        Coordinator(filename: filename, ext: ext, content: content, isDark: isDark)
    }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.defaultWebpagePreferences.allowsContentJavaScript = true
        config.setURLSchemeHandler(context.coordinator.schemeHandler, forURLScheme: LocalAppSchemeHandler.toolScheme)

        let wv = WKWebView(frame: .zero, configuration: config)
        wv.isOpaque = false
        wv.backgroundColor = isDark ? UIColor(Color(hex: "#0B0D12")) : UIColor(Color(hex: "#F6F7F9"))
        wv.navigationDelegate = context.coordinator

        if let url = URL(string: "clouddock-tool://viewer/index.html") {
            wv.load(URLRequest(url: url))
        }
        return wv
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {
        if context.coordinator.isDark != isDark
            || context.coordinator.filename != filename
            || context.coordinator.content != content {
            context.coordinator.filename = filename
            context.coordinator.ext = ext
            context.coordinator.content = content
            context.coordinator.isDark = isDark
            if context.coordinator.didFinishInitialLoad {
                context.coordinator.injectPayload(into: uiView)
            }
        }
    }

    final class Coordinator: NSObject, WKNavigationDelegate {
        let schemeHandler = LocalAppSchemeHandler()
        var filename: String
        var ext: String
        var content: String
        var isDark: Bool
        var didFinishInitialLoad: Bool = false

        init(filename: String, ext: String, content: String, isDark: Bool) {
            self.filename = filename
            self.ext = ext
            self.content = content
            self.isDark = isDark
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            didFinishInitialLoad = true
            injectPayload(into: webView)
        }

        func injectPayload(into webView: WKWebView) {
            let payload: [String: Any] = [
                "filename": filename,
                "ext": ext,
                "content": content,
                "dark": isDark
            ]
            guard let data = try? JSONSerialization.data(withJSONObject: payload, options: []),
                  let json = String(data: data, encoding: .utf8) else {
                return
            }
            let js = "window.__CLOUDDOCK_RENDER_FILE__ && window.__CLOUDDOCK_RENDER_FILE__(\(json));"
            webView.evaluateJavaScript(js, completionHandler: nil)
        }
    }
}
