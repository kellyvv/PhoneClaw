import CoreImage
import Darwin
import Foundation
import PhoneClawCore
import PhoneClawEngine
import PhoneClawRemoteProtocol
import WebKit
import XCTest
@testable import PhoneClaw

// MARK: - Helpers for P0-3 & P0-4 Tests

private final class P0WebFetchMockURLProtocol: URLProtocol {
    static let lock = NSLock()
    static var handler: ((URLRequest) -> ResponseAction)?
    static var requestedURLs: [String] = []
    static var streamedChunkCount = 0

    enum ResponseAction {
        case redirect(status: Int, location: String)
        case html(status: Int, body: String)
        case nonHTTPResponse(Data)
        case largeStream(chunkSize: Int, totalChunks: Int)
    }

    private var stopped = false

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let client, let url = request.url else { return }
        Self.lock.lock()
        Self.requestedURLs.append(url.absoluteString)
        let action = Self.handler?(request)
        Self.lock.unlock()

        guard let action else {
            client.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }

        switch action {
        case .redirect(let status, let location):
            let response = HTTPURLResponse(
                url: url,
                statusCode: status,
                httpVersion: "HTTP/1.1",
                headerFields: ["Location": location]
            )!
            let redirectReq = URLRequest(url: URL(string: location, relativeTo: url)!.absoluteURL)
            client.urlProtocol(self, wasRedirectedTo: redirectReq, redirectResponse: response)

        case .html(let status, let body):
            let data = Data(body.utf8)
            let response = HTTPURLResponse(
                url: url,
                statusCode: status,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "text/html; charset=utf-8", "Content-Length": "\(data.count)"]
            )!
            client.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client.urlProtocol(self, didLoad: data)
            client.urlProtocolDidFinishLoading(self)

        case .nonHTTPResponse(let data):
            let response = URLResponse(
                url: url,
                mimeType: "text/plain",
                expectedContentLength: data.count,
                textEncodingName: "utf-8"
            )
            client.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client.urlProtocol(self, didLoad: data)
            client.urlProtocolDidFinishLoading(self)

        case .largeStream(let chunkSize, let totalChunks):
            let response = HTTPURLResponse(
                url: url,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "text/html; charset=utf-8"]
            )!
            client.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            let chunk = Data(repeating: 0x41, count: chunkSize)
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                for _ in 0..<totalChunks {
                    guard let self, !self.stopped else { return }
                    Self.lock.lock()
                    Self.streamedChunkCount += 1
                    Self.lock.unlock()
                    client.urlProtocol(self, didLoad: chunk)
                    usleep(2_000)
                }
                guard let self, !self.stopped else { return }
                client.urlProtocolDidFinishLoading(self)
            }
        }
    }

    override func stopLoading() {
        stopped = true
    }
}

private final class StallingRemoteSSEServer: @unchecked Sendable {
    private let lock = NSLock()
    private var listenFD: Int32 = -1
    private var clientFDs: [Int32] = []
    private var stopped = false
    let port: UInt16
    private let acceptQueue = DispatchQueue(label: "phoneclaw.test.p0-stalling-sse.accept")

    init() throws {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        var reuse: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let bindRes = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindRes == 0 else {
            let err = errno
            Darwin.close(fd)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(err))
        }

        var boundAddr = sockaddr_in()
        var addrLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameRes = withUnsafeMutablePointer(to: &boundAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.getsockname(fd, sockPtr, &addrLen)
            }
        }
        guard nameRes == 0, Darwin.listen(fd, 8) == 0 else {
            let err = errno
            Darwin.close(fd)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(err))
        }

        self.listenFD = fd
        self.port = UInt16(bigEndian: boundAddr.sin_port)
        startAcceptLoop()
    }

    var baseURL: URL { URL(string: "http://127.0.0.1:\(port)/v1")! }

    func stop() {
        lock.lock()
        guard !stopped else { lock.unlock(); return }
        stopped = true
        let fd = listenFD
        listenFD = -1
        let clients = clientFDs
        clientFDs.removeAll()
        lock.unlock()
        for c in clients {
            Darwin.shutdown(c, SHUT_RDWR)
            Darwin.close(c)
        }
        if fd >= 0 {
            Darwin.shutdown(fd, SHUT_RDWR)
            Darwin.close(fd)
        }
    }

    deinit { stop() }

    private func startAcceptLoop() {
        acceptQueue.async { [weak self] in
            while let self {
                self.lock.lock()
                let fd = self.listenFD
                let isStopped = self.stopped
                self.lock.unlock()
                if isStopped || fd < 0 { break }

                var clientAddr = sockaddr_in()
                var clientLen = socklen_t(MemoryLayout<sockaddr_in>.size)
                let clientFD = withUnsafeMutablePointer(to: &clientAddr) { ptr in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                        Darwin.accept(fd, sockPtr, &clientLen)
                    }
                }
                if clientFD < 0 { continue }
                self.lock.lock()
                self.clientFDs.append(clientFD)
                self.lock.unlock()
                DispatchQueue.global(qos: .userInitiated).async {
                    self.handleClient(clientFD)
                }
            }
        }
    }

    private func handleClient(_ fd: Int32) {
        var noSigPipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

        var buf = Data()
        var tmp = [UInt8](repeating: 0, count: 4096)
        let headerEnd = Data("\r\n\r\n".utf8)
        while buf.range(of: headerEnd) == nil && buf.count < 65_536 {
            let n = Darwin.read(fd, &tmp, tmp.count)
            if n <= 0 { return }
            buf.append(tmp, count: n)
        }

        let raw = String(decoding: buf, as: UTF8.self)
        let requestLine = raw.components(separatedBy: "\r\n").first ?? ""

        if requestLine.contains("GET /v1/models") {
            let body = #"{"data":[{"id":"stalling-model"}]}"#
            let resp = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
            sendAll(fd, Data(resp.utf8))
            Darwin.close(fd)
            return
        }
        if requestLine.contains("/models/prepare") {
            let resp = "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
            sendAll(fd, Data(resp.utf8))
            Darwin.close(fd)
            return
        }

        // Send headers + first SSE chunk, then intentionally keep socket open (stalled) until cancelled/stopped
        let headers = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nCache-Control: no-cache\r\n\r\n"
        let firstChunk = "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"你好\"}}]}\n\n"
        sendAll(fd, Data(headers.utf8))
        sendAll(fd, Data(firstChunk.utf8))

        // Sleep in small increments until server stops or client disconnects
        for _ in 0..<200 {
            lock.lock()
            let isStopped = stopped
            lock.unlock()
            if isStopped { break }
            usleep(50_000)
        }
        Darwin.close(fd)
    }

    private func sendAll(_ fd: Int32, _ data: Data) {
        data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var sent = 0
            while sent < data.count {
                let n = Darwin.write(fd, base.advanced(by: sent), data.count - sent)
                if n <= 0 { return }
                sent += n
            }
        }
    }
}

// MARK: - Batch 1 P0 White-Box & Black-Box E2E Tests

final class P0Batch1EndToEndTests: XCTestCase {
    private var tempDirs: [URL] = []
    private var isolatedSuites: [String] = []
    private var toolsToRestore: [(String, RegisteredTool?)] = []

    override func tearDownWithError() throws {
        WebTools.fetchSessionConfigurationProvider = nil
        WebTools.hostIPResolverOverride = nil
        WebTools.allowLoopbackForTesting = false
        P0WebFetchMockURLProtocol.lock.lock()
        P0WebFetchMockURLProtocol.handler = nil
        P0WebFetchMockURLProtocol.requestedURLs = []
        P0WebFetchMockURLProtocol.streamedChunkCount = 0
        P0WebFetchMockURLProtocol.lock.unlock()
        ModelPaths.documentsRootOverride = nil
        for (name, previous) in toolsToRestore.reversed() {
            if let previous {
                ToolRegistry.shared.register(previous)
            } else {
                _ = name
            }
        }
        toolsToRestore.removeAll()
        for suite in isolatedSuites {
            UserDefaults.standard.removePersistentDomain(forName: suite)
        }
        isolatedSuites.removeAll()
        for dir in tempDirs {
            try? FileManager.default.removeItem(at: dir)
        }
        tempDirs.removeAll()
        try super.tearDownWithError()
    }

