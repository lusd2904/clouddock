import Foundation

extension CloudAccountManager {
    // MARK: - v3.0 SDUI 零前端声明式原生微应用 API

    @discardableResult
    func saveSDUIApp(
        id: String? = nil,
        name: String,
        subtitle: String = "",
        symbol: String = "rectangle.3.group.fill",
        themeColor: String = "#0284C7",
        category: String = "微应用",
        pinned: Bool = false,
        sduiSchemaJSON: String
    ) async throws -> CloudServerAppDTO {
        struct Resp: Codable { let ok: Bool?; let app: CloudServerAppDTO }
        var body: [String: Any] = [
            "name": name.trimmingCharacters(in: .whitespacesAndNewlines),
            "subtitle": subtitle.trimmingCharacters(in: .whitespacesAndNewlines),
            "symbol": symbol,
            "themeColor": themeColor,
            "category": category,
            "pinned": pinned,
            "appKind": CloudAppKind.sdui.rawValue,
            "entry": "clouddock-sdui://\(id ?? UUID().uuidString.lowercased())"
        ]
        if let id, !id.isEmpty {
            body["id"] = id
        }
        if let data = sduiSchemaJSON.data(using: .utf8),
           let parsed = try? JSONSerialization.jsonObject(with: data) {
            body["sduiSchema"] = parsed
        } else {
            body["sduiSchema"] = sduiSchemaJSON
        }
        let res: Resp = try await requestJSON(path: "/api/v1/apps/sdui", method: "POST", body: body)
        return res.app
    }

    // MARK: - v3.0 CloudFlow 跨应用自动化流 API

    func pullFlows() async throws -> [CloudFlowDTO] {
        struct Resp: Codable { let flows: [CloudFlowDTO] }
        let res: Resp = try await requestJSON(path: "/api/v1/flows", method: "GET")
        return res.flows
    }

    @discardableResult
    func upsertFlow(_ req: CloudFlowUpsertRequest) async throws -> CloudFlowDTO {
        struct Resp: Codable { let ok: Bool?; let flow: CloudFlowDTO }
        var body: [String: Any] = [
            "name": req.name.trimmingCharacters(in: .whitespacesAndNewlines),
            "desc": req.desc,
            "triggerType": req.triggerType,
            "cooldownSeconds": req.cooldownSeconds,
            "isEnabled": req.isEnabled
        ]
        if let id = req.id, !id.isEmpty {
            body["id"] = id
        }
        if let cfgData = req.triggerConfigJSON.data(using: .utf8),
           let cfgObj = try? JSONSerialization.jsonObject(with: cfgData) {
            body["triggerConfig"] = cfgObj
        } else {
            body["triggerConfig"] = [:]
        }
        if let actData = req.actionsJSON.data(using: .utf8),
           let actObj = try? JSONSerialization.jsonObject(with: actData) {
            body["actions"] = actObj
        } else {
            body["actions"] = []
        }
        let res: Resp = try await requestJSON(path: "/api/v1/flows", method: "POST", body: body)
        return res.flow
    }

    func deleteFlow(id: String) async throws {
        let encoded = id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? id
        let _: [String: AnyCodableShim] = try await requestJSON(path: "/api/v1/flows/\(encoded)", method: "DELETE")
    }

    @discardableResult
    func runFlow(id: String, input: [String: Any] = [:]) async throws -> CloudFlowRunDTO {
        struct Resp: Codable {
            let ok: Bool?
            let run: CloudFlowRunDTO?
            let id: String?
            let flowId: String?
            let status: String?
            let summary: String?
            let error: String?
            let durationMs: Int?
        }
        let encoded = id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? id
        let res: Resp = try await requestJSON(
            path: "/api/v1/flows/\(encoded)/run",
            method: "POST",
            body: ["input": input]
        )
        if let run = res.run {
            return run
        }
        return CloudFlowRunDTO(
            id: res.id ?? UUID().uuidString,
            flowId: res.flowId ?? id,
            status: res.status ?? ((res.ok ?? true) ? "success" : "failed"),
            summary: res.summary,
            error: res.error,
            durationMs: res.durationMs
        )
    }

