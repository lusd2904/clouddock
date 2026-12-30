import CoreImage
import CoreImage.CIFilterBuiltins
import SwiftUI
import UIKit

/// 轻量内存缓存：将实景壁纸和用户相册壁纸离线低分辨率高斯模糊后缓存，
/// 彻底消除二级页面每帧实时 `.blur(radius: 8)` 叠加毛玻璃带来的掉帧与 GPU 发热。
final class BlurredWallpaperCache {
    static let shared = BlurredWallpaperCache()

    private let cache: NSCache<NSString, UIImage> = {
        let c = NSCache<NSString, UIImage>()
        c.countLimit = 18
        c.totalCostLimit = 28 * 1024 * 1024 // 28 MB 上限
        return c
    }()

    private let ciContext = CIContext(options: [
        .cacheIntermediates: false
    ])

    private init() {}

    func clearCache() {
        cache.removeAllObjects()
    }

    /// 解析自定义壁纸相对/绝对路径，仅当文件真实存在时返回 URL
    static func resolveCustomWallpaperURL(path: String) -> URL? {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let url: URL
        if trimmed.hasPrefix("/") {
            url = URL(fileURLWithPath: trimmed)
        } else {
            guard let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else {
                return nil
            }
            url = docs.appendingPathComponent(trimmed)
        }
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// 获取 Asset 实景壁纸的离线预模糊缓存图
    func blurredAssetImage(named imageName: String, blurRadius: CGFloat) -> UIImage? {
        let quantized = Int((max(0, blurRadius) * 2).rounded())
        let key = "asset::\(imageName)::r\(quantized)" as NSString
        if let hit = cache.object(forKey: key) {
            return hit
        }
        guard let source = UIImage(named: imageName) else { return nil }
        let processed = processImage(source, blurRadius: blurRadius, maxDimension: blurRadius > 0.1 ? 420 : 1600)
        if let processed {
            let cost = estimatedBytes(of: processed)
            cache.setObject(processed, forKey: key, cost: cost)
        }
        return processed
    }

    /// 获取用户自定义相册壁纸（支持低内存降采样与离线高斯模糊缓存）
    func customWallpaperImage(path: String, blurRadius: CGFloat) -> UIImage? {
        guard let fileURL = Self.resolveCustomWallpaperURL(path: path) else { return nil }
        let vals = try? fileURL.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
        let mtime = Int(vals?.contentModificationDate?.timeIntervalSince1970 ?? 0)
        let fsize = vals?.fileSize ?? 0
        let quantized = Int((max(0, blurRadius) * 2).rounded())
        let key = "file::\(fileURL.path)::\(mtime)::\(fsize)::r\(quantized)" as NSString

        if let hit = cache.object(forKey: key) {
            return hit
        }
        guard let data = try? Data(contentsOf: fileURL),
              let source = UIImage(data: data) else {
            return nil
        }
        let maxDim: CGFloat = blurRadius > 0.1 ? 460 : 1600
        let processed = processImage(source, blurRadius: blurRadius, maxDimension: maxDim)
        if let processed {
            let cost = estimatedBytes(of: processed)
            cache.setObject(processed, forKey: key, cost: cost)
        }
        return processed
    }

    private func processImage(_ source: UIImage, blurRadius: CGFloat, maxDimension: CGFloat) -> UIImage? {
        let downsampled = downsample(source, maxDimension: maxDimension)
        guard blurRadius > 0.1 else { return downsampled }
        guard let ciInput = CIImage(image: downsampled) else { return downsampled }

        let extent = ciInput.extent
        let clamped = ciInput.clampedToExtent()
        let filter = CIFilter.gaussianBlur()
        filter.inputImage = clamped
        // 根据低分辨率画布自适应换算等效半径，保证与实时 .blur(radius:) 视觉一致
        let ratio = max(extent.width, extent.height) / 1000.0
        filter.radius = Float(max(1.5, blurRadius * max(0.75, ratio) * 1.45))

        guard let output = filter.outputImage?.cropped(to: extent),
              let cgImage = ciContext.createCGImage(output, from: extent) else {
            return downsampled
        }
        return UIImage(cgImage: cgImage, scale: 1.0, orientation: .up)
    }

    private func downsample(_ image: UIImage, maxDimension: CGFloat) -> UIImage {
        let size = image.size
        guard size.width > 0, size.height > 0 else { return image }
        let longest = max(size.width, size.height)
        let scaleFactor = longest > maxDimension ? (maxDimension / longest) : 1.0
        let targetSize = CGSize(
            width: max(1, (size.width * scaleFactor).rounded()),
            height: max(1, (size.height * scaleFactor).rounded())
        )
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: targetSize, format: format)
        return renderer.image { _ in
            image.draw(in: CGRect(origin: .zero, size: targetSize))
        }
    }

