import Foundation
import CoreImage
import PhoneClawCore

#if canImport(FoundationModels, _version: 2.0) && canImport(CoreAI)
import FoundationModels

@available(iOS 27.0, macOS 27.0, *)
@Observable
final class FoundationModelsInferenceService: InferenceService {
    private(set) var isLoaded = false
    private(set) var isLoading = false
    private(set) var isGenerating = false
    var statusMessage = ""
    private(set) var stats = InferenceStats()

    var samplingTopK: Int = 64
    var samplingTopP: Float = 0.95
    var samplingTemperature: Float = 0.7
    var maxOutputTokens: Int = 1024

    var activeCapabilities: ModelCapabilities? {
        ModelCapabilities(
            supportsVision: false,
            supportsAudio: false,
            supportsLive: true,
            supportsStructuredPlanning: true,
            supportsThinking: false,
            supportsPersistentSession: true,
            supportsSessionSnapshot: false,
            safeContextBudgetTokens: 4096,
            defaultReservedOutputTokens: 700
        )
    }

    @ObservationIgnored private let stateLock = NSLock()
    @ObservationIgnored private var session: LanguageModelSession?
    @ObservationIgnored private var liveSession: LanguageModelSession?
    @ObservationIgnored private var streamTask: Task<Void, Never>?
    @ObservationIgnored private var activeStreamID: UUID?
    @ObservationIgnored private var cancelledStreamIDs: Set<UUID> = []
    @ObservationIgnored private var loadedModelID: String?
    @ObservationIgnored private var liveSystemPrompt: String?
    @ObservationIgnored private var profileSessionCache: [String: LanguageModelSession] = [:]

    init() {
        stats.backend = "foundation-models"
        statusMessage = tr("等待 Apple Foundation Models", "Waiting for Apple Foundation Models", "Apple Foundation Models 待機中")
    }

    func load(modelID: String) async throws {
        guard modelID == FoundationModelsCatalog.systemModelID else {
            throw FoundationModelsInferenceError.unsupportedModel(modelID)
        }

        isLoading = true
        defer { isLoading = false }

        let model = SystemLanguageModel.default
        guard case .available = model.availability else {
            throw FoundationModelsInferenceError.unavailable(Self.availabilityDescription(model.availability))
        }

        statusMessage = tr("正在准备 Apple Foundation Models", "Preparing Apple Foundation Models", "Apple Foundation Models 準備中")
        let start = CFAbsoluteTimeGetCurrent()
        let prepared = makeSession(instructions: Self.defaultInstructions)
        prepared.prewarm()

        session = prepared
        loadedModelID = modelID
        isLoaded = true
        stats.loadTimeMs = (CFAbsoluteTimeGetCurrent() - start) * 1000
        statusMessage = tr("Apple Foundation Models 已就绪", "Apple Foundation Models ready", "Apple Foundation Models 準備完了")
    }

    func unload() {
        let existingTask = stateLock.withLock { () -> Task<Void, Never>? in
            if let activeID = activeStreamID {
                cancelledStreamIDs.insert(activeID)
            }
            let task = streamTask
            streamTask = nil
            activeStreamID = nil
            return task
        }
        existingTask?.cancel()
        session = nil
        liveSession = nil
        profileSessionCache.removeAll(keepingCapacity: false)
        loadedModelID = nil
        isLoaded = false
        isGenerating = false
        statusMessage = ""
    }

    func cancel() {
        let (existingTask, shouldClearImmediately) = stateLock.withLock { () -> (Task<Void, Never>?, Bool) in
            if let activeID = activeStreamID {
                cancelledStreamIDs.insert(activeID)
            }
            let task = streamTask
            if task == nil {
                activeStreamID = nil
                return (nil, true)
            }
            return (task, false)
        }
        existingTask?.cancel()
        // Only clear `isGenerating` immediately if no stream task is actively running;
        // otherwise let the exiting stream task clear `isGenerating = false` right before finishing
        // so `ModelRuntimeCoordinator` observes `needsStreamWait == true` until drain completes.
        if shouldClearImmediately {
            isGenerating = false
        }
    }

