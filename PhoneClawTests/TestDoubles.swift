import CoreImage
import Foundation
import PhoneClawCore
import PhoneClawRemoteProtocol
import XCTest
@testable import PhoneClaw

// MARK: - 脚本化推理测试替身

final class ScriptedInferenceService: InferenceService, @unchecked Sendable {
    private let lock = NSLock()

    private var _isLoaded: Bool = false
    private var _isLoading: Bool = false
    private var _isGenerating: Bool = false
    private var _statusMessage: String = ""
    private var _stats = InferenceStats()
    private var _activeCapabilities: ModelCapabilities?
    private var _isLiveSessionActive: Bool = false
    private var _usesMetalGPU: Bool = false

    private var _samplingTopK: Int = 64
    private var _samplingTopP: Float = 0.95
    private var _samplingTemperature: Float = 1.0
    private var _maxOutputTokens: Int = 2048

    private var _lastKVPrefillTokens: Int = 0
    private var _kvSessionActive: Bool = false
    private var _sessionHasContext: Bool = false
    private var _probeSharesPrimaryKVSession: Bool = false

    private var _loadedModelIDs: [String] = []
    private var _preferredBackends: [String] = []
    private var _recordedPrompts: [String] = []
    private var _recordedMultimodalCalls: [(prompt: String, systemPrompt: String, imageCount: Int, audioCount: Int)] = []
    private var _recordedLivePrompts: [(prompt: String, imageCount: Int, audioCount: Int)] = []
    private var _cancelCount: Int = 0
    private var _unloadCount: Int = 0
    private var _resetKVCount: Int = 0
    private var _abandonReasons: [String] = []

    private var _loadHandler: ((_ modelID: String, _ backend: String) async throws -> Void)?
    private var _unloadAsyncHandler: (() async -> Void)?
    private var _generateHandler: ((_ prompt: String) -> AsyncThrowingStream<String, Error>)?
    private var _generateMultimodalHandler: ((_ images: [CIImage], _ audios: [AudioInput], _ prompt: String, _ systemPrompt: String) -> AsyncThrowingStream<String, Error>)?
    private var _generateLiveHandler: ((_ prompt: String, _ images: [CIImage], _ audios: [AudioInput]) -> AsyncThrowingStream<String, Error>)?

    private var queuedResponses: [Result<[String], Error>] = []
    private var currentBackend: String = "cpu"

    var isLoaded: Bool {
        get { lock.withLock { _isLoaded } }
        set { lock.withLock { _isLoaded = newValue } }
    }
    var isLoading: Bool {
        get { lock.withLock { _isLoading } }
        set { lock.withLock { _isLoading = newValue } }
    }
    var isGenerating: Bool {
        get { lock.withLock { _isGenerating } }
        set { lock.withLock { _isGenerating = newValue } }
    }
    var statusMessage: String {
        get { lock.withLock { _statusMessage } }
        set { lock.withLock { _statusMessage = newValue } }
    }
    var stats: InferenceStats {
        get { lock.withLock { _stats } }
        set { lock.withLock { _stats = newValue } }
    }
    var activeCapabilities: ModelCapabilities? {
        get { lock.withLock { _activeCapabilities } }
        set { lock.withLock { _activeCapabilities = newValue } }
    }
    var isLiveSessionActive: Bool {
        get { lock.withLock { _isLiveSessionActive } }
        set { lock.withLock { _isLiveSessionActive = newValue } }
    }
    var usesMetalGPU: Bool {
        get { lock.withLock { _usesMetalGPU } }
        set { lock.withLock { _usesMetalGPU = newValue } }
    }

    var samplingTopK: Int {
        get { lock.withLock { _samplingTopK } }
        set { lock.withLock { _samplingTopK = newValue } }
    }
    var samplingTopP: Float {
        get { lock.withLock { _samplingTopP } }
        set { lock.withLock { _samplingTopP = newValue } }
    }
    var samplingTemperature: Float {
        get { lock.withLock { _samplingTemperature } }
        set { lock.withLock { _samplingTemperature = newValue } }
    }
    var maxOutputTokens: Int {
        get { lock.withLock { _maxOutputTokens } }
        set { lock.withLock { _maxOutputTokens = newValue } }
    }