    private func makeIsolatedDefaults() -> UserDefaults {
        let suite = "ai.phoneclaw.p0tests.\(UUID().uuidString)"
        isolatedSuites.append(suite)
        return UserDefaults(suiteName: suite)!
    }

    private func registerTemporaryTool(_ tool: RegisteredTool) {
        let existing = ToolRegistry.shared.find(name: tool.name)
        toolsToRestore.append((tool.name, existing))
        ToolRegistry.shared.register(tool)
    }

    private func makeTempDir(prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirs.append(dir)
        return dir
    }

    @MainActor
    private func makeIsolatedEngine() async throws -> (
        engine: AgentEngine,
        inference: ScriptedInferenceService,
        sessionDir: URL
    ) {
        let dir = try makeTempDir(prefix: "p0-agent-e2e")
        let inference = ScriptedInferenceService()
        let catalog = InMemoryModelCatalog(localModels: [.gemma4E2B])
        _ = catalog.select(modelID: ModelDescriptor.gemma4E2B.id)
        let installer = InMemoryModelInstaller()
        installer.setInstalled(modelID: ModelDescriptor.gemma4E2B.id)
        let lan = LANConnectionManager(
            bindings: BindingStore(defaults: makeIsolatedDefaults(), credentialStore: InMemoryCredentialStore()),
            session: StubURLProtocol.makeSession()
        )
        let sessionStore = ChatSessionStore(
            sessionsDirectory: dir,
            defaults: makeIsolatedDefaults()
        )
        let engine = AgentEngine(
            inference: inference,
            catalog: catalog,
            installer: installer,
            lan: lan,
            sessionStore: sessionStore
        )
        engine.setSessionPersistenceEnabled(false)
        engine.config.selectedModelID = ModelDescriptor.gemma4E2B.id
        engine.config.preferredBackend = "cpu"
        engine.config.enableThinking = false
        try await engine.coordinator.load(modelID: ModelDescriptor.gemma4E2B.id, backend: "cpu")
        return (engine, inference, dir)
    }

    private func makeContactsDestructiveSkillDefinition() -> SkillDefinition {
        let parsed = ParsedSkillMetadata(
            id: "contacts",
            name: "Contacts",
            localizedNameZh: "通讯录",
            description: "Manage contacts",
            version: "1.1.0",
            icon: "person.crop.circle",
            disabled: false,
            type: .device,
            activationMode: .prompt,
            history: .defaultPolicy(for: .device),
            sideEffects: SkillSideEffectPolicy(
                isDeclared: true,
                level: .read,
                tools: [
                    "contacts-search": SkillToolSideEffectPolicy(level: .read, requiresExplicitIntent: false, confirmation: .none),
                    "contacts-delete": SkillToolSideEffectPolicy(level: .destructive, requiresExplicitIntent: true, confirmation: .always)
                ]
            ),
            requiresTimeAnchor: false,
            triggers: ["联系人", "删除联系人"],
            allowedTools: ["contacts-search", "contacts-upsert", "contacts-delete"],
            examples: [],
            chipPrompt: nil,
            chipLabel: nil
        )
        return SkillDefinition(
            id: "contacts",
            filePath: URL(fileURLWithPath: "/tmp/contacts/SKILL.md"),
            metadata: SkillMetadata(from: parsed),
            body: "Contacts skill",
            isEnabled: true
        )
    }

    // MARK: - P0-2: LiteRTStreamCallbackBridge Atomic Once-Release, Error-Then-Final, Non-Deadlock & Cancel Bridge