    func enterLiveMode(systemPrompt: String?) async throws {
        guard isLoaded else {
            throw ModelBackendError.modelNotLoaded
        }
        let model = SystemLanguageModel.default
        guard case .available = model.availability else {
            throw FoundationModelsInferenceError.unavailable(Self.availabilityDescription(model.availability))
        }
        liveSystemPrompt = systemPrompt
        liveSession = makeSession(instructions: Self.liveInstructions(systemPrompt))
        liveSession?.prewarm()
    }

    func exitLiveMode() async {
        liveSession = nil
        liveSystemPrompt = nil
    }

    func generate(prompt: String) -> AsyncThrowingStream<String, Error> {
        generate(prompt: prompt, runtimeToolScope: RuntimeToolScope())
    }

    func generate(prompt: String, runtimeToolScope: RuntimeToolScope) -> AsyncThrowingStream<String, Error> {
        streamProfile(
            Self.runtimeProfile(fromGemmaPrompt: prompt),
            using: session,
            runtimeToolScope: runtimeToolScope
        )
    }

    func generateRaw(text: String, images: [CIImage]) -> AsyncThrowingStream<String, Error> {
        if !images.isEmpty {
            PCLog.debug("[FoundationModels] generateRaw ignores \(images.count) image(s); text-only adapter")
        }
        return streamProfile(Self.runtimeProfile(fromGemmaPrompt: text), using: session)
    }

    func generateMultimodal(
        images: [CIImage],
        audios: [AudioInput],
        prompt: String,
        systemPrompt: String
    ) -> AsyncThrowingStream<String, Error> {
        if !images.isEmpty || !audios.isEmpty {
            PCLog.debug("[FoundationModels] generateMultimodal ignores \(images.count) image(s) / \(audios.count) audio input(s); text-only adapter")
        }
        return streamProfile(
            PromptRuntimeProfile(
                instructions: Self.instructions(adding: systemPrompt),
                prompt: "User:\n\(prompt)"
            ),
            using: session
        )
    }

    func generateLive(
        prompt: String,
        images: [CIImage],
        audios: [AudioInput]
    ) -> AsyncThrowingStream<String, Error> {
        if !images.isEmpty || !audios.isEmpty {
            PCLog.debug("[FoundationModels] generateLive ignores \(images.count) image(s) / \(audios.count) audio input(s); text-only adapter")
        }
        if liveSession == nil {
            liveSession = makeSession(instructions: Self.liveInstructions(liveSystemPrompt))
            liveSession?.prewarm()
        }
        return streamText(prompt: prompt, using: liveSession)
    }

    private func streamProfile(
        _ profile: PromptRuntimeProfile,
        using sourceSession: LanguageModelSession?,
        runtimeToolScope: RuntimeToolScope = RuntimeToolScope()
    ) -> AsyncThrowingStream<String, Error> {
        guard isLoaded, sourceSession != nil else {
            return AsyncThrowingStream { $0.finish(throwing: ModelBackendError.modelNotLoaded) }
        }

        let boundedProfile = profile.applyingTokenBudget(
            maxInputTokens: Self.maxInputTokens(
                safeContextTokens: activeCapabilities?.safeContextBudgetTokens,
                reservedOutputTokens: maxOutputTokens
            )
        )
        let requestSession = requestSession(
            for: boundedProfile,
            fallback: sourceSession,
            runtimeToolScope: runtimeToolScope
        )
        return streamText(
            prompt: boundedProfile.prompt,
            using: requestSession.session,
            toolCallingMode: requestSession.toolCallingMode,
            nativeToolBridge: requestSession.nativeToolBridge
        )
    }