    var lastKVPrefillTokens: Int {
        get { lock.withLock { _lastKVPrefillTokens } }
        set { lock.withLock { _lastKVPrefillTokens = newValue } }
    }
    var kvSessionActive: Bool {
        get { lock.withLock { _kvSessionActive } }
        set { lock.withLock { _kvSessionActive = newValue } }
    }
    var sessionHasContext: Bool {
        get { lock.withLock { _sessionHasContext } }
        set { lock.withLock { _sessionHasContext = newValue } }
    }
    var probeSharesPrimaryKVSession: Bool {
        get { lock.withLock { _probeSharesPrimaryKVSession } }
        set { lock.withLock { _probeSharesPrimaryKVSession = newValue } }
    }

    var loadedModelIDs: [String] { lock.withLock { _loadedModelIDs } }
    var preferredBackends: [String] { lock.withLock { _preferredBackends } }
    var recordedPrompts: [String] { lock.withLock { _recordedPrompts } }
    var recordedMultimodalCalls: [(prompt: String, systemPrompt: String, imageCount: Int, audioCount: Int)] { lock.withLock { _recordedMultimodalCalls } }
    var recordedLivePrompts: [(prompt: String, imageCount: Int, audioCount: Int)] { lock.withLock { _recordedLivePrompts } }
    var cancelCount: Int { lock.withLock { _cancelCount } }
    var unloadCount: Int { lock.withLock { _unloadCount } }
    var resetKVCount: Int { lock.withLock { _resetKVCount } }
    var abandonReasons: [String] { lock.withLock { _abandonReasons } }

    var loadHandler: ((_ modelID: String, _ backend: String) async throws -> Void)? {
        get { lock.withLock { _loadHandler } }
        set { lock.withLock { _loadHandler = newValue } }
    }
    var unloadAsyncHandler: (() async -> Void)? {
        get { lock.withLock { _unloadAsyncHandler } }
        set { lock.withLock { _unloadAsyncHandler = newValue } }
    }
    var generateHandler: ((_ prompt: String) -> AsyncThrowingStream<String, Error>)? {
        get { lock.withLock { _generateHandler } }
        set { lock.withLock { _generateHandler = newValue } }
    }
    var generateMultimodalHandler: ((_ images: [CIImage], _ audios: [AudioInput], _ prompt: String, _ systemPrompt: String) -> AsyncThrowingStream<String, Error>)? {
        get { lock.withLock { _generateMultimodalHandler } }
        set { lock.withLock { _generateMultimodalHandler = newValue } }
    }
    var generateLiveHandler: ((_ prompt: String, _ images: [CIImage], _ audios: [AudioInput]) -> AsyncThrowingStream<String, Error>)? {
        get { lock.withLock { _generateLiveHandler } }
        set { lock.withLock { _generateLiveHandler = newValue } }
    }

    func enqueueResponse(_ text: String) {
        lock.withLock {
            queuedResponses.append(.success([text]))
        }
    }

    func enqueueChunks(_ chunks: [String]) {
        lock.withLock {
            queuedResponses.append(.success(chunks))
        }
    }

    func enqueueError(_ error: Error) {
        lock.withLock {
            queuedResponses.append(.failure(error))
        }
    }

    func load(modelID: String) async throws {
        isLoading = true
        defer { isLoading = false }
        let (backend, handler) = lock.withLock { (currentBackend, _loadHandler) }
        if let handler {
            try await handler(modelID, backend)
        }
        lock.withLock {
            _loadedModelIDs.append(modelID)
            _isLoaded = true
            _usesMetalGPU = (backend == "gpu" && !modelID.hasPrefix("remote::"))
        }
    }

    func unload() {
        lock.withLock {
            _unloadCount += 1
            _isLoaded = false
            _isGenerating = false
            _usesMetalGPU = false
        }
    }

    func unloadAsync() async {
        if let handler = unloadAsyncHandler {
            await handler()
        }
        unload()
    }

    func abandonActiveRuntime(reason: String) async {
        lock.withLock {
            _abandonReasons.append(reason)
            _isLoaded = false
            _isGenerating = false
            _usesMetalGPU = false
        }
    }

