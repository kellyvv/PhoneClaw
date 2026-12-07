import Foundation
import Network
import PhoneClawRemoteProtocol

// MARK: - Mac 网关（局域网服务端）

enum GatewayCredentialStore {
    static func loadPairedDeviceTokenResult(macID: String, deviceID: String) -> KeychainLoadResult {
        KeychainCredentialStore.loadResult(
            service: KeychainServiceNames.gatewayPairedDevices,
            account: "\(macID)::\(deviceID)"
        )
    }

    static func loadPairedDeviceToken(macID: String, deviceID: String) -> String? {
        KeychainCredentialStore.load(
            service: KeychainServiceNames.gatewayPairedDevices,
            account: "\(macID)::\(deviceID)"
        )
    }

    @discardableResult
    static func savePairedDeviceToken(_ token: String, macID: String, deviceID: String) -> Bool {
        KeychainCredentialStore.save(
            token,
            service: KeychainServiceNames.gatewayPairedDevices,
            account: "\(macID)::\(deviceID)"
        )
    }

    @discardableResult
    static func deletePairedDeviceToken(macID: String, deviceID: String) -> Bool {
        KeychainCredentialStore.delete(
            service: KeychainServiceNames.gatewayPairedDevices,
            account: "\(macID)::\(deviceID)"
        )
    }

    static func randomToken(byteCount: Int = 32) -> String {
        KeychainCredentialStore.randomToken(byteCount: byteCount)
    }
}

// MARK: - 网关

final class MacGateway {
    let port: UInt16
    private let macID: String
    private let name: String
    private let providers: [GatewayProvider]
    private let defaultProviderID: String
    /// 配对审批: 手机请求配对时调用 (传设备名, 返回是否允许)。nil = 自动允许 (CLI / 无 UI)。
    private let onPairRequest: (@Sendable (String) async -> Bool)?
    /// 配对设备列表变化时通知 (给 UI 刷新)。
    private let onPairedChanged: (@Sendable () -> Void)?
    /// listener 状态变化时通知 (给 UI 展示 ready / failed / stopped)。
    private let onRuntimeEvent: (@Sendable (String) -> Void)?
    private var listener: NWListener?
    private let lock = NSLock()
    private var paired: [PairedDevice]
    private var transientlyUnhydratedDeviceIDs: Set<String>
    private var lastTransientHydrationRetryAt: TimeInterval?
    private let pairedDefaults: UserDefaults
    private let monotonicClock: @Sendable () -> TimeInterval
    private static let transientHydrationRetryCooldown: TimeInterval = 1.0

    init(
        port: UInt16, macID: String, name: String,
        providers: [GatewayProvider], defaultProviderID: String,
        defaults: UserDefaults = .standard,
        monotonicClock: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        onPairRequest: (@Sendable (String) async -> Bool)? = nil,
        onPairedChanged: (@Sendable () -> Void)? = nil,
        onRuntimeEvent: (@Sendable (String) -> Void)? = nil
    ) {
        self.port = port; self.macID = macID; self.name = name
        self.providers = providers; self.defaultProviderID = defaultProviderID
        self.pairedDefaults = defaults
        self.monotonicClock = monotonicClock
        self.onPairRequest = onPairRequest
        self.onPairedChanged = onPairedChanged
        self.onRuntimeEvent = onRuntimeEvent
        let loaded = Self.loadPairedWithStatus(macID: macID, defaults: defaults)
        self.paired = loaded.devices
        self.transientlyUnhydratedDeviceIDs = loaded.transientDeviceIDs
    }

