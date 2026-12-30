import Foundation
import Security

/// 单条链路探测结果（公网 / 内网 / 云壳服务端）
struct EndpointProbeResult: Identifiable, Hashable {
    var id: String { "\(url)|\(label)" }
    let label: String
    let url: String
    let reachable: Bool
    let statusCode: Int?
    let latencyMs: Int?
    let tlsSubject: String?
    let tlsDaysRemaining: Int?
    let tlsNotAfter: Date?
    let errorMessage: String?

    var statusSummary: String {
        if reachable {
            let codeStr = statusCode.map { "HTTP \($0)" } ?? "OK"
            let msStr = latencyMs.map { "\($0)ms" } ?? ""
            return "\(codeStr) · \(msStr)".trimmingCharacters(in: CharacterSet(charactersIn: " ·"))
        }
        return errorMessage ?? "不可达"
    }
}

/// 单个云应用的诊断项（包含公网主路由 + 可选内网直连路由）
struct AppDiagnosticItem: Identifiable, Hashable {
    let id: String
    let appName: String
    let primaryResult: EndpointProbeResult
    let lanResult: EndpointProbeResult?
}

/// 纯值类型检测输入目标（可跨并发任务安全传递）
struct AppDiagnosticTarget: Sendable {
    let id: String
    let name: String
    let entryURL: String
    let lanURL: String?
    let allowInsecureTLS: Bool
}

/// 全量网络与证书诊断报告
struct NetworkDiagnosticReport {
    let generatedAt: Date
    let serverHealthResult: EndpointProbeResult?
    let isSSEConnected: Bool
    let appItems: [AppDiagnosticItem]

    var healthyAppCount: Int {
        appItems.filter { $0.primaryResult.reachable || ($0.lanResult?.reachable == true) }.count
    }

    var expiringCertApps: [AppDiagnosticItem] {
        appItems.filter { item in
            if let days = item.primaryResult.tlsDaysRemaining, days <= 15 { return true }
            if let days = item.lanResult?.tlsDaysRemaining, days <= 15 { return true }
            return false
        }
    }
}

/// 一键并发网络延迟、HTTP 状态码、TLS 证书到期天数与云壳服务端连通性诊断服务
enum NetworkDiagnosticsService {

    /// `@MainActor` 便捷入口：从 SwiftData `CloudApp` 列表提取纯值目标并执行并发诊断
    @MainActor
    static func runFullDiagnostics(
        apps: [CloudApp],
        serverBaseURL: String?,
        isSSEConnected: Bool
    ) async -> NetworkDiagnosticReport {
        let targets = apps
            .filter { !$0.isSystemApp && !$0.isBuiltin }
            .sorted { $0.sortOrder < $1.sortOrder }
            .map { app in
                AppDiagnosticTarget(
                    id: app.id,
                    name: app.name,
                    entryURL: app.entryURL,
                    lanURL: app.lanURL,
                    allowInsecureTLS: app.allowInsecureTLS
                )
            }
        return await runDiagnostics(
            targets: targets,
            serverBaseURL: serverBaseURL,
            isSSEConnected: isSSEConnected
        )
    }

    /// 并发探测云壳服务器与所有注册应用的公网/内网链路及 TLS 证书
    static func runDiagnostics(
        targets: [AppDiagnosticTarget],
        serverBaseURL: String?,
        isSSEConnected: Bool
    ) async -> NetworkDiagnosticReport {
        async let serverProbe: EndpointProbeResult? = {
            guard let raw = serverBaseURL?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
                return nil
            }
            let base = raw.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            return await probeEndpoint(label: "云壳服务器", urlString: "\(base)/api/health", allowInsecureTLS: false, timeout: 6)
        }()

        let items = await withTaskGroup(of: (Int, AppDiagnosticItem).self) { group in
            for (idx, target) in targets.enumerated() {
                group.addTask {
                    async let primary = probeEndpoint(
                        label: "公网",
                        urlString: target.entryURL,
                        allowInsecureTLS: target.allowInsecureTLS,
                        timeout: 6
                    )
                    async let lan: EndpointProbeResult? = {
                        guard let lanURL = target.lanURL?.trimmingCharacters(in: .whitespacesAndNewlines), !lanURL.isEmpty else {
                            return nil
                        }
                        return await probeEndpoint(
                            label: "内网",
                            urlString: lanURL,
                            allowInsecureTLS: true,
                            timeout: 3
                        )
                    }()
                    let item = AppDiagnosticItem(
                        id: target.id,
                        appName: target.name,
                        primaryResult: await primary,
                        lanResult: await lan
                    )
                    return (idx, item)
                }
            }
            var collected: [(Int, AppDiagnosticItem)] = []
            for await pair in group {
                collected.append(pair)
            }
            return collected.sorted { $0.0 < $1.0 }.map(\.1)
        }

