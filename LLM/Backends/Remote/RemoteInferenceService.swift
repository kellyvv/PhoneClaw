import Foundation
import CoreImage
import PhoneClawCore
import PhoneClawRemoteProtocol

#if canImport(FoundationModels)
import FoundationModels
#endif

// MARK: - Remote Inference Service (P0)
//
// 第 4 个推理 backend：把推理甩给局域网内 Mac 上的 OpenAI 兼容网关。
// P0 直连「裸 Ollama」(手填地址) 验证整条链路；之后 Mac 端换成自研网关，本类基本不动。
//
// 对产品层完全透明 —— 跟 LiteRT / MiniCPM-V 一样实现 InferenceService，
// AgentEngine / UI 不知道 token 是手机本地算的还是 Mac 算的。
//
// 为什么本类这么薄 (契约决定，见 InferenceService.swift / BackendDispatcher.swift)：
//   1. generate(prompt:) 收到「已渲染好的完整 prompt 字符串」(PromptBuilder 出的
//      Gemma 4 <|turn> 模板)，不是 messages、也不带 tools。
//   2. 工具调用是「文本协议」：模型吐 <tool_call>…</tool_call> 纯文本，AgentEngine
//      在 token 流上解析 + 手机本地执行 + 拼进下一轮 prompt。
//   ⇒ 远程 backend 只干一件事：prompt → PromptRuntimeProfile → ChatCompletions messages → POST 给 Mac →
//      把回来的 SSE 文本流逐块 yield。agent 循环 / 工具 / 多轮编排全留在 AgentEngine。
//
// Gemma 模板 → messages：复用 PromptRuntimeProfile 的结构化 transcript，让 Foundation
//   Models / Remote ChatCompletions 走同一套 role 解析，而不是各自维护 parser。
//
// P0 取舍 (明确标记，P1 收敛)：
//   - 端点 /v1/chat/completions + stream；SSE 逐行解析 choices[].delta.content。
//   - 图片/音频：generateMultimodal 暂走纯文本 (忽略媒体 + 日志)，P1 接 vision content。
//   - Live：generateLive / enterLiveMode 暂不支持 (空流 / no-op)。
//   - 端点配置从 UserDefaults 读 (手填)，throwaway —— P2 被「自动发现 + 配对绑定」取代，
//     故意不进 ModelConfig，不污染正式配置层。

@Observable
final class RemoteInferenceService: InferenceService, @unchecked Sendable {

    // MARK: - Endpoint Config (P0 throwaway)

    static let endpointDefaultsKey = "PhoneClaw.remote.endpointURL"  // e.g. http://192.168.1.10:11434/v1
    static let modelNameDefaultsKey = "PhoneClaw.remote.modelName"   // e.g. gemma2:9b (Ollama tag)

    /// OpenAI 兼容网关 base (内部拼 /chat/completions、/models)。nil = 未配置。
    var baseURL: URL? {
        get {
            access(keyPath: \.baseURL)
            return withStateLock { _baseURL }
        }
        set {
            withMutation(keyPath: \.baseURL) {
                withStateLock { _baseURL = newValue }
            }
        }
    }
    /// 发给网关的 `model` 字段 (Ollama tag)，跟手机侧 descriptor.id 解耦。
    var remoteModelName: String {
        get {
            access(keyPath: \.remoteModelName)
            return withStateLock { _remoteModelName }
        }
        set {
            withMutation(keyPath: \.remoteModelName) {
                withStateLock { _remoteModelName = newValue }
            }
        }
    }
    /// 配对握手拿到的 token;非 nil 时所有请求带 `Authorization: Bearer`。
    var authToken: String? {
        get {
            access(keyPath: \.authToken)
            return withStateLock { _authToken }
        }
        set {
            withMutation(keyPath: \.authToken) {
                withStateLock { _authToken = newValue }
            }
        }
    }
    /// 注入的端点解析器: 给 modelID 返回 (绑定解析出的 url, token, 远程模型名)。
    /// AgentEngine 用它把"选中的远程模型"映射到对应 Mac;nil 则回退 UserDefaults (P0)。
    var endpointResolver: (@Sendable (String) async -> (url: URL, token: String?, modelName: String)?)? {
        get { withStateLock { _endpointResolver } }
        set { withStateLock { _endpointResolver = newValue } }
    }

    // MARK: - Observable State

    var isLoaded: Bool {
        access(keyPath: \.isLoaded)
        return withStateLock { _isLoaded }
    }
    var isLoading: Bool {
        access(keyPath: \.isLoading)
        return withStateLock { _isLoading }
    }
    var isGenerating: Bool {
        access(keyPath: \.isGenerating)
        return withStateLock { _isGenerating }
    }
    var statusMessage: String {
        get {
            access(keyPath: \.statusMessage)
            return withStateLock { _statusMessage }
        }
        set {
            withMutation(keyPath: \.statusMessage) {
                withStateLock { _statusMessage = newValue }
            }
        }
    }
    var stats: InferenceStats {
        access(keyPath: \.stats)
        return withStateLock { _stats }
    }

    // MARK: - Sampling

