import QuickLook
import SwiftUI
import UIKit

// MARK: - 统一毛玻璃表单样式修饰器

struct CloudGlassFormModifier: ViewModifier {
    let theme: AppAppearanceMode

    func body(content: Content) -> some View {
        content
            .scrollContentBackground(.hidden)
            .background {
                CyberNexusBackground(theme: theme, showCyberParticles: false)
            }
            .toolbarBackground(.ultraThinMaterial, for: .navigationBar)
            .preferredColorScheme(theme.colorScheme)
    }
}

extension View {
    /// 统一半透明毛玻璃表单/列表背景与导航栏材质
    func cloudGlassForm(theme: AppAppearanceMode) -> some View {
        modifier(CloudGlassFormModifier(theme: theme))
    }

    /// 统一 iOS 分组列表行毛玻璃底色
    func cloudGlassRow(theme: AppAppearanceMode) -> some View {
        listRowBackground(DesignTokens.settingsRowBackground(for: theme))
    }
}

// MARK: - 暗色高对比自适应色板工具

enum CloudThemePalette {
    /// 替代低对比度深靛蓝，在暗色主题下自动提升为电光天蓝
    static func highContrastIndigo(for theme: AppAppearanceMode) -> Color {
        theme.isDarkTheme ? DesignTokens.auroraBlue : DesignTokens.auroraIndigo
    }

    /// 保证任意主题下标签文字均有清晰可读对比度
    static func readableTagForeground(hex: String, theme: AppAppearanceMode) -> Color {
        let base = Color(hex: hex)
        if theme.isDarkTheme {
            return base.isLightColor ? base : Color.white.opacity(0.92)
        }
        return base.isLightColor ? Color(hex: "#0F172A") : base
    }

    static func readableTagBackground(hex: String, theme: AppAppearanceMode) -> Color {
        let base = Color(hex: hex)
        if theme.isDarkTheme {
            return base.opacity(base.isLightColor ? 0.22 : 0.42)
        }
        return base.opacity(base.isLightColor ? 0.30 : 0.14)
    }
}

// MARK: - 原生 QuickLook 极速文件预览（PDF / Word / Excel / PPT / 图片 / 视频）

struct QuickLookPreviewView: UIViewControllerRepresentable {
    let url: URL
    var title: String? = nil

    func makeCoordinator() -> Coordinator {
        Coordinator(url: url)
    }

    func makeUIViewController(context: Context) -> UINavigationController {
        let controller = QLPreviewController()
        controller.dataSource = context.coordinator
        if let title, !title.isEmpty {
            controller.navigationItem.title = title
        }
        controller.navigationItem.leftBarButtonItem = UIBarButtonItem(
            title: "完成",
            style: .done,
            target: context.coordinator,
            action: #selector(Coordinator.dismissTapped(_:))
        )
        let nav = UINavigationController(rootViewController: controller)
        context.coordinator.hostNav = nav
        return nav
    }

    func updateUIViewController(_ uiViewController: UINavigationController, context: Context) {
        if context.coordinator.url != url {
            context.coordinator.url = url
            if let ql = uiViewController.viewControllers.first as? QLPreviewController {
                ql.reloadData()
            }
        }
    }

    final class Coordinator: NSObject, QLPreviewControllerDataSource {
        var url: URL
        weak var hostNav: UINavigationController?

        init(url: URL) {
            self.url = url
        }

        func numberOfPreviewItems(in controller: QLPreviewController) -> Int {
            1
        }

        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem {
            url as NSURL
        }

        @objc func dismissTapped(_ sender: Any) {
            hostNav?.dismiss(animated: true)
        }
    }
}

// MARK: - 原生系统分享面板（UIActivityViewController）

struct SystemShareSheet: UIViewControllerRepresentable {
    let activityItems: [Any]
    var applicationActivities: [UIActivity]? = nil

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(
            activityItems: activityItems,
            applicationActivities: applicationActivities
        )
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

// MARK: - 异步保存图片至系统相册辅助工具

@MainActor
final class PhotoLibrarySaver: NSObject {
    private var continuation: CheckedContinuation<Void, Error>?
    private static var activeSavers: Set<PhotoLibrarySaver> = []

    static func saveImage(_ image: UIImage) async throws {
        try await withCheckedThrowingContinuation { continuation in
            let saver = PhotoLibrarySaver()
            saver.continuation = continuation
            activeSavers.insert(saver)
            UIImageWriteToSavedPhotosAlbum(
                image,
                saver,
                #selector(PhotoLibrarySaver.image(_:didFinishSavingWithError:contextInfo:)),
                nil
            )
        }
    }

    @objc private func image(
        _ image: UIImage,
        didFinishSavingWithError error: Error?,
        contextInfo: UnsafeMutableRawPointer?
    ) {
        if let error {
            continuation?.resume(throwing: error)
        } else {
            continuation?.resume(returning: ())
        }
        continuation = nil
        Self.activeSavers.remove(self)
    }
}