    func pullFlowRuns(flowId: String? = nil, limit: Int = 50) async throws -> [CloudFlowRunDTO] {
        struct Resp: Codable { let runs: [CloudFlowRunDTO] }
        let path: String
        if let flowId, !flowId.isEmpty {
            let encoded = flowId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? flowId
            path = "/api/v1/flows/\(encoded)/runs?limit=\(max(1, min(limit, 200)))"
        } else {
            path = "/api/v1/flows/runs?limit=\(max(1, min(limit, 200)))"
        }
        let res: Resp = try await requestJSON(path: path, method: "GET")
        return res.runs
    }

    // MARK: - v3.0 Circle Store 私有小程序商店 API

    func pullStorePackages(category: String? = nil, search: String? = nil) async throws -> [StorePackageDTO] {
        struct Resp: Codable { let packages: [StorePackageDTO] }
        var queryParts: [String] = []
        if let category, !category.isEmpty,
           let q = category.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) {
            queryParts.append("category=\(q)")
        }
        if let search, !search.isEmpty,
           let q = search.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) {
            queryParts.append("q=\(q)")
        }
        let suffix = queryParts.isEmpty ? "" : "?\(queryParts.joined(separator: "&"))"
        let res: Resp = try await requestJSON(path: "/api/v1/store/packages\(suffix)", method: "GET")
        return res.packages
    }

    /// 上传离线小程序 `.zip` 包至服务端商店静态仓库（流式 binary，返回 zipUrl + sha256）
    func uploadStoreZip(data: Data, filename: String) async throws -> StoreUploadZipResultDTO {
        let base = normalizedBaseURL
        let encodedName = filename.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? "miniapp.zip"
        guard !base.isEmpty, let url = URL(string: "\(base)/api/v1/store/upload-zip?filename=\(encodedName)") else {
            throw CloudAccountError.invalidServerURL
        }
        let token = CloudAccountTokenStore.readToken()
        guard !token.isEmpty else { throw CloudAccountError.notLoggedIn }

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 120
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("application/zip", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue(encodedName, forHTTPHeaderField: "X-Filename")
        req.httpBody = data

        let (respData, response) = try await URLSession.shared.data(for: req)
        guard let http = response as? HTTPURLResponse else {
            throw CloudAccountError.serverError("上传响应无效")
        }
        if http.statusCode == 401 || http.statusCode == 403 {
            requiresRelogin = true
            throw CloudAccountError.unauthorized("登录已过期或无上传权限 (HTTP \(http.statusCode))")
        }
        if !(200...299).contains(http.statusCode) {
            if let errObj = try? JSONDecoder().decode(ErrorResponseDTO.self, from: respData), let msg = errObj.error {
                throw CloudAccountError.serverError(msg)
            }
            throw CloudAccountError.serverError("上传小程序包失败 (HTTP \(http.statusCode))")
        }
        return try JSONDecoder().decode(StoreUploadZipResultDTO.self, from: respData)
    }

    @discardableResult
    func publishStorePackage(_ req: StorePackagePublishRequest) async throws -> StorePackageDTO {
        struct Resp: Codable { let ok: Bool?; let package: StorePackageDTO }
        var body: [String: Any] = [
            "name": req.name.trimmingCharacters(in: .whitespacesAndNewlines),
            "subtitle": req.subtitle,
            "description": req.description,
            "packageKind": req.appKind,
            "appKind": req.appKind,
            "version": req.version,
            "iconSymbol": req.symbol,
            "symbol": req.symbol,
            "accentHex": req.accentHex,
            "category": req.category,
            "permissions": req.permissions,
            "changelog": req.changelog
        ]
        if let id = req.id, !id.isEmpty { body["id"] = id }
        if let zipUrl = req.zipUrl, !zipUrl.isEmpty { body["zipUrl"] = zipUrl }
        if let sha256 = req.sha256, !sha256.isEmpty { body["sha256"] = sha256 }
        if let sizeBytes = req.sizeBytes { body["sizeBytes"] = sizeBytes }
        if let entryUrl = req.entryUrl, !entryUrl.isEmpty { body["entryUrl"] = entryUrl }
        if let schemaStr = req.sduiSchemaJSON, !schemaStr.isEmpty {
            if let d = schemaStr.data(using: .utf8), let parsed = try? JSONSerialization.jsonObject(with: d) {
                body["sduiSchema"] = parsed
            } else {
                body["sduiSchema"] = schemaStr
            }
        }
        let res: Resp = try await requestJSON(path: "/api/v1/store/packages", method: "POST", body: body)
        return res.package
    }

    @discardableResult
    func installStorePackage(id: String) async throws -> StoreInstallResultDTO {
        let encoded = id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? id
        return try await requestJSON(path: "/api/v1/store/packages/\(encoded)/install", method: "POST", body: [:])
    }

    func deleteStorePackage(id: String) async throws {
        let encoded = id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? id
        let _: [String: AnyCodableShim] = try await requestJSON(path: "/api/v1/store/packages/\(encoded)", method: "DELETE")
    }

    // MARK: - SSE 实时推送长连接（Header Bearer 鉴权 + 标准空行 \n\n 帧解析 + 401/403 熔断）

    func startRealtimeStream() {
        stopRealtimeStream()
        guard isLoggedIn else { return }

        sseTask = Task { [weak self] in
            var retryDelay: UInt64 = 2
            var hasEverConnected = false

            while !Task.isCancelled {
                guard let self else { return }
                let token = CloudAccountTokenStore.readToken()
                let base = self.normalizedBaseURL
                guard !token.isEmpty, !base.isEmpty,
                      var comps = URLComponents(string: "\(base)/api/v1/stream") else { return }
                // 安全加固：绝不在 URL Query 中透传 JWT Token，仅保留非敏感 deviceId
                comps.queryItems = [
                    URLQueryItem(name: "deviceId", value: self.deviceId)
                ]
                guard let url = comps.url else { return }

                var req = URLRequest(url: url)
                req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
                req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
                req.timeoutInterval = TimeInterval(Int.max)

                var shouldStopForAuth = false

                do {
                    let (bytes, response) = try await URLSession.shared.bytes(for: req)
                    guard let http = response as? HTTPURLResponse else {
                        throw URLError(.badServerResponse)
                    }
                    if http.statusCode == 401 || http.statusCode == 403 {
                        shouldStopForAuth = true
                        self.isStreamConnected = false
                        self.requiresRelogin = true
                        AppLog.sync.warning("SSE 鉴权失败 HTTP \(http.statusCode, privacy: .public)，触发重登熔断")
                        break
                    }
                    guard (200...299).contains(http.statusCode) else {
                        AppLog.sync.warning("SSE 建连返回异常状态码 HTTP \(http.statusCode, privacy: .public)")
                        throw URLError(.badServerResponse)
                    }

                    self.isStreamConnected = true
                    self.requiresRelogin = false
                    retryDelay = 2
                    AppLog.sync.info("SSE 实时通道已连接 reconnected=\(hasEverConnected, privacy: .public)")

                    if hasEverConnected {
                        self.onStreamReconnected?()
                    }
                    hasEverConnected = true

                    // 标准 SSE 帧缓冲解析：按字节切分每行（保留空行作为 \n\n 帧分隔符）
                    var lineBuffer = Data()
                    var currentEvent = ""
                    var dataLines: [String] = []

                    let dispatchFrame: () -> Void = {
                        defer {
                            currentEvent = ""
                            dataLines.removeAll(keepingCapacity: true)
                        }
                        guard !dataLines.isEmpty else { return }
                        let joined = dataLines.joined(separator: "\n")
                        if currentEvent == "push" || currentEvent.isEmpty {
                            guard let data = joined.data(using: .utf8) else { return }
                            do {
                                let envelope = try JSONDecoder().decode(CloudPushEventEnvelope.self, from: data)
                                self.handleIncomingPushEvent(envelope)
                            } catch {
                                AppLog.sync.logError(error, context: "SSE 推送帧解码失败 event=\(currentEvent)")
                            }
                        }
                    }

                    for try await byte in bytes {
                        if Task.isCancelled { break }
                        if byte == 0x0A { // '\n'
                            if lineBuffer.last == 0x0D { // 兼容 '\r\n'
                                lineBuffer.removeLast()
                            }
                            let line = String(data: lineBuffer, encoding: .utf8) ?? ""
                            lineBuffer.removeAll(keepingCapacity: true)

                            if line.isEmpty {
                                // 空行标志一帧 SSE 事件完整结束
                                dispatchFrame()
                            } else if line.hasPrefix(":") {
                                continue
                            } else if line.hasPrefix("event:") {
                                currentEvent = String(line.dropFirst(6)).trimmingCharacters(in: .whitespaces)
                            } else if line.hasPrefix("data:") {
                                var piece = String(line.dropFirst(5))
                                if piece.hasPrefix(" ") { piece.removeFirst() }
                                dataLines.append(piece)
                            }
                        } else {
                            lineBuffer.append(byte)
                        }
                    }
                    // 流意外关闭前若有残留帧尝试派发
                    if !dataLines.isEmpty {
                        dispatchFrame()
                    }
                } catch {
                    if Task.isCancelled { break }
                    AppLog.sync.warning("SSE 长连接中断，\(retryDelay, privacy: .public)s 后重试：\(error.localizedDescription, privacy: .public)")
                }

                self.isStreamConnected = false
                if shouldStopForAuth || self.requiresRelogin {
                    break
                }
                try? await Task.sleep(nanoseconds: retryDelay * 1_000_000_000)
                retryDelay = min(retryDelay * 2, 20)
            }
        }
    }

    func stopRealtimeStream() {
        sseTask?.cancel()
        sseTask = nil
        isStreamConnected = false
    }

    func handleIncomingPushEvent(_ envelope: CloudPushEventEnvelope) {
        AppLog.sync.info("收到 SSE 推送 eventId=\(envelope.eventId, privacy: .public) type=\(envelope.eventType, privacy: .public) appId=\(envelope.appId, privacy: .public)")
        if envelope.eventId > lastPushEventId {
            lastPushEventId = envelope.eventId
        }
        switch envelope.eventType {
        case "app_upsert":
            if let app = envelope.appPayload {
                onAppUpsert?(app, envelope.message)
            }
        case "app_delete":
            onAppDelete?(envelope.appId, envelope.message)
        case "ipa_install":
            if let release = envelope.releasePayload {
                latestRelease = release
                onIPAInstallPush?(release, envelope.message)
            }
        case "message_new":
            if let msg = envelope.messagePayload {
                onNewMessage?(msg)
            }
        case "widget_upsert":
            if let widget = envelope.widgetPayload {
                onWidgetUpsert?(widget, envelope.message)
            }
        case "widget_delete":
            onWidgetDelete?(envelope.appId, envelope.message)
        case "script_upsert":
            if let script = envelope.scriptPayload {
                onScriptUpsert?(script, envelope.message)
            }
        case "script_delete":
            onScriptDelete?(envelope.appId, envelope.message)
        case "clip_upsert":
            if let clip = envelope.clipPayload {
                onClipUpsert?(clip, envelope.message)
            }
        case "clip_delete":
            onClipDelete?(envelope.appId, envelope.message)
        case "flow_client_action":
            if let action = envelope.flowActionPayload {
                onFlowClientAction?(action)
            }
        case "miniapp_update":
            if let upd = envelope.miniAppUpdatePayload, !upd.zipUrl.isEmpty {
                let targetAppId = (upd.appId?.isEmpty == false) ? upd.appId! : envelope.appId
                onMiniAppUpdate?(targetAppId, upd.version, upd.zipUrl, upd.sha256)
            }
        default:
            break
        }
    }
}