    var samplingTopK: Int {
        get {
            access(keyPath: \.samplingTopK)
            return withStateLock { _samplingTopK }
        }
        set {
            withMutation(keyPath: \.samplingTopK) {
                withStateLock { _samplingTopK = newValue }
            }
        }
    }
    var samplingTopP: Float {
        get {
            access(keyPath: \.samplingTopP)
            return withStateLock { _samplingTopP }
        }
        set {
            withMutation(keyPath: \.samplingTopP) {
                withStateLock { _samplingTopP = newValue }
            }
        }
    }
    var samplingTemperature: Float {
        get {
            access(keyPath: \.samplingTemperature)
            return withStateLock { _samplingTemperature }
        }
        set {
            withMutation(keyPath: \.samplingTemperature) {
                withStateLock { _samplingTemperature = newValue }
            }
        }
    }
    var maxOutputTokens: Int {
        get {
            access(keyPath: \.maxOutputTokens)
            return withStateLock { _maxOutputTokens }
        }
        set {
            withMutation(keyPath: \.maxOutputTokens) {
                withStateLock { _maxOutputTokens = newValue }
            }
        }
    }

    // MARK: - Internals

    @ObservationIgnored private let stateLock = NSLock()
    @ObservationIgnored private var _baseURL: URL?
    @ObservationIgnored private var _remoteModelName: String
    @ObservationIgnored private var _authToken: String?
    @ObservationIgnored private var _endpointResolver: (@Sendable (String) async -> (url: URL, token: String?, modelName: String)?)?
    @ObservationIgnored private var _isLoaded = false
    @ObservationIgnored private var _isLoading = false
    @ObservationIgnored private var _isGenerating = false
    @ObservationIgnored private var _statusMessage = ""
    @ObservationIgnored private var _stats = InferenceStats()
    @ObservationIgnored private var _samplingTopK = 64
    @ObservationIgnored private var _samplingTopP: Float = 0.95
    @ObservationIgnored private var _samplingTemperature: Float = 1.0
    @ObservationIgnored private var _maxOutputTokens = 1024
    @ObservationIgnored private var _streamTask: Task<Void, Never>?
    @ObservationIgnored private var _activeStreamID: UUID?
    @ObservationIgnored private var _loadGeneration: UInt64 = 0
    @ObservationIgnored private var _streamGeneration: UInt64 = 0
    @ObservationIgnored private let session: URLSession

    nonisolated private func withStateLock<T>(_ body: () -> T) -> T {
        stateLock.lock()
        defer { stateLock.unlock() }
        return body()
    }

    nonisolated private func currentLoadGeneration() -> UInt64 {
        withStateLock { _loadGeneration }
    }

    nonisolated private func isCurrentLoadGeneration(_ generation: UInt64) -> Bool {
        withStateLock { _loadGeneration == generation }
    }

    nonisolated private func currentStreamGeneration() -> UInt64 {
        withStateLock { _streamGeneration }
    }

    nonisolated private func isCurrentStreamGeneration(_ generation: UInt64) -> Bool {
        withStateLock { _streamGeneration == generation }
    }

    nonisolated private func isActiveStream(_ streamID: UUID) -> Bool {
        withStateLock { _activeStreamID == streamID }
    }

    private func setStatusMessage(_ message: String, ifLoadGeneration generation: UInt64) {
        guard isCurrentLoadGeneration(generation) else { return }
        withMutation(keyPath: \.statusMessage) {
            withStateLock {
                guard _loadGeneration == generation else { return }
                _statusMessage = message
            }
        }
    }

    private func commitResolvedEndpoint(
        baseURL newBaseURL: URL?,
        authToken newAuthToken: String?,
        modelName newModelName: String,
        ifLoadGeneration generation: UInt64
    ) -> (baseURL: URL?, authToken: String?, modelName: String)? {
        guard isCurrentLoadGeneration(generation), !Task.isCancelled else { return nil }
        return withMutation(keyPath: \.baseURL) {
            withMutation(keyPath: \.authToken) {
                withMutation(keyPath: \.remoteModelName) {
                    withStateLock { () -> (URL?, String?, String)? in
                        guard _loadGeneration == generation, !Task.isCancelled else { return nil }
                        _baseURL = newBaseURL
                        _authToken = newAuthToken
                        _remoteModelName = newModelName
                        return (_baseURL, _authToken, _remoteModelName)
                    }
                }
            }
        }
    }
    private static let defaultRemoteContextBudgetTokens = 8192

    // MARK: - Init

    init(
        baseURL: URL? = RemoteInferenceService.storedEndpoint(),
        remoteModelName: String = RemoteInferenceService.storedModelName(),
        authToken: String? = nil,
        urlSession: URLSession? = nil
    ) {
        self._baseURL = baseURL
        self._remoteModelName = remoteModelName
        self._authToken = authToken
        if let urlSession {
            self.session = urlSession
        } else {
            let cfg = URLSessionConfiguration.ephemeral
            // 这是"多久没收到新数据就超时"。对流式 LLM,危险窗口在**首 token 之前**:
            // 大模型(12B/云端 120B)prefill 一段长 prompt(agent 的总结/工具回合 prompt 可达数千字)
            // 再吐第一个 token,常 >30s。卡这里会让长 prompt 轮整轮无输出(本机 LiteRT 无此闸)。
            // 放宽到 180s 容忍 TTFT;开始流式后 token 间隔很小,不会误伤。整体仍有 resource 600s 兜底。
            cfg.timeoutIntervalForRequest = 180
            cfg.timeoutIntervalForResource = 600
            cfg.waitsForConnectivity = false
            self.session = URLSession(configuration: cfg)
        }
        self._stats.backend = "remote"
    }