    private var _cancelHandler: (() -> Void)?
    private var _activeQueuedStreamCancel: (() -> Void)?

    var cancelHandler: (() -> Void)? {
        get { lock.withLock { _cancelHandler } }
        set { lock.withLock { _cancelHandler = newValue } }
    }

    func cancel() {
        let (customHandler, queuedCancel) = lock.withLock { () -> ((() -> Void)?, (() -> Void)?) in
            _cancelCount += 1
            return (_cancelHandler, _activeQueuedStreamCancel)
        }
        // Faithful production contract: `cancel()` signals cancellation without prematurely clearing
        // `_isGenerating = false` synchronously — the active stream clears `_isGenerating` only when
        // it actually terminates, preserving `ModelRuntimeCoordinator`'s drain & stuck-isolation logic.
        if let customHandler {
            customHandler()
        } else if let queuedCancel {
            queuedCancel()
        } else if lock.withLock({ _generateHandler == nil && _generateMultimodalHandler == nil && _generateLiveHandler == nil }) {
            isGenerating = false
        }
    }

    func enterLiveMode(systemPrompt: String?) async throws {
        isLiveSessionActive = true
    }

    func exitLiveMode() async {
        isLiveSessionActive = false
    }

    func generate(prompt: String) -> AsyncThrowingStream<String, Error> {
        let handler = lock.withLock { () -> ((String) -> AsyncThrowingStream<String, Error>)? in
            _recordedPrompts.append(prompt)
            return _generateHandler
        }
        if let handler {
            return handler(prompt)
        }
        return dequeueStream()
    }

    func generateMultimodal(
        images: [CIImage],
        audios: [AudioInput],
        prompt: String,
        systemPrompt: String
    ) -> AsyncThrowingStream<String, Error> {
        let handlers = lock.withLock { () -> (
            ((_ images: [CIImage], _ audios: [AudioInput], _ prompt: String, _ systemPrompt: String) -> AsyncThrowingStream<String, Error>)?,
            ((String) -> AsyncThrowingStream<String, Error>)?
        ) in
            _recordedPrompts.append(prompt)
            _recordedMultimodalCalls.append((prompt, systemPrompt, images.count, audios.count))
            return (_generateMultimodalHandler, _generateHandler)
        }
        if let mmHandler = handlers.0 {
            return mmHandler(images, audios, prompt, systemPrompt)
        }
        if let handler = handlers.1 {
            return handler(prompt)
        }
        return dequeueStream()
    }

    func generateRaw(text: String, images: [CIImage]) -> AsyncThrowingStream<String, Error> {
        let handler = lock.withLock { () -> ((String) -> AsyncThrowingStream<String, Error>)? in
            _recordedPrompts.append(text)
            return _generateHandler
        }
        if let handler {
            return handler(text)
        }
        return dequeueStream()
    }

    func generateLive(
        prompt: String,
        images: [CIImage],
        audios: [AudioInput]
    ) -> AsyncThrowingStream<String, Error> {
        let handler = lock.withLock { () -> ((String, [CIImage], [AudioInput]) -> AsyncThrowingStream<String, Error>)? in
            _recordedLivePrompts.append((prompt, images.count, audios.count))
            return _generateLiveHandler
        }
        if let handler {
            return handler(prompt, images, audios)
        }
        return dequeueStream()
    }

    func resetKVSession() async {
        lock.withLock {
            _resetKVCount += 1
            _sessionHasContext = false
        }
    }

    func setPreferredBackend(_ backend: String) {
        lock.withLock {
            currentBackend = backend
            _preferredBackends.append(backend)
        }
    }

