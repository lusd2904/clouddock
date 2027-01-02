import Darwin
import Foundation
import Network
import UIKit

/// 局域网快传操作日志条目
struct WiFiDropLog: Identifiable, Equatable {
    let id: UUID
    let timestamp: Date
    let direction: String // "upload" | "download" | "clip" | "hotreload" | "system"
    let summary: String
    let detail: String

    init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        direction: String,
        summary: String,
        detail: String = ""
    ) {
        self.id = id
        self.timestamp = timestamp
        self.direction = direction
        self.summary = summary
        self.detail = detail
    }
}

private final class WiFiDropConnectionRegistry: @unchecked Sendable {
    private let lock = NSLock()
    private var connections: [ObjectIdentifier: NWConnection] = [:]

    func insert(_ connection: NWConnection) -> ObjectIdentifier {
        let id = ObjectIdentifier(connection)
        lock.lock()
        connections[id] = connection
        lock.unlock()
        return id
    }

    func remove(id: ObjectIdentifier) {
        lock.lock()
        connections.removeValue(forKey: id)
        lock.unlock()
    }

    func removeAllAndCancel() {
        lock.lock()
        let all = Array(connections.values)
        connections.removeAll()
        lock.unlock()
        for conn in all {
            conn.cancel()
        }
    }
}

/// 纯原生 `Network.framework` (`NWListener`) 局域网 Wi-Fi Drop HTTP 快传与小程序热重载服务器
/// - 零第三方依赖，支持浏览器拖拽多文件秒传至 `DownloadManager` 下载箱（≤ 150MB）
/// - 支持浏览/下载手机已有文件（严格防路径穿越）、双向剪贴板同步
/// - 支持拖拽前端 `dist.zip` 一键热安装/热重载离线小程序
@MainActor
final class WiFiDropServer: ObservableObject {
    static let shared = WiFiDropServer()

    nonisolated static let maxUploadBytes: Int = 150 * 1024 * 1024 // 150 MB

    @Published var isRunning: Bool = false
    @Published var serverURL: String = ""
    @Published var activePort: UInt16 = 18666
    @Published var transferLogs: [WiFiDropLog] = []
    @Published var lastError: String? = nil

    /// 当电脑端通过 Web 控制台拖拽上传小程序 `.zip` 热更新包时的回调：`(本地临时 zipURL, 小程序名称) async -> 提示文案`
    var onMiniAppHotReload: ((URL, String) async -> String)?

    private var listener: NWListener?
    private let networkQueue = DispatchQueue(label: "com.clouddock.wifidrop.server", qos: .userInitiated)
    private let connectionRegistry = WiFiDropConnectionRegistry()

    private init() {}

    // MARK: - 启停控制

    func start(port: UInt16 = 18666) {
        stop()
        lastError = nil
        activePort = port

        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            lastError = "端口号无效：\(port)"
            return
        }

        do {
            let params = NWParameters.tcp
            params.allowLocalEndpointReuse = true
            let newListener = try NWListener(using: params, on: nwPort)

            newListener.stateUpdateHandler = { [weak self] state in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    switch state {
                    case .ready:
                        self.isRunning = true
                        let ip = Self.localWiFiIPAddress() ?? "127.0.0.1"
                        self.serverURL = "http://\(ip):\(port)"
                        self.lastError = nil
                        self.appendLog(direction: "system", summary: "传文件服务已启动", detail: self.serverURL)
                    case .failed(let error):
                        self.isRunning = false
                        self.serverURL = ""
                        self.lastError = error.localizedDescription
                        self.appendLog(direction: "system", summary: "传文件服务启动失败", detail: error.localizedDescription)
                        self.listener?.cancel()
                        self.listener = nil
                    case .cancelled:
                        self.isRunning = false
                    default:
                        break
                    }
                }
            }

            newListener.newConnectionHandler = { [weak self] connection in
                self?.accept(connection: connection)
            }