    private func estimatedBytes(of image: UIImage) -> Int {
        guard let cg = image.cgImage else { return 256 * 1024 }
        return cg.bytesPerRow * cg.height
    }
}

/// 云壳 5 大主题动态氛围背景 + 自定义相册壁纸引擎：
/// - 支持 `isPaused` + 退后台 + 系统“减少动态效果”自动暂停粒子渲染，零空转发热
/// - 支持用户自定义相册壁纸 + 离线高斯模糊预缓存 + 暗化遮罩
/// - 二级页面实景壁纸改用 `BlurredWallpaperCache` 离线低分辨模糊图，彻底告别实时 `.blur` 掉帧
struct CyberNexusBackground: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.cloudDockTheme) private var envTheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase

    @AppStorage("clouddock.wallpaper.customPath") private var storedCustomWallpaperPath: String = ""
    @AppStorage("clouddock.wallpaper.blurRadius") private var storedWallpaperBlurRadius: Double = 0.0
    @AppStorage("clouddock.wallpaper.dimOpacity") private var storedWallpaperDimOpacity: Double = 0.18

    var theme: AppAppearanceMode? = nil
    var showCyberParticles: Bool = true
    var isPaused: Bool = false
    var customWallpaperPath: String? = nil
    var wallpaperBlurRadius: Double? = nil
    var wallpaperDimOpacity: Double? = nil

    private var resolvedTheme: AppAppearanceMode {
        theme ?? envTheme
    }

    private var effectivePaused: Bool {
        isPaused || reduceMotion || scenePhase != .active
    }

    private var activeCustomPath: String {
        let raw = customWallpaperPath ?? storedCustomWallpaperPath
        return raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var activeBlurRadius: Double {
        wallpaperBlurRadius ?? storedWallpaperBlurRadius
    }

    private var activeDimOpacity: Double {
        wallpaperDimOpacity ?? storedWallpaperDimOpacity
    }

    var body: some View {
        ZStack {
            if !activeCustomPath.isEmpty,
               let customImage = BlurredWallpaperCache.shared.customWallpaperImage(
                   path: activeCustomPath,
                   blurRadius: showCyberParticles ? CGFloat(activeBlurRadius) : max(10, CGFloat(activeBlurRadius))
               ) {
                customWallpaperLayer(image: customImage)
            } else {
                presetThemeBackground
            }
        }
        .ignoresSafeArea()
    }

    @ViewBuilder
    private var presetThemeBackground: some View {
        switch resolvedTheme {
        case .light:
            auroraLayer(isDark: false)
            if showCyberParticles && !reduceMotion {
                CyberParticlesCanvas(isDark: false, isPaused: effectivePaused)
                    .allowsHitTesting(false)
            }
        case .dark:
            auroraLayer(isDark: true)
            if showCyberParticles && !reduceMotion {
                CyberParticlesCanvas(isDark: true, isPaused: effectivePaused)
                    .allowsHitTesting(false)
            }
        case .sunrise:
            sunriseLayer
            if showCyberParticles && !reduceMotion {
                SunriseGlowParticlesCanvas(isPaused: effectivePaused)
                    .allowsHitTesting(false)
            }
        case .sunset:
            sunsetLayer
            if showCyberParticles && !reduceMotion {
                SunsetTwilightCanvas(isPaused: effectivePaused)
                    .allowsHitTesting(false)
            }
        case .snow:
            snowLayer
            if showCyberParticles && !reduceMotion {
                SnowfallCanvas(isPaused: effectivePaused)
                    .allowsHitTesting(false)
            }
        }
    }

    private func customWallpaperLayer(image: UIImage) -> some View {
        let dim = showCyberParticles
            ? min(max(activeDimOpacity, 0.0), 0.78)
            : min(max(activeDimOpacity + 0.14, 0.24), 0.82)
        return GeometryReader { geo in
            ZStack {
                (resolvedTheme.isDarkTheme ? Color(hex: "#020617") : Color(hex: "#0F172A"))
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
                    .frame(width: geo.size.width, height: geo.size.height)
                    .clipped()
                Color.black.opacity(dim)
            }
        }
    }

    // MARK: - 1. 晴空浅色 & 极夜深色

    private func auroraLayer(isDark: Bool) -> some View {
        ZStack {
            (isDark ? Color(hex: "#020617") : Color(hex: "#E2E8F0"))

            GeometryReader { geo in
                let w = geo.size.width
                let h = geo.size.height
                ZStack {
                    RadialGradient(
                        colors: [
                            isDark ? Color(hex: "#3B82F6").opacity(0.42) : Color(hex: "#60A5FA").opacity(0.55),
                            Color.clear
                        ],
                        center: UnitPoint(x: 0.10, y: 0.18),
                        startRadius: 8,
                        endRadius: max(w, h) * 0.52
                    )

                    RadialGradient(
                        colors: [
                            isDark ? Color(hex: "#9333EA").opacity(0.38) : Color(hex: "#C084FC").opacity(0.48),
                            Color.clear
                        ],
                        center: UnitPoint(x: 0.90, y: 0.82),
                        startRadius: 8,
                        endRadius: max(w, h) * 0.52
                    )

                    RadialGradient(
                        colors: [
                            isDark ? Color(hex: "#10B981").opacity(0.22) : Color(hex: "#34D399").opacity(0.34),
                            Color.clear
                        ],
                        center: UnitPoint(x: 0.50, y: 0.50),
                        startRadius: 8,
                        endRadius: max(w, h) * 0.58
                    )
                }
            }
        }
    }

    // MARK: - 2. 晨曦日出（高清实景壁纸 + 预缓存二级页模糊）

    private var sunriseLayer: some View {
        scenicWallpaperLayer(
            imageName: "ThemeBgSunrise",
            fallbackBottom: Color(hex: "#FCE7D8"),
            overlayTint: Color(hex: "#FFF7ED").opacity(showCyberParticles ? 0.04 : 0.16)
        )
    }

    // MARK: - 3. 暮色夕阳（高清实景壁纸 + 预缓存二级页模糊）

    private var sunsetLayer: some View {
        scenicWallpaperLayer(
            imageName: "ThemeBgSunset",
            fallbackBottom: Color(hex: "#1D1028"),
            overlayTint: Color(hex: "#1A0D24").opacity(showCyberParticles ? 0.08 : 0.24)
        )
    }

    // MARK: - 4. 凛冬雪景（高清实景壁纸 + 预缓存二级页模糊）

    private var snowLayer: some View {
        scenicWallpaperLayer(
            imageName: "ThemeBgSnow",
            fallbackBottom: Color(hex: "#E6F0FA"),
            overlayTint: Color(hex: "#F0F9FF").opacity(showCyberParticles ? 0.04 : 0.18)
        )
    }

    private func scenicWallpaperLayer(imageName: String, fallbackBottom: Color, overlayTint: Color) -> some View {
        GeometryReader { geo in
            ZStack {
                fallbackBottom
                if !showCyberParticles,
                   let blurred = BlurredWallpaperCache.shared.blurredAssetImage(named: imageName, blurRadius: 10) {
                    Image(uiImage: blurred)
                        .resizable()
                        .scaledToFill()
                        .frame(width: geo.size.width, height: geo.size.height)
                        .clipped()
                } else {
                    Image(imageName)
                        .resizable()
                        .scaledToFill()
                        .frame(width: geo.size.width, height: geo.size.height)
                        .clipped()
                }
                overlayTint
            }
        }
    }
}

