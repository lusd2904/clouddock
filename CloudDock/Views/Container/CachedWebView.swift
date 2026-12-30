import SwiftUI
import WebKit

/// 确定性单宿主 UIView 容器，复用保活池中的 WKWebView 实例，切换 0ms 且无 SwiftUI 重建闪烁
struct WebViewHostContainer: UIViewRepresentable {
    let webView: WKWebView

    func makeUIView(context: Context) -> UIView {
        let host = UIView()
        host.backgroundColor = .clear
        mount(webView: webView, into: host)
        return host
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        mount(webView: webView, into: uiView)
    }

    private func mount(webView: WKWebView, into container: UIView) {
        for subview in container.subviews where subview !== webView {
            subview.isHidden = true
        }
        if webView.superview !== container {
            webView.removeFromSuperview()
            webView.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(webView)
            NSLayoutConstraint.activate([
                webView.topAnchor.constraint(equalTo: container.topAnchor),
                webView.bottomAnchor.constraint(equalTo: container.bottomAnchor),
                webView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
                webView.trailingAnchor.constraint(equalTo: container.trailingAnchor)
            ])
        }
        webView.isHidden = false
        container.bringSubviewToFront(webView)
    }
}
