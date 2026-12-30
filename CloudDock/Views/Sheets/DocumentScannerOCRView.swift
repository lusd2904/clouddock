import PhotosUI
import SwiftUI
import UIKit
import VisionKit

/// 扫描文档与提取文字（真机支持 VisionKit 连拍扫描，模拟器与相册图片支持 PhotosPicker 离线提取文字、合成 PDF 与分享）
struct DocumentScannerOCRView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.cloudDockTheme) private var cloudTheme

    var embeddedInNavigation: Bool = false
    var onBridgeResult: (([String: Any]) -> Void)? = nil
    let onToast: (String) -> Void

    @State private var scannedImages: [UIImage] = []
    @State private var extractedText: String = ""
    @State private var isRecognizing: Bool = false
    @State private var isSavingPDF: Bool = false
    @State private var showCameraScanner: Bool = false
    @State private var pickedPhotoItems: [PhotosPickerItem] = []
    @State private var sharePDFURL: URL? = nil
    @State private var savedPDFPath: String? = nil
    @State private var errorMessage: String? = nil

    private var supportsCameraScan: Bool {
        VNDocumentCameraViewController.isSupported
    }

    var body: some View {
        Group {
            if embeddedInNavigation {
                scannerBody
            } else {
                NavigationStack {
                    scannerBody
                }
            }
        }
    }

    private var scannerBody: some View {
        ScrollView {
            VStack(spacing: 16) {
                // 1. 扫描与选图入口卡
                VStack(spacing: 12) {
                    ZStack {
                        Circle()
                            .fill(cloudTheme.accentColor.opacity(0.15))
                            .frame(width: 60, height: 60)
                        Image(systemName: "doc.viewfinder.fill")
                            .font(.system(size: 26, weight: .bold))
                            .foregroundStyle(cloudTheme.accentColor)
                    }

                    Text("拍照扫描文档或从相册选图")
                        .font(.headline)
                    Text("自动离线识别中英文文字，并可一键合成为高清 PDF 保存或分享。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)

                    HStack(spacing: 10) {
                        if supportsCameraScan {
                            Button {
                                showCameraScanner = true
                            } label: {
                                Label("相机扫描", systemImage: "camera.viewfinder")
                                    .font(.subheadline.bold())
                                    .foregroundStyle(.white)
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 12)
                                    .background(cloudTheme.primaryButtonGradient, in: RoundedRectangle(cornerRadius: 13, style: .continuous))
                            }
                            .buttonStyle(.plain)
                        }

                        PhotosPicker(
                            selection: $pickedPhotoItems,
                            maxSelectionCount: 12,
                            matching: .images,
                            photoLibrary: .shared()
                        ) {
                            Label(supportsCameraScan ? "相册选图" : "从相册选图识别", systemImage: "photo.on.rectangle.angled")
                                .font(.subheadline.bold())
                                .foregroundStyle(supportsCameraScan ? cloudTheme.accentColor : .white)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 12)
                                .background {
                                    if supportsCameraScan {
                                        RoundedRectangle(cornerRadius: 13, style: .continuous)
                                            .fill(cloudTheme.accentColor.opacity(0.14))
                                    } else {
                                        RoundedRectangle(cornerRadius: 13, style: .continuous)
                                            .fill(cloudTheme.primaryButtonGradient)
                                    }
                                }
                        }
                        .buttonStyle(.plain)
                    }

                    if !supportsCameraScan {
                        Text("当前设备不支持文档相机连拍，已自动切换为相册选图识别。")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                }
                .padding(16)
                .background(cardBackground)

                if let errorMessage {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(DesignTokens.dangerCoral)
                        Text(errorMessage)
                            .font(.caption)
                            .foregroundStyle(DesignTokens.dangerCoral)
                        Spacer()
                    }
                    .padding(12)
                    .background(cardBackground)
                }

                // 2. 已扫描页缩略图
                if !scannedImages.isEmpty {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text("已选文档（\(scannedImages.count) 页）")
                                .font(.caption.bold())
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button("清空重来") {
                                scannedImages.removeAll()
                                extractedText = ""
                                savedPDFPath = nil
                                errorMessage = nil
                            }
                            .font(.caption.bold())
                            .foregroundStyle(DesignTokens.dangerCoral)
                            .buttonStyle(.plain)
                        }

                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 10) {
                                ForEach(Array(scannedImages.enumerated()), id: \.offset) { idx, img in
                                    ZStack(alignment: .bottomTrailing) {
                                        Image(uiImage: img)
                                            .resizable()
                                            .scaledToFill()
                                            .frame(width: 82, height: 112)
                                            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                                            .overlay(
                                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                                    .stroke(Color.primary.opacity(0.12), lineWidth: 0.8)
                                            )
                                        Text("第 \(idx + 1) 页")
                                            .font(.system(size: 9, weight: .bold))
                                            .foregroundStyle(.white)
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 2)
                                            .background(Color.black.opacity(0.65), in: Capsule())
                                            .padding(4)
                                    }
                                }
                            }
                        }

                        // PDF 保存与分享操作
                        HStack(spacing: 10) {
                            Button {
                                saveAsPDFToDownloads()
                            } label: {
                                HStack(spacing: 5) {
                                    if isSavingPDF { ProgressView().controlSize(.mini) }
                                    Image(systemName: "arrow.down.doc.fill")
                                    Text("存为 PDF")
                                }
                                .font(.caption.bold())
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 10)
                            }
                            .buttonStyle(.bordered)
                            .tint(cloudTheme.accentColor)
                            .disabled(isSavingPDF)

                            Button {
                                shareScannedPDF()
                            } label: {
                                Label("分享 PDF", systemImage: "square.and.arrow.up")
                                    .font(.caption.bold())
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 10)
                            }
                            .buttonStyle(.bordered)
                            .tint(DesignTokens.runningMint)
                        }
                    }
                    .padding(14)
                    .background(cardBackground)
                }

                // 3. 识别结果与编辑区
                if isRecognizing || !extractedText.isEmpty {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text("提取的文字")
                                .font(.caption.bold())
                                .foregroundStyle(.secondary)
                            Spacer()
                            if isRecognizing {
                                HStack(spacing: 6) {
                                    ProgressView().controlSize(.mini)
                                    Text("正在本地识别...")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                            } else {
                                Text("\(extractedText.count) 字")
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.tertiary)
                            }
                        }

                        TextEditor(text: $extractedText)
                            .font(.subheadline)
                            .scrollContentBackground(.hidden)
                            .frame(minHeight: 190)
                            .padding(8)
                            .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 12, style: .continuous))

                        HStack(spacing: 10) {
                            Button {
                                UIPasteboard.general.string = extractedText
                                onToast("已复制识别文字")
                            } label: {
                                Label("复制文字", systemImage: "doc.on.doc")
                                    .font(.caption.bold())
                                    .foregroundStyle(.white)
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 11)
                                    .background(cloudTheme.accentColor, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                            }
                            .buttonStyle(.plain)
                            .disabled(extractedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                            if onBridgeResult != nil {
                                Button {
                                    deliverBridgeResultAndClose()
                                } label: {
                                    Label("使用结果", systemImage: "checkmark.circle.fill")
                                        .font(.caption.bold())
                                        .foregroundStyle(.white)
                                        .frame(maxWidth: .infinity)
                                        .padding(.vertical, 11)
                                        .background(DesignTokens.runningMint, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                    .padding(14)
                    .background(cardBackground)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 14)
        }
        .cloudGlassForm(theme: cloudTheme)
        .navigationTitle("扫描文档")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if !embeddedInNavigation {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
            if onBridgeResult != nil && !scannedImages.isEmpty {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") {
                        deliverBridgeResultAndClose()
                    }
                    .bold()
                }
            }
        }
        .fullScreenCover(isPresented: $showCameraScanner) {
            VNDocumentCameraScannerSheet(
                onScanned: { images in
                    showCameraScanner = false
                    handleNewImages(images)
                },
                onCancel: {
                    showCameraScanner = false
                },
                onError: { err in
                    showCameraScanner = false
                    errorMessage = err.localizedDescription
                }
            )
            .ignoresSafeArea()
        }
        .sheet(isPresented: Binding(
            get: { sharePDFURL != nil },
            set: { if !$0 { sharePDFURL = nil } }
        )) {
            if let url = sharePDFURL {
                SystemShareSheet(activityItems: [url])
            }
        }
        .onChange(of: pickedPhotoItems) { _, newItems in
            guard !newItems.isEmpty else { return }
            Task { await loadPickedPhotos(newItems) }
        }
    }

    private var cardBackground: some View {
        DesignTokens.settingsRowBackground(for: cloudTheme)
            .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .stroke(DesignTokens.homeWidgetBorder(for: cloudTheme).opacity(0.65), lineWidth: 0.8)
            )
    }

    private func loadPickedPhotos(_ items: [PhotosPickerItem]) async {
        var loaded: [UIImage] = []
        for item in items {
            if let data = try? await item.loadTransferable(type: Data.self),
               let img = UIImage(data: data) {
                loaded.append(img)
            }
        }
        pickedPhotoItems = []
        guard !loaded.isEmpty else {
            errorMessage = "未能读取选中的图片"
            return
        }
        handleNewImages(loaded)
    }

    private func handleNewImages(_ images: [UIImage]) {
        scannedImages = images
        savedPDFPath = nil
        errorMessage = nil
        Task { await runTextRecognition(on: images) }
    }

    private func runTextRecognition(on images: [UIImage]) async {
        isRecognizing = true
        defer { isRecognizing = false }
        do {
            let text = try await NativeHardwareBridge.shared.recognizeText(from: images)
            extractedText = text
            if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                onToast("未识别到清晰文字，仍可存为 PDF")
            } else {
                onToast("已提取 \(images.count) 页文档文字")
            }
        } catch {
            errorMessage = error.localizedDescription
            onToast("文字提取失败：\(error.localizedDescription)")
        }
    }

    private func saveAsPDFToDownloads() {
        guard !scannedImages.isEmpty else { return }
        isSavingPDF = true
        defer { isSavingPDF = false }
        do {
            let savedURL = try NativeHardwareBridge.shared.saveScannedPDF(from: scannedImages)
            savedPDFPath = savedURL.path
            onToast("已保存到「下载的文件」：\(savedURL.lastPathComponent)")
        } catch {
            errorMessage = error.localizedDescription
            onToast("保存 PDF 失败：\(error.localizedDescription)")
        }
    }

    private func shareScannedPDF() {
        guard !scannedImages.isEmpty else { return }
        let data = NativeHardwareBridge.shared.makePDF(from: scannedImages)
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("扫描文档-\(formatter.string(from: Date())).pdf")
        do {
            try data.write(to: tempURL, options: .atomic)
            sharePDFURL = tempURL
        } catch {
            onToast("生成分享文件失败：\(error.localizedDescription)")
        }
    }

    private func deliverBridgeResultAndClose() {
        var result: [String: Any] = [
            "text": extractedText,
            "pageCount": scannedImages.count
        ]
        if let savedPDFPath {
            result["pdfPath"] = savedPDFPath
        }
        onBridgeResult?(result)
        dismiss()
    }
}