/// 日出晨光浮尘粒子（柔和温暖上浮）
private struct SunriseGlowParticlesCanvas: View {
    let isPaused: Bool

    private struct Dust {
        let x: Double
        let y: Double
        let speed: Double
        let size: CGFloat
        let phase: Double
        let opacity: Double
    }

    private static let particles: [Dust] = {
        var list: [Dust] = []
        var seed: UInt64 = 20260701
        func rand() -> Double {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return Double((seed >> 33) & 0x7FFFFFFF) / Double(0x7FFFFFFF)
        }
        for _ in 0..<24 {
            list.append(Dust(
                x: rand(),
                y: rand(),
                speed: 0.012 + rand() * 0.018,
                size: CGFloat(2.5 + rand() * 4.5),
                phase: rand() * .pi * 2,
                opacity: 0.25 + rand() * 0.45
            ))
        }
        return list
    }()

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 20.0, paused: isPaused)) { timeline in
            Canvas { context, size in
                let t = timeline.date.timeIntervalSinceReferenceDate
                guard size.width > 0, size.height > 0 else { return }
                for p in Self.particles {
                    let ny = (1.0 - (p.y + t * p.speed).truncatingRemainder(dividingBy: 1.0))
                    let nx = p.x + sin(t * 0.6 + p.phase) * 0.025
                    let cx = nx * size.width
                    let cy = ny * size.height
                    let rect = CGRect(x: cx - p.size / 2, y: cy - p.size / 2, width: p.size, height: p.size)
                    let twinkle = 0.65 + 0.35 * sin(t * 1.4 + p.phase)
                    context.fill(
                        Path(ellipseIn: rect),
                        with: .color(Color(hex: "#FFFBEB").opacity(p.opacity * twinkle))
                    )
                }
            }
        }
    }
}