    private func streamText(
        prompt: String,
        using sourceSession: LanguageModelSession?,
        toolCallingMode: GenerationOptions.ToolCallingMode = .disallowed,
        nativeToolBridge: FoundationModelsNativeToolBridge? = nil
    ) -> AsyncThrowingStream<String, Error> {
        guard isLoaded, let sourceSession else {
            return AsyncThrowingStream { $0.finish(throwing: ModelBackendError.modelNotLoaded) }
        }

        let streamID = UUID()
        let supersededTask = stateLock.withLock { () -> Task<Void, Never>? in
            if let previousID = activeStreamID {
                cancelledStreamIDs.insert(previousID)
            }
            let previousTask = streamTask
            activeStreamID = streamID
            streamTask = nil
            return previousTask
        }
        supersededTask?.cancel()
        isGenerating = true

        return AsyncThrowingStream { continuation in
            let task = Task { [weak self] in
                guard let self else {
                    continuation.finish(throwing: CancellationError())
                    return
                }

                let start = CFAbsoluteTimeGetCurrent()
                var firstChunkTime: Double?
                var chunkCount = 0
                var emitted = ""
                var terminalError: Error?
                var wasCancelled = false

                func isStreamCancelledLocked() -> Bool {
                    self.stateLock.withLock {
                        self.cancelledStreamIDs.contains(streamID) || self.activeStreamID != streamID
                    }
                }

                nativeToolBridge?.attach(continuation)
                do {
                    if Task.isCancelled || isStreamCancelledLocked() {
                        wasCancelled = true
                    } else {
                        let stream = sourceSession.streamResponse(
                            to: prompt,
                            options: GenerationOptions(
                                samplingMode: samplingMode,
                                temperature: Double(self.samplingTemperature),
                                maximumResponseTokens: self.maxOutputTokens,
                                toolCallingMode: toolCallingMode
                            ),
                            contextOptions: ContextOptions(includeSchemaInPrompt: false),
                            metadata: [
                                "phoneclaw_component": "inference_service",
                                "phoneclaw_backend": "foundation_models"
                            ]
                        )

                        for try await snapshot in stream {
                            if Task.isCancelled || isStreamCancelledLocked() {
                                wasCancelled = true
                                break
                            }
                            let next = snapshot.content
                            guard next.hasPrefix(emitted) else {
                                // Consumers expect append-only deltas, so do not replay a revised snapshot.
                                emitted = next
                                continue
                            }
                            let suffix = String(next.dropFirst(emitted.count))
                            emitted = next
                            guard !suffix.isEmpty else { continue }
                            if firstChunkTime == nil {
                                firstChunkTime = (CFAbsoluteTimeGetCurrent() - start) * 1000
                            }
                            chunkCount += 1
                            continuation.yield(suffix)
                        }
                    }
                } catch {
                    if Task.isCancelled || error is CancellationError || isStreamCancelledLocked() {
                        wasCancelled = true
                    } else {
                        terminalError = error
                    }
                }

                let elapsed = CFAbsoluteTimeGetCurrent() - start
                nativeToolBridge?.detach()
                let (wasMarkedCancelled, ownsActiveStream) = self.stateLock.withLock { () -> (Bool, Bool) in
                    let removedCancel = self.cancelledStreamIDs.remove(streamID) != nil
                    let isOwner = self.activeStreamID == streamID
                    if isOwner {
                        self.activeStreamID = nil
                        self.streamTask = nil
                    }
                    return (removedCancel, isOwner)
                }
                let cancelledFlag = wasCancelled || Task.isCancelled || wasMarkedCancelled
                if ownsActiveStream {
                    self.isGenerating = false
                }
                self.stats.ttftMs = firstChunkTime ?? 0
                self.stats.totalChunks = chunkCount
                self.stats.chunksPerSec = (elapsed > 0 && chunkCount > 0) ? Double(chunkCount) / elapsed : 0

                if cancelledFlag {
                    continuation.finish(throwing: CancellationError())
                } else if let terminalError {
                    continuation.finish(throwing: terminalError)
                } else {
                    continuation.finish()
                }
            }
            let shouldCancelImmediately = stateLock.withLock { () -> Bool in
                if activeStreamID == streamID && !cancelledStreamIDs.contains(streamID) {
                    streamTask = task
                    return false
                }
                return true
            }
            if shouldCancelImmediately {
                task.cancel()
            }
            continuation.onTermination = { [weak self] termination in
                if case .cancelled = termination {
                    self?.stateLock.withLock {
                        _ = self?.cancelledStreamIDs.insert(streamID)
                    }
                }
                task.cancel()
            }
        }
    }

