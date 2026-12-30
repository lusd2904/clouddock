import Foundation
import UniformTypeIdentifiers
import WebKit

/// 自定义本地离线协议处理器 (`clouddock-app://` 与 `clouddock-tool://`)
/// - 严格防护符号链接与相对路径穿越（`resolvingSymlinksInPath().standardizedFileURL`）
/// - 后台并发队列 + `FileHandle` 256KB 分块流式读取，完整支持 HTTP `Range` (`206 Partial Content`)
/// - 线程安全管理已停止 `WKURLSchemeTask` 状态，避免 `NSInternalInconsistencyException`
/// - 使用 `UniformTypeIdentifiers` (`UTType`) 兜底补全全部 MIME 类型
/// - 支持 `clouddock-tool://viewer/index.html` 加载内置离线工具（如 `BuiltinTools/offline-viewer.html`）
/// - 支持 `clouddock-tool://devbox/index.html` 加载极客离线全能工具台（`BuiltinTools/dev-toolbox.html`）
final class LocalAppSchemeHandler: NSObject, WKURLSchemeHandler {
    nonisolated static let scheme = "clouddock-app"
    nonisolated static let toolScheme = "clouddock-tool"

    private let ioQueue = DispatchQueue(
        label: "com.clouddock.localscheme.io",
        qos: .userInitiated,
        attributes: .concurrent
    )
    private let stateLock = NSLock()
    private var activeTasks = Set<ObjectIdentifier>()

    private let chunkSize = 256 * 1024

    func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
        let taskId = ObjectIdentifier(urlSchemeTask as AnyObject)
        markActive(taskId)

        let request = urlSchemeTask.request
        guard let url = request.url else {
            failIfActive(taskId: taskId, task: urlSchemeTask, error: URLError(.badURL))
            return
        }

        let rangeHeader = request.value(forHTTPHeaderField: "Range")
        let reqScheme = url.scheme?.lowercased() ?? Self.scheme

        ioQueue.async { [weak self] in
            guard let self else { return }
            self.handleRequest(
                taskId: taskId,
                task: urlSchemeTask,
                url: url,
                scheme: reqScheme,
                rangeHeader: rangeHeader
            )
        }
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {
        let taskId = ObjectIdentifier(urlSchemeTask as AnyObject)
        markStopped(taskId)
    }

    // MARK: - 核心路由与文件流式服务

    private func handleRequest(
        taskId: ObjectIdentifier,
        task: WKURLSchemeTask,
        url: URL,
        scheme: String,
        rangeHeader: String?
    ) {
        guard isActive(taskId) else { return }

        let host = (url.host ?? "").lowercased()
        let rawPath = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let cleanPath = rawPath.removingPercentEncoding ?? rawPath

        // 1. 内置离线工具协议 `clouddock-tool://viewer/...`
        if scheme == Self.toolScheme {
            if let toolFile = resolveBuiltinToolFile(host: host, cleanPath: cleanPath) {
                streamFile(
                    taskId: taskId,
                    task: task,
                    url: url,
                    fileURL: toolFile,
                    rangeHeader: rangeHeader
                )
            } else {
                respondNotFound(taskId: taskId, task: task, url: url)
            }
            return
        }

        // 2. 本地离线包目录 Documents/OfflineApps/<host>/<path>（严格防路径穿越 + SPA History Fallback）
        guard !host.isEmpty else {
            respondNotFound(taskId: taskId, task: task, url: url)
            return
        }

        let appRoot = OfflineBundleManager.bundleDirectory(for: host)
            .resolvingSymlinksInPath()
            .standardizedFileURL
        let rootPrefix = appRoot.path.hasSuffix("/") ? appRoot.path : (appRoot.path + "/")

        let relativePath = cleanPath.isEmpty ? "index.html" : cleanPath
        let rawCandidate = appRoot.appendingPathComponent(relativePath)
        let candidate = rawCandidate.resolvingSymlinksInPath().standardizedFileURL

        // 严格校验解析软链后的真实路径位于 appRoot 目录内部
        if candidate.path.hasPrefix(rootPrefix),
           FileManager.default.fileExists(atPath: candidate.path),
           !isDirectory(candidate) {
            streamFile(
                taskId: taskId,
                task: task,
                url: url,
                fileURL: candidate,
                rangeHeader: rangeHeader
            )
            return
        }

        // SPA 前端路由兜底：仅当请求不带扩展名时回退到 index.html
        if rawCandidate.pathExtension.isEmpty {
            let spaIndex = appRoot.appendingPathComponent("index.html")
                .resolvingSymlinksInPath()
                .standardizedFileURL
            if spaIndex.path.hasPrefix(rootPrefix),
               FileManager.default.fileExists(atPath: spaIndex.path),
               !isDirectory(spaIndex) {
                streamFile(
                    taskId: taskId,
                    task: task,
                    url: url,
                    fileURL: spaIndex,
                    rangeHeader: rangeHeader
                )
                return
            }
        }

        respondNotFound(taskId: taskId, task: task, url: url)
    }