        return NetworkDiagnosticReport(
            generatedAt: Date(),
            serverHealthResult: await serverProbe,
            isSSEConnected: isSSEConnected,
            appItems: items
        )
    }

    /// 探测单个 HTTP(S) 端点：采集延迟（ms）、状态码及 TLS 叶证书主题与剩余有效天数
    static func probeEndpoint(
        label: String,
        urlString: String,
        allowInsecureTLS: Bool,
        timeout: TimeInterval = 6
    ) async -> EndpointProbeResult {
        guard let url = URL(string: MetadataFetcher.normalizeURLString(urlString)),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            return EndpointProbeResult(
                label: label,
                url: urlString,
                reachable: false,
                statusCode: nil,
                latencyMs: nil,
                tlsSubject: nil,
                tlsDaysRemaining: nil,
                tlsNotAfter: nil,
                errorMessage: "地址格式无效"
            )
        }

        let delegate = ProbeSessionDelegate(allowInsecureTLS: allowInsecureTLS)
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = timeout
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }

        var req = URLRequest(url: url)
        req.httpMethod = "HEAD"
        req.timeoutInterval = timeout

        let start = CFAbsoluteTimeGetCurrent()
        do {
            var (_, response) = try await session.data(for: req)
            if let http = response as? HTTPURLResponse, http.statusCode == 405 {
                // 部分站点禁止 HEAD，自动降级轻量 GET 探测
                req.httpMethod = "GET"
                req.setValue("bytes=0-0", forHTTPHeaderField: "Range")
                (_, response) = try await session.data(for: req)
            }
            let elapsedMs = Int(((CFAbsoluteTimeGetCurrent() - start) * 1000).rounded())
            let status = (response as? HTTPURLResponse)?.statusCode
            let certInfo = delegate.snapshotCertInfo()
            let daysLeft = certInfo.notAfter.map { Int(floor($0.timeIntervalSinceNow / 86400.0)) }

            return EndpointProbeResult(
                label: label,
                url: url.absoluteString,
                reachable: true,
                statusCode: status,
                latencyMs: max(1, elapsedMs),
                tlsSubject: certInfo.subject,
                tlsDaysRemaining: daysLeft,
                tlsNotAfter: certInfo.notAfter,
                errorMessage: nil
            )
        } catch {
            let elapsedMs = Int(((CFAbsoluteTimeGetCurrent() - start) * 1000).rounded())
            let certInfo = delegate.snapshotCertInfo()
            let daysLeft = certInfo.notAfter.map { Int(floor($0.timeIntervalSinceNow / 86400.0)) }

            return EndpointProbeResult(
                label: label,
                url: url.absoluteString,
                reachable: false,
                statusCode: nil,
                latencyMs: elapsedMs,
                tlsSubject: certInfo.subject,
                tlsDaysRemaining: daysLeft,
                tlsNotAfter: certInfo.notAfter,
                errorMessage: error.localizedDescription
            )
        }
    }
}

// MARK: - TLS 证书链捕获与 X.509 notAfter ASN.1 解析器（零第三方依赖）

private final class ProbeSessionDelegate: NSObject, URLSessionDelegate {
    private let allowInsecureTLS: Bool
    private let lock = NSLock()
    private var subjectSummary: String?
    private var notAfterDate: Date?

    init(allowInsecureTLS: Bool) {
        self.allowInsecureTLS = allowInsecureTLS
    }

    func snapshotCertInfo() -> (subject: String?, notAfter: Date?) {
        lock.lock()
        defer { lock.unlock() }
        return (subjectSummary, notAfterDate)
    }

    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust else {
            completionHandler(.performDefaultHandling, nil)
            return
        }

        if let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate], let leaf = chain.first {
            let subject = SecCertificateCopySubjectSummary(leaf) as String?
            let der = SecCertificateCopyData(leaf) as Data
            let expiry = X509DateExtractor.extractNotAfter(fromDER: der)
            lock.lock()
            self.subjectSummary = subject
            self.notAfterDate = expiry
            lock.unlock()
        }

        if allowInsecureTLS {
            completionHandler(.useCredential, URLCredential(trust: trust))
        } else {
            completionHandler(.performDefaultHandling, nil)
        }
    }
}

private enum X509DateExtractor {
    /// 从 X.509 DER 证书中解析 Validity 序列中的第二个时间（notAfter）
    static func extractNotAfter(fromDER data: Data) -> Date? {
        let bytes = [UInt8](data)
        var dates: [Date] = []
        var i = 0
        while i + 2 < bytes.count {
            let tag = bytes[i]
            // UTCTime (0x17) 或 GeneralizedTime (0x18)
            if tag == 0x17 || tag == 0x18 {
                let len = Int(bytes[i + 1])
                if len >= 12 && len <= 20 && i + 2 + len <= bytes.count {
                    let slice = bytes[(i + 2)..<(i + 2 + len)]
                    if let str = String(bytes: slice, encoding: .ascii),
                       let parsed = parseASN1Date(str, isGeneralized: tag == 0x18) {
                        dates.append(parsed)
                        if dates.count >= 2 {
                            return dates[1]
                        }
                        i += 2 + len
                        continue
                    }
                }
            }
            i += 1
        }
        return dates.last
    }

    private static func parseASN1Date(_ raw: String, isGeneralized: Bool) -> Date? {
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.timeZone = TimeZone(secondsFromGMT: 0)
        fmt.dateFormat = isGeneralized ? "yyyyMMddHHmmss'Z'" : "yyMMddHHmmss'Z'"
        return fmt.date(from: raw)
    }
}