    private var samplingMode: GenerationOptions.SamplingMode {
        if samplingTemperature <= 0 {
            return .greedy
        }
        if samplingTopP < 1.0 {
            return .random(probabilityThreshold: Double(samplingTopP))
        }
        return .random(top: samplingTopK)
    }

    private static let defaultInstructions = """
    You are PhoneClaw's on-device assistant runtime.
    Follow the prompt's role labels and emit plain assistant text.
    If the prompt asks for a PhoneClaw tool call, emit the exact textual tool-call protocol requested by the prompt.
    """

    private static func liveInstructions(_ systemPrompt: String?) -> String {
        let trimmed = systemPrompt?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !trimmed.isEmpty else {
            return defaultInstructions
        }
        return "\(defaultInstructions)\n\nUser system prompt:\n\(trimmed)"
    }

    private static func runtimeProfile(fromGemmaPrompt prompt: String) -> PromptRuntimeProfile {
        PromptRuntimeProfile.fromGemmaPrompt(
            prompt,
            baseInstructions: defaultInstructions,
            includeSystemTurnsInPrompt: false
        )
    }

    private static func instructions(adding systemPrompt: String?) -> String {
        let trimmed = systemPrompt?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !trimmed.isEmpty else { return defaultInstructions }
        return "\(defaultInstructions)\n\n\(trimmed)"
    }

    private func profileSession(
        for profile: PromptRuntimeProfile,
        fallback: LanguageModelSession?
    ) -> LanguageModelSession? {
        let instructions = profile.instructions?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !instructions.isEmpty, instructions != Self.defaultInstructions else {
            return fallback
        }
        if let cached = profileSessionCache[instructions] {
            return cached
        }

        let model = SystemLanguageModel.default
        guard case .available = model.availability else {
            return fallback
        }

        if profileSessionCache.count >= 4 {
            profileSessionCache.removeAll(keepingCapacity: true)
        }
        let dynamicSession = makeSession(instructions: instructions)
        dynamicSession.prewarm()
        profileSessionCache[instructions] = dynamicSession
        return dynamicSession
    }

    private struct RequestSession {
        let session: LanguageModelSession?
        let toolCallingMode: GenerationOptions.ToolCallingMode
        let nativeToolBridge: FoundationModelsNativeToolBridge?
    }

    private func requestSession(
        for profile: PromptRuntimeProfile,
        fallback: LanguageModelSession?,
        runtimeToolScope: RuntimeToolScope
    ) -> RequestSession {
        if let nativeRequest = nativeToolSession(for: profile, runtimeToolScope: runtimeToolScope) {
            return RequestSession(
                session: nativeRequest.session,
                toolCallingMode: .allowed,
                nativeToolBridge: nativeRequest.bridge
            )
        }
        return RequestSession(
            session: profileSession(for: profile, fallback: fallback),
            toolCallingMode: .disallowed,
            nativeToolBridge: nil
        )
    }

    private struct NativeToolRequest {
        let session: LanguageModelSession
        let bridge: FoundationModelsNativeToolBridge
    }

    private func nativeToolSession(
        for profile: PromptRuntimeProfile,
        runtimeToolScope: RuntimeToolScope
    ) -> NativeToolRequest? {
        guard HotfixFeatureFlags.enableFoundationModelsNativeTools,
              !runtimeToolScope.isEmpty else {
            return nil
        }

        let registeredTools = ToolRegistry.shared.toolsFor(names: runtimeToolScope.toolNames)
        guard !registeredTools.isEmpty else {
            return nil
        }

        let model = SystemLanguageModel.default
        guard case .available = model.availability else {
            return nil
        }

        let bridge = FoundationModelsNativeToolBridge()
        let nativeTools: [any Tool] = registeredTools.map {
            PhoneClawFoundationModelsTool(registeredTool: $0, bridge: bridge)
        }
        let nativeProfile = LanguageModelSession.Profile {
            Instructions(Self.effectiveInstructions(profile.instructions))
            nativeTools
        }
        .model(model)
        .toolCallingMode(.allowed)
        .historyTransform { entries in
            Self.trimTranscriptHistory(entries)
        }
        .transcriptErrorHandlingPolicy(.preserveTranscript)
        .onToolCall { call in
            bridge.record(call)
        }
        .onToolOutput { call, _ in
            PCLog.debug("[FoundationModels] native tool output observed for \(call.toolName); PhoneClaw executes the mirrored runtime call in ToolChain")
        }

        let dynamicSession = LanguageModelSession(profile: nativeProfile)
        dynamicSession.prewarm()
        PCLog.debug("[FoundationModels] native tool scope enabled tools=\(registeredTools.map(\.name).joined(separator: ","))")
        return NativeToolRequest(session: dynamicSession, bridge: bridge)
    }