    private func dequeueStream() -> AsyncThrowingStream<String, Error> {
        let next: Result<[String], Error>? = lock.withLock {
            queuedResponses.isEmpty ? nil : queuedResponses.removeFirst()
        }
        isGenerating = true
        return AsyncThrowingStream { continuation in
            let task = Task { [weak self] in
                defer {
                    self?.lock.withLock {
                        self?._activeQueuedStreamCancel = nil
                    }
                }
                if Task.isCancelled {
                    self?.isGenerating = false
                    continuation.finish(throwing: CancellationError())
                    return
                }
                switch next {
                case .success(let chunks):
                    for chunk in chunks {
                        if Task.isCancelled {
                            self?.isGenerating = false
                            continuation.finish(throwing: CancellationError())
                            return
                        }
                        continuation.yield(chunk)
                    }
                    self?.isGenerating = false
                    continuation.finish()
                case .failure(let error):
                    self?.isGenerating = false
                    continuation.finish(throwing: error)
                case nil:
                    self?.isGenerating = false
                    continuation.finish()
                }
            }
            lock.withLock {
                _activeQueuedStreamCancel = { task.cancel() }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

// MARK: - 内存模型目录与安装器替身

final class InMemoryModelCatalog: ModelCatalog {
    var localModels: [ModelDescriptor]
    private(set) var remoteModels: [ModelDescriptor] = []
    private(set) var selectedModel: ModelDescriptor
    private(set) var loadedModel: ModelDescriptor?

    init(localModels: [ModelDescriptor] = [.gemma4E2B, .gemma4E4B]) {
        self.localModels = localModels
        self.selectedModel = localModels.first ?? .defaultModel
    }

    var availableModels: [ModelDescriptor] {
        localModels + remoteModels
    }

    @discardableResult
    func select(modelID: String) -> Bool {
        guard let model = availableModels.first(where: { $0.id == modelID }) else {
            return false
        }
        selectedModel = model
        return true
    }

    func capabilities(for modelID: String) -> ModelCapabilities {
        availableModels.first(where: { $0.id == modelID })?.capabilities ?? ModelCapabilities()
    }

    func runtimePolicy(for modelID: String) -> RuntimePolicy {
        let descriptor = availableModels.first(where: { $0.id == modelID }) ?? .defaultModel
        return RuntimePolicy(profile: descriptor.runtimeProfile, capabilities: descriptor.capabilities)
    }

    func markLoaded(_ model: ModelDescriptor) {
        loadedModel = model
    }

    func markUnloaded() {
        loadedModel = nil
    }

    func setRemoteModels(_ models: [ModelDescriptor]) {
        remoteModels = models
    }
}

final class InMemoryModelInstaller: ModelInstaller, @unchecked Sendable {
    private let lock = NSLock()
    private var states: [String: ModelInstallState] = [:]
    private var paths: [String: URL] = [:]

    @MainActor var downloadProgress: [String: DownloadProgress] = [:]
    @MainActor var installStates: [String: ModelInstallState] {
        lock.withLock { states }
    }

    func setInstalled(modelID: String, state: ModelInstallState = .downloaded, artifactURL: URL? = URL(fileURLWithPath: "/tmp/mock-model.litertlm")) {
        lock.withLock {
            states[modelID] = state
            if let artifactURL, state == .downloaded || state == .bundled {
                paths[modelID] = artifactURL
            } else {
                paths.removeValue(forKey: modelID)
            }
        }
    }

    @MainActor func install(model: ModelDescriptor) async throws {
        setInstalled(modelID: model.id)
    }

    @MainActor func remove(model: ModelDescriptor) throws {
        lock.withLock {
            states[model.id] = .notInstalled
            paths.removeValue(forKey: model.id)
        }
    }

    @MainActor func cancelInstall(modelID: String) {}

    @MainActor func installState(for modelID: String) -> ModelInstallState {
        lock.withLock { states[modelID] ?? .notInstalled }
    }

    func artifactPath(for model: ModelDescriptor) -> URL? {
        lock.withLock { paths[model.id] }
    }

    @MainActor func refreshInstallStates() {}
}

// MARK: - 确定性 HTTP 拦截协议

final class StubURLProtocol: URLProtocol {
    typealias RequestHandler = @Sendable (URLRequest) throws -> (HTTPURLResponse, Data)

    private static let lock = NSLock()
    private static var handlersByHost: [String: RequestHandler] = [:]

    static func register(host: String, handler: @escaping RequestHandler) {
        lock.withLock {
            handlersByHost[host] = handler
        }
    }

    static func unregister(host: String) {
        _ = lock.withLock {
            handlersByHost.removeValue(forKey: host)
        }
    }

    static func makeSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        return URLSession(configuration: config)
    }

    override class func canInit(with request: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        let host = request.url?.host ?? ""
        let handler: RequestHandler? = Self.lock.withLock { Self.handlersByHost[host] }
        guard let handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
            return
        }

        do {
            let (response, data) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            if !data.isEmpty {
                client?.urlProtocol(self, didLoad: data)
            }
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

final class StreamingStubURLProtocol: URLProtocol {
    final class Responder: @unchecked Sendable {
        private let lock = NSLock()
        private weak var proto: StreamingStubURLProtocol?
        private var terminated = false
        private var cancelHandler: (@Sendable () -> Void)?

        init(proto: StreamingStubURLProtocol) {
            self.proto = proto
        }

        var isTerminated: Bool {
            lock.withLock { terminated }
        }

        func setCancelHandler(_ handler: @escaping @Sendable () -> Void) {
            let callImmediately: Bool = lock.withLock {
                if terminated { return true }
                cancelHandler = handler
                return false
            }
            if callImmediately {
                handler()
            }
        }

        func sendResponse(_ response: HTTPURLResponse) {
            lock.withLock {
                guard !terminated, let proto, let client = proto.client else { return }
                client.urlProtocol(proto, didReceive: response, cacheStoragePolicy: .notAllowed)
            }
        }

        func sendData(_ data: Data) {
            guard !data.isEmpty else { return }
            lock.withLock {
                guard !terminated, let proto, let client = proto.client else { return }
                client.urlProtocol(proto, didLoad: data)
            }
        }

        func finish() {
            lock.withLock {
                guard !terminated, let proto, let client = proto.client else { return }
                terminated = true
                cancelHandler = nil
                client.urlProtocolDidFinishLoading(proto)
            }
        }

        func fail(_ error: Error) {
            lock.withLock {
                guard !terminated, let proto, let client = proto.client else { return }
                terminated = true
                cancelHandler = nil
                client.urlProtocol(proto, didFailWithError: error)
            }
        }

        func cancelFromStopLoading() {
            let handler: (@Sendable () -> Void)? = lock.withLock {
                guard !terminated else { return nil }
                terminated = true
                let h = cancelHandler
                cancelHandler = nil
                return h
            }
            handler?()
        }
    }

    typealias StreamHandler = @Sendable (URLRequest, Responder) -> Void

    private static let lock = NSLock()
    private static var handlersByHost: [String: StreamHandler] = [:]
    private let responderLock = NSLock()
    private var activeResponder: Responder?

    static func register(host: String, handler: @escaping StreamHandler) {
        lock.withLock {
            handlersByHost[host] = handler
        }
    }

    static func unregister(host: String) {
        _ = lock.withLock {
            handlersByHost.removeValue(forKey: host)
        }
    }

    static func makeSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StreamingStubURLProtocol.self]
        return URLSession(configuration: config)
    }

    override class func canInit(with request: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        let host = request.url?.host ?? ""
        let handler: StreamHandler? = Self.lock.withLock { Self.handlersByHost[host] }
        let responder = Responder(proto: self)
        responderLock.withLock { activeResponder = responder }
        guard let handler else {
            responder.fail(URLError(.cannotFindHost))
            return
        }
        let req = request
        DispatchQueue.global(qos: .userInitiated).async {
            handler(req, responder)
        }
    }

    override func stopLoading() {
        let responder = responderLock.withLock { () -> Responder? in
            let current = activeResponder
            activeResponder = nil
            return current
        }
        responder?.cancelFromStopLoading()
    }
}

// MARK: - 确定性人工时钟（供 VoiceTurnController 注入）

final class ManualSleeper: Sleeper, @unchecked Sendable {
    private struct Waiter {
        let id: UUID
        let duration: TimeInterval
        let continuation: CheckedContinuation<Void, Error>
    }

    private let lock = NSLock()
    private var waiters: [Waiter] = []
    private var arrivalWaiters: [CheckedContinuation<Void, Never>] = []

    var pendingDurations: [TimeInterval] {
        lock.withLock { waiters.map(\.duration) }
    }

    func sleep(for duration: TimeInterval) async throws {
        let waiterID = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let result: (cancelledImmediately: Bool, toNotify: [CheckedContinuation<Void, Never>]) = lock.withLock {
                    if Task.isCancelled {
                        return (true, [])
                    }
                    waiters.append(Waiter(id: waiterID, duration: duration, continuation: continuation))
                    let waiting = arrivalWaiters
                    arrivalWaiters.removeAll()
                    return (false, waiting)
                }
                if result.cancelledImmediately {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                if Task.isCancelled {
                    if removeWaiter(id: waiterID) != nil {
                        continuation.resume(throwing: CancellationError())
                    }
                    return
                }
                for item in result.toNotify {
                    item.resume()
                }
            }
        } onCancel: {
            if let removed = self.removeWaiter(id: waiterID) {
                removed.continuation.resume(throwing: CancellationError())
            }
        }
    }

    func waitForPendingCount(_ expected: Int, timeoutSeconds: TimeInterval = 2.0) async {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            let count = lock.withLock { waiters.count }
            if count >= expected { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    @discardableResult
    func resumeMatching(duration target: TimeInterval, tolerance: TimeInterval = 0.001) -> Bool {
        let matched: Waiter? = lock.withLock {
            guard let idx = waiters.firstIndex(where: { abs($0.duration - target) <= tolerance }) else {
                return nil
            }
            return waiters.remove(at: idx)
        }
        guard let matched else { return false }
        matched.continuation.resume()
        return true
    }

    func cancelAll() {
        let remaining: [Waiter] = lock.withLock {
            let copy = waiters
            waiters.removeAll()
            return copy
        }
        for waiter in remaining {
            waiter.continuation.resume(throwing: CancellationError())
        }
    }

    private func removeWaiter(id: UUID) -> Waiter? {
        lock.withLock {
            guard let idx = waiters.firstIndex(where: { $0.id == id }) else { return nil }
            return waiters.remove(at: idx)
        }
    }
}

// MARK: - 通用线程安全盒与临时目录工具

final class LockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Value

    init(_ initialValue: Value) {
        self.storage = initialValue
    }

    var value: Value {
        get { lock.withLock { storage } }
        set { lock.withLock { storage = newValue } }
    }

    @discardableResult
    func withValue<Result>(_ body: (inout Value) throws -> Result) rethrows -> Result {
        try lock.withLock { try body(&storage) }
    }
}

final class AsyncSignal: @unchecked Sendable {
    private let lock = NSLock()
    private var signaled = false
    private var waiters: [(id: UUID, continuation: CheckedContinuation<Bool, Never>)] = []

    func signal() {
        let toResume: [CheckedContinuation<Bool, Never>] = lock.withLock {
            if signaled { return [] }
            signaled = true
            let copy = waiters.map(\.continuation)
            waiters.removeAll()
            return copy
        }
        for waiter in toResume {
            waiter.resume(returning: true)
        }
    }

    func wait() async {
        _ = await wait(timeoutSeconds: nil)
    }

    @discardableResult
    func wait(timeoutSeconds: TimeInterval?) async -> Bool {
        let waiterID = UUID()
        return await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                    let shouldResume: Bool = self.lock.withLock {
                        if self.signaled { return true }
                        self.waiters.append((id: waiterID, continuation: continuation))
                        return false
                    }
                    if shouldResume {
                        continuation.resume(returning: true)
                    }
                }
            }
            if let timeoutSeconds {
                group.addTask {
                    try? await Task.sleep(nanoseconds: UInt64(max(0, timeoutSeconds) * 1_000_000_000))
                    let timedOutWaiter: CheckedContinuation<Bool, Never>? = self.lock.withLock {
                        guard let idx = self.waiters.firstIndex(where: { $0.id == waiterID }) else {
                            return nil
                        }
                        return self.waiters.remove(at: idx).continuation
                    }
                    timedOutWaiter?.resume(returning: false)
                    return false
                }
            }
            let result = await group.next() ?? false
            group.cancelAll()
            return result
        }
    }
}

enum TestTempDirectory {
    static func make(prefix: String = "PhoneClawTests") throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
}
