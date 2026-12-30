import SwiftUI
import WebKit

/// 极客工具箱（离线加载 `clouddock-tool://devbox/index.html`，挂载 `LocalAppSchemeHandler` 与 `CloudShellBridge` 体验全部原生接口）
struct DevToolboxSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.cloudDockTheme) private var cloudTheme

    var embeddedInNavigation: Bool = false
    @ObservedObject var pool: WebViewPoolManager

    @State private var reloadToken: Int = 0

    var body: some View {
        Group {
            if embeddedInNavigation {
                toolboxBody
            } else {
                NavigationStack {
                    toolboxBody
                }
            }
        }
    }

    private var toolboxBody: some View {
        DevToolboxWebView(
            pool: pool,
            isDark: cloudTheme.isDarkTheme,
            reloadToken: reloadToken
        )
        .ignoresSafeArea(edges: .bottom)
        .navigationTitle("极客工具箱")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(.ultraThinMaterial, for: .navigationBar)
        .preferredColorScheme(cloudTheme.colorScheme)
        .toolbar {
            if !embeddedInNavigation {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
            ToolbarItem(placement: .primaryAction) {
                Button {
                    reloadToken += 1
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .accessibilityLabel("刷新工具箱")
            }
        }
    }
}

private struct DevToolboxWebView: UIViewRepresentable {
    let pool: WebViewPoolManager
    let isDark: Bool
    let reloadToken: Int

    func makeCoordinator() -> Coordinator {
        Coordinator(pool: pool, isDark: isDark)
    }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.defaultWebpagePreferences.allowsContentJavaScript = true
        config.allowsInlineMediaPlayback = true
        config.setURLSchemeHandler(context.coordinator.schemeHandler, forURLScheme: LocalAppSchemeHandler.toolScheme)

        let bridge = CloudShellBridge(
            appId: "builtin.devbox",
            appName: "极客工具箱",
            allowedOrigins: ["\(LocalAppSchemeHandler.toolScheme)://devbox"],
            host: pool.bridgeHost
        )
        context.coordinator.bridge = bridge

        let contentController = WKUserContentController()
        contentController.addUserScript(CloudShellBridge.makeUserScript(appId: "builtin.devbox", appName: "极客工具箱"))
        contentController.add(WeakScriptMessageHandler(delegate: bridge), name: CloudShellBridge.handlerName)
        config.userContentController = contentController

        let wv = WKWebView(frame: .zero, configuration: config)
        wv.isOpaque = false
        wv.backgroundColor = isDark ? UIColor(Color(hex: "#080D17")) : UIColor(Color(hex: "#F3F6FB"))
        wv.navigationDelegate = context.coordinator
        bridge.webView = wv

        if let url = URL(string: "\(LocalAppSchemeHandler.toolScheme)://devbox/index.html") {
            wv.load(URLRequest(url: url))
        }
        return wv
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {
        context.coordinator.bridge?.host = pool.bridgeHost
        if context.coordinator.isDark != isDark {
            context.coordinator.isDark = isDark
            context.coordinator.applyTheme(to: uiView)
        }
        if context.coordinator.lastReloadToken != reloadToken {
            context.coordinator.lastReloadToken = reloadToken
            uiView.reload()
        }
    }

    static func dismantleUIView(_ uiView: WKWebView, coordinator: Coordinator) {
        uiView.configuration.userContentController.removeScriptMessageHandler(forName: CloudShellBridge.handlerName)
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate {
        let schemeHandler = LocalAppSchemeHandler()
        let pool: WebViewPoolManager
        var bridge: CloudShellBridge?
        var isDark: Bool
        var lastReloadToken: Int = 0

        init(pool: WebViewPoolManager, isDark: Bool) {
            self.pool = pool
            self.isDark = isDark
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            applyTheme(to: webView)
        }

        func applyTheme(to webView: WKWebView) {
            let mode = isDark ? "dark" : "light"
            webView.evaluateJavaScript("document.documentElement.setAttribute('data-theme', '\(mode)');", completionHandler: nil)
        }
    }
}