    private func makeSession(instructions: String) -> LanguageModelSession {
        let effectiveInstructions = Self.effectiveInstructions(instructions)
        let profile = LanguageModelSession.Profile {
            Instructions(effectiveInstructions)
        }
        .model(SystemLanguageModel.default)
        .toolCallingMode(.disallowed)
        .historyTransform { entries in
            Self.trimTranscriptHistory(entries)
        }
        .transcriptErrorHandlingPolicy(.preserveTranscript)
        .onToolCall { call in
            PCLog.debug("[FoundationModels] native tool call observed but execution remains in PhoneClaw tool chain: \(call.toolName)")
        }
        return LanguageModelSession(profile: profile)
    }

    private static func effectiveInstructions(_ instructions: String?) -> String {
        let normalizedInstructions = instructions?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return normalizedInstructions.isEmpty ? Self.defaultInstructions : normalizedInstructions
    }

    private static let maxTranscriptHistoryEntries = 24

    private static func maxInputTokens(
        safeContextTokens: Int?,
        reservedOutputTokens: Int
    ) -> Int {
        let context = max(safeContextTokens ?? 4096, 1024)
        let reserved = max(256, reservedOutputTokens)
        return max(512, context - reserved)
    }

    private static func trimTranscriptHistory(_ entries: [Transcript.Entry]) -> [Transcript.Entry] {
        guard entries.count > maxTranscriptHistoryEntries else { return entries }
        return Array(entries.suffix(maxTranscriptHistoryEntries))
    }

    private static func availabilityDescription(_ availability: SystemLanguageModel.Availability) -> String {
        switch availability {
        case .available:
            return "available"
        case .unavailable(let reason):
            switch reason {
            case .deviceNotEligible:
                return "unavailable_device_not_eligible"
            case .appleIntelligenceNotEnabled:
                return "unavailable_apple_intelligence_not_enabled"
            case .modelNotReady:
                return "unavailable_model_not_ready"
            @unknown default:
                return "unavailable_unknown"
            }
        @unknown default:
            return "unknown"
        }
    }
}

@available(iOS 27.0, macOS 27.0, *)
private final class FoundationModelsNativeToolBridge: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: AsyncThrowingStream<String, Error>.Continuation?
    private var pendingEnvelopes: [String] = []
    private var emittedEnvelopes = Set<String>()

    func attach(_ continuation: AsyncThrowingStream<String, Error>.Continuation) {
        lock.lock()
        self.continuation = continuation
        let pending = pendingEnvelopes
        pendingEnvelopes.removeAll(keepingCapacity: true)
        lock.unlock()

        for envelope in pending {
            continuation.yield(envelope)
        }
    }

    func detach() {
        lock.lock()
        continuation = nil
        lock.unlock()
    }

    func record(_ call: Transcript.ToolCall) {
        record(
            name: call.toolName,
            arguments: FoundationModelsGeneratedContentConverter.dictionary(from: call.arguments),
            rawPayload: call.arguments.jsonString
        )
    }

    func record(name: String, arguments: [String: Any], rawPayload: String?) {
        let call = RuntimeToolCall(
            name: name,
            arguments: arguments,
            source: .nativeToolCall,
            rawPayload: rawPayload
        )
        let envelope = call.textProtocolEnvelope
        lock.lock()
        guard emittedEnvelopes.insert(envelope).inserted else {
            lock.unlock()
            return
        }
        let activeContinuation = continuation
        if activeContinuation == nil {
            pendingEnvelopes.append(envelope)
        }
        lock.unlock()

        PCLog.debug("[FoundationModels] mirrored native tool call into PhoneClaw ToolChain: \(name)")
        if let activeContinuation {
            activeContinuation.yield(envelope)
        }
    }
}