/// 夕阳暮色天顶微星
private struct SunsetTwilightCanvas: View {
    let isPaused: Bool

    private struct Star {
        let x: Double
        let y: Double
        let size: CGFloat
        let phase: Double
        let opacity: Double
    }

    private static let stars: [Star] = {
        var list: [Star] = []
        var seed: UInt64 = 20260909
        func rand() -> Double {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return Double((seed >> 33) & 0x7FFFFFFF) / Double(0x7FFFFFFF)
        }
        for _ in 0..<28 {
            list.append(Star(
                x: rand(),
                y: rand() * 0.48,
                size: CGFloat(1.4 + rand() * 2.2),
                phase: rand() * .pi * 2,
                opacity: 0.30 + rand() * 0.55
            ))
        }
        return list
    }()

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 15.0, paused: isPaused)) { timeline in
            Canvas { context, size in
                let t = timeline.date.timeIntervalSinceReferenceDate
                guard size.width > 0, size.height > 0 else { return }
                for s in Self.stars {
                    let twinkle = 0.45 + 0.55 * sin(t * 1.5 + s.phase)
                    let rect = CGRect(x: s.x * size.width, y: s.y * size.height, width: s.size, height: s.size)
                    context.fill(
                        Path(ellipseIn: rect),
                        with: .color(Color(hex: "#FEF3C7").opacity(s.opacity * twinkle))
                    )
                }
            }
        }
    }
}

/// 凛冬雪景多景深柔和飘雪
private struct SnowfallCanvas: View {
    let isPaused: Bool