    static func storedEndpoint() -> URL? {
        guard let s = UserDefaults.standard.string(forKey: endpointDefaultsKey),
              !s.isEmpty, let u = URL(string: s) else { return nil }
        return u
    }

    static func storedModelName() -> String {
        UserDefaults.standard.string(forKey: modelNameDefaultsKey) ?? ""
    }

    // MARK: - Lifecycle

    /// 远程模型没有「加载」概念 —— 刷新配置 + 确认网关可达即视为已加载。
    func load(modelID: String) async throws {
        let (generation, previousStreamTask) = withMutation(keyPath: \.isLoaded) {
            withMutation(keyPath: \.isLoading) {
                withMutation(keyPath: \.isGenerating) {
                    withStateLock { () -> (UInt64, Task<Void, Never>?) in
                        _loadGeneration &+= 1
                        _streamGeneration &+= 1
                        _isLoaded = false
                        _isLoading = true
                        _isGenerating = false
                        _activeStreamID = nil
                        let task = _streamTask
                        _streamTask = nil
                        return (_loadGeneration, task)
                    }
                }
            }
        }
        previousStreamTask?.cancel()
        defer {
            if isCurrentLoadGeneration(generation) {
                withMutation(keyPath: \.isLoading) {
                    withStateLock {
                        if _loadGeneration == generation {
                            _isLoading = false
                        }
                    }
                }
            }
        }

        // P0：用户可能刚在设置里改了地址 / 模型名，每次 load 重新取。
        // 优先用注入的 resolver (从绑定解析 endpoint/token/model);否则回退 UserDefaults (P0)。
        let targetSnapshot: (baseURL: URL?, authToken: String?, modelName: String)?
        if let resolver = endpointResolver {
            let resolved = await resolver(modelID)
            guard isCurrentLoadGeneration(generation), !Task.isCancelled else {
                throw CancellationError()
            }
            if let r = resolved {
                targetSnapshot = commitResolvedEndpoint(
                    baseURL: r.url,
                    authToken: r.token,
                    modelName: r.modelName,
                    ifLoadGeneration: generation
                )
            } else if modelID.hasPrefix("remote::") {
                // 已配置绑定解析器却无法解析目标 remote:: 模型时，清除陈旧端点避免静默串台到上一台 Mac。
                guard commitResolvedEndpoint(
                    baseURL: nil,
                    authToken: nil,
                    modelName: "",
                    ifLoadGeneration: generation
                ) != nil else {
                    throw CancellationError()
                }
                throw RemoteInferenceError.notConfigured
            } else {
                let fallback = withStateLock { () -> (URL?, String?, String) in
                    let url = RemoteInferenceService.storedEndpoint() ?? _baseURL
                    let name = _remoteModelName.isEmpty ? RemoteInferenceService.storedModelName() : _remoteModelName
                    return (url, _authToken, name)
                }
                targetSnapshot = commitResolvedEndpoint(
                    baseURL: fallback.0,
                    authToken: fallback.1,
                    modelName: fallback.2,
                    ifLoadGeneration: generation
                )
            }
        } else {
            let fallback = withStateLock { () -> (URL?, String?, String) in
                let url = RemoteInferenceService.storedEndpoint() ?? _baseURL
                let name = _remoteModelName.isEmpty ? RemoteInferenceService.storedModelName() : _remoteModelName
                return (url, _authToken, name)
            }
            targetSnapshot = commitResolvedEndpoint(
                baseURL: fallback.0,
                authToken: fallback.1,
                modelName: fallback.2,
                ifLoadGeneration: generation
            )
        }

        guard let targetSnapshot else {
            throw CancellationError()
        }
        guard let resolvedBaseURL = targetSnapshot.baseURL else {
            throw RemoteInferenceError.notConfigured
        }
        let resolvedAuthToken = targetSnapshot.authToken
        let resolvedModelName = targetSnapshot.modelName

        setStatusMessage(
            tr("正在连接 Mac · \(resolvedModelName)", "Connecting to Mac · \(resolvedModelName)", "Mac に接続中 · \(resolvedModelName)"),
            ifLoadGeneration: generation
        )
        try await pingReachable(resolvedBaseURL, authToken: resolvedAuthToken, generation: generation)
        guard isCurrentLoadGeneration(generation), !Task.isCancelled else {
            throw CancellationError()
        }
        try await prepareRemoteModelIfSupported(
            resolvedBaseURL,
            authToken: resolvedAuthToken,
            modelName: resolvedModelName,
            generation: generation
        )
        guard isCurrentLoadGeneration(generation), !Task.isCancelled else {
            throw CancellationError()
        }
        let finalized = withMutation(keyPath: \.isLoaded) {
            withMutation(keyPath: \.statusMessage) {
                withStateLock { () -> Bool in
                    guard _loadGeneration == generation, !Task.isCancelled else {
                        return false
                    }
                    _isLoaded = true
                    _statusMessage = tr("已连接 Mac · \(resolvedModelName)", "Connected to Mac · \(resolvedModelName)", "Mac に接続済み · \(resolvedModelName)")
                    return true
                }
            }
        }
        guard finalized else {
            throw CancellationError()
        }
        PCLog.debug("[Remote] loaded \(resolvedBaseURL.absoluteString) model=\(resolvedModelName)")
    }