    private func resolveBuiltinToolFile(host: String, cleanPath: String) -> URL? {
        let targetRel: String
        switch host {
        case "viewer":
            targetRel = cleanPath.isEmpty || cleanPath == "index.html" ? "offline-viewer.html" : cleanPath
        case "devbox":
            targetRel = cleanPath.isEmpty || cleanPath == "index.html" ? "dev-toolbox.html" : cleanPath
        default:
            return nil
        }
        // 防止路径穿越
        guard !targetRel.contains(".."), !targetRel.hasPrefix("/") else { return nil }

        let nsName = targetRel as NSString
        let ext = nsName.pathExtension
        let stem = nsName.deletingPathExtension

        if let subURL = Bundle.main.url(forResource: stem, withExtension: ext.isEmpty ? nil : ext, subdirectory: "BuiltinTools") {
            return subURL
        }
        if let flatURL = Bundle.main.url(forResource: stem, withExtension: ext.isEmpty ? nil : ext) {
            return flatURL
        }
        return nil
    }

    private func streamFile(
        taskId: ObjectIdentifier,
        task: WKURLSchemeTask,
        url: URL,
        fileURL: URL,
        rangeHeader: String?
    ) {
        guard isActive(taskId) else { return }

        guard let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path),
              let totalSize = (attrs[.size] as? NSNumber)?.int64Value else {
            respondNotFound(taskId: taskId, task: task, url: url)
            return
        }

        let mime = Self.mimeType(for: fileURL.pathExtension)
        let contentType = Self.formattedContentType(for: mime)

        var startOffset: Int64 = 0
        var endOffset: Int64 = max(0, totalSize - 1)
        var statusCode = 200

        if let rangeHeader, !rangeHeader.isEmpty {
            if let parsed = Self.parseByteRange(header: rangeHeader, totalSize: totalSize) {
                startOffset = parsed.start
                endOffset = parsed.end
                statusCode = 206
            } else {
                // 416 Range Not Satisfiable
                let headers: [String: String] = [
                    "Content-Range": "bytes */\(totalSize)",
                    "Accept-Ranges": "bytes",
                    "Content-Length": "0"
                ]
                if let resp = HTTPURLResponse(url: url, statusCode: 416, httpVersion: "HTTP/1.1", headerFields: headers) {
                    deliverCompleteIfActive(taskId: taskId, task: task, response: resp, data: Data())
                }
                return
            }
        }

        let contentLength: Int64 = totalSize == 0 ? 0 : (endOffset - startOffset + 1)
        var headers: [String: String] = [
            "Content-Type": contentType,
            "Content-Length": "\(contentLength)",
            "Accept-Ranges": "bytes",
            "Cache-Control": "no-cache"
        ]
        if statusCode == 206 {
            headers["Content-Range"] = "bytes \(startOffset)-\(endOffset)/\(totalSize)"
        }

        guard let response = HTTPURLResponse(
            url: url,
            statusCode: statusCode,
            httpVersion: "HTTP/1.1",
            headerFields: headers
        ) else {
            failIfActive(taskId: taskId, task: task, error: URLError(.cannotDecodeRawData))
            return
        }

        guard let handle = try? FileHandle(forReadingFrom: fileURL) else {
            respondNotFound(taskId: taskId, task: task, url: url)
            return
        }
        defer { try? handle.close() }

        guard sendResponseIfActive(taskId: taskId, task: task, response: response) else { return }

        if contentLength == 0 {
            finishIfActive(taskId: taskId, task: task)
            return
        }

