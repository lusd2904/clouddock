import SwiftUI
import UIKit

// MARK: - 轻量内存 + URLCache 图标缓存（彻底消除 AsyncImage 切页闪烁）

final class AppIconMemoryCache {
    static let shared = AppIconMemoryCache()

    private let cache: NSCache<NSString, UIImage> = {
        let c = NSCache<NSString, UIImage>()
        c.countLimit = 120
        c.totalCostLimit = 16 * 1024 * 1024
        return c
    }()

    private init() {}

    func image(for urlString: String) -> UIImage? {
        cache.object(forKey: urlString as NSString)
    }

    func store(_ image: UIImage, for urlString: String) {
        let cost = image.cgImage.map { $0.bytesPerRow * $0.height } ?? 64 * 1024
        cache.setObject(image, forKey: urlString as NSString, cost: cost)
    }
}

private struct CachedRemoteIconView<Fallback: View>: View {
    let urlString: String
    let size: CGFloat
    let cornerRadius: CGFloat
    @ViewBuilder let fallback: () -> Fallback

    @State private var loadedImage: UIImage? = nil

    private var displayImage: UIImage? {
        loadedImage ?? AppIconMemoryCache.shared.image(for: urlString)
    }

    var body: some View {
        Group {
            if let uiImage = displayImage {
                if urlString.lowercased().contains("favicon") {
                    Image(uiImage: uiImage)
                        .resizable()
                        .scaledToFit()
                        .padding(size * 0.19)
                        .background(
                            RoundedRectangle(cornerRadius: cornerRadius * 0.72, style: .continuous)
                                .fill(.white.opacity(0.92))
                                .padding(size * 0.1)
                        )
                } else {
                    Image(uiImage: uiImage)
                        .resizable()
                        .scaledToFill()
                        .frame(width: size, height: size)
                        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                }
            } else {
                fallback()
            }
        }
        .task(id: urlString) {
            await loadIfNeeded()
        }
    }

    @MainActor
    private func loadIfNeeded() async {
        if let cached = AppIconMemoryCache.shared.image(for: urlString) {
            loadedImage = cached
            return
        }
        guard let url = URL(string: urlString) else { return }
        var req = URLRequest(url: url, cachePolicy: .returnCacheDataElseLoad, timeoutInterval: 10)
        req.httpShouldHandleCookies = false

        if let cachedResp = URLCache.shared.cachedResponse(for: req),
           let img = UIImage(data: cachedResp.data) {
            AppIconMemoryCache.shared.store(img, for: urlString)
            loadedImage = img
            return
        }

        do {
            let (data, response) = try await URLSession.shared.data(for: req)
            if let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode),
               let img = UIImage(data: data) {
                let cached = CachedURLResponse(response: response, data: data)
                URLCache.shared.storeCachedResponse(cached, for: req)
                AppIconMemoryCache.shared.store(img, for: urlString)
                loadedImage = img
            }
        } catch {
            // 加载失败时静默保持 fallback 矢量符号
        }
    }
}

// MARK: - 桌面应用图标卡片（支持实景/自定义壁纸文字护底 + 无硬编码灰圈投影角标）

struct AppIconTileView: View {
    let app: CloudApp
    let isRunning: Bool
    var size: CGFloat = 58
    var badgeCount: Int = 0
    var badgeColor: Color = DesignTokens.dangerCoral

    @Environment(\.cloudDockTheme) private var theme
    @AppStorage("clouddock.wallpaper.customPath") private var customWallpaperPath: String = ""

    private var hasCustomWallpaper: Bool {
        BlurredWallpaperCache.resolveCustomWallpaperURL(path: customWallpaperPath) != nil
    }

    private var needsDarkBackdropText: Bool {
        hasCustomWallpaper || theme.isDarkTheme
    }

    private var isLightScenicWallpaper: Bool {
        !hasCustomWallpaper && !theme.isDarkTheme && theme.wallpaperImageName != nil
    }