    func unload() {
        let taskToCancel = withMutation(keyPath: \.isLoading) {
            withMutation(keyPath: \.isGenerating) {
                withMutation(keyPath: \.isLoaded) {
                    withMutation(keyPath: \.statusMessage) {
                        withStateLock { () -> Task<Void, Never>? in
                            _loadGeneration &+= 1
                            _streamGeneration &+= 1
                            _isLoading = false
                            _isGenerating = false
                            _isLoaded = false
                            _statusMessage = ""
                            _activeStreamID = nil
                            let task = _streamTask
                            _streamTask = nil
                            return task
                        }
                    }
                }
            }
        }
        taskToCancel?.cancel()
    }

    func unloadAsync() async {
        let (unloadGeneration, taskToCancel) = withMutation(keyPath: \.isGenerating) {
            withStateLock { () -> (UInt64, Task<Void, Never>?) in
                _loadGeneration &+= 1
                _streamGeneration &+= 1
                _isGenerating = false
                _activeStreamID = nil
                let task = _streamTask
                _streamTask = nil
                return (_loadGeneration, task)
            }
        }
        taskToCancel?.cancel()
        await taskToCancel?.value
        guard isCurrentLoadGeneration(unloadGeneration) else { return }
        withMutation(keyPath: \.isLoading) {
            withMutation(keyPath: \.isGenerating) {
                withMutation(keyPath: \.isLoaded) {
                    withMutation(keyPath: \.statusMessage) {
                        withStateLock {
                            guard _loadGeneration == unloadGeneration else { return }
                            _isLoading = false
                            _isGenerating = false
                            _isLoaded = false
                            _statusMessage = ""
                        }
                    }
                }
            }
        }
    }

    func cancel() {
        let (taskToCancel, shouldClearImmediately) = withStateLock { () -> (Task<Void, Never>?, Bool) in
            _streamGeneration &+= 1
            let task = _streamTask
            if task == nil {
                _activeStreamID = nil
                return (nil, true)
            }
            // Keep `_isGenerating == true` and `_activeStreamID` intact until the cancelling task
            // finishes and calls `finalizeGenerationMetrics()`, preserving coordinator drain protection.
            return (task, false)
        }
        if shouldClearImmediately {
            withMutation(keyPath: \.isGenerating) {
                withStateLock {
                    if _activeStreamID == nil {
                        _isGenerating = false
                    }
                }
            }
        }
        taskToCancel?.cancel()
    }

    // Live：P0 不支持远程 Live。enter / exit 走 no-op (不抛，免得切模型时炸)。
    func enterLiveMode(systemPrompt: String?) async throws { /* P0: no-op */ }
    func exitLiveMode() async { /* P0: no-op */ }

    // MARK: - Generation

    func generate(prompt: String) -> AsyncThrowingStream<String, Error> {
        streamChat(messages: Self.gatewayChatMessages(
            from: prompt,
            maxInputTokens: maxInputTokensForCurrentRequest()
        ))
    }

    func generateRaw(text: String, images: [CIImage]) -> AsyncThrowingStream<String, Error> {
        if !images.isEmpty {
            PCLog.debug("[Remote] generateRaw: \(images.count) image(s) ignored (P0 text-only)")
        }
        return streamChat(messages: Self.gatewayChatMessages(
            from: text,
            maxInputTokens: maxInputTokensForCurrentRequest()
        ))
    }

    func generateMultimodal(
        images: [CIImage],
        audios: [AudioInput],
        prompt: String,
        systemPrompt: String
    ) -> AsyncThrowingStream<String, Error> {
        // P0：忽略图/音，只走文本。P1 接 OpenAI vision content (base64 data URL)。
        if !images.isEmpty || !audios.isEmpty {
            PCLog.debug("[Remote] generateMultimodal: \(images.count) img / \(audios.count) audio ignored (P0 text-only)")
        }
        let profile = PromptRuntimeProfile(instructions: systemPrompt, prompt: prompt)
        let messages = profile
            .applyingTokenBudget(maxInputTokens: maxInputTokensForCurrentRequest())
            .chatCompletionMessages()
            .map { GatewayChatMessage(role: $0.role, content: $0.content) }
        return streamChat(messages: messages)
    }

    func generateLive(
        prompt: String,
        images: [CIImage],
        audios: [AudioInput]
    ) -> AsyncThrowingStream<String, Error> {
        // P0：远程 Live 未支持 —— 返回空流 (立即 finish)，不让上层卡住。
        AsyncThrowingStream { $0.finish() }
    }

