import AVFoundation
import CoreLocation
import EventKit
import Foundation
import PDFKit
import Speech
import UIKit
import Vision

// MARK: - 原生定位返回模型

struct NativeLocationResult: Codable, Equatable {
    let latitude: Double
    let longitude: Double
    let accuracy: Double
    let altitude: Double
    let timestamp: Double
    let address: String

    var asDictionary: [String: Any] {
        [
            "latitude": latitude,
            "longitude": longitude,
            "accuracy": accuracy,
            "altitude": altitude,
            "timestamp": timestamp,
            "address": address
        ]
    }
}

// MARK: - 跨应用事件总线 CloudBus

enum CloudBus {
    static let notificationName = Notification.Name("com.clouddock.cloudbus.event")

    struct Message: Codable, Equatable {
        let event: String
        let payloadJSON: String
        let fromAppId: String
        let timestamp: Double
    }

    /// 广播跨应用事件（`WebViewPoolManager` 会监听并派发 `window.dispatchEvent(new CustomEvent('cloudshell:bus', ...))` 给所有保活 WKWebView，主容器也可直接订阅）
    @MainActor
    static func emit(event: String, payload: Any? = nil, fromAppId: String) {
        let cleanedEvent = event.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanedEvent.isEmpty else { return }

        let payloadJSON: String
        if let str = payload as? String {
            payloadJSON = str
        } else if let obj = payload,
                  JSONSerialization.isValidJSONObject(obj),
                  let data = try? JSONSerialization.data(withJSONObject: obj),
                  let str = String(data: data, encoding: .utf8) {
            payloadJSON = str
        } else {
            payloadJSON = "{}"
        }

        let msg = Message(
            event: cleanedEvent,
            payloadJSON: payloadJSON,
            fromAppId: fromAppId,
            timestamp: Date().timeIntervalSince1970 * 1000
        )

        NotificationCenter.default.post(
            name: notificationName,
            object: nil,
            userInfo: [
                "message": msg,
                "event": cleanedEvent,
                "payloadJSON": payloadJSON,
                "fromAppId": fromAppId,
                "timestamp": msg.timestamp
            ]
        )
    }
}

// MARK: - 原生硬件桥错误定义

enum NativeHardwareError: LocalizedError {
    case calendarPermissionDenied
    case reminderPermissionDenied
    case noCalendarSource
    case noReminderList
    case ocrEmptyInput
    case ocrFailed(String)
    case speechPermissionDenied
    case microphonePermissionDenied
    case speechRecognizerUnavailable
    case locationPermissionDenied
    case locationTimeout
    case locationFailed(String)

    var errorDescription: String? {
        switch self {
        case .calendarPermissionDenied: return "未授予系统日历访问权限，请在 iOS 设置中开启"
        case .reminderPermissionDenied: return "未授予系统提醒事项权限，请在 iOS 设置中开启"
        case .noCalendarSource: return "未找到可写入的系统默认日历"
        case .noReminderList: return "未找到可写入的系统默认提醒事项列表"
        case .ocrEmptyInput: return "没有可供识别的扫描图片"
        case .ocrFailed(let msg): return "离线 OCR 识别失败：\(msg)"
        case .speechPermissionDenied: return "未授予语音识别权限，请在 iOS 设置中开启"
        case .microphonePermissionDenied: return "未授予麦克风录音权限，请在 iOS 设置中开启"
        case .speechRecognizerUnavailable: return "当前语言语音识别服务暂不可用"
        case .locationPermissionDenied: return "未授予定位权限，请在 iOS 设置中允许「使用 App 期间」定位"
        case .locationTimeout: return "获取当前位置超时，请检查定位开关与信号"
        case .locationFailed(let msg): return "获取定位失败：\(msg)"
        }
    }
}

// MARK: - 全原生硬件能力桥（EventKit / Vision OCR / AVFoundation + Speech / CoreLocation）

@MainActor
final class NativeHardwareBridge: NSObject, ObservableObject {
    static let shared = NativeHardwareBridge()

    @Published var isSpeaking: Bool = false
    @Published var isListening: Bool = false
    @Published var recognizedText: String = ""

    private let eventStore = EKEventStore()
    private let synthesizer = AVSpeechSynthesizer()