    private struct Flake {
        let x: Double
        let y: Double
        let speed: Double
        let driftAmp: Double
        let driftFreq: Double
        let phase: Double
        let radius: CGFloat
        let opacity: Double
    }

    private static let flakes: [Flake] = {
        var list: [Flake] = []
        var seed: UInt64 = 20261230
        func rand() -> Double {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return Double((seed >> 33) & 0x7FFFFFFF) / Double(0x7FFFFFFF)
        }
        for _ in 0..<48 {
            let depth = rand()
            list.append(Flake(
                x: rand(),
                y: rand(),
                speed: 0.025 + depth * 0.048,
                driftAmp: 0.012 + depth * 0.024,
                driftFreq: 0.5 + rand() * 0.9,
                phase: rand() * .pi * 2,
                radius: CGFloat(1.6 + depth * 3.2),
                opacity: 0.42 + depth * 0.48
            ))
        }
        return list
    }()

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 24.0, paused: isPaused)) { timeline in
            Canvas { context, size in
                let t = timeline.date.timeIntervalSinceReferenceDate
                guard size.width > 0, size.height > 0 else { return }
                for f in Self.flakes {
                    let ny = (f.y + t * f.speed).truncatingRemainder(dividingBy: 1.04) - 0.02
                    let nx = f.x + sin(t * f.driftFreq + f.phase) * f.driftAmp
                    let cx = nx * size.width
                    let cy = ny * size.height
                    let d = f.radius * 2
                    let rect = CGRect(x: cx - f.radius, y: cy - f.radius, width: d, height: d)
                    context.fill(
                        Path(ellipseIn: rect),
                        with: .color(Color.white.opacity(f.opacity))
                    )
                }
            }
        }
    }
}

/// 赛博神经网格与流星画布（使用预解析 Symbol 纹理避免每帧重复排版 Text）
private struct CyberParticlesCanvas: View {
    let isDark: Bool
    let isPaused: Bool

    private static let uniqueGlyphs = ["0", "1", "A", "B", "C", "D", "E", "F"]

    private struct NodeSeed {
        let x0: Double
        let y0: Double
        let vx: Double
        let vy: Double
        let glyphIndex: Int
        let scale: CGFloat
    }

    private struct MeteorSeed {
        let startX: Double
        let startY: Double
        let dx: Double
        let dy: Double
        let speed: Double
        let phase: Double
        let length: Double
    }

    private static let nodes: [NodeSeed] = {
        let mapping = [0, 1, 2, 3, 4, 5, 6, 7, 0, 1]
        var list: [NodeSeed] = []
        var seed: UInt64 = 20261229
        func nextRand() -> Double {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return Double((seed >> 33) & 0x7FFFFFFF) / Double(0x7FFFFFFF)
        }
        for i in 0..<26 {
            list.append(NodeSeed(
                x0: nextRand(),
                y0: nextRand(),
                vx: (nextRand() - 0.5) * 0.042,
                vy: (nextRand() - 0.5) * 0.032,
                glyphIndex: mapping[i % mapping.count],
                scale: CGFloat(0.82 + nextRand() * 0.36)
            ))
        }
        return list
    }()

    private static let meteors: [MeteorSeed] = [
        MeteorSeed(startX: -0.2, startY: 0.22, dx: 1.4, dy: 0.18, speed: 0.13, phase: 0.0, length: 130),
        MeteorSeed(startX: 1.2, startY: 0.58, dx: -1.4, dy: -0.14, speed: 0.11, phase: 0.42, length: 150),
        MeteorSeed(startX: -0.15, startY: 0.1, dx: 1.3, dy: 0.9, speed: 0.09, phase: 0.74, length: 165)
    ]