    func start() throws {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            throw NSError(domain: "MacGateway", code: 1, userInfo: [NSLocalizedDescriptionKey: "bad port"])
        }
        let listener = try NWListener(using: .tcp, on: nwPort)
        // 同一个 listener 既 serve HTTP 又广播 Bonjour —— 不能再开第二个 listener 抢同端口。
        listener.service = NWListener.Service(
            name: name, type: LANService.type, domain: nil,
            txtRecord: LANService.txtData(macID: macID)
        )
        listener.newConnectionHandler = { [weak self] conn in self?.accept(conn) }
        let runtimeEvent = onRuntimeEvent
        let port = port
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready:
                runtimeEvent?("运行中 · 端口 \(port)")
            case .failed(let e):
                print("[gateway] listener failed: \(e)")
                runtimeEvent?("启动失败: \(e.localizedDescription)")
            case .cancelled:
                break
            default:
                break
            }
        }
        listener.start(queue: .global())
        self.listener = listener
        print("[gateway] serving :\(port) · providers=[\(providers.map { $0.id }.joined(separator: ","))] · 广播 \(LANService.type) id=\(macID)")
    }

    func stop() {
        listener?.cancel(); listener = nil
    }

    // MARK: - 每连接: 收完整请求 → 代理 → 流式回 → 关

    private func accept(_ conn: NWConnection) {
        conn.start(queue: .global())
        receive(conn, buffer: Data())
    }

    private func receive(_ conn: NWConnection, buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self else { conn.cancel(); return }
            var buf = buffer
            if let data, !data.isEmpty { buf.append(data) }
            switch GatewayHTTPRequest.parseResult(buf) {
            case .complete(let req):
                Task { await self.proxy(req, to: conn) }
            case .failure(let parseError):
                self.sendStatus(conn, parseError.httpStatusCode, parseError.reasonPhrase)
            case .incomplete:
                if isComplete || error != nil || buf.count > 8_000_000 {
                    conn.cancel()
                } else {
                    self.receive(conn, buffer: buf)   // 还要更多
                }
            }
        }
    }

    private func proxy(_ req: GatewayHTTPRequest, to conn: NWConnection) async {
        // 配对端点: 经审批 (onPairRequest; nil 则自动允许) → 记录设备 + 签发 token。
        if req.method == "POST", req.path == "/pair" {
            guard isAllowedPairOrigin(req) else {
                sendStatus(conn, 403, "Pairing origin denied")
                return
            }
            let deviceName = GatewayBody.deviceName(req.body) ?? "未知设备"
            let approved = await (onPairRequest?(deviceName) ?? true)
            guard approved else { sendStatus(conn, 403, "Pairing denied"); return }
            let token = GatewayCredentialStore.randomToken()
            guard recordPairedDevice(name: deviceName, token: token) else {
                sendStatus(conn, 500, "Failed to persist pairing token")
                return
            }
            onPairedChanged?()
            sendJSON(conn, 200, gatewayEncodableString(GatewayPairResponse(token: token)))
            return
        }
        // /v1/* 要 Bearer 鉴权
        guard isAuthorized(req) else { sendStatus(conn, 401, "Unauthorized"); return }
        switch (req.method, req.path) {
        case ("GET", "/v1/models"):
            await handleModels(conn)
        case ("POST", "/v1/model/prepare"):
            await handlePrepare(req, conn)
        case ("POST", "/v1/chat/completions"):
            await handleChat(req, conn)
        default:
            sendStatus(conn, 404, "Not Found")
        }
    }

    /// 聚合各提供方模型，标识附加 provider 前缀消除歧义。
    private func handleModels(_ conn: NWConnection) async {
        var items: [GatewayModelItem] = []
        for p in providers {
            for model in await p.listModelInfo() {
                let displayName = (model.displayName?.isEmpty == false) ? model.displayName : nil
                items.append(
                    GatewayModelItem(
                        id: "\(p.id)/\(model.id)",
                        object: "model",
                        ownedBy: p.id,
                        displayName: displayName
                    )
                )
            }
        }
        let payload = GatewayModelsListResponse(object: "list", data: items)
        sendJSON(conn, 200, gatewayEncodableString(payload, fallback: "{\"object\":\"list\",\"data\":[]}"))
    }

    /// 选择模型时由手机端调用；Ollama 本地模型在此触发加载。
    private func handlePrepare(_ req: GatewayHTTPRequest, _ conn: NWConnection) async {
        let requested = GatewayBody.model(req.body) ?? ""
        let (providerID, bareModel) = routeModel(requested)
        guard let provider = providers.first(where: { $0.id == providerID }) else {
            sendStatus(conn, 404, "Unknown provider"); return
        }
        guard !bareModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            sendStatus(conn, 400, "Missing model")
            return
        }
        do {
            let result = try await provider.prepare(model: bareModel)
            let payload = GatewayModelPrepareResponse(
                ok: true,
                provider: providerID,
                model: bareModel,
                status: result.status,
                loaded: result.loaded,
                detail: result.detail ?? ""
            )
            sendJSON(conn, 200, gatewayEncodableString(payload))
        } catch {
            print("[gateway] provider \(providerID) prepare error: \(error.localizedDescription)")
            sendStatus(conn, 502, "Provider \(providerID) prepare error: \(error.localizedDescription)")
        }
    }

    /// 按 model 前缀路由到对应 provider;无前缀走默认 provider。
    private func handleChat(_ req: GatewayHTTPRequest, _ conn: NWConnection) async {
        let requested = GatewayBody.model(req.body) ?? ""
        let (providerID, bareModel) = routeModel(requested)
        guard let provider = providers.first(where: { $0.id == providerID }) else {
            sendStatus(conn, 404, "Unknown provider"); return
        }
        guard !bareModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            sendStatus(conn, 400, "Missing model")
            return
        }
        let health = await provider.health()
        guard health.reachable else {
            sendStatus(conn, 502, "Provider \(providerID) unavailable: \(health.detail ?? "unknown error")")
            return
        }
        if !health.models.isEmpty, !health.models.contains(bareModel) {
            sendStatus(conn, 404, "Model \(bareModel) not found on provider \(providerID)")
            return
        }
        let body = GatewayBody.rewriteModel(req.body, to: bareModel)
        sendChunk(conn, "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n")
        do {
            try await provider.chat(model: bareModel, body: body, yield: { [weak self] line in self?.sendChunk(conn, line) })
            finish(conn)
        } catch {
            print("[gateway] provider \(providerID) error: \(error.localizedDescription)")
            sendSSEContent(conn, "Provider \(providerID) error: \(error.localizedDescription)")
            finish(conn)
        }
    }

    private func routeModel(_ requested: String) -> (providerID: String, bareModel: String) {
        if let slash = requested.firstIndex(of: "/") {
            return (
                String(requested[..<slash]),
                String(requested[requested.index(after: slash)...])
            )
        }
        return (defaultProviderID, requested)
    }

    // MARK: - 发送 helpers

    private func sendChunk(_ conn: NWConnection, _ s: String) {
        conn.send(content: Data(s.utf8), isComplete: false, completion: .contentProcessed { _ in })
    }

    private func finish(_ conn: NWConnection) {
        conn.send(content: nil, isComplete: true, completion: .contentProcessed { _ in conn.cancel() })
    }

    private func sendStatus(_ conn: NWConnection, _ code: Int, _ text: String) {
        let body = gatewayEncodableString(GatewayErrorResponse(error: text))
        sendJSON(conn, code, body, reason: HTTPReason.phrase(for: code))
    }

    private func sendJSON(_ conn: NWConnection, _ code: Int, _ body: String, reason: String = "OK") {
        let head = "HTTP/1.1 \(code) \(reason)\r\nContent-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n"
        conn.send(content: Data((head + body).utf8), isComplete: true, completion: .contentProcessed { _ in conn.cancel() })
    }

    private func sendSSEContent(_ conn: NWConnection, _ text: String) {
        let payload: [String: Any] = ["choices": [["delta": ["content": "\n\(text)"]]]]
        sendChunk(conn, "data: \(gatewayJSONString(payload))\n\n")
    }

    private func isAuthorized(_ req: GatewayHTTPRequest) -> Bool {
        guard let auth = req.headers["authorization"], auth.hasPrefix("Bearer ") else { return false }
        let token = String(auth.dropFirst(7))
        return markDeviceSeenIfAuthorized(token: token)
    }

    private func isAllowedPairOrigin(_ req: GatewayHTTPRequest) -> Bool {
        PairOriginPolicy.allows(
            origin: req.headers["origin"],
            referer: req.headers["referer"]
        )
    }

    /// 在锁外按需水合因锁屏瞬态错误尚未读入内存的已配对设备令牌，杜绝持全局锁执行同步钥匙串 IPC 及对 `.itemNotFound` 僵尸项无限重试。
    private func hydrateTransientDevicesOutsideLock(allowThrottleBypass: Bool = false) {
        let nowMono = monotonicClock()
        let pendingIDs: [String] = {
            lock.lock()
            defer { lock.unlock() }
            guard !transientlyUnhydratedDeviceIDs.isEmpty else { return [] }
            if !allowThrottleBypass,
               let lastRetryAt = lastTransientHydrationRetryAt,
               nowMono >= lastRetryAt,
               (nowMono - lastRetryAt) < Self.transientHydrationRetryCooldown {
                return []
            }
            return paired
                .filter { $0.token.isEmpty && transientlyUnhydratedDeviceIDs.contains($0.id) }
                .map(\.id)
        }()
        guard !pendingIDs.isEmpty else { return }

        var fetchedResults: [(id: String, result: KeychainLoadResult)] = []
        fetchedResults.reserveCapacity(pendingIDs.count)
        for deviceID in pendingIDs {
            let result = GatewayCredentialStore.loadPairedDeviceTokenResult(
                macID: macID,
                deviceID: deviceID
            )
            fetchedResults.append((deviceID, result))
        }

        lock.lock()
        var encounteredTransientFailure = false
        for (deviceID, result) in fetchedResults {
            guard let index = paired.firstIndex(where: { $0.id == deviceID }) else {
                transientlyUnhydratedDeviceIDs.remove(deviceID)
                continue
            }
            switch result {
            case .value(let reloaded):
                let cleanReloaded = reloaded.trimmingCharacters(in: .whitespacesAndNewlines)
                if !cleanReloaded.isEmpty {
                    paired[index].token = cleanReloaded
                }
                transientlyUnhydratedDeviceIDs.remove(deviceID)
            case .itemNotFound:
                // 条目确已不存在，移出待水合集合防止后续错误请求反复查询钥匙串 IPC。
                transientlyUnhydratedDeviceIDs.remove(deviceID)
            case .transientError:
                encounteredTransientFailure = true
            }
        }
        if encounteredTransientFailure {
            lastTransientHydrationRetryAt = monotonicClock()
        } else {
            lastTransientHydrationRetryAt = nil
        }
        lock.unlock()
    }

    func markDeviceSeenIfAuthorized(token: String) -> Bool {
        let candidate = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !candidate.isEmpty else { return false }
        let now = Date()

        lock.lock()
        let directMatchIndex = paired.firstIndex(where: { !$0.token.isEmpty && $0.token == candidate })
        let hasPendingHydration = !transientlyUnhydratedDeviceIDs.isEmpty
        lock.unlock()

        if directMatchIndex == nil && hasPendingHydration {
            hydrateTransientDevicesOutsideLock(allowThrottleBypass: false)
        }

        var changed = false
        lock.lock()
        guard let idx = paired.firstIndex(where: { !$0.token.isEmpty && $0.token == candidate }) else {
            lock.unlock()
            return false
        }
        if paired[idx].lastSeenAt.map({ now.timeIntervalSince($0) > 30 }) ?? true {
            paired[idx].lastSeenAt = now
            persistPairedLocked()
            changed = true
        }
        lock.unlock()
        if changed { onPairedChanged?() }
        return true
    }

    /// 当前已配对设备 (给 UI)。
    func pairedDevicesSnapshot() -> [PairedDevice] {
        lock.lock(); defer { lock.unlock() }
        return paired.sorted { ($0.lastSeenAt ?? $0.pairedAt) > ($1.lastSeenAt ?? $1.pairedAt) }
    }

    /// 撤销一台设备的配对 (其 token 立即失效)。
    func revoke(token: String) {
        let cleanToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanToken.isEmpty else { return }

        lock.lock()
        let needsHydration = !paired.contains(where: { $0.token == cleanToken }) && !transientlyUnhydratedDeviceIDs.isEmpty
        lock.unlock()
        if needsHydration {
            hydrateTransientDevicesOutsideLock(allowThrottleBypass: true)
        }

        lock.lock()
        let revoked = paired.filter { $0.token == cleanToken }
        guard !revoked.isEmpty else {
            lock.unlock()
            return
        }
        paired.removeAll { $0.token == cleanToken }
        for device in revoked {
            transientlyUnhydratedDeviceIDs.remove(device.id)
        }
        persistPairedLocked()
        lock.unlock()

        for device in revoked {
            GatewayCredentialStore.deletePairedDeviceToken(macID: macID, deviceID: device.id)
        }
        onPairedChanged?()
    }

    /// 按设备唯一标识撤销配对，兼容钥匙串瞬态未加载 token 时的精准移除。
    func revoke(deviceID: String) {
        guard !deviceID.isEmpty else { return }
        lock.lock()
        let revoked = paired.filter { $0.id == deviceID }
        guard !revoked.isEmpty else {
            lock.unlock()
            return
        }
        paired.removeAll { $0.id == deviceID }
        transientlyUnhydratedDeviceIDs.remove(deviceID)
        persistPairedLocked()
        lock.unlock()

        for device in revoked {
            GatewayCredentialStore.deletePairedDeviceToken(macID: macID, deviceID: device.id)
        }
        onPairedChanged?()
    }

    @discardableResult
    private func recordPairedDevice(name: String, token: String) -> Bool {
        let now = Date()
        let deviceID = "device-\(UUID().uuidString)"
        let device = PairedDevice(id: deviceID, name: name, pairedAt: now, lastSeenAt: now, token: token)
        guard GatewayCredentialStore.savePairedDeviceToken(token, macID: macID, deviceID: deviceID) else {
            return false
        }
        lock.lock()
        let replaced = paired.filter { $0.name == name }
        paired.removeAll { $0.name == name }
        for oldDevice in replaced {
            transientlyUnhydratedDeviceIDs.remove(oldDevice.id)
        }
        paired.append(device)
        persistPairedLocked()
        lock.unlock()

        for oldDevice in replaced {
            GatewayCredentialStore.deletePairedDeviceToken(macID: macID, deviceID: oldDevice.id)
        }
        return true
    }

    private func persistPairedLocked() {
        Self.savePaired(paired, macID: macID, defaults: pairedDefaults)
    }

    private static func pairedDefaultsKey(macID: String) -> String {
        "PhoneClaw.gateway.pairedDevices.\(macID)"
    }

    static func loadPaired(macID: String, defaults: UserDefaults = .standard) -> [PairedDevice] {
        loadPairedWithStatus(macID: macID, defaults: defaults).devices
    }

    private static func loadPairedWithStatus(
        macID: String,
        defaults: UserDefaults = .standard
    ) -> (devices: [PairedDevice], transientDeviceIDs: Set<String>) {
        guard let data = defaults.data(forKey: pairedDefaultsKey(macID: macID)),
              let list = try? JSONDecoder().decode([PairedDevice].self, from: data) else {
            return ([], [])
        }
        var migrated = false
        var transientDeviceIDs = Set<String>()
        let hydrated: [PairedDevice] = list.map { device in
            let loadResult = GatewayCredentialStore.loadPairedDeviceTokenResult(
                macID: macID,
                deviceID: device.id
            )
            if case .value(let token) = loadResult {
                let cleanToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
                if !cleanToken.isEmpty {
                    return PairedDevice(
                        id: device.id,
                        name: device.name,
                        pairedAt: device.pairedAt,
                        lastSeenAt: device.lastSeenAt,
                        token: cleanToken
                    )
                }
            }

            if device.id.hasPrefix("device-") {
                if case .transientError = loadResult {
                    transientDeviceIDs.insert(device.id)
                }
                return PairedDevice(
                    id: device.id,
                    name: device.name,
                    pairedAt: device.pairedAt,
                    lastSeenAt: device.lastSeenAt,
                    token: ""
                )
            }

            let legacyToken = device.id.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !legacyToken.isEmpty else {
                return device
            }
            let migratedID = "device-\(UUID().uuidString)"
            if GatewayCredentialStore.savePairedDeviceToken(legacyToken, macID: macID, deviceID: migratedID) {
                migrated = true
                return PairedDevice(
                    id: migratedID,
                    name: device.name,
                    pairedAt: device.pairedAt,
                    lastSeenAt: device.lastSeenAt,
                    token: legacyToken
                )
            }
            return PairedDevice(
                id: device.id,
                name: device.name,
                pairedAt: device.pairedAt,
                lastSeenAt: device.lastSeenAt,
                token: legacyToken
            )
        }
        if migrated {
            savePaired(hydrated, macID: macID, defaults: defaults)
        }
        return (hydrated, transientDeviceIDs)
    }

    private static func savePaired(_ list: [PairedDevice], macID: String, defaults: UserDefaults = .standard) {
        if let data = try? JSONEncoder().encode(list) {
            defaults.set(data, forKey: pairedDefaultsKey(macID: macID))
        }
    }
}

private enum HTTPReason {
    static func phrase(for code: Int) -> String {
        switch code {
        case 200: return "OK"
        case 400: return "Bad Request"
        case 401: return "Unauthorized"
        case 403: return "Forbidden"
        case 404: return "Not Found"
        case 502: return "Bad Gateway"
        default: return "Error"
        }
    }
}

private func gatewayEncodableString<T: Encodable>(
    _ value: T,
    fallback: String = "{\"error\":\"JSON encoding failed\"}"
) -> String {
    guard let data = try? JSONEncoder().encode(value),
          let string = String(data: data, encoding: .utf8) else {
        return fallback
    }
    return string
}

private func gatewayJSONString(_ object: Any) -> String {
    guard JSONSerialization.isValidJSONObject(object),
          let data = try? JSONSerialization.data(withJSONObject: object),
          let string = String(data: data, encoding: .utf8) else {
        return "{\"error\":\"JSON encoding failed\"}"
    }
    return string
}