    // Speech-to-Text
    private var audioEngine: AVAudioEngine?
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private var speechPartialCallback: ((String, Bool) -> Void)?

    // CoreLocation one-shot
    private lazy var locationManager: CLLocationManager = {
        let mgr = CLLocationManager()
        mgr.desiredAccuracy = kCLLocationAccuracyBest
        mgr.delegate = self
        return mgr
    }()
    private var pendingAuthContinuations: [CheckedContinuation<CLAuthorizationStatus, Never>] = []
    private var pendingLocationContinuations: [CheckedContinuation<CLLocation, Error>] = []

    private override init() {
        super.init()
        synthesizer.delegate = self
    }

    // MARK: - 1. EventKit 日历与提醒事项（兼容 iOS 17 FullAccess API）

    @discardableResult
    func addCalendarEvent(
        title: String,
        notes: String? = nil,
        startDate: Date,
        endDate: Date,
        alarmMinutesBefore: Int? = 15
    ) async throws -> String {
        let granted = try await requestCalendarAccess()
        guard granted else { throw NativeHardwareError.calendarPermissionDenied }

        guard let calendar = eventStore.defaultCalendarForNewEvents else {
            throw NativeHardwareError.noCalendarSource
        }

        let event = EKEvent(eventStore: eventStore)
        event.calendar = calendar
        event.title = title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "云壳日程" : title
        event.notes = notes
        event.startDate = startDate
        event.endDate = endDate >= startDate ? endDate : startDate.addingTimeInterval(1800)

        if let minutes = alarmMinutesBefore, minutes >= 0 {
            event.addAlarm(EKAlarm(relativeOffset: -TimeInterval(minutes * 60)))
        }

        try eventStore.save(event, span: .thisEvent, commit: true)
        return event.eventIdentifier ?? UUID().uuidString
    }