            listener = newListener
            newListener.start(queue: networkQueue)
        } catch {
            AppLog.wifiDrop.logError(error, context: "WiFiDropServer 启动监听失败 port=\(port)")
            lastError = "无法启动本地监听：\(error.localizedDescription)"
            isRunning = false
            serverURL = ""
        }
    }

    func stop() {
        listener?.stateUpdateHandler = nil
        listener?.newConnectionHandler = nil
        listener?.cancel()
        listener = nil

        connectionRegistry.removeAllAndCancel()

        if isRunning {
            appendLog(direction: "system", summary: "传文件服务已停止")
        }
        isRunning = false
        serverURL = ""
    }

    func clearLogs() {
        transferLogs.removeAll()
    }

    func appendLog(direction: String, summary: String, detail: String = "") {
        transferLogs.insert(WiFiDropLog(direction: direction, summary: summary, detail: detail), at: 0)
        if transferLogs.count > 120 {
            transferLogs.removeLast(transferLogs.count - 120)
        }
    }

    // MARK: - 通过 getifaddrs 获取 Wi-Fi (en0) 局域网 IPv4 地址

    nonisolated static func localWiFiIPAddress() -> String? {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let firstAddr = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }

        var preferredEn0: String?
        var fallbackLan: String?

        var ptr: UnsafeMutablePointer<ifaddrs>? = firstAddr
        while let current = ptr {
            let interface = current.pointee
            let flags = Int32(interface.ifa_flags)
            let isUp = (flags & (IFF_UP | IFF_RUNNING)) == (IFF_UP | IFF_RUNNING)
            let isLoopback = (flags & IFF_LOOPBACK) != 0

            if isUp && !isLoopback, let sa = interface.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET) {
                var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(
                    sa,
                    socklen_t(sa.pointee.sa_len),
                    &hostname,
                    socklen_t(hostname.count),
                    nil,
                    0,
                    NI_NUMERICHOST
                ) == 0 {
                    let address = String(cString: hostname)
                    let name = String(cString: interface.ifa_name)
                    if name == "en0" {
                        preferredEn0 = address
                    } else if name.hasPrefix("en") || name.hasPrefix("bridge") {
                        fallbackLan = fallbackLan ?? address
                    }
                }
            }
            ptr = interface.ifa_next
        }

        return preferredEn0 ?? fallbackLan
    }

    // MARK: - TCP 连接受理与 HTTP/1.1 完整分包解析

    private nonisolated func accept(connection: NWConnection) {
        let connId = connectionRegistry.insert(connection)

        let cleanup: () -> Void = { [weak self] in
            self?.connectionRegistry.remove(id: connId)
            connection.cancel()
        }

        connection.stateUpdateHandler = { state in
            switch state {
            case .failed, .cancelled:
                cleanup()
            default:
                break
            }
        }

        connection.start(queue: networkQueue)
        receiveHTTPRequest(on: connection, buffer: Data(), headersParsed: nil, cleanup: cleanup)
    }

    private struct ParsedHTTPHeader {
        let method: String
        let target: String
        let headers: [String: String]
        let headerEndIndex: Int
        let contentLength: Int
    }

    private nonisolated func receiveHTTPRequest(
        on connection: NWConnection,
        buffer: Data,
        headersParsed: ParsedHTTPHeader?,
        cleanup: @escaping () -> Void
    ) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else {
                cleanup()
                return
            }
            if error != nil {
                cleanup()
                return
            }

            var nextBuffer = buffer
            if let data, !data.isEmpty {
                nextBuffer.append(data)
            }

            if nextBuffer.count > Self.maxUploadBytes + 131_072 {
                self.sendHTTPResponse(
                    on: connection,
                    status: 413,
                    statusText: "Payload Too Large",
                    contentType: "application/json; charset=utf-8",
                    body: Data("{\"ok\":false,\"error\":\"文件超出 150MB 大小上限\"}".utf8),
                    cleanup: cleanup
                )
                return
            }

            var parsed = headersParsed
            if parsed == nil {
                let separator = Data("\r\n\r\n".utf8)
                if let range = nextBuffer.range(of: separator) {
                    let headerData = nextBuffer.subdata(in: 0..<range.lowerBound)
                    guard let headerObj = Self.parseHTTPHeader(headerData, bodyStartIndex: range.upperBound) else {
                        self.sendHTTPResponse(
                            on: connection,
                            status: 400,
                            statusText: "Bad Request",
                            contentType: "application/json; charset=utf-8",
                            body: Data("{\"ok\":false,\"error\":\"无效的 HTTP 请求头\"}".utf8),
                            cleanup: cleanup
                        )
                        return
                    }
                    if headerObj.contentLength > Self.maxUploadBytes {
                        self.sendHTTPResponse(
                            on: connection,
                            status: 413,
                            statusText: "Payload Too Large",
                            contentType: "application/json; charset=utf-8",
                            body: Data("{\"ok\":false,\"error\":\"单次传输不能超过 150MB\"}".utf8),
                            cleanup: cleanup
                        )
                        return
                    }
                    // 兼容 curl/客户端发送 Expect: 100-continue
                    if headerObj.headers["expect"]?.lowercased().contains("100-continue") == true {
                        let cont = Data("HTTP/1.1 100 Continue\r\n\r\n".utf8)
                        connection.send(content: cont, completion: .idempotent)
                    }
                    parsed = headerObj
                } else if nextBuffer.count > 65536 || isComplete {
                    cleanup()
                    return
                }
            }

            if let header = parsed {
                let receivedBodyCount = nextBuffer.count - header.headerEndIndex
                if receivedBodyCount >= header.contentLength || isComplete {
                    let endIdx = min(nextBuffer.count, header.headerEndIndex + header.contentLength)
                    let bodyData = header.contentLength > 0 && endIdx > header.headerEndIndex
                        ? nextBuffer.subdata(in: header.headerEndIndex..<endIdx)
                        : Data()

                    Task { @MainActor [weak self] in
                        guard let self else { cleanup(); return }
                        await self.routeRequest(
                            method: header.method,
                            target: header.target,
                            headers: header.headers,
                            body: bodyData,
                            connection: connection,
                            cleanup: cleanup
                        )
                    }
                    return
                }
            }

            if isComplete {
                cleanup()
                return
            }

            self.receiveHTTPRequest(on: connection, buffer: nextBuffer, headersParsed: parsed, cleanup: cleanup)
        }
    }

    private nonisolated static func parseHTTPHeader(_ data: Data, bodyStartIndex: Int) -> ParsedHTTPHeader? {
        guard let raw = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else {
            return nil
        }
        let lines = raw.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { return nil }
        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2 else { return nil }

        let method = String(parts[0]).uppercased()
        let target = String(parts[1])
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let val = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers[key] = val
        }
        let contentLength = max(0, Int(headers["content-length"] ?? "0") ?? 0)
        return ParsedHTTPHeader(
            method: method,
            target: target,
            headers: headers,
            headerEndIndex: bodyStartIndex,
            contentLength: contentLength
        )
    }

    // MARK: - HTTP 路由分发

    private func routeRequest(
        method: String,
        target: String,
        headers: [String: String],
        body: Data,
        connection: NWConnection,
        cleanup: @escaping () -> Void
    ) async {
        if method == "OPTIONS" {
            sendHTTPResponse(
                on: connection,
                status: 204,
                statusText: "No Content",
                contentType: "text/plain",
                body: Data(),
                cleanup: cleanup
            )
            return
        }

        let comps = URLComponents(string: "http://localhost\(target)")
        let path = comps?.path ?? "/"
        let queryItems = comps?.queryItems ?? []
        let queryVal: (String) -> String? = { name in
            queryItems.first(where: { $0.name == name })?.value
        }

        // 1. Web 控制台主页 GET /
        if method == "GET" && (path == "/" || path == "/index.html") {
            let html = Self.makeConsoleHTML(serverURL: serverURL)
            sendHTTPResponse(
                on: connection,
                status: 200,
                statusText: "OK",
                contentType: "text/html; charset=utf-8",
                body: Data(html.utf8),
                cleanup: cleanup
            )
            return
        }

        // 2. 列出手机下载箱文件 GET /api/files
        if method == "GET" && path == "/api/files" {
            DownloadManager.shared.refreshDownloadedFiles()
            let iso = ISO8601DateFormatter()
            let list: [[String: Any]] = DownloadManager.shared.downloadedFiles.map { item in
                let relPath = Self.relativePathUnderDownloads(item.fileURL)
                let encoded = relPath.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? item.filename
                return [
                    "filename": item.filename,
                    "appId": item.appId,
                    "sizeBytes": item.sizeBytes,
                    "formattedSize": item.formattedSize,
                    "modifiedAt": iso.string(from: item.modifiedAt),
                    "downloadUrl": "/api/files/\(encoded)"
                ]
            }
            sendJSON(on: connection, status: 200, object: ["ok": true, "files": list], cleanup: cleanup)
            return
        }

        // 3. 下载手机已有文件 GET /api/files/<name>（严格防路径穿越）
        if method == "GET" && path.hasPrefix("/api/files/") {
            let rawSegment = String(path.dropFirst("/api/files/".count))
            let decoded = rawSegment.removingPercentEncoding ?? rawSegment
            guard !decoded.isEmpty,
                  !decoded.contains(".."),
                  !decoded.contains("\\"),
                  !decoded.contains("\0") else {
                sendJSON(on: connection, status: 400, object: ["ok": false, "error": "非法文件路径"], cleanup: cleanup)
                return
            }

            guard let fileURL = Self.resolveSafeDownloadFile(relativeOrName: decoded) else {
                sendJSON(on: connection, status: 404, object: ["ok": false, "error": "文件不存在"], cleanup: cleanup)
                return
            }

            guard let fileData = try? Data(contentsOf: fileURL) else {
                sendJSON(on: connection, status: 500, object: ["ok": false, "error": "读取文件失败"], cleanup: cleanup)
                return
            }

            let safeName = fileURL.lastPathComponent
            let encodedName = safeName.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? safeName
            let mime = LocalAppSchemeHandler.mimeType(for: fileURL.pathExtension)
            appendLog(
                direction: "download",
                summary: "电脑下载了 \(safeName)",
                detail: ByteCountFormatter.string(fromByteCount: Int64(fileData.count), countStyle: .file)
            )
            sendHTTPResponse(
                on: connection,
                status: 200,
                statusText: "OK",
                contentType: mime,
                extraHeaders: [
                    "Content-Disposition": "attachment; filename*=UTF-8''\(encodedName)"
                ],
                body: fileData,
                cleanup: cleanup
            )
            return
        }

        // 4. 上传文件到手机下载箱 POST /api/upload?filename=...（支持 raw binary 与 multipart/form-data）
        if method == "POST" && path == "/api/upload" {
            let extracted = Self.extractUploadedPayload(
                body: body,
                contentType: headers["content-type"],
                queryFilename: queryVal("filename") ?? headers["x-filename"]?.removingPercentEncoding
            )
            guard !extracted.data.isEmpty else {
                sendJSON(on: connection, status: 400, object: ["ok": false, "error": "上传内容为空"], cleanup: cleanup)
                return
            }

            let safeName = Self.sanitizeFilename(extracted.filename)
            do {
                let destURL = try Self.makeUniqueWiFiDropURL(filename: safeName)
                try extracted.data.write(to: destURL, options: .atomic)
                DownloadManager.shared.refreshDownloadedFiles()
                let sizeStr = ByteCountFormatter.string(fromByteCount: Int64(extracted.data.count), countStyle: .file)
                appendLog(direction: "upload", summary: "收到文件 \(destURL.lastPathComponent)", detail: sizeStr)
                sendJSON(
                    on: connection,
                    status: 200,
                    object: [
                        "ok": true,
                        "filename": destURL.lastPathComponent,
                        "sizeBytes": extracted.data.count,
                        "message": "已保存至手机下载箱"
                    ],
                    cleanup: cleanup
                )
            } catch {
                AppLog.wifiDrop.logError(error, context: "WiFiDropServer 处理上传失败")
                sendJSON(on: connection, status: 500, object: ["ok": false, "error": error.localizedDescription], cleanup: cleanup)
            }
            return
        }

        // 5. 双向剪贴板同步 GET / POST /api/clip
        if path == "/api/clip" && method == "GET" {
            let text = UIPasteboard.general.string ?? ""
            sendJSON(on: connection, status: 200, object: ["ok": true, "text": text], cleanup: cleanup)
            return
        }

        if path == "/api/clip" && method == "POST" {
            var newText = ""
            if let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
               let txt = obj["text"] as? String {
                newText = txt
            } else {
                newText = String(data: body, encoding: .utf8) ?? ""
            }
            UIPasteboard.general.string = newText
            let preview = String(newText.prefix(48))
            appendLog(direction: "clip", summary: "已写入手机系统剪贴板", detail: preview)
            sendJSON(on: connection, status: 200, object: ["ok": true, "length": newText.count], cleanup: cleanup)
            return
        }

        // 6. 拖拽 dist.zip 热安装/热重载离线小程序 POST /api/hotreload?name=...
        if method == "POST" && path == "/api/hotreload" {
            let extracted = Self.extractUploadedPayload(
                body: body,
                contentType: headers["content-type"],
                queryFilename: queryVal("name") ?? queryVal("filename") ?? headers["x-filename"]?.removingPercentEncoding
            )
            guard extracted.data.count >= 22,
                  extracted.data[0] == 0x50, extracted.data[1] == 0x4B else {
                sendJSON(on: connection, status: 400, object: ["ok": false, "error": "请上传有效的 .zip 小程序压缩包"], cleanup: cleanup)
                return
            }

            let rawName = (queryVal("name") ?? extracted.filename)
                .replacingOccurrences(of: ".zip", with: "", options: .caseInsensitive)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let cleanName = rawName.isEmpty ? "本地热更新小程序" : String(rawName.prefix(48))

            let tmpURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("wifidrop-hotreload-\(UUID().uuidString).zip")
            do {
                try extracted.data.write(to: tmpURL, options: .atomic)
                defer { try? FileManager.default.removeItem(at: tmpURL) }

                let msg: String
                if let handler = onMiniAppHotReload {
                    msg = await handler(tmpURL, cleanName)
                } else {
                    let key = OfflineBundleManager.sanitizeKey(cleanName)
                    let res = try OfflineBundleManager.installFromLocalZip(at: tmpURL, bundleKey: key)
                    msg = "已热安装 \(cleanName)（\(res.fileCount) 个文件，\(OfflineBundleManager.formattedSize(bytes: res.totalBytes))）"
                }

                appendLog(direction: "hotreload", summary: "小程序热重载：\(cleanName)", detail: msg)
                sendJSON(on: connection, status: 200, object: ["ok": true, "name": cleanName, "message": msg], cleanup: cleanup)
            } catch {
                AppLog.wifiDrop.logError(error, context: "WiFiDropServer 小程序热重载失败 name=\(cleanName)")
                appendLog(direction: "hotreload", summary: "热重载失败：\(cleanName)", detail: error.localizedDescription)
                sendJSON(on: connection, status: 400, object: ["ok": false, "error": error.localizedDescription], cleanup: cleanup)
            }
            return
        }

        sendJSON(on: connection, status: 404, object: ["ok": false, "error": "接口不存在：\(path)"], cleanup: cleanup)
    }

    // MARK: - 响应发送与辅助工具

    private nonisolated func sendJSON(
        on connection: NWConnection,
        status: Int,
        object: [String: Any],
        cleanup: @escaping () -> Void
    ) {
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [])) ?? Data("{}".utf8)
        sendHTTPResponse(
            on: connection,
            status: status,
            statusText: status == 200 ? "OK" : "Error",
            contentType: "application/json; charset=utf-8",
            body: data,
            cleanup: cleanup
        )
    }

    private nonisolated func sendHTTPResponse(
        on connection: NWConnection,
        status: Int,
        statusText: String,
        contentType: String,
        extraHeaders: [String: String] = [:],
        body: Data,
        cleanup: @escaping () -> Void
    ) {
        var headerLines = [
            "HTTP/1.1 \(status) \(statusText)",
            "Content-Type: \(contentType)",
            "Content-Length: \(body.count)",
            "Connection: close",
            "Access-Control-Allow-Origin: *",
            "Access-Control-Allow-Methods: GET, POST, OPTIONS",
            "Access-Control-Allow-Headers: Content-Type, X-Filename",
            "Cache-Control: no-store"
        ]
        for (k, v) in extraHeaders {
            headerLines.append("\(k): \(v)")
        }
        var responseData = Data((headerLines.joined(separator: "\r\n") + "\r\n\r\n").utf8)
        responseData.append(body)

        connection.send(content: responseData, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in
            cleanup()
        })
    }

    private static func relativePathUnderDownloads(_ fileURL: URL) -> String {
        let root = DownloadManager.downloadsRootDirectory.resolvingSymlinksInPath().standardizedFileURL.path
        let target = fileURL.resolvingSymlinksInPath().standardizedFileURL.path
        if target.hasPrefix(root + "/") {
            return String(target.dropFirst(root.count + 1))
        }
        return fileURL.lastPathComponent
    }

    private static func resolveSafeDownloadFile(relativeOrName: String) -> URL? {
        let fm = FileManager.default
        let root = DownloadManager.downloadsRootDirectory.resolvingSymlinksInPath().standardizedFileURL
        let rootPrefix = root.path.hasSuffix("/") ? root.path : (root.path + "/")

        // 1. 先按相对路径精确匹配
        let direct = root.appendingPathComponent(relativeOrName).resolvingSymlinksInPath().standardizedFileURL
        if direct.path.hasPrefix(rootPrefix), fm.fileExists(atPath: direct.path) {
            return direct
        }

        // 2. 兼容仅传文件名查找
        let targetName = (relativeOrName as NSString).lastPathComponent
        DownloadManager.shared.refreshDownloadedFiles()
        if let hit = DownloadManager.shared.downloadedFiles.first(where: { $0.filename == targetName }) {
            let resolved = hit.fileURL.resolvingSymlinksInPath().standardizedFileURL
            if resolved.path.hasPrefix(rootPrefix), fm.fileExists(atPath: resolved.path) {
                return resolved
            }
        }
        return nil
    }

    private static func makeUniqueWiFiDropURL(filename: String) throws -> URL {
        let fm = FileManager.default
        let dir = DownloadManager.downloadsRootDirectory.appendingPathComponent("wifidrop", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)

        var candidate = dir.appendingPathComponent(filename)
        let ext = candidate.pathExtension
        let stem = candidate.deletingPathExtension().lastPathComponent
        var idx = 1
        while fm.fileExists(atPath: candidate.path) {
            let next = ext.isEmpty ? "\(stem) (\(idx))" : "\(stem) (\(idx)).\(ext)"
            candidate = dir.appendingPathComponent(next)
            idx += 1
        }
        return candidate
    }

    private static func sanitizeFilename(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let base = (trimmed as NSString).lastPathComponent
        let forbidden = CharacterSet(charactersIn: "/\\:*?\"<>|\0")
        let cleaned = base.components(separatedBy: forbidden).joined(separator: "_")
        if cleaned.isEmpty || cleaned == "." || cleaned == ".." {
            return "wifidrop-\(Int(Date().timeIntervalSince1970)).bin"
        }
        return String(cleaned.prefix(120))
    }

    /// 兼容解析 Raw Binary 上传与标准 `multipart/form-data` 文件上传
    private static func extractUploadedPayload(
        body: Data,
        contentType: String?,
        queryFilename: String?
    ) -> (filename: String, data: Data) {
        let fallbackName = (queryFilename?.isEmpty == false) ? queryFilename! : "upload-\(Int(Date().timeIntervalSince1970)).bin"

        guard let ct = contentType,
              ct.lowercased().contains("multipart/form-data"),
              let boundaryRange = ct.range(of: "boundary=", options: .caseInsensitive) else {
            return (fallbackName, body)
        }

        var boundary = String(ct[boundaryRange.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        if let semi = boundary.firstIndex(of: ";") {
            boundary = String(boundary[..<semi]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        boundary = boundary.trimmingCharacters(in: CharacterSet(charactersIn: "\""))
        guard !boundary.isEmpty else { return (fallbackName, body) }

        let delimiter = Data("--\(boundary)".utf8)
        let headerSep = Data("\r\n\r\n".utf8)

        guard let firstDelim = body.range(of: delimiter),
              let headerEnd = body.range(of: headerSep, in: firstDelim.upperBound..<body.endIndex) else {
            return (fallbackName, body)
        }

        let partHeaderData = body.subdata(in: firstDelim.upperBound..<headerEnd.lowerBound)
        let partHeaderStr = String(data: partHeaderData, encoding: .utf8) ?? ""
        var parsedFilename = fallbackName
        if let fnRange = partHeaderStr.range(of: "filename=\"") {
            let tail = partHeaderStr[fnRange.upperBound...]
            if let quoteEnd = tail.firstIndex(of: "\"") {
                let candidate = String(tail[..<quoteEnd])
                if !candidate.isEmpty { parsedFilename = candidate }
            }
        }

        let contentStart = headerEnd.upperBound
        let nextDelimPrefix = Data("\r\n--\(boundary)".utf8)
        if let nextDelim = body.range(of: nextDelimPrefix, in: contentStart..<body.endIndex) {
            return (parsedFilename, body.subdata(in: contentStart..<nextDelim.lowerBound))
        }
        return (parsedFilename, body.subdata(in: contentStart..<body.endIndex))
    }

    // MARK: - 内置精美中文自适应 Web 控制台（零外部资源依赖）

    private static func makeConsoleHTML(serverURL: String) -> String {
        let safeURL = serverURL.isEmpty ? "当前局域网设备" : serverURL
        return """
        <!DOCTYPE html>
        <html lang="zh-CN">
        <head>
        <meta charset="UTF-8">
        <meta name="viewport" content="width=device-width, initial-scale=1.0">
        <title>云壳 Wi-Fi Drop 局域网快传控制台</title>
        <style>
        :root {
          --bg: #0b1120; --card: #131c31; --card2: #1a2640; --border: rgba(255,255,255,.1);
          --text: #f1f5f9; --muted: #94a3b8; --accent: #38bdf8; --accent2: #818cf8;
          --ok: #34d399; --err: #f87171;
        }
        @media (prefers-color-scheme: light) {
          :root {
            --bg: #f1f5f9; --card: #ffffff; --card2: #f8fafc; --border: rgba(15,23,42,.1);
            --text: #0f172a; --muted: #64748b; --accent: #0284c7; --accent2: #6366f1;
            --ok: #059669; --err: #dc2626;
          }
        }
        * { box-sizing: border-box; }
        body { margin: 0; font-family: -apple-system, BlinkMacSystemFont, "PingFang SC", sans-serif; background: var(--bg); color: var(--text); line-height: 1.5; }
        .wrap { max-width: 980px; margin: 0 auto; padding: 24px 16px 60px; }
        .hero { display: flex; flex-wrap: wrap; align-items: center; justify-content: space-between; gap: 12px; margin-bottom: 20px; }
        .hero h1 { margin: 0; font-size: 22px; }
        .pill { font-family: ui-monospace, Menlo, monospace; font-size: 12px; padding: 5px 12px; border-radius: 999px; background: rgba(56,189,248,.16); color: var(--accent); font-weight: 600; }
        .grid { display: grid; grid-template-columns: repeat(auto-fit, minmax(300px, 1fr)); gap: 16px; }
        .card { background: var(--card); border: 1px solid var(--border); border-radius: 16px; padding: 18px; }
        .card h2 { margin: 0 0 10px; font-size: 16px; display: flex; align-items: center; justify-content: space-between; }
        .dropzone { border: 2px dashed var(--accent); border-radius: 14px; padding: 26px 16px; text-align: center; background: var(--card2); cursor: pointer; transition: .15s; }
        .dropzone.drag { background: rgba(56,189,248,.18); transform: scale(1.01); }
        .dropzone.zip { border-color: var(--accent2); }
        .btn { border: none; border-radius: 10px; padding: 9px 14px; font-weight: 600; font-size: 13px; cursor: pointer; background: linear-gradient(135deg, var(--accent), var(--accent2)); color: #fff; }
        .btn.ghost { background: var(--card2); color: var(--text); border: 1px solid var(--border); }
        textarea, input[type="text"] { width: 100%; border: 1px solid var(--border); border-radius: 10px; padding: 10px; background: var(--card2); color: var(--text); font-size: 13px; outline: none; }
        textarea { min-height: 92px; resize: vertical; }
        .row { display: flex; gap: 8px; flex-wrap: wrap; align-items: center; margin-top: 10px; }
        .progress { height: 6px; border-radius: 99px; background: var(--card2); overflow: hidden; margin-top: 10px; display: none; }
        .progress > div { height: 100%; width: 0%; background: linear-gradient(90deg, var(--accent), var(--ok)); transition: width .12s; }
        .file-list { margin-top: 10px; max-height: 360px; overflow: auto; }
        .file-item { display: flex; align-items: center; justify-content: space-between; gap: 10px; padding: 10px; border-bottom: 1px solid var(--border); }
        .file-name { font-weight: 600; font-size: 13.5px; word-break: break-all; }
        .file-meta { font-size: 12px; color: var(--muted); }
        .status { font-size: 12.5px; margin-top: 8px; color: var(--muted); }
        .status.ok { color: var(--ok); }
        .status.err { color: var(--err); }
        </style>
        </head>
        <body>
        <div class="wrap">
          <div class="hero">
            <div>
              <h1>⚡ 云壳 Wi-Fi Drop · 局域网快传</h1>
              <div style="font-size:13px;color:var(--muted);">免数据线 · 局域网高速互传文件、剪贴板同步与小程序 dist.zip 热重载</div>
            </div>
            <span class="pill">\(safeURL)</span>
          </div>

          <div class="grid">
            <div class="card">
              <h2>📤 拖拽多文件传到手机下载箱</h2>
              <div class="dropzone" id="fileDrop">
                <div style="font-size:26px;margin-bottom:6px;">📁</div>
                <div style="font-weight:700;">拖拽任意文件到此处，或点击选择</div>
                <div style="font-size:12px;color:var(--muted);margin-top:4px;">支持多选，单文件上限 150MB，自动存入云壳下载箱</div>
                <input id="fileInput" type="file" multiple style="display:none;">
              </div>
              <div class="progress" id="uploadProg"><div></div></div>
              <div class="status" id="uploadStatus">等待传输...</div>
            </div>

            <div class="card">
              <h2>🚀 小程序 dist.zip 一键热重载</h2>
              <input id="miniAppName" type="text" placeholder="可选：小程序名称（默认取压缩包文件名）" style="margin-bottom:10px;">
              <div class="dropzone zip" id="zipDrop">
                <div style="font-size:26px;margin-bottom:6px;">📦</div>
                <div style="font-weight:700;">拖入前端 dist.zip 秒级热安装</div>
                <div style="font-size:12px;color:var(--muted);margin-top:4px;">自动校验 index.html 并通知 iPhone 热更新运行</div>
                <input id="zipInput" type="file" accept=".zip" style="display:none;">
              </div>
              <div class="status" id="zipStatus">等待上传小程序压缩包...</div>
            </div>
          </div>

          <div class="grid" style="margin-top:16px;">
            <div class="card">
              <h2>📋 双向文本剪贴板同步</h2>
              <textarea id="clipBox" placeholder="在这里输入文本发送到 iPhone 剪贴板，或点击「读取手机剪贴板」..."></textarea>
              <div class="row">
                <button class="btn" id="clipPushBtn">发送至手机剪贴板</button>
                <button class="btn ghost" id="clipPullBtn">读取手机剪贴板</button>
              </div>
              <div class="status" id="clipStatus"></div>
            </div>

            <div class="card">
              <h2>
                <span>📱 手机下载箱文件</span>
                <button class="btn ghost" id="refreshFilesBtn" style="padding:5px 10px;font-size:12px;">刷新</button>
              </h2>
              <div class="file-list" id="fileList">
                <div class="file-meta">正在加载文件列表...</div>
              </div>
            </div>
          </div>
        </div>

        <script>
        const $ = id => document.getElementById(id);
        const setSt = (id, msg, cls='') => { const el = $(id); el.textContent = msg; el.className = 'status ' + cls; };

        async function refreshFiles() {
          try {
            const res = await fetch('/api/files');
            const data = await res.json();
            const files = data.files || [];
            if (!files.length) {
              $('fileList').innerHTML = '<div class="file-meta" style="padding:12px 0;">手机下载箱暂无文件</div>';
              return;
            }
            $('fileList').innerHTML = files.map(f => `
              <div class="file-item">
                <div>
                  <div class="file-name">${f.filename.replace(/</g,'&lt;')}</div>
                  <div class="file-meta">${f.formattedSize} · 来源: ${f.appId}</div>
                </div>
                <a class="btn ghost" style="text-decoration:none;flex-shrink:0;" href="${f.downloadUrl}">下载</a>
              </div>
            `).join('');
          } catch (e) {
            $('fileList').innerHTML = '<div class="status err">加载失败：' + e.message + '</div>';
          }
        }

        function uploadOneFile(file, onProgress) {
          return new Promise((resolve, reject) => {
            const xhr = new XMLHttpRequest();
            xhr.open('POST', '/api/upload?filename=' + encodeURIComponent(file.name));
            xhr.upload.onprogress = e => { if (e.lengthComputable) onProgress(Math.round(e.loaded * 100 / e.total)); };
            xhr.onload = () => {
              try {
                const json = JSON.parse(xhr.responseText);
                if (xhr.status >= 200 && xhr.status < 300 && json.ok) resolve(json);
                else reject(new Error(json.error || ('HTTP ' + xhr.status)));
              } catch (err) { reject(err); }
            };
            xhr.onerror = () => reject(new Error('网络连接中断'));
            xhr.send(file);
          });
        }

        async function handleFiles(fileList) {
          const files = Array.from(fileList || []);
          if (!files.length) return;
          $('uploadProg').style.display = 'block';
          let okCount = 0;
          for (let i = 0; i < files.length; i++) {
            const f = files[i];
            setSt('uploadStatus', `正在传输 (${i+1}/${files.length}): ${f.name}...`);
            try {
              await uploadOneFile(f, pct => { $('uploadProg').firstElementChild.style.width = pct + '%'; });
              okCount++;
            } catch (e) {
              setSt('uploadStatus', `传输 ${f.name} 失败：${e.message}`, 'err');
              return;
            }
          }
          setSt('uploadStatus', `✅ 成功传输 ${okCount} 个文件至手机下载箱`, 'ok');
          setTimeout(() => { $('uploadProg').style.display = 'none'; $('uploadProg').firstElementChild.style.width = '0%'; }, 1200);
          refreshFiles();
        }

        async function handleHotReload(file) {
          if (!file) return;
          const customName = $('miniAppName').value.trim() || file.name.replace(/\\.zip$/i, '');
          setSt('zipStatus', `正在上传并热重载「${customName}」...`);
          try {
            const res = await fetch('/api/hotreload?name=' + encodeURIComponent(customName), {
              method: 'POST',
              body: file
            });
            const data = await res.json();
            if (res.ok && data.ok) setSt('zipStatus', '✅ ' + (data.message || '热重载成功'), 'ok');
            else setSt('zipStatus', '❌ ' + (data.error || '热重载失败'), 'err');
          } catch (e) {
            setSt('zipStatus', '❌ 上传失败：' + e.message, 'err');
          }
        }

        function bindDrop(zoneId, inputId, cb) {
          const zone = $(zoneId), input = $(inputId);
          zone.addEventListener('click', () => input.click());
          input.addEventListener('change', () => { cb(input.files); input.value = ''; });
          ['dragenter','dragover'].forEach(ev => zone.addEventListener(ev, e => { e.preventDefault(); zone.classList.add('drag'); }));
          ['dragleave','drop'].forEach(ev => zone.addEventListener(ev, e => { e.preventDefault(); zone.classList.remove('drag'); }));
          zone.addEventListener('drop', e => cb(e.dataTransfer.files));
        }

        bindDrop('fileDrop', 'fileInput', handleFiles);
        bindDrop('zipDrop', 'zipInput', files => handleHotReload(files[0]));

        $('clipPushBtn').addEventListener('click', async () => {
          try {
            const res = await fetch('/api/clip', { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify({ text: $('clipBox').value }) });
            const data = await res.json();
            setSt('clipStatus', data.ok ? '✅ 已同步到手机系统剪贴板' : ('❌ ' + data.error), data.ok ? 'ok' : 'err');
          } catch (e) { setSt('clipStatus', '❌ 同步失败：' + e.message, 'err'); }
        });

        $('clipPullBtn').addEventListener('click', async () => {
          try {
            const res = await fetch('/api/clip');
            const data = await res.json();
            $('clipBox').value = data.text || '';
            setSt('clipStatus', '✅ 已读取手机当前剪贴板', 'ok');
          } catch (e) { setSt('clipStatus', '❌ 读取失败：' + e.message, 'err'); }
        });

        $('refreshFilesBtn').addEventListener('click', refreshFiles);
        refreshFiles();
        </script>
        </body>
        </html>
        """
    }
}