// MARK: - VisionKit 文档相机封装

private struct VNDocumentCameraScannerSheet: UIViewControllerRepresentable {
    let onScanned: ([UIImage]) -> Void
    let onCancel: () -> Void
    let onError: (Error) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onScanned: onScanned, onCancel: onCancel, onError: onError)
    }

    func makeUIViewController(context: Context) -> VNDocumentCameraViewController {
        let vc = VNDocumentCameraViewController()
        vc.delegate = context.coordinator
        return vc
    }

    func updateUIViewController(_ uiViewController: VNDocumentCameraViewController, context: Context) {}

    final class Coordinator: NSObject, VNDocumentCameraViewControllerDelegate {
        let onScanned: ([UIImage]) -> Void
        let onCancel: () -> Void
        let onError: (Error) -> Void

        init(onScanned: @escaping ([UIImage]) -> Void, onCancel: @escaping () -> Void, onError: @escaping (Error) -> Void) {
            self.onScanned = onScanned
            self.onCancel = onCancel
            self.onError = onError
        }

        func documentCameraViewControllerDidCancel(_ controller: VNDocumentCameraViewController) {
            onCancel()
        }

        func documentCameraViewController(_ controller: VNDocumentCameraViewController, didFailWithError error: Error) {
            onError(error)
        }

        func documentCameraViewController(_ controller: VNDocumentCameraViewController, didFinishWith scan: VNDocumentCameraScan) {
            var images: [UIImage] = []
            for i in 0..<scan.pageCount {
                images.append(scan.imageOfPage(at: i))
            }
            onScanned(images)
        }
    }
}