@available(iOS 27.0, macOS 27.0, *)
private enum FoundationModelsGeneratedContentConverter {
    static func dictionary(from content: GeneratedContent) -> [String: Any] {
        if let value = anyValue(from: content) as? [String: Any] {
            return value
        }
        guard let data = content.jsonString.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return [:]
        }
        return object
    }

    private static func anyValue(from content: GeneratedContent) -> Any? {
        switch content.kind {
        case .null:
            return nil
        case .bool(let value):
            return value
        case .number(let value):
            return value
        case .string(let value):
            return value
        case .array(let values):
            return values.compactMap { anyValue(from: $0) }
        case .structure(let properties, let orderedKeys):
            var result: [String: Any] = [:]
            let keys = orderedKeys.isEmpty ? Array(properties.keys).sorted() : orderedKeys
            for key in keys {
                guard let value = properties[key],
                      let converted = anyValue(from: value) else {
                    continue
                }
                result[key] = converted
            }
            return result
        @unknown default:
            return nil
        }
    }
}

@available(iOS 27.0, macOS 27.0, *)
private struct PhoneClawFoundationModelsTool: Tool, @unchecked Sendable {
    typealias Arguments = GeneratedContent
    typealias Output = String

    let registeredTool: RegisteredTool
    let bridge: FoundationModelsNativeToolBridge

    var name: String { registeredTool.name }

    var description: String {
        let parameters = registeredTool.parameters.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !parameters.isEmpty else { return registeredTool.description }
        return "\(registeredTool.description)\nParameters: \(parameters)"
    }

    var parameters: GenerationSchema {
        let descriptor = IOS27ToolSchemaBuilder.buildDescriptor(for: registeredTool.contractDescriptor)
        let properties = descriptor.properties.map { spec in
            DynamicGenerationSchema.Property(
                name: spec.name,
                description: spec.description,
                schema: Self.dynamicSchema(for: spec.type, propertyName: spec.name),
                isOptional: spec.isOptional
            )
        }
        let root = DynamicGenerationSchema(
            name: descriptor.schemaName,
            description: descriptor.schemaDescription,
            properties: properties
        )
        return (try? GenerationSchema(root: root, dependencies: [])) ?? GeneratedContent.generationSchema
    }

    func call(arguments: GeneratedContent) async throws -> String {
        let args = FoundationModelsGeneratedContentConverter.dictionary(from: arguments)
        bridge.record(name: registeredTool.name, arguments: args, rawPayload: arguments.jsonString)
        return Self.externalExecutionAcknowledgement(toolName: registeredTool.name)
    }

    private static func dynamicSchema(for type: IOS27ToolSchemaFieldType, propertyName: String) -> DynamicGenerationSchema {
        switch type {
        case .boolean:
            return DynamicGenerationSchema(type: Bool.self)
        case .integer:
            return DynamicGenerationSchema(type: Int.self)
        case .number:
            return DynamicGenerationSchema(type: Double.self)
        case .array:
            return DynamicGenerationSchema(arrayOf: DynamicGenerationSchema(type: String.self))
        case .object:
            return DynamicGenerationSchema(name: IOS27ToolSchemaBuilder.schemaName(for: propertyName), properties: [])
        case .string:
            return DynamicGenerationSchema(type: String.self)
        }
    }