    // MARK: - Streaming Core

    private actor LazyStreamDriver {
        private var iterator: AsyncThrowingStream<String, Error>.AsyncIterator?
        private let makeStream: @Sendable () -> AsyncThrowingStream<String, Error>

        init(makeStream: @escaping @Sendable () -> AsyncThrowingStream<String, Error>) {
            self.makeStream = makeStream
        }

        func next() async throws -> String? {
            if iterator == nil, Task.isCancelled {
                throw CancellationError()
            }
            var iter: AsyncThrowingStream<String, Error>.AsyncIterator
            if let existing = iterator {
                iter = existing
                iterator = nil
            } else {
                iter = makeStream().makeAsyncIterator()
            }
            defer { iterator = iter }
            return try await iter.next()
        }
    }

    private func streamChat(messages: [GatewayChatMessage]) -> AsyncThrowingStream<String, Error> {
        let streamGeneration = currentStreamGeneration()
        let streamID = UUID()
        let driver = LazyStreamDriver { [weak self] in
            self?.makeEagerStreamChat(
                messages: messages,
                streamGeneration: streamGeneration,
                streamID: streamID
            ) ?? AsyncThrowingStream { $0.finish() }
        }
        return AsyncThrowingStream {
            try await driver.next()
        }
    }

    private func makeEagerStreamChat(
        messages: [GatewayChatMessage],
        streamGeneration: UInt64,
        streamID: UUID
    ) -> AsyncThrowingStream<String, Error> {
        return AsyncThrowingStream { continuation in
            let registration = self.withStateLock { () -> (accepted: Bool, supersededTask: Task<Void, Never>?) in
                guard self._streamGeneration == streamGeneration else {
                    return (false, nil)
                }
                let previous = self._streamTask
                self._streamTask = nil
                self._activeStreamID = streamID
                return (true, previous)
            }
            registration.supersededTask?.cancel()
            guard registration.accepted else {
                continuation.finish(throwing: CancellationError())
                return
            }

            let task = Task { [weak self] in
                guard let self else { continuation.finish(); return }

                enum StartCheck {
                    case cancelled
                    case notConfigured
                    case ready(
                        baseURL: URL,
                        authToken: String?,
                        modelName: String,
                        temperature: Float,
                        topP: Float,
                        maxTokens: Int
                    )
                }

                let startCheck = self.withMutation(keyPath: \.isGenerating) {
                    self.withStateLock { () -> StartCheck in
                        guard self._streamGeneration == streamGeneration,
                              self._activeStreamID == streamID,
                              !Task.isCancelled else {
                            return .cancelled
                        }
                        guard let baseURL = self._baseURL else {
                            self._activeStreamID = nil
                            self._streamTask = nil
                            self._isGenerating = false
                            return .notConfigured
                        }
                        self._isGenerating = true
                        return .ready(
                            baseURL: baseURL,
                            authToken: self._authToken,
                            modelName: self._remoteModelName,
                            temperature: self._samplingTemperature,
                            topP: self._samplingTopP,
                            maxTokens: self._maxOutputTokens
                        )
                    }
                }

                guard case .ready(
                    let baseURL,
                    let authToken,
                    let modelName,
                    let temperature,
                    let topP,
                    let maxTokens
                ) = startCheck else {
                    if case .notConfigured = startCheck {
                        continuation.finish(throwing: RemoteInferenceError.notConfigured)
                    } else {
                        self.withMutation(keyPath: \.isGenerating) {
                            self.withStateLock {
                                if self._activeStreamID == streamID {
                                    self._activeStreamID = nil
                                    self._streamTask = nil
                                    self._isGenerating = false
                                }
                            }
                        }
                        continuation.finish(throwing: CancellationError())
                    }
                    return
                }

                let startTime = CFAbsoluteTimeGetCurrent()
                var ttftMs: Double?
                var chunkCount = 0

                func finalizeGenerationMetrics() {
                    let elapsed = CFAbsoluteTimeGetCurrent() - startTime
                    guard self.isActiveStream(streamID) else { return }
                    self.withMutation(keyPath: \.isGenerating) {
                        self.withMutation(keyPath: \.stats) {
                            self.withStateLock {
                                guard self._activeStreamID == streamID else { return }
                                self._activeStreamID = nil
                                self._streamTask = nil
                                self._isGenerating = false
                                self._stats.ttftMs = ttftMs ?? 0
                                self._stats.totalChunks = chunkCount
                                self._stats.chunksPerSec = (elapsed > 0 && chunkCount > 0) ? Double(chunkCount) / elapsed : 0
                            }
                        }
                    }
                }

                do {
                    var req = URLRequest(url: baseURL.appendingPathComponent("chat/completions"))
                    req.httpMethod = "POST"
                    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                    req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
                    if let token = authToken {
                        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
                    }
                    let body = GatewayChatCompletionRequest(
                        model: modelName,
                        messages: messages,
                        stream: true,
                        streamOptions: nil,
                        temperature: Double(temperature),
                        topP: Double(topP),
                        maxTokens: maxTokens
                    )
                    req.httpBody = try JSONEncoder().encode(body)

                    guard self.isCurrentStreamGeneration(streamGeneration),
                          self.isActiveStream(streamID),
                          !Task.isCancelled else {
                        finalizeGenerationMetrics()
                        continuation.finish(throwing: CancellationError())
                        return
                    }

                    let (bytes, response) = try await self.session.bytes(for: req)
                    guard let http = response as? HTTPURLResponse else {
                        throw RemoteInferenceError.unreachable
                    }
                    guard (200..<300).contains(http.statusCode) else {
                        throw RemoteInferenceError.httpStatus(http.statusCode)
                    }

                    // SSE：每行 "data: {json}"，[DONE] 收尾。只取 choices[0].delta.content。
                    let decoder = JSONDecoder()
                    var cancelledMidStream = false
                    for try await line in bytes.lines {
                        if Task.isCancelled || !self.isCurrentStreamGeneration(streamGeneration) || !self.isActiveStream(streamID) {
                            cancelledMidStream = true
                            break
                        }
                        guard line.hasPrefix("data:") else { continue }
                        let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
                        if payload.isEmpty { continue }
                        if payload == "[DONE]" { break }
                        guard let data = payload.data(using: .utf8),
                              let chunk = try? decoder.decode(GatewayChatCompletionChunk.self, from: data) else { continue }
                        let content = chunk.primaryDeltaContent
                        guard !content.isEmpty else { continue }
                        if ttftMs == nil { ttftMs = (CFAbsoluteTimeGetCurrent() - startTime) * 1000 }
                        chunkCount += 1
                        continuation.yield(content)
                    }
                    let wasCancelledAfterLoop = cancelledMidStream
                        || Task.isCancelled
                        || !self.isCurrentStreamGeneration(streamGeneration)
                        || !self.isActiveStream(streamID)
                    // 先完成指标与 isGenerating 状态复位，再结束流，避免调用方刚退出 for-await 读到陈旧状态。
                    finalizeGenerationMetrics()
                    if wasCancelledAfterLoop {
                        continuation.finish(throwing: CancellationError())
                    } else {
                        continuation.finish()
                    }
                } catch {
                    let wasCancelledOrSuperseded = Task.isCancelled
                        || error is CancellationError
                        || !self.isCurrentStreamGeneration(streamGeneration)
                        || !self.isActiveStream(streamID)
                    finalizeGenerationMetrics()
                    if wasCancelledOrSuperseded {
                        continuation.finish(throwing: CancellationError())
                    } else {
                        continuation.finish(throwing: error)
                    }
                }
            }

            // 同步登记 streamTask，并与代际号 / streamID 共同关闭 cancel 竞态窗口与任务已完成后的滞后覆盖。
            let shouldCancelImmediately = self.withStateLock { () -> Bool in
                if self._streamGeneration == streamGeneration, self._activeStreamID == streamID {
                    self._streamTask = task
                    return false
                }
                return true
            }
            if shouldCancelImmediately {
                task.cancel()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    // MARK: - Reachability

    private func pingReachable(_ base: URL, authToken: String?, generation: UInt64) async throws {
        var req = URLRequest(url: base.appendingPathComponent("models"))
        req.httpMethod = "GET"
        req.timeoutInterval = 6
        if let authToken { req.setValue("Bearer \(authToken)", forHTTPHeaderField: "Authorization") }
        do {
            let (_, response) = try await session.data(for: req)
            // 2xx 理想；4xx 也算「连得上」(可能 /models 需要 auth)，真正生成时再暴露。
            guard let http = response as? HTTPURLResponse, http.statusCode < 500 else {
                throw RemoteInferenceError.unreachable
            }
        } catch let e as RemoteInferenceError {
            throw e
        } catch is CancellationError {
            throw CancellationError()
        } catch let urlError as URLError where urlError.code == .cancelled {
            throw CancellationError()
        } catch {
            if Task.isCancelled || !isCurrentLoadGeneration(generation) {
                throw CancellationError()
            }
            throw RemoteInferenceError.unreachable
        }
    }

    private func prepareRemoteModelIfSupported(
        _ base: URL,
        authToken: String?,
        modelName: String,
        generation: UInt64
    ) async throws {
        let cleanModel = modelName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanModel.isEmpty else { return }

        setStatusMessage(
            tr("正在请求 Mac 加载模型 · \(cleanModel)", "Asking Mac to load · \(cleanModel)", "Mac にモデル読込を要求中 · \(cleanModel)"),
            ifLoadGeneration: generation
        )

        var req = URLRequest(url: base
            .appendingPathComponent("model")
            .appendingPathComponent("prepare"))
        req.httpMethod = "POST"
        req.timeoutInterval = 300
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let authToken { req.setValue("Bearer \(authToken)", forHTTPHeaderField: "Authorization") }
        req.httpBody = try JSONEncoder().encode(GatewayModelPrepareRequest(model: cleanModel))

        do {
            let (data, response) = try await session.data(for: req)
            guard isCurrentLoadGeneration(generation), !Task.isCancelled else {
                throw CancellationError()
            }
            guard let http = response as? HTTPURLResponse else {
                throw RemoteInferenceError.unreachable
            }
            switch http.statusCode {
            case 200..<300:
                let status = Self.prepareStatus(from: data)
                if status == "loaded" {
                    setStatusMessage(
                        tr("Mac 已加载模型 · \(cleanModel)", "Mac loaded · \(cleanModel)", "Mac が読込済み · \(cleanModel)"),
                        ifLoadGeneration: generation
                    )
                } else {
                    PCLog.debug("[Remote] prepare \(cleanModel) status=\(status ?? "unknown")")
                }
            case 404, 405:
                // 兼容旧的手填 OpenAI-compatible endpoint:没有 PhoneClaw prepare 端点也能继续使用。
                PCLog.debug("[Remote] prepare endpoint unavailable (\(http.statusCode)); continuing without preload")
            default:
                throw RemoteInferenceError.httpStatus(http.statusCode)
            }
        } catch let e as RemoteInferenceError {
            throw e
        } catch is CancellationError {
            throw CancellationError()
        } catch let urlError as URLError where urlError.code == .cancelled {
            throw CancellationError()
        } catch {
            if Task.isCancelled || !isCurrentLoadGeneration(generation) {
                throw CancellationError()
            }
            throw RemoteInferenceError.unreachable
        }
    }

    private static func prepareStatus(from data: Data) -> String? {
        if let decoded = try? JSONDecoder().decode(GatewayModelPrepareResponse.self, from: data) {
            return decoded.status
        }
        return (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["status"] as? String
    }

    // MARK: - Prompt profile → OpenAI messages
    //
    // `PromptRuntimeProfile` is the compatibility bridge shared with the iOS 27
    // Foundation Models adapter. Remote keeps native tool calling disabled at the
    // gateway boundary; PhoneClaw's text tool protocol still drives execution.
    private func maxInputTokensForCurrentRequest() -> Int {
        max(512, Self.defaultRemoteContextBudgetTokens - max(256, maxOutputTokens))
    }

    private static func gatewayChatMessages(
        from prompt: String,
        maxInputTokens: Int? = nil
    ) -> [GatewayChatMessage] {
        chatCompletionMessages(from: prompt, maxInputTokens: maxInputTokens)
            .compactMap { dict in
                guard let role = dict["role"], let content = dict["content"] else { return nil }
                return GatewayChatMessage(role: role, content: content)
            }
    }

    static func chatCompletionMessages(
        from prompt: String,
        maxInputTokens: Int? = nil
    ) -> [[String: String]] {
        let profile = PromptRuntimeProfile.fromGemmaPrompt(
            prompt,
            includeSystemTurnsInPrompt: false
        )
        let boundedProfile = maxInputTokens.map {
            profile.applyingTokenBudget(maxInputTokens: $0)
        } ?? profile

        return boundedProfile
            .chatCompletionMessages()
            .map(\.dictionary)
    }
}

// MARK: - Errors

enum RemoteInferenceError: LocalizedError {
    case notConfigured
    case unreachable
    case httpStatus(Int)

    var errorDescription: String? {
        switch self {
        case .notConfigured:
            return tr("未配置 Mac 推理地址，请在设置里填写。",
                      "Mac inference endpoint not configured. Set it in Settings.",
                      "Mac 推論のアドレスが未設定です。設定で入力してください。")
        case .unreachable:
            return tr("连不上 Mac 推理服务，确认在同一局域网且服务已开启。",
                      "Can't reach the Mac inference service — check you're on the same LAN and it's running.",
                      "Mac 推論サービスに接続できません。同じLANにいて、サービスが起動しているか確認してください。")
        case .httpStatus(let code):
            return tr("Mac 推理返回错误 (HTTP \(code))。",
                      "Mac inference returned an error (HTTP \(code)).",
                      "Mac 推論がエラーを返しました (HTTP \(code))。")
        }
    }
}

// 仅在包含 iOS 27 / macOS 27 第二代 FoundationModels（模块版本 >= 2.0，Swift >= 6.4）的 SDK 下编译实验桥接；
// 标准 Xcode 26 SDK 中 canImport(FoundationModels) 为真但尚无 LanguageModelExecutor 等符号，跳过编译以消除阻断。
#if canImport(FoundationModels, _version: 2.0) && canImport(CoreAI)
@available(iOS 27.0, macOS 27.0, *)
struct ChatCompletionsLanguageModel: LanguageModel, Sendable {
    typealias Executor = ChatCompletionsLanguageModelExecutor

    let baseURL: URL
    let modelName: String
    let authToken: String?

    var capabilities: LanguageModelCapabilities {
        LanguageModelCapabilities(capabilities: [])
    }

    var executorConfiguration: ChatCompletionsLanguageModelExecutor.Configuration {
        ChatCompletionsLanguageModelExecutor.Configuration(
            baseURL: baseURL,
            modelName: modelName,
            authToken: authToken
        )
    }
}

@available(iOS 27.0, macOS 27.0, *)
struct ChatCompletionsLanguageModelExecutor: LanguageModelExecutor {
    struct Configuration: Hashable, Sendable {
        let baseURL: URL
        let modelName: String
        let authToken: String?
    }

    typealias Model = ChatCompletionsLanguageModel

    let configuration: Configuration

    init(configuration: Configuration) {
        self.configuration = configuration
    }

    func prewarm(model: ChatCompletionsLanguageModel, transcript: Transcript) {
        // Remote OpenAI-compatible gateways have no local cache to prewarm.
    }

    nonisolated func respond(
        to request: LanguageModelExecutorGenerationRequest,
        model: ChatCompletionsLanguageModel,
        streamingInto channel: LanguageModelExecutorGenerationChannel
    ) async throws {
        var urlRequest = URLRequest(url: model.baseURL.appendingPathComponent("chat/completions"))
        urlRequest.httpMethod = "POST"
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlRequest.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        if let authToken = model.authToken {
            urlRequest.setValue("Bearer \(authToken)", forHTTPHeaderField: "Authorization")
        }

        let rawMessages = Self.chatCompletionMessages(from: request.transcript)
        let messages = rawMessages.compactMap { dict -> GatewayChatMessage? in
            guard let role = dict["role"], let content = dict["content"] else { return nil }
            return GatewayChatMessage(role: role, content: content)
        }
        let body = GatewayChatCompletionRequest(
            model: model.modelName,
            messages: messages,
            stream: true,
            streamOptions: GatewayStreamOptions(includeUsage: true),
            temperature: request.generationOptions.temperature ?? 1.0,
            topP: nil,
            maxTokens: request.generationOptions.maximumResponseTokens ?? 1024
        )
        urlRequest.httpBody = try JSONEncoder().encode(body)

        let (bytes, response) = try await URLSession.shared.bytes(for: urlRequest)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let code = (response as? HTTPURLResponse)?.statusCode ?? -1
            throw ChatCompletionsLanguageModelError.httpStatus(code)
        }

        let decoder = JSONDecoder()
        for try await line in bytes.lines {
            guard line.hasPrefix("data:") else { continue }
            let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
            if payload.isEmpty { continue }
            if payload == "[DONE]" { break }
            guard let data = payload.data(using: .utf8),
                  let chunk = try? decoder.decode(GatewayChatCompletionChunk.self, from: data) else {
                continue
            }

            let content = chunk.primaryDeltaContent
            if !content.isEmpty {
                await channel.send(.response(action: .appendText(
                    content,
                    tokenCount: PromptTokenEstimator.estimate(content)
                )))
            }

            if let usage = chunk.usage {
                await channel.send(.response(action: .updateUsage(
                    input: .init(
                        totalTokenCount: usage.promptTokens,
                        cachedTokenCount: 0
                    ),
                    output: .init(
                        totalTokenCount: usage.completionTokens,
                        reasoningTokenCount: 0
                    )
                )))
            }
        }
    }

    private static func chatCompletionMessages(from transcript: Transcript) -> [[String: String]] {
        var messages: [[String: String]] = []
        for entry in transcript {
            switch entry {
            case .instructions(let instructions):
                appendMessage(role: "system", segments: instructions.segments, to: &messages)
            case .prompt(let prompt):
                appendMessage(role: "user", segments: prompt.segments, to: &messages)
            case .response(let response):
                appendMessage(role: "assistant", segments: response.segments, to: &messages)
            case .toolOutput(let output):
                appendMessage(role: "user", segments: output.segments, to: &messages)
            case .toolCalls(let calls):
                let content = calls.map { call in
                    RuntimeToolCall(
                        name: call.toolName,
                        arguments: FoundationModelsGeneratedContentBridge.dictionary(from: call.arguments),
                        source: .nativeToolCall,
                        callID: call.id,
                        rawPayload: call.arguments.jsonString
                    ).textProtocolEnvelope
                }.joined(separator: "\n")
                appendMessage(role: "assistant", content: content, to: &messages)
            case .reasoning:
                continue
            @unknown default:
                continue
            }
        }
        return messages.isEmpty ? [["role": "user", "content": ""]] : messages
    }

    private static func appendMessage(
        role: String,
        segments: [Transcript.Segment],
        to messages: inout [[String: String]]
    ) {
        let content = segments.map(segmentText).joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        appendMessage(role: role, content: content, to: &messages)
    }

    private static func appendMessage(
        role: String,
        content: String,
        to messages: inout [[String: String]]
    ) {
        guard !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        messages.append(["role": role, "content": content])
    }

    private static func segmentText(_ segment: Transcript.Segment) -> String {
        switch segment {
        case .text(let text):
            return text.content
        case .structure(let structure):
            return structure.content.jsonString
        case .attachment(let attachment):
            return attachment.description
        case .custom(let custom):
            return custom.description
        @unknown default:
            return segment.description
        }
    }
}

@available(iOS 27.0, macOS 27.0, *)
private enum FoundationModelsGeneratedContentBridge {
    static func dictionary(from content: GeneratedContent) -> [String: Any] {
        guard let data = content.jsonString.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return [:]
        }
        return object
    }
}

enum ChatCompletionsLanguageModelError: LocalizedError {
    case httpStatus(Int)

    var errorDescription: String? {
        switch self {
        case .httpStatus(let code):
            return "Chat Completions gateway returned HTTP \(code)."
        }
    }
}
#endif