        do {
            try handle.seek(toOffset: UInt64(startOffset))
            var remaining = contentLength
            while remaining > 0 {
                guard isActive(taskId) else { return }
                let toRead = Int(min(Int64(chunkSize), remaining))
                guard let chunk = try handle.read(upToCount: toRead), !chunk.isEmpty else {
                    break
                }
                guard sendDataIfActive(taskId: taskId, task: task, data: chunk) else { return }
                remaining -= Int64(chunk.count)
            }
            finishIfActive(taskId: taskId, task: task)
        } catch {
            failIfActive(taskId: taskId, task: task, error: error)
        }
    }

    private func respondNotFound(taskId: ObjectIdentifier, task: WKURLSchemeTask, url: URL) {
        let escapedURL = Self.escapeHTML(url.absoluteString)
        let notFoundHTML = """
        <!doctype html>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width,initial-scale=1">
        <body style="font-family:-apple-system,sans-serif;background:#0f172a;color:#f8fafc;display:flex;align-items:center;justify-content:center;height:100vh;margin:0">
          <div style="text-align:center;padding:24px;max-width:420px">
            <h2 style="margin:0 0 10px">404 · 离线资源未找到</h2>
            <p style="opacity:.7;word-break:break-all;font-size:13px">\(escapedURL)</p>
          </div>
        </body>
        """
        let data = Data(notFoundHTML.utf8)
        let headers: [String: String] = [
            "Content-Type": "text/html; charset=utf-8",
            "Content-Length": "\(data.count)",
            "Cache-Control": "no-store"
        ]
        if let response = HTTPURLResponse(url: url, statusCode: 404, httpVersion: "HTTP/1.1", headerFields: headers) {
            deliverCompleteIfActive(taskId: taskId, task: task, response: response, data: data)
        }
    }

    // MARK: - 锁保护的任务生命周期回调（杜绝停止后回调崩溃）

    private func markActive(_ id: ObjectIdentifier) {
        stateLock.lock()
        activeTasks.insert(id)
        stateLock.unlock()
    }

    private func markStopped(_ id: ObjectIdentifier) {
        stateLock.lock()
        activeTasks.remove(id)
        stateLock.unlock()
    }

    private func isActive(_ id: ObjectIdentifier) -> Bool {
        stateLock.lock()
        let ok = activeTasks.contains(id)
        stateLock.unlock()
        return ok
    }

    private func sendResponseIfActive(taskId: ObjectIdentifier, task: WKURLSchemeTask, response: URLResponse) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard activeTasks.contains(taskId) else { return false }
        task.didReceive(response)
        return true
    }

    private func sendDataIfActive(taskId: ObjectIdentifier, task: WKURLSchemeTask, data: Data) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard activeTasks.contains(taskId) else { return false }
        task.didReceive(data)
        return true
    }

    private func finishIfActive(taskId: ObjectIdentifier, task: WKURLSchemeTask) {
        stateLock.lock()
        let ok = activeTasks.remove(taskId) != nil
        if ok {
            task.didFinish()
        }
        stateLock.unlock()
    }

    private func failIfActive(taskId: ObjectIdentifier, task: WKURLSchemeTask, error: Error) {
        stateLock.lock()
        let ok = activeTasks.remove(taskId) != nil
        if ok {
            task.didFailWithError(error)
        }
        stateLock.unlock()
    }

    private func deliverCompleteIfActive(taskId: ObjectIdentifier, task: WKURLSchemeTask, response: URLResponse, data: Data) {
        stateLock.lock()
        let ok = activeTasks.remove(taskId) != nil
        if ok {
            task.didReceive(response)
            if !data.isEmpty {
                task.didReceive(data)
            }
            task.didFinish()
        }
        stateLock.unlock()
    }

    // MARK: - 辅助工具

    private func isDirectory(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
    }

    static func parseByteRange(header: String, totalSize: Int64) -> (start: Int64, end: Int64)? {
        guard totalSize > 0 else { return nil }
        let trimmed = header.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.lowercased().hasPrefix("bytes=") else { return nil }
        let spec = trimmed.dropFirst(6).split(separator: ",").first.map(String.init) ?? ""
        let parts = spec.split(separator: "-", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
        guard parts.count == 2 else { return nil }

        if parts[0].isEmpty {
            // 后缀范围：bytes=-500
            guard let suffix = Int64(parts[1]), suffix > 0 else { return nil }
            let start = max(0, totalSize - suffix)
            return (start, totalSize - 1)
        }
        guard let start = Int64(parts[0]), start >= 0, start < totalSize else { return nil }
        if parts[1].isEmpty {
            return (start, totalSize - 1)
        }
        guard let rawEnd = Int64(parts[1]), rawEnd >= start else { return nil }
        return (start, min(rawEnd, totalSize - 1))
    }

    private static func escapeHTML(_ text: String) -> String {
        text
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&#39;")
    }

    private static func formattedContentType(for mime: String) -> String {
        if mime.hasPrefix("text/") || mime == "application/javascript" || mime == "application/json" || mime == "image/svg+xml" {
            return "\(mime); charset=utf-8"
        }
        return mime
    }

    static func mimeType(for ext: String) -> String {
        let lower = ext.lowercased()
        switch lower {
        case "html", "htm": return "text/html"
        case "js", "mjs", "cjs": return "application/javascript"
        case "css": return "text/css"
        case "json", "map": return "application/json"
        case "svg": return "image/svg+xml"
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "gif": return "image/gif"
        case "webp": return "image/webp"
        case "avif": return "image/avif"
        case "ico": return "image/x-icon"
        case "woff": return "font/woff"
        case "woff2": return "font/woff2"
        case "ttf": return "font/ttf"
        case "otf": return "font/otf"
        case "wasm": return "application/wasm"
        case "mp3": return "audio/mpeg"
        case "m4a": return "audio/mp4"
        case "ogg": return "audio/ogg"
        case "wav": return "audio/wav"
        case "mp4": return "video/mp4"
        case "webm": return "video/webm"
        case "m3u8": return "application/vnd.apple.mpegurl"
        case "ts": return "video/mp2t"
        case "pdf": return "application/pdf"
        case "md": return "text/markdown"
        case "xml": return "application/xml"
        case "txt": return "text/plain"
        default:
            if !lower.isEmpty, let ut = UTType(filenameExtension: lower), let preferred = ut.preferredMIMEType {
                return preferred
            }
            return "application/octet-stream"
        }
    }
}