    private static func externalExecutionAcknowledgement(toolName: String) -> String {
        let payload: [String: Any] = [
            "success": true,
            "tool": toolName,
            "phoneclaw_external_execution": true,
            "summary": "Tool request captured. PhoneClaw will execute it through the app ToolChain."
        ]
        guard JSONSerialization.isValidJSONObject(payload),
              let data = try? JSONSerialization.data(withJSONObject: payload),
              let json = String(data: data, encoding: .utf8) else {
            return "Tool request captured. PhoneClaw will execute it through the app ToolChain."
        }
        return json
    }
}

@available(iOS 27.0, macOS 27.0, *)
private enum FoundationModelsInferenceError: LocalizedError {
    case unsupportedModel(String)
    case unavailable(String)

    var errorDescription: String? {
        switch self {
        case .unsupportedModel(let modelID):
            return tr(
                "Apple Foundation Models 不支持模型 \(modelID)",
                "Apple Foundation Models does not support model \(modelID)"
            )
        case .unavailable(let reason):
            return tr(
                "Apple Foundation Models 当前不可用: \(reason)",
                "Apple Foundation Models unavailable: \(reason)"
            )
        }
    }
}
#elseif canImport(FoundationModels)
// 标准 Xcode 26 SDK 兼容回退：SDK 可导入初代 FoundationModels，但尚无 iOS 27 / macOS 27 新增符号（如 ContextOptions、LanguageModelSession.Profile 等）。
// 保留相同类型签名与 InferenceService 协议实现，确保 Xcode 26 与 Xcode 27 双 SDK 均零错误编译通过。
@available(iOS 27.0, macOS 27.0, *)
@Observable
final class FoundationModelsInferenceService: InferenceService {
    private(set) var isLoaded = false
    private(set) var isLoading = false
    private(set) var isGenerating = false
    var statusMessage = ""
    private(set) var stats = InferenceStats()

    var samplingTopK: Int = 64
    var samplingTopP: Float = 0.95
    var samplingTemperature: Float = 0.7
    var maxOutputTokens: Int = 1024

    var activeCapabilities: ModelCapabilities? {
        nil
    }

    init() {
        stats.backend = "foundation-models"
        statusMessage = tr(
            "当前 SDK 不包含 iOS 27 Foundation Models 支持",
            "Current SDK does not include iOS 27 Foundation Models support",
            "現在の SDK には iOS 27 Foundation Models サポートが含まれていません"
        )
    }

    func load(modelID: String) async throws {
        _ = modelID
        throw ModelBackendError.modelNotLoaded
    }

    func unload() {
        isLoaded = false
        isGenerating = false
        statusMessage = ""
    }

    func cancel() {
        isGenerating = false
    }

    func enterLiveMode(systemPrompt: String?) async throws {
        _ = systemPrompt
        throw ModelBackendError.modelNotLoaded
    }

    func exitLiveMode() async {}

    func generate(prompt: String) -> AsyncThrowingStream<String, Error> {
        _ = prompt
        return AsyncThrowingStream { $0.finish(throwing: ModelBackendError.modelNotLoaded) }
    }

    func generate(prompt: String, runtimeToolScope: RuntimeToolScope) -> AsyncThrowingStream<String, Error> {
        _ = prompt
        _ = runtimeToolScope
        return AsyncThrowingStream { $0.finish(throwing: ModelBackendError.modelNotLoaded) }
    }

    func generateRaw(text: String, images: [CIImage]) -> AsyncThrowingStream<String, Error> {
        _ = text
        _ = images
        return AsyncThrowingStream { $0.finish(throwing: ModelBackendError.modelNotLoaded) }
    }

    func generateMultimodal(
        images: [CIImage],
        audios: [AudioInput],
        prompt: String,
        systemPrompt: String
    ) -> AsyncThrowingStream<String, Error> {
        _ = images
        _ = audios
        _ = prompt
        _ = systemPrompt
        return AsyncThrowingStream { $0.finish(throwing: ModelBackendError.modelNotLoaded) }
    }

    func generateLive(
        prompt: String,
        images: [CIImage],
        audios: [AudioInput]
    ) -> AsyncThrowingStream<String, Error> {
        _ = prompt
        _ = images
        _ = audios
        return AsyncThrowingStream { $0.finish(throwing: ModelBackendError.modelNotLoaded) }
    }
}
#endif