    func testP0_2_LiteRTStreamCallbackBridgeErrorThenFinalDoesNotDoubleReleaseOrPrematurelyUnblock() async throws {
        weak var weakBridge: LiteRTStreamCallbackBridge?
        var collectedChunks: [String] = []
        var receivedError: Error?
        let waitFinished = XCTestExpectation(description: "inferenceQueue barrier unblocked only after isFinal=true")
        let finishHookCounter = LockedCounter()
        var waitReturnedFinal = false

        let stream = AsyncThrowingStream<String, Error> { continuation in
            let bridge = LiteRTStreamCallbackBridge(
                continuation: continuation,
                onFinish: { finishHookCounter.increment() }
            )
            weakBridge = bridge
            XCTAssertTrue(bridge.tryMarkStarted())
            let ptrBits = UInt(bitPattern: Unmanaged.passRetained(bridge).toOpaque())

            // Simulate `inferenceQueue` waiting for native C++ completion
            DispatchQueue.global(qos: .userInitiated).async {
                waitReturnedFinal = bridge.waitForNativeCompletion(nonFinalErrorGraceTimeout: 1.0)
                waitFinished.fulfill()
            }

            // Simulate C++ emitting chunk -> (error != nil, isFinal = false) -> (nil, isFinal = true)
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.02) {
                let ptr = UnsafeMutableRawPointer(bitPattern: ptrBits)
                "chunk-1".withCString { cChunk in
                    LiteRTStreamCallbackBridge.handleNativeCallback(
                        callbackData: ptr,
                        chunk: cChunk,
                        isFinal: false,
                        errorMsg: nil
                    )
                }
                "native warning error".withCString { cErr in
                    LiteRTStreamCallbackBridge.handleNativeCallback(
                        callbackData: ptr,
                        chunk: nil,
                        isFinal: false,
                        errorMsg: cErr
                    )
                }
                // After non-final error, bridge ref MUST NOT be released yet so trailing isFinal=true cannot UAF!
                XCTAssertFalse(bridge.didReleaseBridgeReferenceForTesting)

                DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.03) {
                    let finalPtr = UnsafeMutableRawPointer(bitPattern: ptrBits)
                    LiteRTStreamCallbackBridge.handleNativeCallback(
                        callbackData: finalPtr,
                        chunk: nil,
                        isFinal: true,
                        errorMsg: nil
                    )
                    XCTAssertTrue(bridge.didReleaseBridgeReferenceForTesting)
                }
            }
        }

        do {
            for try await chunk in stream {
                collectedChunks.append(chunk)
            }
        } catch {
            receivedError = error
        }

        await fulfillment(of: [waitFinished], timeout: 2.0)
        XCTAssertEqual(collectedChunks, ["chunk-1"])
        XCTAssertNotNil(receivedError)
        XCTAssertEqual(finishHookCounter.value, 1, "onFinish 只能执行一次")
        XCTAssertTrue(waitReturnedFinal, "应在收到 isFinal=true 后安全解除 inferenceQueue 屏障")

        // Wait briefly for closures to unwind and verify exact retain/release balance (zero leak, zero double-release)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertNil(weakBridge, "LiteRTStreamCallbackBridge 应在唯一一次 isFinal release 后完全释放，零泄漏")
    }

    func testP0_2_LiteRTStreamCallbackBridgeNonFinalErrorWithoutFinalUnblocksAfterGraceWindowAndCancelSemantics() async throws {
        // 1) Non-final error with NO trailing isFinal=true must not deadlock inferenceQueue
        let stream = AsyncThrowingStream<String, Error> { continuation in
            let bridge = LiteRTStreamCallbackBridge(continuation: continuation)
            XCTAssertTrue(bridge.tryMarkStarted())
            let ptrBits = UInt(bitPattern: Unmanaged.passRetained(bridge).toOpaque())

            DispatchQueue.global(qos: .userInitiated).async {
                let ptr = UnsafeMutableRawPointer(bitPattern: ptrBits)
                "fatal without final".withCString { cErr in
                    LiteRTStreamCallbackBridge.handleNativeCallback(
                        callbackData: ptr,
                        chunk: nil,
                        isFinal: false,
                        errorMsg: cErr
                    )
                }
            }
            let sawFinal = bridge.waitForNativeCompletion(nonFinalErrorGraceTimeout: 0.05)
            XCTAssertFalse(sawFinal, "未收到 isFinal 时应在宽限期后安全返回 false 而非永久死锁")
            XCTAssertFalse(bridge.didReleaseBridgeReferenceForTesting, "未收到 isFinal 时保留引用避免滞后回调 UAF")
        }

        do {
            for try await _ in stream {}
            XCTFail("应抛出推理错误")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("fatal without final"))
        }

        // 2) Cancel before start -> tryMarkStarted returns false; cancel after start -> needs native cancel;
        //    late cancel after final -> does NOT trigger native cancel on subsequent streams.
        let (_, cont1) = AsyncThrowingStream<String, Error>.makeStream()
        let b1 = LiteRTStreamCallbackBridge(continuation: cont1)
        XCTAssertFalse(b1.markCancelledAndCheckNeedsNativeCancel())
        XCTAssertFalse(b1.tryMarkStarted())
        cont1.finish()

        let (_, cont2) = AsyncThrowingStream<String, Error>.makeStream()
        let b2 = LiteRTStreamCallbackBridge(continuation: cont2)
        XCTAssertTrue(b2.tryMarkStarted())
        XCTAssertTrue(b2.markCancelledAndCheckNeedsNativeCancel())
        cont2.finish()

        let (_, cont3) = AsyncThrowingStream<String, Error>.makeStream()
        let b3 = LiteRTStreamCallbackBridge(continuation: cont3)
        XCTAssertTrue(b3.tryMarkStarted())
        let ptr3 = Unmanaged.passRetained(b3).toOpaque()
        LiteRTStreamCallbackBridge.handleNativeCallback(callbackData: ptr3, chunk: nil, isFinal: true, errorMsg: nil)
        XCTAssertFalse(b3.markCancelledAndCheckNeedsNativeCancel(), "已完成的流收到滞后取消不得误取消后续流")
    }

    // MARK: - P0-3: Cross-Backend Cancellation, Remote Loopback Cancel, MiniCPMV Abandon, ProcessInput Guard

    func testP0_3_StreamWithBatchedCallbacksPropagatesCancellationAndNeverReportsSuccess() async throws {
        let onTerminationCalled = XCTestExpectation(description: "AsyncThrowingStream onTermination(.cancelled) triggered")
        let onCompleteCalled = XCTestExpectation(description: "onComplete called with CancellationError")
        let completionResultBox = LockedBox<Result<String, Error>?>(nil)

        let inference = ScriptedInferenceService()
        inference.isLoaded = true
        inference.generateHandler = { _ in
            AsyncThrowingStream { continuation in
                continuation.onTermination = { termination in
                    if case .cancelled = termination {
                        onTerminationCalled.fulfill()
                    }
                }
                continuation.yield("部分输出")
                // Intentionally never finishes on its own
            }
        }

        let consumerTask = inference.generate(
            prompt: "hello",
            onToken: { _ in },
            onComplete: { result in
                completionResultBox.value = result
                onCompleteCalled.fulfill()
            }
        )

        try await Task.sleep(for: .milliseconds(40))
        consumerTask.cancel()

        await fulfillment(of: [onTerminationCalled, onCompleteCalled], timeout: 2.0)
        switch completionResultBox.value {
        case .failure(let error):
            XCTAssertTrue(error is CancellationError, "取消后必须回调 CancellationError，实际: \(error)")
        default:
            XCTFail("取消后绝不能按 .success 回调，实际: \(String(describing: completionResultBox.value))")
        }
    }

    func testP0_3_RemoteInferenceServiceCancelPreservesIsGeneratingUntilDrainAndThrowsCancellationError() async throws {
        let server = try StallingRemoteSSEServer()
        defer { server.stop() }

        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }

        let remote = RemoteInferenceService(
            baseURL: server.baseURL,
            remoteModelName: "stalling-model",
            authToken: "secret",
            urlSession: session
        )
        try await remote.load(modelID: "remote::stalling-model")

        let stream = remote.generate(prompt: "<|turn>user\nhi<turn|>\n<|turn>model\n")
        var chunks: [String] = []
        var caughtError: Error?

        let consumeTask = Task {
            do {
                for try await chunk in stream {
                    chunks.append(chunk)
                    if chunks.count == 1 {
                        // Cancel while stream is stalled waiting for more SSE frames
                        remote.cancel()
                        XCTAssertTrue(
                            remote.isGenerating,
                            "cancel() 不得在底层网络任务退出前同步将 isGenerating 清为 false"
                        )
                    }
                }
            } catch {
                caughtError = error
            }
        }

        await consumeTask.value
        XCTAssertEqual(chunks, ["你好"])
        XCTAssertTrue(caughtError is CancellationError, "RemoteInferenceService 取消必须以 CancellationError 终止流，实际: \(String(describing: caughtError))")
        XCTAssertFalse(remote.isGenerating, "流终止后 isGenerating 必须复位为 false")
    }

    func testP0_3_MiniCPMVBackendAbandonActiveRuntimeIsolatesSubsequentOperations() async throws {
        let backend = MiniCPMVBackend(bundleResolver: { _ in nil })
        await backend.abandonActiveRuntime(reason: "stuck_generation_timeout")

        XCTAssertFalse(backend.isLoaded)
        XCTAssertFalse(backend.isGenerating)

        do {
            try await backend.load(modelID: "minicpm-v-4_6")
            XCTFail("已隔离的 MiniCPMVBackend 必须拒绝后续 load")
        } catch let error as ModelBackendError {
            guard case .runtimeAbandoned(let reason) = error else {
                return XCTFail("预期 runtimeAbandoned，实际: \(error)")
            }
            XCTAssertEqual(reason, "stuck_generation_timeout")
        }

        do {
            for try await _ in backend.generate(prompt: "hi") {}
            XCTFail("已隔离的 MiniCPMVBackend 必须拒绝后续 generate")
        } catch let error as ModelBackendError {
            guard case .runtimeAbandoned = error else {
                return XCTFail("预期 runtimeAbandoned，实际: \(error)")
            }
        }
    }

    @MainActor
    func testP0_3_ProcessInputCancellingTurnNeverExecutesToolChainEvenOnStaleSuccessCallback() async throws {
        let (engine, inference, _) = try await makeIsolatedEngine()

        let spyToolName = "p0-cancel-guard-tool-\(UUID().uuidString.prefix(8))"
        let executionCount = LockedCounter()
        registerTemporaryTool(RegisteredTool(
            name: spyToolName,
            description: "Sentinel tool",
            parameters: "",
            execute: { _ in
                executionCount.increment()
                return #"{"status":"ok"}"#
            }
        ))

        let firstTokenArrived = XCTestExpectation(description: "first token yielded")
        var streamContinuation: AsyncThrowingStream<String, Error>.Continuation?

        inference.generateHandler = { prompt in
            if prompt.contains("你只做路由分类") || prompt.contains("You only classify routing") {
                return AsyncThrowingStream { c in
                    c.yield("none")
                    c.finish()
                }
            }
            if prompt.contains("你只做对话行为分类") || prompt.contains("dialogue act") {
                return AsyncThrowingStream { c in
                    c.yield("{\"act\":\"new_task\",\"target_previous_result\":false}")
                    c.finish()
                }
            }
            inference.isGenerating = true
            return AsyncThrowingStream { continuation in
                streamContinuation = continuation
                continuation.yield("正在思考")
                firstTokenArrived.fulfill()
            }
        }
        // Simulate a backend whose cancel() does NOT clear isGenerating synchronously
        inference.cancelHandler = {
            // Deliberately keep isGenerating == true until stream finishes below
        }

        await engine.processInput("帮我测试取消后不执行工具")
        await fulfillment(of: [firstTokenArrived], timeout: 2.0)

        // User taps Stop!
        engine.cancelActiveGeneration()
        XCTAssertTrue(inference.isGenerating, "ScriptedInferenceService.cancel() 不得镜像生产 bug 同步清零 isGenerating")
        XCTAssertEqual(engine.coordinator.currentTransaction?.state, .cancelling)

        // Now simulate a misbehaving backend that ignores cancel and finishes with a `.success` containing a `<tool_call>`!
        streamContinuation?.yield("<tool_call>{\"name\":\"\(spyToolName)\",\"arguments\":{}}</tool_call>")
        inference.isGenerating = false
        streamContinuation?.finish()

        let readyDeadline = Date().addingTimeInterval(2.0)
        while Date() < readyDeadline {
            if !engine.isProcessing && !engine.isModelGenerating && engine.coordinator.sessionState.canGenerate {
                break
            }
            try? await Task.sleep(for: .milliseconds(20))
        }

        XCTAssertEqual(executionCount.value, 0, "取消后的滞后 .success 回调绝不能触发工具执行")
        XCTAssertFalse(engine.isProcessing)
        if case .ready = engine.coordinator.sessionState {
            // Expected
        } else {
            XCTFail("取消完成后 coordinator 应安全回归 .ready，实际: \(engine.coordinator.sessionState)")
        }
    }

    // MARK: - P0-4: WebTools LFI, SSRF, Redirect SSRF, Final URL & Streaming Byte Cap

    func testP0_4_WebToolsBlocksLFIPrivateIPsIPv6MappedLocalDomainsDNSRebindingAndUnsafeRSSLinks() async {
        let blockedURLs = [
            "file:///etc/hosts",
            "data:text/html,<h1>pwn</h1>",
            "ftp://example.com/file.txt",
            "http://127.0.0.1:8080/admin",
            "http://localhost/secret",
            "http://[::1]/",
            "http://[::127.0.0.1]/",
            "http://[::ffff:127.0.0.1]/",
            "http://[::ffff:192.168.1.1]/",
            "http://[64:ff9b::127.0.0.1]/",
            "http://0x7f000001/",
            "http://0x7f.0.0.1/",
            "http://2130706433/",
            "http://0177.0.0.1/",
            "http://012.0.0.1/",
            "http://127.1/",
            "http://10.0.0.1/router",
            "http://172.16.0.1/",
            "http://192.168.1.1/",
            "http://169.254.169.254/latest/meta-data/",
            "http://100.64.0.1/",
            "http://[fc00::1]/",
            "http://[fe80::1]/",
            "http://macbook.local:18790/v1/models",
            "http://router/config",
        ]

        for raw in blockedURLs {
            let url = URL(string: raw)!
            XCTAssertThrowsError(
                try WebTools.validateExternalWebURL(url, resolveDNS: false),
                "必须拦截不安全/私网/LFI URL: \(raw)"
            )
            let toolResult = await WebTools.fetchCanonical(["url": raw])
            XCTAssertFalse(toolResult.success, "web-fetch 必须拒绝 \(raw)")
        }

        // DNS rebinding: public hostname resolving to 192.168.1.10 must be rejected
        WebTools.hostIPResolverOverride = { host in
            host == "rebind.example.com" ? ["192.168.1.10"] : ["93.184.216.34"]
        }
        XCTAssertThrowsError(
            try WebTools.validateExternalWebURL(URL(string: "https://rebind.example.com/data")!, resolveDNS: true),
            "解析到局域网 IP 的域名必须被 SSRF 拦截"
        )
        XCTAssertNoThrow(
            try WebTools.validateExternalWebURL(URL(string: "https://public.example.com/news")!, resolveDNS: true)
        )
        XCTAssertNoThrow(
            try WebTools.validateExternalWebURL(URL(string: "https://93.184.216.34/page")!, resolveDNS: false)
        )

        // BingRSSParser must filter out file://, data:, and LAN IP links
        let rssXML = """
        <rss><channel>
          <item><title>Local Leak</title><link>file:///etc/hosts</link><description>secret</description></item>
          <item><title>LAN Admin</title><link>http://192.168.1.1/admin</link><description>router</description></item>
          <item><title>Data URI</title><link>data:text/html,hi</link><description>data</description></item>
          <item><title>Legit News</title><link>https://public.example.com/article</link><description>Valid article snippet</description></item>
        </channel></rss>
        """
        let parsed = WebTools.parseBingRSS(Data(rssXML.utf8), source: "bing-rss")
        XCTAssertEqual(parsed.map(\.url), ["https://public.example.com/article"], "RSS 解析器必须过滤所有非 http(s) 与私网链接")
    }

    func testP0_4_WebToolsBlocksRedirectSSRFNonHTTPLFIPropagatesFinalURLAndCapsStreamingBytes() async throws {
        WebTools.hostIPResolverOverride = { _ in ["93.184.216.34"] }
        WebTools.fetchSessionConfigurationProvider = {
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [P0WebFetchMockURLProtocol.self]
            return config
        }

        P0WebFetchMockURLProtocol.lock.withLock {
            P0WebFetchMockURLProtocol.handler = { req in
                switch req.url?.path {
                case "/redir-ssrf":
                    return .redirect(status: 302, location: "http://127.0.0.1/secret")
                case "/redir-lfi":
                    return .redirect(status: 302, location: "file:///etc/hosts")
                case "/non-http":
                    return .nonHTTPResponse(Data("LOCAL FILE CONTENT".utf8))
                case "/old-article":
                    return .redirect(status: 302, location: "https://public.example.com/canonical-article")
                case "/canonical-article":
                    return .html(status: 200, body: "<html><head><title>Canonical</title></head><body><p>Final redirected body content for testing.</p></body></html>")
                case "/huge-stream":
                    return .largeStream(chunkSize: 128 * 1024, totalChunks: 80) // 10 MB stream
                default:
                    return .html(status: 404, body: "Not found")
                }
            }
        }

        // 1) 302 -> 127.0.0.1 SSRF blocked
        do {
            _ = try await WebTools.fetchData(url: URL(string: "https://public.example.com/redir-ssrf")!, accept: "text/html")
            XCTFail("302 重定向到 127.0.0.1 必须被拦截")
        } catch let error as WebTools.WebToolError {
            guard case .blockedPrivateAddress = error else {
                return XCTFail("预期 blockedPrivateAddress，实际: \(error)")
            }
        }
        XCTAssertFalse(
            P0WebFetchMockURLProtocol.requestedURLs.contains(where: { $0.contains("127.0.0.1") }),
            "拦截重定向后绝不能向 127.0.0.1 发起请求"
        )

        // 2) 302 -> file:// LFI blocked
        do {
            _ = try await WebTools.fetchData(url: URL(string: "https://public.example.com/redir-lfi")!, accept: "text/html")
            XCTFail("302 重定向到 file:// 必须被拦截")
        } catch let error as WebTools.WebToolError {
            guard case .unsupportedURLScheme = error else {
                return XCTFail("预期 unsupportedURLScheme，实际: \(error)")
            }
        }

        // 3) Non-HTTP URLResponse blocked (closes LFI gap on line 131)
        do {
            _ = try await WebTools.fetchData(url: URL(string: "https://public.example.com/non-http")!, accept: "text/html")
            XCTFail("非 HTTPURLResponse 必须被拒绝")
        } catch let error as WebTools.WebToolError {
            guard case .invalidResponse = error else {
                return XCTFail("预期 invalidResponse，实际: \(error)")
            }
        }

        // 4) Public 302 redirect succeeds and reports finalURL (not original URL)
        let page = try await WebTools.fetchReadablePage(
            url: URL(string: "https://public.example.com/old-article")!,
            maxCharacters: 2000
        )
        XCTAssertEqual(page.finalURL, "https://public.example.com/canonical-article")
        XCTAssertEqual(page.title, "Canonical")
        XCTAssertTrue(page.content.contains("Final redirected body content"))

        // 5) 10 MB streaming response stops strictly at 512 KB cap (anti-OOM)
        let cap = 512 * 1024
        let capped = try await WebTools.fetchDataWithMetadata(
            url: URL(string: "https://public.example.com/huge-stream")!,
            accept: "text/html",
            maxBytes: cap
        )
        XCTAssertEqual(capped.data.count, cap, "流式读取必须在字节上限处精确截断")
        XCTAssertTrue(capped.truncated, "触顶后必须标记 truncated = true")
        let chunksRead = P0WebFetchMockURLProtocol.lock.withLock {
            P0WebFetchMockURLProtocol.streamedChunkCount
        }
        XCTAssertLessThan(chunksRead, 20, "超限后应立即取消传输，不得拉完整 80 块 (10 MB)，实际读了 \(chunksRead) 块")
    }

    // MARK: - P0-5: ASRService Strict Concurrent Serialization & Unload Safety

    func testP0_5_ASRServiceSerializesConcurrentTranscribesAndSurvivesConcurrentUnload() async {
        let asr = ASRService(backend: .sherpaOnnx)
        let lock = NSLock()
        var currentInFlight = 0
        var maxInFlight = 0
        var completedCount = 0

        asr.fullTurnDecodeOverrideForTesting = { samples, _ in
            lock.lock()
            currentInFlight += 1
            maxInFlight = max(maxInFlight, currentInFlight)
            lock.unlock()

            usleep(4_000)

            lock.lock()
            currentInFlight -= 1
            completedCount += 1
            lock.unlock()
            return "decoded-\(samples.count)"
        }

        await withTaskGroup(of: String.self) { group in
            for i in 0..<16 {
                group.addTask {
                    await asr.transcribe(samples: [Float](repeating: 0.1, count: 160 + i))
                }
            }
            group.addTask {
                for _ in 0..<4 {
                    try? await Task.sleep(for: .milliseconds(8))
                    asr.unload()
                }
                return "unloader"
            }
            for await _ in group {}
        }

        XCTAssertEqual(maxInFlight, 1, "并发 transcribe 必须严格串行化，严禁多线程同时进入底层 recognizer")
        XCTAssertGreaterThan(completedCount, 0)
    }

    // MARK: - P0-6: contacts-delete Explicit Confirmation State Machine (White-Box + E2E)

    func testP0_6_ContactsDeleteConfirmationStateMachineWhiteBoxEdgeCases() {
        let def = makeContactsDestructiveSkillDefinition()
        let sessionID = UUID()
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        let args: [String: Any] = ["name": "张三", "phone": "13812345678", "identifier": "id-42"]

        // Turn 1: blocked and returns pending confirmation token
        let first = ToolSideEffectGate.prepareInvocation(
            canonicalToolName: "contacts-delete",
            arguments: args,
            skillDefinition: def,
            displayName: "通讯录",
            userQuestion: "删除联系人张三",
            sessionID: sessionID,
            pendingConfirmation: nil,
            now: t0
        )
        XCTAssertNotNil(first.gateBlockReply)
        guard let pending = first.pendingConfirmationToStore else {
            return XCTFail("confirmation=.always 首次拦截必须产出 pendingConfirmationToStore")
        }

        // Turn 2a: explicit confirmation matching target -> ALLOWED
        for validReply in ["确认", "确认删除张三", "是的，删除 13812345678", "Yes, confirm delete"] {
            let approved = ToolSideEffectGate.prepareInvocation(
                canonicalToolName: "contacts-delete",
                arguments: args,
                skillDefinition: def,
                displayName: "通讯录",
                userQuestion: validReply,
                sessionID: sessionID,
                pendingConfirmation: pending,
                now: t0.addingTimeInterval(10)
            )
            XCTAssertNil(approved.gateBlockReply, "合法二次确认 '\(validReply)' 必须放行")
            XCTAssertTrue(approved.consumedPendingConfirmation)
        }

        // Turn 2b: mismatched target name in reply -> BLOCKED
        let wrongNameReply = ToolSideEffectGate.prepareInvocation(
            canonicalToolName: "contacts-delete",
            arguments: args,
            skillDefinition: def,
            displayName: "通讯录",
            userQuestion: "确认删除李四",
            sessionID: sessionID,
            pendingConfirmation: pending,
            now: t0.addingTimeInterval(10)
        )
        XCTAssertNotNil(wrongNameReply.gateBlockReply, "回复指定了不同联系人姓名时绝不能放行")

        // Turn 2c: mismatched argument identifier -> BLOCKED
        let wrongArgTarget = ToolSideEffectGate.prepareInvocation(
            canonicalToolName: "contacts-delete",
            arguments: ["name": "张三", "identifier": "id-99"],
            skillDefinition: def,
            displayName: "通讯录",
            userQuestion: "确认删除张三",
            sessionID: sessionID,
            pendingConfirmation: pending,
            now: t0.addingTimeInterval(10)
        )
        XCTAssertNotNil(wrongArgTarget.gateBlockReply, "identifier 变化时绝不能复用旧确认令牌")

        // Turn 2d: bulk escalation -> BLOCKED
        let bulkEscalation = ToolSideEffectGate.prepareInvocation(
            canonicalToolName: "contacts-delete",
            arguments: args,
            skillDefinition: def,
            displayName: "通讯录",
            userQuestion: "确认删除全部联系人",
            sessionID: sessionID,
            pendingConfirmation: pending,
            now: t0.addingTimeInterval(10)
        )
        XCTAssertNotNil(bulkEscalation.gateBlockReply)

        // Turn 2e: expired TTL (> 300s) -> BLOCKED
        let expired = ToolSideEffectGate.prepareInvocation(
            canonicalToolName: "contacts-delete",
            arguments: args,
            skillDefinition: def,
            displayName: "通讯录",
            userQuestion: "确认删除张三",
            sessionID: sessionID,
            pendingConfirmation: pending,
            now: t0.addingTimeInterval(305)
        )
        XCTAssertNotNil(expired.gateBlockReply, "过期的待确认上下文必须失效")

        // Turn 2f: explicit cancellation / negation
        XCTAssertEqual(ToolSideEffectGate.classifyConfirmationReply("取消", pending: pending), .cancelled)
        XCTAssertEqual(ToolSideEffectGate.classifyConfirmationReply("不要删了", pending: pending), .cancelled)
        XCTAssertEqual(ToolSideEffectGate.classifyConfirmationReply("No, cancel", pending: pending), .cancelled)
        XCTAssertEqual(ToolSideEffectGate.classifyConfirmationReply("キャンセル", pending: pending), .cancelled)
    }

    @MainActor
    func testP0_6_ContactsDeleteEndToEndTwoTurnConfirmationCancelAndSessionIsolation() async throws {
        let (engine, inference, _) = try await makeIsolatedEngine()
        _ = engine.skillRegistry.discoverSkills()

        let deletedIdentifiers = LockedStringList()
        // Override contacts-delete handler with a deterministic spy so no real Contacts store is touched
        registerTemporaryTool(RegisteredTool(
            name: "contacts-delete",
            description: "Delete contact (test spy)",
            parameters: "name, phone, identifier",
            execute: { args in
                let id = (args["identifier"] as? String) ?? ""
                deletedIdentifiers.append(id)
                return #"{"status":"ok","summary":"已删除联系人 张三。"}"#
            }
        ))

        // Turn 1: prepareValidatedToolInvocation blocks & arms pending confirmation (simulating ToolChain/Planner gate)
        let armed = engine.prepareValidatedToolInvocation(
            skillId: "contacts",
            displayName: "通讯录",
            toolName: "contacts-delete",
            arguments: ["name": "张三", "phone": "13812345678", "identifier": "id-42"],
            userQuestion: "删除联系人张三"
        )
        XCTAssertNotNil(armed.gateBlockReply)
        XCTAssertNotNil(engine.pendingDestructiveConfirmation)
        XCTAssertEqual(deletedIdentifiers.snapshot(), [], "首次拦截绝不能执行删除")

        // Turn 2: user replies with explicit confirmation -> processInput executes contacts-delete ONCE & consumes token
        await engine.processInput("确认删除张三")
        XCTAssertEqual(deletedIdentifiers.snapshot(), ["id-42"], "用户明确确认后必须执行一次精确目标的删除")
        XCTAssertNil(engine.pendingDestructiveConfirmation, "确认令牌必须一次性消费清零")
        XCTAssertTrue(engine.messages.last?.content.contains("已删除") == true)

        // Install probe-aware responder for non-confirmation turns (Turn 3 & Turn 7)
        let directReply = LockedStringList()
        inference.generateHandler = { prompt in
            if prompt.contains("你只做路由分类") || prompt.contains("You only classify routing") {
                return AsyncThrowingStream { c in c.yield("none"); c.finish() }
            }
            if prompt.contains("你只做对话行为分类") || prompt.contains("dialogue act") {
                return AsyncThrowingStream { c in c.yield("{\"act\":\"new_task\",\"target_previous_result\":false}"); c.finish() }
            }
            let reply = directReply.popFirst() ?? "好的。"
            return AsyncThrowingStream { c in c.yield(reply); c.finish() }
        }

        // Turn 3: replay "确认" -> must NOT delete again!
        directReply.append("好的，没有待删除的操作。")
        await engine.processInput("确认")
        let t3Deadline = Date().addingTimeInterval(2.0)
        while Date() < t3Deadline && (engine.isProcessing || engine.isModelGenerating) {
            try? await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(deletedIdentifiers.snapshot(), ["id-42"], "重复发送'确认'绝不能二次触发删除")

        // Turn 4 + 5: arm again, then user cancels -> must NOT execute
        _ = engine.prepareValidatedToolInvocation(
            skillId: "contacts",
            displayName: "通讯录",
            toolName: "contacts-delete",
            arguments: ["name": "王五", "identifier": "id-77"],
            userQuestion: "删除联系人王五"
        )
        XCTAssertNotNil(engine.pendingDestructiveConfirmation)
        await engine.processInput("算了，取消")
        XCTAssertEqual(deletedIdentifiers.snapshot(), ["id-42"], "用户取消后绝不能执行删除")
        XCTAssertNil(engine.pendingDestructiveConfirmation)

        // Turn 6 + 7: arm again, switch to new session -> confirmation MUST NOT leak across sessions!
        _ = engine.prepareValidatedToolInvocation(
            skillId: "contacts",
            displayName: "通讯录",
            toolName: "contacts-delete",
            arguments: ["name": "赵六", "identifier": "id-88"],
            userQuestion: "删除联系人赵六"
        )
        XCTAssertNotNil(engine.pendingDestructiveConfirmation)
        engine.startNewSession()
        XCTAssertNil(engine.pendingDestructiveConfirmation, "新建会话必须清空未消费的破坏性待确认上下文")
        directReply.append("请问需要确认什么？")
        await engine.processInput("确认")
        let t7Deadline = Date().addingTimeInterval(2.0)
        while Date() < t7Deadline && (engine.isProcessing || engine.isModelGenerating) {
            try? await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(deletedIdentifiers.snapshot(), ["id-42"], "跨会话绝不能触发上一会话的删除确认")
    }

    // MARK: - P0-7: OrbSceneView CADisplayLink Retain Cycle & Dismantle Cleanup

    @MainActor
    func testP0_7_OrbSceneViewCoordinatorDeallocatesCleanlyWithoutDisplayLinkRetainCycle() async throws {
        // Case A: Explicit dismantleUIView invalidates displayLink and allows immediate deallocation
        weak var weakCoordA: OrbSceneView.Coordinator?
        autoreleasepool {
            let coord = OrbSceneView.Coordinator()
            weakCoordA = coord
            let webView = coord.makeWebView()
            coord.loadOrb(into: webView)
            XCTAssertTrue(coord.hasActiveDisplayLinkForTesting)

            OrbSceneView.dismantleUIView(webView, coordinator: coord)
            XCTAssertFalse(coord.hasActiveDisplayLinkForTesting, "dismantleUIView 必须销毁 CADisplayLink")
            XCTAssertNil(webView.navigationDelegate)
        }
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertNil(weakCoordA, "dismantleUIView 后 Coordinator 必须完全释放，零泄漏")

        // Case B: Even without dismantleUIView, weak DisplayLinkProxy breaks the retain cycle
        weak var weakCoordB: OrbSceneView.Coordinator?
        autoreleasepool {
            let coord = OrbSceneView.Coordinator()
            weakCoordB = coord
            let webView = coord.makeWebView()
            coord.loadOrb(into: webView)
            XCTAssertTrue(coord.hasActiveDisplayLinkForTesting)
            _ = webView
        }
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertNil(weakCoordB, "CADisplayLink 通过弱代理不得强引用 Coordinator，退出作用域后必须自动释放")
    }

    // MARK: - P0-10: App Store Privacy Manifest & iCloud Backup Exclusion Compliance

    func testP0_10_PrivacyManifestDeclaresZeroCollectedDataTypesAndRequiredReasonAPIs() throws {
        // Locate PrivacyInfo.xcprivacy either inside the app bundle or directly from source tree
        let bundlePrivacyURL = Bundle.main.url(forResource: "PrivacyInfo", withExtension: "xcprivacy")
        let repoPrivacyURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("PrivacyInfo.xcprivacy")
        let targetURL = bundlePrivacyURL ?? repoPrivacyURL

        let data = try Data(contentsOf: targetURL)
        let rawPlist = try PropertyListSerialization.propertyList(from: data, options: [], format: nil)
        guard let dict = rawPlist as? [String: Any] else {
            return XCTFail("PrivacyInfo.xcprivacy 必须是合法字典 plist")
        }

        XCTAssertEqual(dict["NSPrivacyTracking"] as? Bool, false)
        let collected = dict["NSPrivacyCollectedDataTypes"] as? [[String: Any]]
        XCTAssertNotNil(collected)
        XCTAssertEqual(collected?.count, 0, "全仓零遥测实现，NSPrivacyCollectedDataTypes 必须为空数组以与隐私政策一致")

        let accessedAPIs = dict["NSPrivacyAccessedAPITypes"] as? [[String: Any]] ?? []
        let apiTypes = Set(accessedAPIs.compactMap { $0["NSPrivacyAccessedAPIType"] as? String })
        XCTAssertTrue(apiTypes.contains("NSPrivacyAccessedAPICategoryUserDefaults"))
        XCTAssertTrue(apiTypes.contains("NSPrivacyAccessedAPICategoryFileTimestamp"))
        XCTAssertTrue(apiTypes.contains("NSPrivacyAccessedAPICategoryDiskSpace"))
        XCTAssertTrue(apiTypes.contains("NSPrivacyAccessedAPICategorySystemBootTime"))
    }

    @MainActor
    func testP0_10_ModelPathsAndLiteRTModelStoreExcludeModelsDirectoryFromICloudBackup() throws {
        let dir = try makeTempDir(prefix: "p0-backup-exclusion")
        let modelsDir = dir.appendingPathComponent("models", isDirectory: true)
        ModelPaths.documentsRootOverride = modelsDir

        let ensured = ModelPaths.ensureDocumentsRootExcludedFromBackup()
        XCTAssertEqual(ensured.standardizedFileURL, modelsDir.standardizedFileURL)
        let excludedFlag = try ensured.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup
        XCTAssertEqual(excludedFlag, true, "Documents/models 目录必须标记 isExcludedFromBackup = true")

        // Also verify retroactively marking a pre-existing un-excluded models directory in LiteRTModelStore.init
        let existingDir = dir.appendingPathComponent("preexisting-models", isDirectory: true)
        try FileManager.default.createDirectory(at: existingDir, withIntermediateDirectories: true)
        let suite = "p0.store.backup.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        _ = LiteRTModelStore(
            modelsDirectory: existingDir,
            defaults: defaults,
            models: [],
            registerBackgroundSession: false
        )
        let storeDirExcluded = try existingDir.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup
        XCTAssertEqual(storeDirExcluded, true, "LiteRTModelStore 初始化必须为存量模型目录补打 isExcludedFromBackup = true")
    }

    // MARK: - Additional Adversarial Review Regressions (P0-3, P0-4, P0-6)

    @MainActor
    func testP0_3_HungBackendCancelTriggersOnTerminationWithoutPrematureTxnFinishAndResponsiveDrainCompletesFast() async throws {
        // 1) Hung backend in ProcessInput: cancelActiveGeneration() must trigger consumer onTermination(.cancelled)
        //    immediately while keeping transaction non-terminal as long as backend.isGenerating == true.
        let (engine, inference, _) = try await makeIsolatedEngine()
        let firstTokenArrived = XCTestExpectation(description: "first token arrived")
        let onTerminationCancelled = XCTestExpectation(description: "consumer cancel triggered onTermination(.cancelled)")
        var hungContinuation: AsyncThrowingStream<String, Error>.Continuation?

        inference.generateHandler = { prompt in
            if prompt.contains("你只做路由分类") || prompt.contains("You only classify routing") {
                return AsyncThrowingStream { c in c.yield("none"); c.finish() }
            }
            if prompt.contains("你只做对话行为分类") || prompt.contains("dialogue act") {
                return AsyncThrowingStream { c in c.yield("{\"act\":\"new_task\",\"target_previous_result\":false}"); c.finish() }
            }
            inference.isGenerating = true
            return AsyncThrowingStream { continuation in
                hungContinuation = continuation
                continuation.onTermination = { termination in
                    if case .cancelled = termination {
                        onTerminationCancelled.fulfill()
                    }
                }
                continuation.yield("部分草稿")
                firstTokenArrived.fulfill()
            }
        }
        // Backend ignores cancel initially and drains 40ms later
        inference.cancelHandler = {
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.04) {
                inference.isGenerating = false
                hungContinuation?.finish(throwing: CancellationError())
            }
        }

        await engine.processInput("测试消费者取消传播与快速排空")
        await fulfillment(of: [firstTokenArrived], timeout: 2.0)

        let cancelStart = CFAbsoluteTimeGetCurrent()
        let cancelTask = Task { @MainActor in
            await engine.cancelActiveGenerationAndWait()
        }
        await fulfillment(of: [onTerminationCancelled], timeout: 1.0)
        let cancelResult = await cancelTask.value
        let cancelElapsed = CFAbsoluteTimeGetCurrent() - cancelStart

        XCTAssertEqual(cancelResult, .completed, "后端 40ms 内排空后应正常完成取消")
        XCTAssertLessThan(cancelElapsed, 1.5, "响应式后端排空不得死等 8s terminationTimeout，实际耗时 \(cancelElapsed)s")

        // 2) Truly hung backend with GenerationRecoveryCoordinator timeout -> must NOT prematurely terminate txn and must isolate runtime
        @MainActor
        final class HungAbandonBackend: GenerationBackendControlling {
            var isGenerating: Bool = false
            var cancelCalled = false
            var abandonedReason: String?
            func cancel() { cancelCalled = true }
            func resetKVSession() async {}
            func abandonActiveRuntime(reason: String) async {
                abandonedReason = reason
                isGenerating = false
            }
            func unloadAsync() async { isGenerating = false }
        }
        let hungBackend = HungAbandonBackend()
        let recovery = GenerationRecoveryCoordinator(
            backend: hungBackend,
            terminationTimeout: 0.15
        )
        recovery.setReady(modelID: ModelDescriptor.gemma4E2B.id, backend: "cpu")
        let txn = try XCTUnwrap(recovery.beginGenerationIfPossible())
        txn.beginStreamAttempt()
        txn.markFirstTokenReceived()
        hungBackend.isGenerating = true

        let isoResult = await recovery.cancelCurrentGeneration()
        XCTAssertEqual(isoResult, .isolated, "卡死后端在取消超时后必须进入 .isolated 隔离路径")
        XCTAssertTrue(hungBackend.cancelCalled)
        XCTAssertNotNil(hungBackend.abandonedReason, "卡死后端超时必须调用 abandonActiveRuntime")

        // 3) MiniCPMVBackend pre-start cancel and abandoned generateLive
        let minicpm = MiniCPMVBackend(bundleResolver: { _ in nil })
        let preCancelStream = minicpm.generate(prompt: "hi")
        minicpm.cancel()
        do {
            for try await _ in preCancelStream {}
            XCTFail("MiniCPMVBackend 启动前 cancel 必须抛出 CancellationError")
        } catch is CancellationError {
            // Expected
        }
        await minicpm.abandonActiveRuntime(reason: "live_hang")
        do {
            for try await _ in minicpm.generateLive(prompt: "hi", images: [], audios: []) {}
            XCTFail("已隔离的 MiniCPMVBackend.generateLive 必须抛出 runtimeAbandoned")
        } catch let err as ModelBackendError {
            guard case .runtimeAbandoned = err else {
                return XCTFail("预期 runtimeAbandoned，实际: \(err)")
            }
        }
    }

    func testP0_4_AdditionalSSRFBypassesRedirectLoopErrorAndPreCancelledFetchDoNotDeadlock() async throws {
        let extraBlocked = [
            "http://[::ffff:0177.0.0.1]/",
            "http://[2002:7f00:0001::]/",
            "http://[2002:c0a8:0101::]/",
            "http://[64:ff9b:1::7f00:0001]/",
            "http://[fe80::1%25en0]/",
            "http://[2606:4700::1%25en0]/",
            "http://[2001:db8::1]/",
            "http://127.0.0.1\\@public.com/",
            "http://user:pass@public.example.com/",
            "http://192.0.2.1/",
            "http://198.51.100.1/",
            "http://203.0.113.1/",
            "HTTP://127.0.0.1/",
        ]
        for raw in extraBlocked {
            guard let url = URL(string: raw) else { continue }
            XCTAssertThrowsError(
                try WebTools.validateExternalWebURL(url, resolveDNS: false),
                "必须拦截额外 SSRF / 畸形 IPv6 / userinfo 绕过 URL: \(raw)"
            )
        }

        // Redirect loop > 5 hops must throw .tooManyRedirects (never overwritten by .httpStatus(302))
        WebTools.hostIPResolverOverride = { _ in ["93.184.216.34"] }
        WebTools.fetchSessionConfigurationProvider = {
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [P0WebFetchMockURLProtocol.self]
            return config
        }
        P0WebFetchMockURLProtocol.lock.withLock {
            P0WebFetchMockURLProtocol.handler = { req in
                if req.url?.path == "/loop" {
                    return .redirect(status: 302, location: "https://public.example.com/loop")
                }
                return .html(status: 200, body: "ok")
            }
        }
        do {
            _ = try await WebTools.fetchData(url: URL(string: "https://public.example.com/loop")!, accept: "text/html")
            XCTFail("超过 5 次重定向必须抛出 tooManyRedirects")
        } catch let error as WebTools.WebToolError {
            guard case .tooManyRedirects = error else {
                return XCTFail("预期 tooManyRedirects，不应被 httpStatus(302) 覆盖，实际: \(error)")
            }
        }

        // Pre-cancelled Task calling fetchData must throw CancellationError immediately without hanging
        let preCancelledTask = Task<Data, Error> {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await WebTools.fetchData(
                url: URL(string: "https://public.example.com/ok")!,
                accept: "text/html"
            )
        }
        do {
            _ = try await preCancelledTask.value
            XCTFail("预取消任务调用 fetchData 必须抛出 CancellationError")
        } catch is CancellationError {
            // Expected
        }
    }

    @MainActor
    func testP0_6_ContactsDeleteFullLLMToolChainTwoTurnEndToEndAndEdgeCases() async throws {
        // 1) White-box edge cases: 1-char phone substring attack rejected, natural phrases & cancel-keyword contact names accepted,
        //    and contradicting name rejected in matchesTarget.
        let def = makeContactsDestructiveSkillDefinition()
        let sessionID = UUID()
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)

        let armedZhang = ToolSideEffectGate.prepareInvocation(
            canonicalToolName: "contacts-delete",
            arguments: ["name": "张三", "phone": "13812345678", "identifier": "id-42"],
            skillDefinition: def,
            displayName: "通讯录",
            userQuestion: "删除联系人张三",
            sessionID: sessionID,
            now: t0
        )
        let pendingZhang = try XCTUnwrap(armedZhang.pendingConfirmationToStore)

        // Attack: 1-char residue "1" is a substring of phone "13812345678" -> MUST NOT confirm!
        XCTAssertEqual(
            ToolSideEffectGate.classifyConfirmationReply("确认删除 1", pending: pendingZhang),
            .unrelatedOrMismatch,
            "单字符残留不得通过 phone 子串误命中确认"
        )
        // Natural phrase with "手机号" and ASCII comma -> MUST confirm!
        XCTAssertEqual(
            ToolSideEffectGate.classifyConfirmationReply("确认删除张三的手机号 13812345678", pending: pendingZhang),
            .confirmed
        )
        XCTAssertEqual(
            ToolSideEffectGate.classifyConfirmationReply("好的,删掉张三", pending: pendingZhang),
            .confirmed
        )
        // Contradicting name with same phone -> matchesTarget MUST reject!
        XCTAssertFalse(
            pendingZhang.matchesTarget(toolName: "contacts-delete", arguments: ["name": "李四", "phone": "13812345678", "identifier": "id-42"]),
            "name 冲突时即使 phone/identifier 相同也不得匹配"
        )

        // Contact names containing cancel/boilerplate words ("取消测试", "小好")
        let armedCancelName = ToolSideEffectGate.prepareInvocation(
            canonicalToolName: "contacts-delete",
            arguments: ["name": "取消测试", "identifier": "id-cancel-name"],
            skillDefinition: def,
            displayName: "通讯录",
            userQuestion: "删除联系人取消测试",
            sessionID: sessionID,
            now: t0
        )
        let pendingCancelName = try XCTUnwrap(armedCancelName.pendingConfirmationToStore)
        XCTAssertEqual(
            ToolSideEffectGate.classifyConfirmationReply("确认删除取消测试", pending: pendingCancelName),
            .confirmed,
            "联系人姓名本身含'取消'时，明确回复'确认删除<姓名>'必须能正常确认"
        )
        XCTAssertEqual(
            ToolSideEffectGate.classifyConfirmationReply("取消删除取消测试", pending: pendingCancelName),
            .cancelled,
            "明确说'取消删除<姓名>'仍必须识别为取消"
        )

        let armedBoilerplateName = ToolSideEffectGate.prepareInvocation(
            canonicalToolName: "contacts-delete",
            arguments: ["name": "小好", "identifier": "id-xiaohao"],
            skillDefinition: def,
            displayName: "通讯录",
            userQuestion: "删除联系人小好",
            sessionID: sessionID,
            now: t0
        )
        let pendingXiaohao = try XCTUnwrap(armedBoilerplateName.pendingConfirmationToStore)
        XCTAssertEqual(
            ToolSideEffectGate.classifyConfirmationReply("确认删除小好", pending: pendingXiaohao),
            .confirmed,
            "联系人姓名含'好'等客套字时不得被客套词剥离破坏匹配"
        )

        // 2) Full Black-Box 2-Turn LLM `<tool_call>` -> `executeToolChain` -> Turn 2 Confirmation Loop!
        let (engine, inference, _) = try await makeIsolatedEngine()
        _ = engine.skillRegistry.discoverSkills()

        let deletedIdentifiers = LockedStringList()
        registerTemporaryTool(RegisteredTool(
            name: "contacts-delete",
            description: "Delete contact (full E2E spy)",
            parameters: "name, phone, identifier",
            execute: { args in
                let id = (args["identifier"] as? String) ?? ""
                deletedIdentifiers.append(id)
                return #"{"status":"ok","summary":"已删除联系人 张三。"}"#
            }
        ))

        inference.generateHandler = { prompt in
            if prompt.contains("你只做路由分类") || prompt.contains("You only classify routing") {
                return AsyncThrowingStream { c in c.yield("contacts"); c.finish() }
            }
            if prompt.contains("你只做对话行为分类") || prompt.contains("dialogue act") {
                return AsyncThrowingStream { c in c.yield("{\"act\":\"new_task\",\"target_previous_result\":false}"); c.finish() }
            }
            // Turn 1: LLM outputs a real <tool_call> for contacts-delete
            return AsyncThrowingStream { c in
                c.yield("<tool_call>{\"name\":\"contacts-delete\",\"arguments\":{\"name\":\"张三\",\"phone\":\"13812345678\",\"identifier\":\"id-full-e2e\"}}</tool_call>")
                c.finish()
            }
        }

        // Turn 1 through full processInput -> streaming -> executeToolChain -> ToolSideEffectGate!
        await engine.processInput("请删除联系人张三，手机号 13812345678")
        let turn1Deadline = Date().addingTimeInterval(3.0)
        while Date() < turn1Deadline && (engine.isProcessing || engine.isModelGenerating || engine.activeTurnTask != nil) {
            try? await Task.sleep(for: .milliseconds(20))
        }

        XCTAssertEqual(deletedIdentifiers.snapshot(), [], "完整 LLM 工具链 Turn 1 必须被副作用门控拦截，不得执行删除")
        XCTAssertNotNil(engine.pendingDestructiveConfirmation, "完整 executeToolChain 拦截后必须挂载 pendingDestructiveConfirmation")
        XCTAssertEqual(engine.pendingDestructiveConfirmation?.normalizedTargetValues["identifier"], "id-full-e2e")

        // Turn 2 through full processInput confirmation interception!
        await engine.processInput("确认删除张三的手机号 13812345678")
        XCTAssertEqual(deletedIdentifiers.snapshot(), ["id-full-e2e"], "Turn 2 确认后必须通过真实闭环精准执行一次删除")
        XCTAssertNil(engine.pendingDestructiveConfirmation, "执行后必须一次性清空待确认状态")
        XCTAssertTrue(engine.messages.last?.content.contains("已删除") == true)
    }
}

// MARK: - Thread-Safe Test Helpers

private final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func increment() { lock.lock(); count += 1; lock.unlock() }
    var value: Int { lock.lock(); defer { lock.unlock() }; return count }
}

private final class LockedStringList: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String] = []
    func append(_ s: String) { lock.lock(); items.append(s); lock.unlock() }
    func popFirst() -> String? {
        lock.lock()
        defer { lock.unlock() }
        return items.isEmpty ? nil : items.removeFirst()
    }
    func snapshot() -> [String] { lock.lock(); defer { lock.unlock() }; return items }
}
