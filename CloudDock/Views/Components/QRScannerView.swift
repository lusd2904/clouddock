import SwiftUI
import AVFoundation

struct QRScannerSheet: View {
    @Environment(\.dismiss) private var dismiss
    var title: String = "扫描二维码"
    var subtitle: String = "支持网址、app-manifest.json、registry.json 或应用配置二维码"
    let onScanned: (String) -> Void

    @State private var isTorchOn = false
    @State private var cameraError: String? = nil
    @State private var hasScanned = false

    var body: some View {
        NavigationStack {
            ZStack {
                Color.black.ignoresSafeArea()

                #if targetEnvironment(simulator)
                simulatorFallbackView
                #else
                if let cameraError {
                    permissionDeniedView(message: cameraError)
                } else {
                    CameraPreviewRepresentable(
                        isTorchOn: $isTorchOn,
                        onCodeDetected: { code in
                            guard !hasScanned else { return }
                            hasScanned = true
                            UINotificationFeedbackGenerator().notificationOccurred(.success)
                            onScanned(code)
                            dismiss()
                        },
                        onError: { err in
                            cameraError = err
                        }
                    )
                    .ignoresSafeArea()

                    scanOverlay
                }
                #endif
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbarColorScheme(.dark, for: .navigationBar)
            .toolbarBackground(.visible, for: .navigationBar)
            .toolbarBackground(Color.black.opacity(0.6), for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                        .foregroundStyle(.white)
                }
                #if !targetEnvironment(simulator)
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        isTorchOn.toggle()
                    } label: {
                        Image(systemName: isTorchOn ? "flashlight.on.fill" : "flashlight.off.fill")
                            .foregroundStyle(isTorchOn ? DesignTokens.warningAmber : .white)
                    }
                }
                #endif
            }
        }
    }

    private var scanOverlay: some View {
        VStack(spacing: 24) {
            Spacer()

            ZStack {
                RoundedRectangle(cornerRadius: 24, style: .continuous)
                    .strokeBorder(
                        LinearGradient(
                            colors: [DesignTokens.auroraCyan, DesignTokens.runningMint],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ),
                        lineWidth: 3
                    )
                    .frame(width: 248, height: 248)
                    .shadow(color: DesignTokens.auroraCyan.opacity(0.5), radius: 12)

                ScanLineView()
                    .frame(width: 224, height: 224)
                    .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
            }

            Text(subtitle)
                .font(.caption)
                .foregroundStyle(.white.opacity(0.88))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 18)
                .padding(.vertical, 10)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .padding(.horizontal, 24)

            Spacer()
        }
    }

    private func permissionDeniedView(message: String) -> some View {
        VStack(spacing: 16) {
            Image(systemName: "camera.fill")
                .font(.system(size: 42))
                .foregroundStyle(DesignTokens.warningAmber)
            Text("无法访问相机")
                .font(.headline)
                .foregroundStyle(.white)
            Text(message)
                .font(.caption)
                .foregroundStyle(.white.opacity(0.72))
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
            if let url = URL(string: UIApplication.openSettingsURLString) {
                Link("前往系统设置开启相机权限", destination: url)
                    .buttonStyle(.borderedProminent)
                    .tint(DesignTokens.auroraBlue)
            }
        }
    }

    private var simulatorFallbackView: some View {
        VStack(spacing: 16) {
            Image(systemName: "qrcode.viewfinder")
                .font(.system(size: 48))
                .foregroundStyle(DesignTokens.auroraCyan)
            Text("当前运行在模拟器中（无物理摄像头）")
                .font(.headline)
                .foregroundStyle(.white)
            Text("在真机上将自动调用 AVFoundation 实时扫码。你可以点击下方按钮模拟扫码结果：")
                .font(.caption)
                .foregroundStyle(.white.opacity(0.75))
                .multilineTextAlignment(.center)
                .padding(.horizontal, 28)

            VStack(spacing: 10) {
                Button("模拟扫入：https://www.apple.com") {
                    onScanned("https://www.apple.com")
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .tint(DesignTokens.auroraBlue)

                Button("模拟扫入：JSON 应用清单") {
                    onScanned("""
                    {"id":"demo.qr.app","name":"扫码演示应用","entry":"https://example.com","symbol":"qrcode","themeColor":"#059669","category":"效率工具","bottomBarMode":"pill"}
                    """)
                    dismiss()
                }
                .buttonStyle(.bordered)
                .tint(.white)
            }
        }
    }
}

