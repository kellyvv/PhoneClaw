import Darwin
import Foundation
import Network
import PhoneClawRemoteProtocol
import XCTest
@testable import PhoneClawGateway

// MARK: - 真实 TCP/HTTP/SSE 网关端到端测试套件

private final class LockedTestValue<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ initial: Value) {
        self.value = initial
    }

    func get() -> Value {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func set(_ newValue: Value) {
        lock.lock()
        value = newValue
        lock.unlock()
    }
}

/// 进程内伪装模型提供方，但所有 HTTP 握手、路由改写与 SSE 传输全部走真实 TCP 回环套接字。
private final class StubStreamingE2EProvider: GatewayProvider, @unchecked Sendable {
    let id: String
    private let capturedModel = LockedTestValue<String?>(nil)
    private let capturedRequestBody = LockedTestValue<Data?>(nil)

    init(id: String) {
        self.id = id
    }

    var lastModel: String? { capturedModel.get() }
    var lastRequestBody: Data? { capturedRequestBody.get() }

    func health() async -> GatewayProviderHealth {
        GatewayProviderHealth(reachable: true, models: ["demo-model"], detail: "e2e-ok")
    }

    func listModelInfo() async -> [GatewayModelInfo] {
        [GatewayModelInfo(id: "demo-model", displayName: "Demo E2E Model")]
    }

    func prepare(model: String) async throws -> GatewayModelPrepareResult {
        GatewayModelPrepareResult(status: "loaded", detail: "prepared \(model)", loaded: true)
    }

    func chat(model: String, body: Data, yield: @Sendable @escaping (String) -> Void) async throws {
        capturedModel.set(model)
        capturedRequestBody.set(body)

        // 依次发送主候选、次候选（必须过滤）、极端 2^63 浮点用量+同帧正文、合法用量+同帧尾段及结束标记
        let frames = [
            #"data: {"choices":[{"index":0,"delta":{"content":"你好"}}]}"# + "\n\n",
            #"data: {"choices":[{"index":1,"delta":{"content":"【绝不能混入的次候选】"}}]}"# + "\n\n",
            #"data: {"choices":[{"index":0,"delta":{"content":"，世界"}}],"usage":{"prompt_tokens":9223372036854775808.0,"completion_tokens":5}}"# + "\n\n",
            #"data: {"choices":[{"index":0,"delta":{"content":"！"}}],"usage":{"prompt_tokens":12,"completion_tokens":8}}"# + "\n\n",
            "data: [DONE]\n\n",
        ]
        for frame in frames {
            yield(frame)
        }
    }
}

final class MacGatewayEndToEndTests: XCTestCase {

    /// 通过绑定本机临时端口获取当前可用 TCP 端口，避免与本机运行服务冲突。
    private static func allocateEphemeralLoopbackPort() throws -> UInt16 {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        defer { Darwin.close(fd) }

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }

        var boundAddr = sockaddr_in()
        var addrLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameResult = withUnsafeMutablePointer(to: &boundAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.getsockname(fd, sockPtr, &addrLen)
            }
        }
        guard nameResult == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        return UInt16(bigEndian: boundAddr.sin_port)
    }

    private final class OneShotContinuationGate<Value>: @unchecked Sendable {
        private let lock = NSLock()
        private var finished = false
        private var continuation: CheckedContinuation<Value, Error>?

        func install(_ continuation: CheckedContinuation<Value, Error>) {
            lock.lock()
            self.continuation = continuation
            lock.unlock()
        }

        func finish(_ result: Result<Value, Error>) {
            lock.lock()
            guard !finished else {
                lock.unlock()
                return
            }
            finished = true
            let cont = continuation
            continuation = nil
            lock.unlock()
            cont?.resume(with: result)
        }
    }

    /// 启动网关并等待底层 NWListener 真实进入 ready 监听状态。
    private func startGatewayAndWaitReady(
        port: UInt16,
        macID: String,
        provider: GatewayProvider,
        defaults: UserDefaults,
        clock: LockedTestValue<TimeInterval>,
        approvalBox: LockedTestValue<Bool>
    ) async throws -> MacGateway {
        let gate = OneShotContinuationGate<Void>()

        let gateway = MacGateway(
            port: port,
            macID: macID,
            name: "E2E Test Mac",
            providers: [provider],
            defaultProviderID: provider.id,
            defaults: defaults,
            monotonicClock: { clock.get() },
            onPairRequest: { _ in approvalBox.get() },
            onRuntimeEvent: { event in
                if event.hasPrefix("运行中") {
                    gate.finish(.success(()))
                } else if event.hasPrefix("启动失败") {
                    gate.finish(.failure(NSError(
                        domain: "MacGatewayEndToEndTests",
                        code: 1,
                        userInfo: [NSLocalizedDescriptionKey: event]
                    )))
                }
            }
        )

        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            gate.install(cont)
            do {
                try gateway.start()
            } catch {
                gate.finish(.failure(error))
            }
        }
        return gateway
    }

    /// 发送原始 TCP HTTP 请求并读取完整响应，用于实测协议走私头等 URLSession 无法直接构造的畸形报文。
    private func sendRawTCPRequest(port: UInt16, rawHTTP: String) async throws -> String {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            throw NSError(domain: "MacGatewayEndToEndTests", code: 2)
        }
        let conn = NWConnection(host: "127.0.0.1", port: nwPort, using: .tcp)
        let queue = DispatchQueue(label: "ai.phoneclaw.e2e.rawtcp")

        return try await withCheckedThrowingContinuation { continuation in
            let gate = OneShotContinuationGate<String>()
            gate.install(continuation)
            let complete: @Sendable (Result<String, Error>) -> Void = { result in
                conn.cancel()
                gate.finish(result)
            }

            let buffer = LockedTestValue<Data>(Data())
            @Sendable func readLoop() {
                conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, isComplete, error in
                    if let data, !data.isEmpty {
                        var current = buffer.get()
                        current.append(data)
                        buffer.set(current)
                    }
                    if isComplete || error != nil {
                        let text = String(decoding: buffer.get(), as: UTF8.self)
                        if text.isEmpty, let error {
                            complete(.failure(error))
                        } else {
                            complete(.success(text))
                        }
                    } else {
                        readLoop()
                    }
                }
            }

            conn.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    conn.send(content: Data(rawHTTP.utf8), completion: .contentProcessed { sendErr in
                        if let sendErr {
                            complete(.failure(sendErr))
                        } else {
                            readLoop()
                        }
                    })
                case .failed(let err):
                    complete(.failure(err))
                default:
                    break
                }
            }
            conn.start(queue: queue)
        }
    }

    func testFullGatewayTCPHTTPSSELockScreenRecoveryAndRevocationEndToEnd() async throws {
        let suiteName = "ai.phoneclaw.gateway.e2e.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let macID = "mac-e2e-\(UUID().uuidString)"
        let provider = StubStreamingE2EProvider(id: "e2e")
        let clock = LockedTestValue<TimeInterval>(10_000.0)
        let approvalBox = LockedTestValue<Bool>(false)
        let mockKeychain = InMemoryCredentialStore()

        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.timeoutIntervalForRequest = 10
        sessionConfig.timeoutIntervalForResource = 15
        let session = URLSession(configuration: sessionConfig)
        defer { session.invalidateAndCancel() }

        try await KeychainCredentialStore.withTestingBackend(mockKeychain) {
            let port1 = try Self.allocateEphemeralLoopbackPort()
            let gateway1 = try await startGatewayAndWaitReady(
                port: port1,
                macID: macID,
                provider: provider,
                defaults: defaults,
                clock: clock,
                approvalBox: approvalBox
            )
            let baseURL1 = URL(string: "http://127.0.0.1:\(port1)")!

            // 1. 原始 TCP 协议走私头 Transfer-Encoding 必须返回 400
            let smuggledRaw = "POST /pair HTTP/1.1\r\nHost: 127.0.0.1:\(port1)\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n"
            let smuggledReply = try await sendRawTCPRequest(port: port1, rawHTTP: smuggledRaw)
            XCTAssertTrue(smuggledReply.hasPrefix("HTTP/1.1 400"), "Transfer-Encoding 请求走私必须返回 400，实际: \(smuggledReply)")

            // 2. 跨源 Origin 与非法带路径回环 Origin 必须返回 403
            for badOrigin in ["https://evil.example", "http://localhost:3000/evil"] {
                var req = URLRequest(url: baseURL1.appendingPathComponent("pair"))
                req.httpMethod = "POST"
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                req.setValue(badOrigin, forHTTPHeaderField: "Origin")
                req.httpBody = try JSONEncoder().encode(GatewayPairRequest(name: "Bad Client"))
                let (_, resp) = try await session.data(for: req)
                XCTAssertEqual((resp as? HTTPURLResponse)?.statusCode, 403, "非法 Origin \(badOrigin) 必须被拒绝")
            }

            // 3. 审批拒绝返回 403；未鉴权访问 /v1/models 返回 401
            do {
                var pairReq = URLRequest(url: baseURL1.appendingPathComponent("pair"))
                pairReq.httpMethod = "POST"
                pairReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
                pairReq.httpBody = try JSONEncoder().encode(GatewayPairRequest(name: "Denied iPhone"))
                let (_, pairResp) = try await session.data(for: pairReq)
                XCTAssertEqual((pairResp as? HTTPURLResponse)?.statusCode, 403)

                let (_, unauthResp) = try await session.data(from: baseURL1.appendingPathComponent("v1/models"))
                XCTAssertEqual((unauthResp as? HTTPURLResponse)?.statusCode, 401)
            }

            // 4. 审批通过完成真实配对，签发 Bearer 令牌
            approvalBox.set(true)
            let token: String
            do {
                var pairReq = URLRequest(url: baseURL1.appendingPathComponent("pair"))
                pairReq.httpMethod = "POST"
                pairReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
                pairReq.httpBody = try JSONEncoder().encode(GatewayPairRequest(name: "Kelly iPhone E2E"))
                let (data, resp) = try await session.data(for: pairReq)
                XCTAssertEqual((resp as? HTTPURLResponse)?.statusCode, 200)
                let decoded = try JSONDecoder().decode(GatewayPairResponse.self, from: data)
                XCTAssertFalse(decoded.token.isEmpty)
                token = decoded.token
            }

            // 5. 带令牌拉取 /v1/models 与 /v1/model/prepare
            do {
                var modelsReq = URLRequest(url: baseURL1.appendingPathComponent("v1/models"))
                modelsReq.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
                let (data, resp) = try await session.data(for: modelsReq)
                XCTAssertEqual((resp as? HTTPURLResponse)?.statusCode, 200)
                let list = try JSONDecoder().decode(GatewayModelsListResponse.self, from: data)
                XCTAssertEqual(list.data.count, 1)
                XCTAssertEqual(list.data.first?.id, "e2e/demo-model")
                XCTAssertEqual(list.data.first?.displayName, "Demo E2E Model")

                var prepReq = URLRequest(url: baseURL1.appendingPathComponent("v1/model/prepare"))
                prepReq.httpMethod = "POST"
                prepReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
                prepReq.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
                prepReq.httpBody = try JSONEncoder().encode(GatewayModelPrepareRequest(model: "e2e/demo-model"))
                let (prepData, prepResp) = try await session.data(for: prepReq)
                XCTAssertEqual((prepResp as? HTTPURLResponse)?.statusCode, 200)
                let prep = try JSONDecoder().decode(GatewayModelPrepareResponse.self, from: prepData)
                XCTAssertTrue(prep.ok)
                XCTAssertEqual(prep.status, "loaded")
                XCTAssertTrue(prep.loaded)
            }

            // 6. 真实 TCP SSE 流式对话端到端校验（主候选过滤、同帧 usage+content 零吞字、2^63 浮点零闪退）
            do {
                var chatReq = URLRequest(url: baseURL1.appendingPathComponent("v1/chat/completions"))
                chatReq.httpMethod = "POST"
                chatReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
                chatReq.setValue("text/event-stream", forHTTPHeaderField: "Accept")
                chatReq.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
                chatReq.httpBody = try JSONEncoder().encode(
                    GatewayChatCompletionRequest(
                        model: "e2e/demo-model",
                        messages: [GatewayChatMessage(role: "user", content: "端到端测试")],
                        stream: true,
                        streamOptions: GatewayStreamOptions(includeUsage: true),
                        temperature: 0.2,
                        topP: 0.9,
                        maxTokens: 128
                    )
                )

                let (bytes, resp) = try await session.bytes(for: chatReq)
                XCTAssertEqual((resp as? HTTPURLResponse)?.statusCode, 200)

                var assembled = ""
                var lastUsage: GatewayChatUsage?
                var sawDone = false
                let decoder = JSONDecoder()

                for try await line in bytes.lines {
                    guard line.hasPrefix("data:") else { continue }
                    let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
                    if payload.isEmpty { continue }
                    if payload == "[DONE]" {
                        sawDone = true
                        break
                    }
                    let chunk = try decoder.decode(GatewayChatCompletionChunk.self, from: Data(payload.utf8))
                    assembled += chunk.primaryDeltaContent
                    if let usage = chunk.usage {
                        lastUsage = usage
                    }
                }

                XCTAssertTrue(sawDone, "必须收到标准 SSE [DONE] 收尾帧")
                XCTAssertEqual(assembled, "你好，世界！", "必须过滤次候选且绝不因同帧 usage 吞掉正文")
                XCTAssertEqual(lastUsage?.promptTokens, 12)
                XCTAssertEqual(lastUsage?.completionTokens, 8)
                XCTAssertEqual(lastUsage?.totalTokens, 20)
                XCTAssertEqual(provider.lastModel, "demo-model", "路由转发给提供方时必须剥离 provider 前缀")
            }

            gateway1.stop()

            // 7. 模拟锁屏状态下重启网关：瞬态钥匙串错误绝不清空已配对设备，解锁后首次真实请求自动水合恢复 200
            mockKeychain.simulatedLoadError = errSecInteractionNotAllowed
            let port2 = try Self.allocateEphemeralLoopbackPort()
            let gateway2 = try await startGatewayAndWaitReady(
                port: port2,
                macID: macID,
                provider: provider,
                defaults: defaults,
                clock: clock,
                approvalBox: approvalBox
            )
            defer { gateway2.stop() }
            let baseURL2 = URL(string: "http://127.0.0.1:\(port2)")!

            XCTAssertEqual(gateway2.pairedDevicesSnapshot().count, 1, "锁屏重启必须保留已配对设备元数据")
            do {
                var lockedReq = URLRequest(url: baseURL2.appendingPathComponent("v1/models"))
                lockedReq.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
                let (_, lockedResp) = try await session.data(for: lockedReq)
                XCTAssertEqual((lockedResp as? HTTPURLResponse)?.statusCode, 401, "锁屏期间尚未水合应返回 401")
            }

            // 解锁并推进单调钟超过 1 秒冷却窗，再次真实请求自动锁外水合并放行 200
            mockKeychain.simulatedLoadError = nil
            clock.set(10_005.0)
            do {
                var recoveredReq = URLRequest(url: baseURL2.appendingPathComponent("v1/models"))
                recoveredReq.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
                let (_, recoveredResp) = try await session.data(for: recoveredReq)
                XCTAssertEqual((recoveredResp as? HTTPURLResponse)?.statusCode, 200, "解锁后原配对设备必须自动水合并恢复 200")
            }

            // 8. 撤销令牌后再次真实请求立即返回 401
            gateway2.revoke(token: token)
            do {
                var revokedReq = URLRequest(url: baseURL2.appendingPathComponent("v1/models"))
                revokedReq.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
                let (_, revokedResp) = try await session.data(for: revokedReq)
                XCTAssertEqual((revokedResp as? HTTPURLResponse)?.statusCode, 401, "撤销令牌后必须立即失效返回 401")
            }
        }
    }
}