    @discardableResult
    func addReminder(
        title: String,
        notes: String? = nil,
        dueDate: Date? = nil
    ) async throws -> String {
        let granted = try await requestReminderAccess()
        guard granted else { throw NativeHardwareError.reminderPermissionDenied }

        guard let list = eventStore.defaultCalendarForNewReminders() else {
            throw NativeHardwareError.noReminderList
        }

        let reminder = EKReminder(eventStore: eventStore)
        reminder.calendar = list
        reminder.title = title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "云壳提醒" : title
        reminder.notes = notes

        if let dueDate {
            let comps = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute], from: dueDate)
            reminder.dueDateComponents = comps
            reminder.addAlarm(EKAlarm(absoluteDate: dueDate))
        }

        try eventStore.save(reminder, commit: true)
        return reminder.calendarItemIdentifier
    }

    private func requestCalendarAccess() async throws -> Bool {
        if #available(iOS 17.0, *) {
            let status = EKEventStore.authorizationStatus(for: .event)
            if status == .fullAccess || status == .writeOnly {
                return true
            }
            if status == .denied || status == .restricted {
                return false
            }
            return try await eventStore.requestFullAccessToEvents()
        } else {
            return try await withCheckedThrowingContinuation { continuation in
                eventStore.requestAccess(to: .event) { granted, error in
                    if let error { continuation.resume(throwing: error) }
                    else { continuation.resume(returning: granted) }
                }
            }
        }
    }

    private func requestReminderAccess() async throws -> Bool {
        if #available(iOS 17.0, *) {
            let status = EKEventStore.authorizationStatus(for: .reminder)
            if status == .fullAccess {
                return true
            }
            if status == .denied || status == .restricted {
                return false
            }
            return try await eventStore.requestFullAccessToReminders()
        } else {
            return try await withCheckedThrowingContinuation { continuation in
                eventStore.requestAccess(to: .reminder) { granted, error in
                    if let error { continuation.resume(throwing: error) }
                    else { continuation.resume(returning: granted) }
                }
            }
        }
    }

    // MARK: - 2. Vision 离线中英文 OCR & 多页 PDF 合成

    /// 对多张扫描图片执行本地离线中英文精确 OCR 识别（后台线程执行不阻塞主线程）
    func recognizeText(from images: [UIImage]) async throws -> String {
        guard !images.isEmpty else { throw NativeHardwareError.ocrEmptyInput }

        let cgImages: [CGImage] = images.compactMap { image in
            if let cg = image.cgImage { return cg }
            let renderer = UIGraphicsImageRenderer(size: image.size)
            return renderer.image { _ in image.draw(at: .zero) }.cgImage
        }
        guard !cgImages.isEmpty else { throw NativeHardwareError.ocrEmptyInput }

        return try await Task.detached(priority: .userInitiated) {
            var pageTexts: [String] = []
            for (index, cgImage) in cgImages.enumerated() {
                var recognizedLines: [String] = []
                var requestError: Error?

                let request = VNRecognizeTextRequest { req, err in
                    if let err {
                        requestError = err
                        return
                    }
                    let observations = (req.results as? [VNRecognizedTextObservation]) ?? []
                    for obs in observations {
                        if let best = obs.topCandidates(1).first?.string, !best.isEmpty {
                            recognizedLines.append(best)
                        }
                    }
                }
                request.recognitionLevel = .accurate
                request.recognitionLanguages = ["zh-Hans", "zh-Hant", "en-US"]
                request.usesLanguageCorrection = true

                let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
                try handler.perform([request])
                if let requestError {
                    throw NativeHardwareError.ocrFailed(requestError.localizedDescription)
                }

                let joined = recognizedLines.joined(separator: "\n")
                if cgImages.count > 1 {
                    pageTexts.append("--- 第 \(index + 1) 页 ---\n\(joined)")
                } else {
                    pageTexts.append(joined)
                }
            }
            return pageTexts.joined(separator: "\n\n")
        }.value
    }

    /// 将多张扫描图片合并为标准 PDF 二进制数据（每页自适应图片原始宽高）
    func makePDF(from images: [UIImage]) -> Data {
        guard !images.isEmpty else { return Data() }

        let firstSize = images[0].size
        let initialBounds = CGRect(
            origin: .zero,
            size: CGSize(width: max(1, firstSize.width), height: max(1, firstSize.height))
        )
        let renderer = UIGraphicsPDFRenderer(bounds: initialBounds)
        return renderer.pdfData { ctx in
            for image in images {
                let targetWidth: CGFloat = min(max(image.size.width, 595), 1654)
                let aspect = image.size.width > 0 ? (image.size.height / image.size.width) : 1.414
                let pageBounds = CGRect(x: 0, y: 0, width: targetWidth, height: max(1, targetWidth * aspect))
                ctx.beginPage(withBounds: pageBounds, pageInfo: [:])
                image.draw(in: pageBounds)
            }
        }
    }

    /// 合并扫描多页生成 PDF 并直接存入 `DownloadManager` 下载箱
    @discardableResult
    func saveScannedPDF(from images: [UIImage], filename: String? = nil, appId: String = "ocr") throws -> URL {
        let pdfData = makePDF(from: images)
        let base64 = pdfData.base64EncodedString()
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let defaultName = "扫描文档-\(formatter.string(from: Date())).pdf"
        let finalName = (filename?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            ? filename!
            : defaultName
        return try DownloadManager.shared.saveBlobBase64(base64, filename: finalName, appId: appId)
    }

    // MARK: - 3. AVFoundation 后台语音播报 & Speech 实时语音转文字

    func speak(text: String, rate: Float = AVSpeechUtteranceDefaultSpeechRate, language: String = "zh-CN") {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        if isListening {
            stopSpeechRecognition()
        }

        // 配置支持后台播放（配合 Info.plist UIBackgroundModes: ["audio"]）
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .spokenAudio, options: [.duckOthers])
            try session.setActive(true, options: [])
        } catch {
            // 忽略音频会话降级失败，仍尝试播报
        }

        if synthesizer.isSpeaking {
            synthesizer.stopSpeaking(at: .immediate)
        }

        let utterance = AVSpeechUtterance(string: trimmed)
        utterance.voice = AVSpeechSynthesisVoice(language: language) ?? AVSpeechSynthesisVoice(language: "zh-CN")
        utterance.rate = min(max(rate, AVSpeechUtteranceMinimumSpeechRate), AVSpeechUtteranceMaximumSpeechRate)
        utterance.pitchMultiplier = 1.0
        isSpeaking = true
        synthesizer.speak(utterance)
    }

    func stopSpeaking() {
        if synthesizer.isSpeaking || synthesizer.isPaused {
            synthesizer.stopSpeaking(at: .immediate)
        }
        isSpeaking = false
    }

    func startSpeechRecognition(
        language: String = "zh-CN",
        onPartial: @escaping (String, Bool) -> Void
    ) async throws {
        stopSpeaking()
        stopSpeechRecognition()

        // 1. 申请 Speech 权限
        let speechAuth = await requestSpeechAuthorization()
        guard speechAuth == .authorized else {
            throw NativeHardwareError.speechPermissionDenied
        }

        // 2. 申请麦克风权限
        let micGranted = await requestMicrophonePermission()
        guard micGranted else {
            throw NativeHardwareError.microphonePermissionDenied
        }

        // 3. 初始化识别器
        guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: language)),
              recognizer.isAvailable else {
            throw NativeHardwareError.speechRecognizerUnavailable
        }

        let audioSession = AVAudioSession.sharedInstance()
        try audioSession.setCategory(.playAndRecord, mode: .measurement, options: [.duckOthers, .defaultToSpeaker])
        try audioSession.setActive(true, options: .notifyOthersOnDeactivation)

        let engine = AVAudioEngine()
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true

        let inputNode = engine.inputNode
        let format = inputNode.outputFormat(forBus: 0)
        inputNode.removeTap(onBus: 0)
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
            request.append(buffer)
        }

        engine.prepare()
        try engine.start()

        self.audioEngine = engine
        self.recognitionRequest = request
        self.speechPartialCallback = onPartial
        self.recognizedText = ""
        self.isListening = true

        self.recognitionTask = recognizer.recognitionTask(with: request) { [weak self] result, error in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if let result {
                    let transcript = result.bestTranscription.formattedString
                    self.recognizedText = transcript
                    self.speechPartialCallback?(transcript, result.isFinal)
                    if result.isFinal {
                        self.stopSpeechRecognition()
                    }
                }
                if error != nil {
                    let latest = self.recognizedText
                    self.speechPartialCallback?(latest, true)
                    self.stopSpeechRecognition()
                }
            }
        }
    }

    func stopSpeechRecognition() {
        if let engine = audioEngine {
            if engine.isRunning {
                engine.stop()
            }
            engine.inputNode.removeTap(onBus: 0)
        }
        recognitionRequest?.endAudio()
        recognitionTask?.cancel()
        audioEngine = nil
        recognitionRequest = nil
        recognitionTask = nil
        speechPartialCallback = nil
        isListening = false
    }

    /// 便捷一次性语音识别（用于 JSBridge `speech.listen` Promise：静默停顿或超时后自动返回识别文本）
    func listenOnce(language: String = "zh-CN", maxDuration: TimeInterval = 10) async throws -> String {
        var latestText = ""
        var finished = false
        var silenceTask: Task<Void, Never>?

        return try await withCheckedThrowingContinuation { continuation in
            let finishOnce: (Result<String, Error>) -> Void = { result in
                guard !finished else { return }
                finished = true
                silenceTask?.cancel()
                self.stopSpeechRecognition()
                continuation.resume(with: result)
            }

            Task { @MainActor in
                do {
                    try await self.startSpeechRecognition(language: language) { partial, isFinal in
                        latestText = partial
                        if isFinal {
                            finishOnce(.success(latestText))
                            return
                        }
                        // 有语音输入后停顿 1.8 秒自动结束返回
                        silenceTask?.cancel()
                        if !partial.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            silenceTask = Task { @MainActor in
                                try? await Task.sleep(nanoseconds: 1_800_000_000)
                                finishOnce(.success(latestText))
                            }
                        }
                    }

                    // 最大录音时长兜底
                    Task { @MainActor in
                        try? await Task.sleep(nanoseconds: UInt64(max(2, maxDuration) * 1_000_000_000))
                        finishOnce(.success(latestText))
                    }
                } catch {
                    finishOnce(.failure(error))
                }
            }
        }
    }

    private func requestSpeechAuthorization() async -> SFSpeechRecognizerAuthorizationStatus {
        let current = SFSpeechRecognizer.authorizationStatus()
        if current != .notDetermined { return current }
        return await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { status in
                continuation.resume(returning: status)
            }
        }
    }

    private func requestMicrophonePermission() async -> Bool {
        if #available(iOS 17.0, *) {
            let perm = AVAudioApplication.shared.recordPermission
            if perm == .granted { return true }
            if perm == .denied { return false }
            return await AVAudioApplication.requestRecordPermission()
        } else {
            return await withCheckedContinuation { continuation in
                AVAudioSession.sharedInstance().requestRecordPermission { granted in
                    continuation.resume(returning: granted)
                }
            }
        }
    }

    // MARK: - 4. CoreLocation 单次 GPS 定位 + CLGeocoder 反地理编码

    func fetchCurrentLocation(timeout: TimeInterval = 12) async throws -> NativeLocationResult {
        var status = locationManager.authorizationStatus
        if status == .notDetermined {
            status = await requestLocationAuthorization()
        }
        guard status == .authorizedWhenInUse || status == .authorizedAlways else {
            throw NativeHardwareError.locationPermissionDenied
        }

        let location = try await requestSingleLocation(timeout: timeout)
        let address = await reverseGeocode(location: location)

        return NativeLocationResult(
            latitude: location.coordinate.latitude,
            longitude: location.coordinate.longitude,
            accuracy: location.horizontalAccuracy,
            altitude: location.altitude,
            timestamp: location.timestamp.timeIntervalSince1970 * 1000,
            address: address
        )
    }

    private func requestLocationAuthorization() async -> CLAuthorizationStatus {
        await withCheckedContinuation { continuation in
            pendingAuthContinuations.append(continuation)
            locationManager.requestWhenInUseAuthorization()
        }
    }

    private func requestSingleLocation(timeout: TimeInterval) async throws -> CLLocation {
        try await withCheckedThrowingContinuation { continuation in
            pendingLocationContinuations.append(continuation)
            locationManager.requestLocation()

            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(max(3, timeout) * 1_000_000_000))
                guard let self, !self.pendingLocationContinuations.isEmpty else { return }
                let timedOut = self.pendingLocationContinuations
                self.pendingLocationContinuations.removeAll()
                for c in timedOut {
                    c.resume(throwing: NativeHardwareError.locationTimeout)
                }
            }
        }
    }

    private func reverseGeocode(location: CLLocation) async -> String {
        let geocoder = CLGeocoder()
        do {
            let placemarks = try await geocoder.reverseGeocodeLocation(location)
            guard let p = placemarks.first else { return "" }
            let parts = [
                p.administrativeArea,
                p.locality,
                p.subLocality,
                p.thoroughfare,
                p.subThoroughfare,
                p.name
            ].compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            var deduped: [String] = []
            for part in parts where !deduped.contains(part) {
                deduped.append(part)
            }
            return deduped.joined(separator: " ")
        } catch {
            return ""
        }
    }
}

// MARK: - AVSpeechSynthesizerDelegate

extension NativeHardwareBridge: AVSpeechSynthesizerDelegate {
    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didStart utterance: AVSpeechUtterance) {
        Task { @MainActor in self.isSpeaking = true }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor in self.isSpeaking = false }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        Task { @MainActor in self.isSpeaking = false }
    }
}

// MARK: - CLLocationManagerDelegate

extension NativeHardwareBridge: CLLocationManagerDelegate {
    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = manager.authorizationStatus
        Task { @MainActor in
            guard status != .notDetermined, !self.pendingAuthContinuations.isEmpty else { return }
            let list = self.pendingAuthContinuations
            self.pendingAuthContinuations.removeAll()
            for c in list {
                c.resume(returning: status)
            }
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let latest = locations.last else { return }
        Task { @MainActor in
            let list = self.pendingLocationContinuations
            self.pendingLocationContinuations.removeAll()
            for c in list {
                c.resume(returning: latest)
            }
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        Task { @MainActor in
            let list = self.pendingLocationContinuations
            self.pendingLocationContinuations.removeAll()
            for c in list {
                c.resume(throwing: NativeHardwareError.locationFailed(error.localizedDescription))
            }
        }
    }
}