    var body: some View {
        let textColor = isDark ? Color(hex: "#38BDF8").opacity(0.58) : Color(hex: "#0284C7").opacity(0.42)
        return TimelineView(.animation(minimumInterval: 1.0 / 24.0, paused: isPaused)) { timeline in
            Canvas { context, size in
                let t = timeline.date.timeIntervalSinceReferenceDate
                let w = size.width
                let h = size.height
                guard w > 0, h > 0 else { return }

                for m in Self.meteors {
                    let progress = (t * m.speed + m.phase).truncatingRemainder(dividingBy: 1.25)
                    let curX = (m.startX + m.dx * progress) * w
                    let curY = (m.startY + m.dy * progress) * h
                    let angle = atan2(m.dy * h, m.dx * w)
                    let tailX = curX - cos(angle) * m.length
                    let tailY = curY - sin(angle) * m.length

                    var path = Path()
                    path.move(to: CGPoint(x: tailX, y: tailY))
                    path.addLine(to: CGPoint(x: curX, y: curY))

                    let headColor = isDark ? Color(hex: "#38BDF8").opacity(0.55) : Color(hex: "#0284C7").opacity(0.38)
                    let shading = GraphicsContext.Shading.linearGradient(
                        Gradient(colors: [.clear, headColor]),
                        startPoint: CGPoint(x: tailX, y: tailY),
                        endPoint: CGPoint(x: curX, y: curY)
                    )
                    context.stroke(path, with: shading, lineWidth: 1.8)

                    let headRect = CGRect(x: curX - 2.5, y: curY - 2.5, width: 5, height: 5)
                    context.fill(
                        Path(ellipseIn: headRect),
                        with: .color(isDark ? Color(hex: "#BAE6FD").opacity(0.85) : Color(hex: "#0284C7").opacity(0.65))
                    )
                }

                let positions: [CGPoint] = Self.nodes.map { n in
                    let rx = Self.pingPong(n.x0 + n.vx * t)
                    let ry = Self.pingPong(n.y0 + n.vy * t)
                    return CGPoint(x: rx * w, y: ry * h)
                }

                let maxDist: CGFloat = 128
                let baseLineColor = isDark ? Color(hex: "#38BDF8") : Color(hex: "#0284C7")
                for i in 0..<positions.count {
                    for j in (i + 1)..<positions.count {
                        let p1 = positions[i]
                        let p2 = positions[j]
                        let dist = hypot(p1.x - p2.x, p1.y - p2.y)
                        if dist < maxDist {
                            let alpha = (1.0 - dist / maxDist) * (isDark ? 0.24 : 0.18)
                            var seg = Path()
                            seg.move(to: p1)
                            seg.addLine(to: p2)
                            context.stroke(seg, with: .color(baseLineColor.opacity(alpha)), lineWidth: 0.8)
                        }
                    }
                }

                // 预解析的 8 个字符 Symbol 纹理直接复用绘制，避免每帧 26 次 Text 布局
                var resolvedSymbols: [GraphicsContext.ResolvedSymbol?] = Array(repeating: nil, count: Self.uniqueGlyphs.count)
                for idx in 0..<Self.uniqueGlyphs.count {
                    resolvedSymbols[idx] = context.resolveSymbol(id: idx)
                }

                for (idx, n) in Self.nodes.enumerated() {
                    guard let sym = resolvedSymbols[n.glyphIndex] else { continue }
                    context.drawLayer { layer in
                        layer.translateBy(x: positions[idx].x, y: positions[idx].y)
                        layer.scaleBy(x: n.scale, y: n.scale)
                        layer.draw(sym, at: .zero)
                    }
                }
            } symbols: {
                ForEach(0..<Self.uniqueGlyphs.count, id: \.self) { idx in
                    Text(Self.uniqueGlyphs[idx])
                        .font(.system(size: 13, weight: .bold, design: .monospaced))
                        .foregroundStyle(textColor)
                        .tag(idx)
                }
            }
        }
    }

    private static func pingPong(_ value: Double) -> Double {
        let mod = value.truncatingRemainder(dividingBy: 2.0)
        let positive = mod < 0 ? mod + 2.0 : mod
        return positive <= 1.0 ? positive : (2.0 - positive)
    }
}