    var body: some View {
        VStack(spacing: 6.5) {
            ZStack {
                AppGlyphBox(
                    iconURL: app.iconURL,
                    symbolName: app.symbolName,
                    accentHex: app.accentHex,
                    size: size,
                    cornerRadius: size * 0.28
                )
                .overlay(alignment: .bottomTrailing) {
                    if isRunning && !app.isSystemApp {
                        Circle()
                            .fill(DesignTokens.runningMint)
                            .frame(width: 10.5, height: 10.5)
                            .overlay(
                                Circle()
                                    .stroke(Color.white.opacity(0.88), lineWidth: 1.3)
                            )
                            .shadow(color: Color.black.opacity(0.28), radius: 3, y: 1)
                            .offset(x: 2.5, y: 2.5)
                    }
                }
                .overlay(alignment: .bottomLeading) {
                    if app.requireLock && !app.isSystemApp {
                        Image(systemName: "lock.fill")
                            .font(.system(size: 8.5, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 16, height: 16)
                            .background(Color.black.opacity(0.62), in: Circle())
                            .overlay(Circle().stroke(Color.white.opacity(0.45), lineWidth: 0.7))
                            .shadow(color: .black.opacity(0.25), radius: 2, y: 1)
                            .offset(x: -2.5, y: 2.5)
                    }
                }
                .overlay(alignment: .topTrailing) {
                    if badgeCount > 0 {
                        Text(badgeCount > 99 ? "99+" : "\(badgeCount)")
                            .font(.system(size: 10.5, weight: .heavy, design: .rounded))
                            .foregroundStyle(.white)
                            .padding(.horizontal, badgeCount > 9 ? 5.5 : 5)
                            .frame(minWidth: 19.5, minHeight: 19.5)
                            .background(badgeColor, in: Capsule())
                            .overlay(
                                Capsule().stroke(Color.white.opacity(0.35), lineWidth: 0.8)
                            )
                            .shadow(color: badgeColor.opacity(0.48), radius: 4, y: 2)
                            .offset(x: 5, y: -5)
                    }
                }
            }

            Text(app.name)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(hasCustomWallpaper ? Color.white : Color.primary)
                .lineLimit(1)
                .minimumScaleFactor(0.82)
                .frame(maxWidth: .infinity)
                .shadow(
                    color: needsDarkBackdropText
                        ? Color.black.opacity(0.58)
                        : (isLightScenicWallpaper ? Color.white.opacity(0.82) : Color.clear),
                    radius: needsDarkBackdropText ? 3 : 2.5,
                    x: 0,
                    y: needsDarkBackdropText ? 1 : 0.5
                )
        }
    }
}

struct AppGlyphBox: View {
    let iconURL: String?
    let symbolName: String
    let accentHex: String
    var size: CGFloat = 58
    var cornerRadius: CGFloat = DesignTokens.appIconCornerRadius

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .fill(DesignTokens.gradient(for: accentHex))

            if let iconURL, !iconURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                CachedRemoteIconView(
                    urlString: iconURL,
                    size: size,
                    cornerRadius: cornerRadius
                ) {
                    fallbackSymbol
                }
            } else {
                fallbackSymbol
            }

            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .strokeBorder(
                    LinearGradient(
                        colors: [.white.opacity(0.45), .white.opacity(0.08)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: 1
                )
        }
        .frame(width: size, height: size)
        .shadow(color: Color(hex: accentHex).opacity(0.28), radius: 8, x: 0, y: 5)
    }

    @ViewBuilder
    private var fallbackSymbol: some View {
        if symbolName.hasPrefix("text:") {
            let label = String(symbolName.dropFirst(5)).trimmingCharacters(in: .whitespacesAndNewlines)
            let display = label.isEmpty ? "云" : String(label.prefix(2))
            let fontSize: CGFloat = display.count == 1 ? size * 0.46 : size * 0.34
            Text(display)
                .font(.system(size: fontSize, weight: .bold, design: .serif))
                .foregroundStyle(.white)
                .shadow(color: .black.opacity(0.22), radius: 3, y: 2)
        } else {
            Image(systemName: symbolName)
                .font(.system(size: size * 0.42, weight: .semibold))
                .foregroundStyle(.white)
                .shadow(color: .black.opacity(0.18), radius: 3, y: 2)
        }
    }
}