private struct ScanLineView: View {
    @State private var offsetY: CGFloat = -96

    var body: some View {
        Rectangle()
            .fill(
                LinearGradient(
                    colors: [.clear, DesignTokens.auroraCyan.opacity(0.85), .clear],
                    startPoint: .leading,
                    endPoint: .trailing
                )
            )
            .frame(height: 2.5)
            .shadow(color: DesignTokens.auroraCyan, radius: 6)
            .offset(y: offsetY)
            .onAppear {
                withAnimation(.easeInOut(duration: 1.8).repeatForever(autoreverses: true)) {
                    offsetY = 96
                }
            }
    }
}

private struct CameraPreviewRepresentable: UIViewControllerRepresentable {
    @Binding var isTorchOn: Bool
    let onCodeDetected: (String) -> Void
    let onError: (String) -> Void

    func makeUIViewController(context: Context) -> QRScannerViewController {
        let vc = QRScannerViewController()
        vc.onCodeDetected = onCodeDetected
        vc.onError = onError
        return vc
    }

    func updateUIViewController(_ uiViewController: QRScannerViewController, context: Context) {
        uiViewController.setTorch(on: isTorchOn)
    }
}

private final class QRScannerViewController: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
    var onCodeDetected: ((String) -> Void)?
    var onError: ((String) -> Void)?

    private let session = AVCaptureSession()
    private var previewLayer: AVCaptureVideoPreviewLayer?
    private var isConfigured = false

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        checkPermissionAndConfigure()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        previewLayer?.frame = view.bounds
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        setTorch(on: false)
        if session.isRunning {
            DispatchQueue.global(qos: .userInitiated).async { [session] in
                session.stopRunning()
            }
        }
    }

    func setTorch(on: Bool) {
        guard let device = AVCaptureDevice.default(for: .video), device.hasTorch else { return }
        do {
            try device.lockForConfiguration()
            device.torchMode = on ? .on : .off
            device.unlockForConfiguration()
        } catch {}
    }

    private func checkPermissionAndConfigure() {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            configureSession()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                DispatchQueue.main.async {
                    if granted {
                        self?.configureSession()
                    } else {
                        self?.onError?("请在系统设置中允许「云壳」使用相机以扫描二维码。")
                    }
                }
            }
        default:
            onError?("相机权限已关闭，请前往「设置 → 隐私与安全性 → 相机」中开启。")
        }
    }

    private func configureSession() {
        guard !isConfigured else { return }
        guard let device = AVCaptureDevice.default(for: .video) else {
            onError?("未检测到可用摄像头。")
            return
        }
        do {
            let input = try AVCaptureDeviceInput(device: device)
            guard session.canAddInput(input) else {
                onError?("无法初始化相机输入源。")
                return
            }
            session.addInput(input)

            let output = AVCaptureMetadataOutput()
            guard session.canAddOutput(output) else {
                onError?("无法初始化二维码识别输出。")
                return
            }
            session.addOutput(output)
            output.setMetadataObjectsDelegate(self, queue: .main)
            output.metadataObjectTypes = [.qr, .ean13, .ean8, .code128, .code39, .pdf417]

            let layer = AVCaptureVideoPreviewLayer(session: session)
            layer.videoGravity = .resizeAspectFill
            layer.frame = view.bounds
            view.layer.addSublayer(layer)
            previewLayer = layer
            isConfigured = true

            DispatchQueue.global(qos: .userInitiated).async { [session] in
                session.startRunning()
            }
        } catch {
            onError?(error.localizedDescription)
        }
    }

    func metadataOutput(
        _ output: AVCaptureMetadataOutput,
        didOutput metadataObjects: [AVMetadataObject],
        from connection: AVCaptureConnection
    ) {
        guard let readable = metadataObjects.first as? AVMetadataMachineReadableCodeObject,
              let value = readable.stringValue,
              !value.isEmpty else {
            return
        }
        DispatchQueue.global(qos: .userInitiated).async { [session] in
            session.stopRunning()
        }
        onCodeDetected?(value)
    }
}
