import Foundation
import os

// MARK: - 后台持续语音活跃会话注册表

/// 跨平台线程安全的后台语音活跃会话注册表。
/// 仅由持有持续实时语音链路的引擎（如 `LiveAudioIO`）在启动/停止时成对注册与释放，
/// 供运行时协调器精确判定后台 Metal GPU 推理豁免，彻底杜绝前台按住说话录音污染全局音频类别判断。
public final class BackgroundVoiceActivityRegistry: @unchecked Sendable {
    public static let shared = BackgroundVoiceActivityRegistry()

    private struct RegistryState {
        var activeAudioPipelines: Set<UUID> = []
        var backgroundGPUExemptSessions: Set<UUID> = []
    }

    private let stateLock = OSAllocatedUnfairLock(initialState: RegistryState())

    public init() {}

    /// 注册活跃语音会话。
    /// - Parameters:
    ///   - id: 会话唯一标识。
    ///   - grantsBackgroundGPUExemption: 是否授予持续后台 Metal GPU 推理豁免（全双工 `Live` 语音传 `true`；灵动岛纯采集 `.inputOnlyMeasurement` 传 `false`，其后台 GPU 仅受 `BGContinuedProcessingTask(.gpu)` 续期控制）。
    public func acquireSession(id: UUID, grantsBackgroundGPUExemption: Bool = true) {
        stateLock.withLock { state in
            _ = state.activeAudioPipelines.insert(id)
            if grantsBackgroundGPUExemption {
                _ = state.backgroundGPUExemptSessions.insert(id)
            } else {
                _ = state.backgroundGPUExemptSessions.remove(id)
            }
        }
    }

    public func releaseSession(id: UUID) {
        stateLock.withLock { state in
            _ = state.activeAudioPipelines.remove(id)
            _ = state.backgroundGPUExemptSessions.remove(id)
        }
    }

    /// 是否存在任何活跃语音引擎管线（用于保护全局 `AVAudioSession` 不被误切回 `.ambient`）。
    public var hasActiveVoiceSession: Bool {
        stateLock.withLock { state in
            !state.activeAudioPipelines.isEmpty
        }
    }

    /// 是否存在授予持续后台 Metal GPU 豁免的全双工实时语音会话。
    public var hasActiveBackgroundGPUVoiceSession: Bool {
        stateLock.withLock { state in
            !state.backgroundGPUExemptSessions.isEmpty
        }
    }

    public var activeSessionCount: Int {
        stateLock.withLock { state in
            state.activeAudioPipelines.count
        }
    }

    public func resetForTesting() {
        stateLock.withLock { state in
            state.activeAudioPipelines.removeAll()
            state.backgroundGPUExemptSessions.removeAll()
        }
    }
}

// MARK: - 跨平台运行时会话契约、生成恢复协调与会话保存纯逻辑

public enum PromptShape: String, Sendable, Codable {
    case lightFull
    case lightDelta
    case agentFull
    case toolFollowup
    case thinking
    case multimodal
    case live
}

public enum SessionGroup: String, Sendable, Codable {
    case text
    case multimodal
    case live
}

public enum SessionResetReason: String, Sendable, Codable {
    case normalContinuation
    case firstTurn
    case systemChanged
    case shapeChanged
    case toolSchemaChanged
    case thinkingToggle
    case retry
    case enterText
    case enterMultimodal
    case enterLive
    case forceFresh
}

public enum ReuseDecision: Sendable, Equatable {
    case reuse
    case reset(SessionResetReason)
}

public struct BudgetDecision: Sendable, Equatable {
    public let estimatedPromptTokens: Int
    public let promptTokenBreakdown: PromptTokenBreakdown
    public let reservedOutputTokens: Int
    public let historyMessagesIncluded: Int
    public let historyCharsIncluded: Int

    public init(
        estimatedPromptTokens: Int,
        promptTokenBreakdown: PromptTokenBreakdown? = nil,
        reservedOutputTokens: Int,
        historyMessagesIncluded: Int,
        historyCharsIncluded: Int
    ) {
        self.estimatedPromptTokens = estimatedPromptTokens
        self.promptTokenBreakdown = promptTokenBreakdown ?? PromptTokenBreakdown(
            totalTokens: estimatedPromptTokens,
            systemTokens: 0,
            userTokens: 0,
            assistantTokens: 0,
            toolTokens: 0,
            otherTokens: estimatedPromptTokens,
            formatOverheadTokens: 0,
            turnCount: 0
        )
        self.reservedOutputTokens = reservedOutputTokens
        self.historyMessagesIncluded = historyMessagesIncluded
        self.historyCharsIncluded = historyCharsIncluded
    }
}

public struct PromptPlan: Sendable, Equatable {
    public let shape: PromptShape
    public let sessionGroup: SessionGroup
    public let prompt: String
    public let budgetDecision: BudgetDecision
    public let reuseDecision: ReuseDecision

    public var sessionResetReason: SessionResetReason {
        switch reuseDecision {
        case .reuse:
            return .normalContinuation
        case .reset(let reason):
            return reason
        }
    }

    public init(
        shape: PromptShape,
        sessionGroup: SessionGroup,
        prompt: String,
        budgetDecision: BudgetDecision,
        reuseDecision: ReuseDecision
    ) {
        self.shape = shape
        self.sessionGroup = sessionGroup
        self.prompt = prompt
        self.budgetDecision = budgetDecision
        self.reuseDecision = reuseDecision
    }
}

public struct ModelCapabilities: Sendable, Equatable {
    public let supportsVision: Bool
    public let supportsAudio: Bool
    public let supportsLive: Bool
    public let supportsStructuredPlanning: Bool
    public let supportsThinking: Bool
    public let supportsPersistentSession: Bool
    public let supportsSessionSnapshot: Bool
    public let safeContextBudgetTokens: Int
    public let defaultReservedOutputTokens: Int

    public init(
        supportsVision: Bool = false,
        supportsAudio: Bool = false,
        supportsLive: Bool = false,
        supportsStructuredPlanning: Bool = false,
        supportsThinking: Bool = false,
        supportsPersistentSession: Bool = false,
        supportsSessionSnapshot: Bool = false,
        safeContextBudgetTokens: Int = 3200,
        defaultReservedOutputTokens: Int = 1024
    ) {
        self.supportsVision = supportsVision
        self.supportsAudio = supportsAudio
        self.supportsLive = supportsLive
        self.supportsStructuredPlanning = supportsStructuredPlanning
        self.supportsThinking = supportsThinking
        self.supportsPersistentSession = supportsPersistentSession
        self.supportsSessionSnapshot = supportsSessionSnapshot
        self.safeContextBudgetTokens = safeContextBudgetTokens
        self.defaultReservedOutputTokens = defaultReservedOutputTokens
    }
}

// MARK: - 跨平台生成事务取消与卡死恢复引擎

public enum GenerationCancelResult: Equatable, Sendable {
    case noActiveTransaction
    case completed
    case deferred
    case isolated

    public var canStartNewRuntime: Bool {
        switch self {
        case .noActiveTransaction, .completed:
            return true
        case .deferred, .isolated:
            return false
        }
    }
}

public enum GenerationUnloadResult: Equatable, Sendable {
    case noActiveRuntime
    case unloaded
    case deferred(GenerationCancelResult)

    public var canStartNewRuntime: Bool {
        switch self {
        case .noActiveRuntime, .unloaded:
            return true
        case .deferred(let result):
            return result.canStartNewRuntime
        }
    }

    public var canRemoveRuntimeFiles: Bool {
        canStartNewRuntime
    }
}

@MainActor
public protocol GenerationBackendControlling: AnyObject {
    var isGenerating: Bool { get }
    func cancel()
    func resetKVSession() async
    func abandonActiveRuntime(reason: String) async
    func unloadAsync() async
}

@MainActor
public final class GenerationRecoveryCoordinator {
    public private(set) var sessionState: RuntimeSessionState = .idle
    public private(set) var currentTransaction: GenerationTransaction?

    /// 可选的前置条件钩子，用于宿主注入额外运行约束（例如后台 GPU 豁免校验）。
    public var canBeginGeneration: (() -> Bool)?

    /// 状态迁移前置通知，供宿主执行状态机合法性校验或故障告警。
    public var onStateWillTransition: ((_ from: RuntimeSessionState, _ to: RuntimeSessionState) -> Void)?

    /// 状态或当前事务发生变化时同步通知宿主更新可观察镜像属性。
    public var onStateDidChange: ((_ state: RuntimeSessionState, _ transaction: GenerationTransaction?) -> Void)?

    private let backend: any GenerationBackendControlling
    private let terminationTimeout: TimeInterval
    private var lastKnownBackend: String = "cpu"
    private var lifecycleGeneration: UInt64 = 0
    private var inFlightUnloadWaiters: [CheckedContinuation<GenerationUnloadResult, Never>] = []

    public init(
        backend: any GenerationBackendControlling,
        terminationTimeout: TimeInterval = 8
    ) {
        self.backend = backend
        self.terminationTimeout = terminationTimeout
    }

    @discardableResult
    public func bumpLifecycleGeneration() -> UInt64 {
        lifecycleGeneration &+= 1
        return lifecycleGeneration
    }

    public var currentLifecycleGeneration: UInt64 {
        lifecycleGeneration
    }

    /// 返回最近一次进入就绪态时记录的权威主后端（供 `.generating` 态精确判定主后端，不与多模态视觉 GPU 混淆）。
    public var lastKnownPrimaryBackend: String {
        lastKnownBackend
    }

    public func setReady(modelID: String, backend backendName: String = "cpu") {
        lastKnownBackend = backendName
        setSessionState(.ready(modelID: modelID, backend: backendName))
    }

    /// 供宿主在 load / switchBackend / recover 等编排流转中同步更新权威运行时状态。
    public func transitionSessionState(
        to newState: RuntimeSessionState,
        lastKnownBackend updatedBackend: String? = nil
    ) {
        if let updatedBackend {
            lastKnownBackend = updatedBackend
        }
        setSessionState(newState)
    }

    /// 非安全退化的强制开启事务入口，仅在调用方已校验前置条件后使用。
    public func beginGeneration(modelID: String) -> GenerationTransaction {
        let txn = GenerationTransaction(modelID: modelID)
        currentTransaction = txn
        setSessionState(.generating(modelID: modelID, txnID: txn.id))
        return txn
    }

    public func beginGenerationIfPossible() -> GenerationTransaction? {
        guard case .ready(let modelID, _) = sessionState else {
            return nil
        }
        if let currentTransaction, !currentTransaction.isTerminal {
            return nil
        }
        if let canBeginGeneration, !canBeginGeneration() {
            return nil
        }
        let txn = GenerationTransaction(modelID: modelID)
        currentTransaction = txn
        setSessionState(.generating(modelID: modelID, txnID: txn.id))
        return txn
    }

    /// 当前事务已终止后由生成状态安全回归就绪状态。
    @discardableResult
    public func completeGeneration() -> Bool {
        guard let txn = currentTransaction, txn.isTerminal else {
            return false
        }
        guard case .generating(let modelID, let activeTxnID) = sessionState,
              activeTxnID == txn.id else {
            return false
        }
        setSessionState(.ready(modelID: modelID, backend: lastKnownBackend))
        return true
    }

    public func recoverStuckGenerationIfBackendIdle(
        minimumAge: TimeInterval,
        reason: String
    ) async -> GenerationTransaction? {
        guard let txn = currentTransaction,
              !txn.isTerminal,
              txn.elapsed >= minimumAge else {
            return nil
        }

        if backend.isGenerating {
            backend.cancel()
            let terminationResult = await txn.waitForTerminationResult(timeout: terminationTimeout)
            guard currentTransaction?.id == txn.id else {
                return txn
            }
            switch terminationResult {
            case .terminated:
                break
            case .timedOut:
                if !backend.isGenerating {
                    txn.markTerminated(reason: .error(reason))
                    break
                }
                let timeoutResult = await waitOneMoreWindowIfStillPrefilling(txn)
                guard currentTransaction?.id == txn.id else {
                    return txn
                }
                if timeoutResult == .terminated {
                    break
                }
                if timeoutResult == .cancelled {
                    if !backend.isGenerating {
                        txn.markTerminated(reason: .error(reason))
                        break
                    }
                    return txn
                }
                if !backend.isGenerating {
                    txn.markTerminated(reason: .error(reason))
                    break
                }
                await abandonTimedOutGeneration(
                    txn,
                    message: "Generation timed out and the runtime was isolated. Restart the app before retrying."
                )
                return txn
            case .cancelled:
                if !backend.isGenerating {
                    txn.markTerminated(reason: .error(reason))
                    break
                }
                return txn
            }
        } else {
            txn.markTerminated(reason: .error(reason))
        }

        guard currentTransaction?.id == txn.id else {
            return txn
        }
        if txn.didBeginStreaming {
            await backend.resetKVSession()
        }
        guard currentTransaction?.id == txn.id else {
            return txn
        }
        if case .generating(let modelID, let activeTxnID) = sessionState,
           activeTxnID == txn.id {
            setSessionState(.ready(modelID: modelID, backend: lastKnownBackend))
        }
        return txn
    }

    @discardableResult
    public func cancelCurrentGeneration() async -> GenerationCancelResult {
        guard let txn = currentTransaction else { return .noActiveTransaction }

        if txn.isTerminal {
            guard currentTransaction?.id == txn.id else { return .completed }
            await backend.resetKVSession()
        } else {
            let didBeginStreaming = txn.didBeginStreaming
            let needsStreamWait = didBeginStreaming && backend.isGenerating

            if txn.state != .cancelling {
                txn.cancel()
            }

            if needsStreamWait {
                backend.cancel()
                let terminationResult = await txn.waitForTerminationResult(timeout: terminationTimeout)
                guard currentTransaction?.id == txn.id else {
                    return .completed
                }
                switch terminationResult {
                case .terminated:
                    break
                case .timedOut:
                    if !backend.isGenerating {
                        txn.markTerminated(reason: .userCancelled)
                        break
                    }
                    let timeoutResult = await waitOneMoreWindowIfStillPrefilling(txn)
                    guard currentTransaction?.id == txn.id else {
                        return .completed
                    }
                    if timeoutResult == .terminated {
                        break
                    }
                    if timeoutResult == .cancelled {
                        if !backend.isGenerating {
                            txn.markTerminated(reason: .userCancelled)
                            break
                        }
                        return .deferred
                    }
                    if !backend.isGenerating {
                        txn.markTerminated(reason: .userCancelled)
                        break
                    }
                    await abandonTimedOutGeneration(
                        txn,
                        message: "Generation cancellation timed out and the runtime was isolated. Restart the app before retrying."
                    )
                    return .isolated
                case .cancelled:
                    if !backend.isGenerating {
                        txn.markTerminated(reason: .userCancelled)
                        break
                    }
                    return .deferred
                }

                guard currentTransaction?.id == txn.id else {
                    return .completed
                }
                await backend.resetKVSession()
            } else {
                txn.markTerminated(reason: .userCancelled)
                if didBeginStreaming, currentTransaction?.id == txn.id {
                    await backend.resetKVSession()
                }
            }
        }

        guard currentTransaction?.id == txn.id else {
            return .completed
        }
        if case .generating(let modelID, let activeTxnID) = sessionState,
           activeTxnID == txn.id {
            setSessionState(.ready(modelID: modelID, backend: lastKnownBackend))
        }
        return .completed
    }

    @discardableResult
    public func unload() async -> GenerationUnloadResult {
        switch sessionState {
        case .idle:
            currentTransaction = nil
            return .noActiveRuntime
        case .unloading:
            return await waitForInFlightUnload()
        case .generating:
            let cancelResult = await cancelCurrentGeneration()
            guard cancelResult.canStartNewRuntime else {
                return .deferred(cancelResult)
            }
            switch sessionState {
            case .idle:
                currentTransaction = nil
                return .noActiveRuntime
            case .unloading:
                return await waitForInFlightUnload()
            default:
                break
            }
        case .loading, .switching:
            backend.cancel()
        default:
            break
        }

        let unloadGen = bumpLifecycleGeneration()
        defer {
            let waiters = inFlightUnloadWaiters
            inFlightUnloadWaiters.removeAll()
            for waiter in waiters {
                waiter.resume(returning: .unloaded)
            }
        }

        let unloadingModelID: String? = {
            if let activeID = sessionState.activeModelID {
                return activeID
            }
            switch sessionState {
            case .loading(let modelID, _):
                return modelID
            case .switching(_, let target):
                return target.modelID
            default:
                return nil
            }
        }()

        if let modelID = unloadingModelID {
            setSessionState(.unloading(modelID: modelID))
        }
        await backend.unloadAsync()
        guard lifecycleGeneration == unloadGen else {
            return .unloaded
        }
        currentTransaction = nil
        if case .unloading = sessionState {
            setSessionState(.idle)
        } else if sessionState != .idle {
            setSessionState(.idle)
        }
        return .unloaded
    }

    /// 校验异步加载或后端切换完成时本轮操作是否仍持有当前生命周期代际归属。
    /// 若已被并发 `unload()` 或新代际 `load` / `switchBackend` 取代，旧代际必须丧失归属。
    public func ownsCompletedLoad(operationGeneration: UInt64, expectedModelID: String) -> Bool {
        guard lifecycleGeneration == operationGeneration,
              case .loading(let loadingModelID, _) = sessionState,
              loadingModelID == expectedModelID else {
            return false
        }
        return true
    }

    /// 判断已被取代的迟到加载完成时是否应当执行孤儿引擎回收：
    /// - 当存在新代际接管（`.loading` / `.ready` / `.generating` / `.switching` / `.unloading`）时返回 `false`，严禁误卸新代际模型；
    /// - 仅当协调器因并发 `unload()` 已静止在 `.idle`（无任何新代际接管）时返回 `true`，供上层按需回收未自清后端残留的孤儿实例。
    public func shouldTeardownOrphanedLoad(operationGeneration: UInt64) -> Bool {
        lifecycleGeneration != operationGeneration && sessionState == .idle
    }

    /// 校验多步工具链、技能规划器或历史产物跟进会话在无界面推理返回后是否仍处于未终结的活跃事务内。
    /// 一旦无界面流因内存熔断或用户取消提前终结了事务（`isTerminal == true` 或 `activeTurnTransactionID` 已清空），立即返回 `false` 阻断无事务裸跑。
    public func isTurnContinuationValid(
        transactionID: UUID,
        activeTurnTransactionID: UUID?,
        isCurrentSession: Bool
    ) -> Bool {
        guard isCurrentSession,
              activeTurnTransactionID == transactionID,
              let currentTransaction,
              currentTransaction.id == transactionID,
              !currentTransaction.isTerminal else {
            return false
        }
        return true
    }

    private func waitForInFlightUnload() async -> GenerationUnloadResult {
        guard case .unloading = sessionState else {
            return sessionState == .idle ? .unloaded : .noActiveRuntime
        }
        return await withCheckedContinuation { continuation in
            inFlightUnloadWaiters.append(continuation)
        }
    }

    private func setSessionState(_ newState: RuntimeSessionState) {
        let oldState = sessionState
        onStateWillTransition?(oldState, newState)
        sessionState = newState
        onStateDidChange?(newState, currentTransaction)
    }

    private func waitOneMoreWindowIfStillPrefilling(
        _ txn: GenerationTransaction
    ) async -> GenerationTransaction.WaitForTerminationResult {
        guard !txn.didReceiveFirstToken else {
            return .timedOut
        }
        return await txn.waitForTerminationResult(timeout: terminationTimeout)
    }

    private func abandonTimedOutGeneration(_ txn: GenerationTransaction, message: String) async {
        guard currentTransaction?.id == txn.id else { return }
        let runtimeError = RuntimeError(
            message: message,
            category: .other,
            recoveryOptions: []
        )
        currentTransaction = nil
        onStateDidChange?(sessionState, nil)
        if case .generating(_, let activeTxnID) = sessionState, activeTxnID == txn.id {
            setSessionState(.failed(runtimeError))
        }
        await backend.abandonActiveRuntime(reason: message)
    }
}

// MARK: - 会话保存防抖上限与流式光标清理

public enum SessionSaveDebouncePolicy {
    public static let defaultDebounceInterval: TimeInterval = 0.35
    public static let defaultMaxPendingInterval: TimeInterval = 3.0

    public static func delaySeconds(
        pendingStartedAt: Date?,
        now: Date,
        debounceInterval: TimeInterval = defaultDebounceInterval,
        maxPendingInterval: TimeInterval = defaultMaxPendingInterval
    ) -> (delay: TimeInterval, updatedPendingStartedAt: Date) {
        let startedAt = pendingStartedAt ?? now
        let elapsed = now.timeIntervalSince(startedAt)
        let delay = max(0, min(debounceInterval, maxPendingInterval - elapsed))
        return (delay, startedAt)
    }
}

public enum ChatSessionContentSanitizer {
    public static let streamingCursor = "▍"

    public static func strippingStreamingCursor(from content: String) -> String {
        guard content.hasSuffix(streamingCursor) else { return content }
        return String(content.dropLast())
    }

    /// 过滤中止结算时的用户可见草稿：阻断半截 JSON 对象/数组、代码块围栏以及任意位置的未闭合 `<tool_call` 泄漏。
    public static func sanitizeUserVisibleAbortDraft(_ text: String) -> String {
        let cleaned = text
            .replacingOccurrences(of: streamingCursor, with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return "" }
        if cleaned.hasPrefix("{")
            || cleaned.hasPrefix("```")
            || cleaned.contains("<tool_call")
            || looksLikeJSONArrayPrefix(cleaned) {
            return ""
        }
        return cleaned
    }

    private static func looksLikeJSONArrayPrefix(_ text: String) -> Bool {
        guard text.hasPrefix("[") else { return false }
        let rest = text.dropFirst().drop(while: { $0.isWhitespace || $0.isNewline })
        guard let next = rest.first else { return false }
        return next == "{" || next == "\"" || next == "["
    }
}

/// 跨平台无界面/带界面流式中止结算幂等闸门：
/// 1. 带界面流完成取消或内存熔断结算后登记 `lastSettledTransactionID` 并清空无界面待结算标志；
/// 2. 无界面流仅在自身取消或内存熔断分支置位待结算，并在 `capturesUserVisibleDraft` 为真且非工具调用时保留清洗后的用户可见草稿；
/// 3. `consumeSettlement` 对同一笔事务最多消费一次，从根源阻断带界面流二次误入无界面结算与半截 JSON 泄漏。
public struct HeadlessAbortSettlementGate: Sendable, Equatable {
    public enum SettlementDecision: Sendable, Equatable {
        case skip
        case settleCancelled(draft: String)
        case settleMemoryPressure(draft: String, abortDescription: String?)
    }

    public private(set) var hasPendingHeadlessAbort: Bool = false
    public private(set) var lastHeadlessStreamedText: String = ""
    public private(set) var lastHeadlessAbortDescription: String?
    public private(set) var lastSettledTransactionID: UUID?

    public init() {}

    public mutating func resetForNewTurn() {
        clearPendingHeadless()
        lastSettledTransactionID = nil
    }

    public mutating func clearPendingHeadless() {
        hasPendingHeadlessAbort = false
        lastHeadlessStreamedText = ""
        lastHeadlessAbortDescription = nil
    }

    public mutating func markUIStreamAbortSettled(transactionID: UUID?) {
        clearPendingHeadless()
        if let transactionID {
            lastSettledTransactionID = transactionID
        }
    }

    public mutating func recordHeadlessAbort(
        isMemoryPressure: Bool,
        capturesUserVisibleDraft: Bool,
        containsToolCall: Bool,
        sanitizedDraft: String,
        abortDescription: String? = nil
    ) {
        hasPendingHeadlessAbort = true
        lastHeadlessStreamedText = (capturesUserVisibleDraft && !containsToolCall)
            ? ChatSessionContentSanitizer.sanitizeUserVisibleAbortDraft(sanitizedDraft)
            : ""
        lastHeadlessAbortDescription = isMemoryPressure ? abortDescription : nil
    }

    public mutating func consumeSettlement(
        transactionID: UUID,
        isCancelled: Bool,
        isMemoryPressure: Bool,
        sanitizedFallbackDraft: String = ""
    ) -> SettlementDecision {
        if lastSettledTransactionID == transactionID {
            clearPendingHeadless()
            return .skip
        }

        if isMemoryPressure {
            guard hasPendingHeadlessAbort else { return .skip }
        } else if !isCancelled {
            return .skip
        }

        let capturedDraft = lastHeadlessStreamedText
        let capturedDescription = lastHeadlessAbortDescription
        clearPendingHeadless()
        lastSettledTransactionID = transactionID

        let safeFallback = ChatSessionContentSanitizer.sanitizeUserVisibleAbortDraft(sanitizedFallbackDraft)
        let safeHeadless = ChatSessionContentSanitizer.sanitizeUserVisibleAbortDraft(capturedDraft)
        let preferredDraft = !safeFallback.isEmpty ? safeFallback : safeHeadless

        if isCancelled {
            return .settleCancelled(draft: preferredDraft)
        }
        return .settleMemoryPressure(draft: preferredDraft, abortDescription: capturedDescription)
    }
}

// MARK: - 跨平台端侧内存水位熔断错误与流式错误仲裁器

public enum LiteRTMemoryGuardError: LocalizedError, Equatable, Sendable {
    case headroomExhausted(availableMB: Int, floorMB: Int)

    public var errorDescription: String? {
        formattedDescription(for: Self.preferredSystemPromptLanguage())
    }

    public func formattedDescription(for language: PromptLanguage) -> String {
        switch self {
        case .headroomExhausted(let availableMB, let floorMB):
            return language.pick(
                "设备可用内存余量不足（剩余 \(availableMB) MB，安全底线 \(floorMB) MB），已安全中止生成。",
                "Insufficient memory headroom (\(availableMB) MB available, floor \(floorMB) MB); generation aborted safely.",
                "利用可能なメモリ余裕が不足しています（残り \(availableMB) MB、安全下限 \(floorMB) MB）。生成を安全に中断しました。"
            )
        }
    }

    /// 仲裁流式推理最终抛出的错误：
    /// 一旦触发了内存熔断并由后端主动向 C/C++ 层发送取消信号，底层引擎随后抛出的
    /// `LiteRTLMError.inferenceFailure("CANCELLED: ...")` 或 `CancellationError` 均为熔断派生产物，
    /// 必须无条件保留权威根因 `memoryAbortError`，严禁被底层取消异常吞掉。
    public static func resolveStreamTerminalError(
        streamError: Error?,
        memoryAbortError: LiteRTMemoryGuardError?
    ) -> Error? {
        if let memoryAbortError {
            return memoryAbortError
        }
        return streamError
    }

    private static func preferredSystemPromptLanguage() -> PromptLanguage {
        let first = Locale.preferredLanguages.first?.lowercased() ?? "en"
        if first.hasPrefix("zh") { return .zhHans }
        if first.hasPrefix("ja") { return .ja }
        return .en
    }
}

// MARK: - 灵动岛后台 GPU 续期任务跨平台并发状态门控

/// 统一管理 `BGContinuedProcessingTask(.gpu)` 的请求握手等待、活跃任务身份校验与异步到期排空顺序。
/// 抽离为纯 Foundation 核心门控，使“先异步取消并卸载 Metal GPU、最后才回调 setTaskCompleted”
/// 以及“退后台等待系统唤醒 handle(task:) 不提前误拆 GPU”均可在跨平台单测与线程竞争检测下直接实证。
public final class BackgroundGPUContinuationGate: @unchecked Sendable {
    private let lock = NSLock()
    private var sessionActive = false
    private var activeTask: AnyObject?
    private var activeTaskGrantsGPU = false
    private var pendingRequestIdentifier: String?
    private var pendingRequestGrantsGPU = false
    private var launchWaiters: [UUID: CheckedContinuation<Bool, Never>] = [:]
    private var _onExpiration: (@Sendable () async -> Void)?

    public init() {}

    public var onExpiration: (@Sendable () async -> Void)? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _onExpiration
        }
        set {
            lock.lock()
            _onExpiration = newValue
            lock.unlock()
        }
    }

    public func isGPUActive(supportsBackgroundGPU: Bool) -> Bool {
        guard supportsBackgroundGPU else { return false }
        lock.lock()
        defer { lock.unlock() }
        return sessionActive && activeTask != nil && activeTaskGrantsGPU
    }

    public var currentActiveTask: AnyObject? {
        lock.lock()
        defer { lock.unlock() }
        return activeTask
    }

    public func markSessionBeginning(canSubmit: Bool) -> (existingTask: AnyObject?, existingIdentifier: String?) {
        lock.lock()
        defer { lock.unlock() }
        if canSubmit {
            sessionActive = true
        } else if activeTask == nil && pendingRequestIdentifier == nil {
            sessionActive = false
        }
        return (activeTask, pendingRequestIdentifier)
    }

    public func markRequestSubmitted(identifier: String, requestsGPU: Bool) {
        lock.lock()
        pendingRequestIdentifier = identifier
        pendingRequestGrantsGPU = requestsGPU
        lock.unlock()
    }

    public func markRequestSubmitFailed(identifier: String) {
        var waitersToResume: [CheckedContinuation<Bool, Never>] = []
        lock.lock()
        if pendingRequestIdentifier == identifier {
            pendingRequestIdentifier = nil
            pendingRequestGrantsGPU = false
        }
        if activeTask == nil && pendingRequestIdentifier == nil {
            sessionActive = false
        }
        if !pendingRequestGrantsGPU && !activeTaskGrantsGPU {
            waitersToResume = Array(launchWaiters.values)
            launchWaiters.removeAll()
        }
        lock.unlock()
        for waiter in waitersToResume {
            waiter.resume(returning: false)
        }
    }

    public func markTaskLaunched(
        _ task: AnyObject,
        fallbackIdentifier: String,
        supportsBackgroundGPU: Bool
    ) -> (keepRunning: Bool, requestIdentifier: String, grantedGPU: Bool) {
        let grantedGPU: Bool
        let keepRunning: Bool
        let reqID: String
        let waitersToResume: [CheckedContinuation<Bool, Never>]

        lock.lock()
        keepRunning = sessionActive
        grantedGPU = sessionActive && pendingRequestGrantsGPU && supportsBackgroundGPU
        if sessionActive {
            activeTask = task
            activeTaskGrantsGPU = grantedGPU
            reqID = pendingRequestIdentifier ?? fallbackIdentifier
            pendingRequestIdentifier = reqID
        } else {
            reqID = pendingRequestIdentifier ?? fallbackIdentifier
            pendingRequestIdentifier = nil
        }
        pendingRequestGrantsGPU = false
        waitersToResume = Array(launchWaiters.values)
        launchWaiters.removeAll()
        lock.unlock()

        for waiter in waitersToResume {
            waiter.resume(returning: grantedGPU)
        }
        return (keepRunning, reqID, grantedGPU)
    }

    public func endSession() -> AnyObject? {
        lock.lock()
        sessionActive = false
        let task = activeTask
        activeTask = nil
        activeTaskGrantsGPU = false
        pendingRequestGrantsGPU = false
        pendingRequestIdentifier = nil
        let waiters = Array(launchWaiters.values)
        launchWaiters.removeAll()
        lock.unlock()

        for waiter in waiters {
            waiter.resume(returning: false)
        }
        return task
    }

    public func claimCompletionIfActive(_ task: AnyObject) -> Bool {
        lock.lock()
        let isActive = activeTask === task
        var waiters: [CheckedContinuation<Bool, Never>] = []
        if isActive {
            sessionActive = false
            activeTask = nil
            activeTaskGrantsGPU = false
            pendingRequestGrantsGPU = false
            pendingRequestIdentifier = nil
            waiters = Array(launchWaiters.values)
            launchWaiters.removeAll()
        }
        lock.unlock()

        for waiter in waiters {
            waiter.resume(returning: false)
        }
        return isActive
    }

    /// 若刚提交了 `.gpu` 后台续期请求但系统 `handle(task:)` 尚未异步回调，执行有界等待（默认 450ms），
    /// 获批到达时立即唤醒返回 `true`，杜绝退后台第 0 毫秒误判未获批而把 GPU 模型强行卸载降级为 CPU。
    public func waitForPendingGPULaunchIfNeeded(
        supportsBackgroundGPU: Bool,
        timeout: TimeInterval = 0.45
    ) async -> Bool {
        guard supportsBackgroundGPU else { return false }
        let clampedTimeout = min(max(timeout, 0.01), 5.0)
        let waiterID = UUID()

        enum ImmediateDecision {
            case ready(Bool)
            case wait
        }

        let decision: ImmediateDecision = {
            lock.lock()
            defer { lock.unlock() }
            if sessionActive && activeTask != nil && activeTaskGrantsGPU {
                return .ready(true)
            }
            if sessionActive && activeTask == nil && pendingRequestGrantsGPU {
                return .wait
            }
            return .ready(false)
        }()

        if case .ready(let granted) = decision {
            return granted
        }

        return await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            var immediate: Bool?
            lock.lock()
            if sessionActive && activeTask != nil && activeTaskGrantsGPU {
                immediate = true
            } else if sessionActive && activeTask == nil && pendingRequestGrantsGPU {
                launchWaiters[waiterID] = continuation
            } else {
                immediate = false
            }
            lock.unlock()

            if let immediate {
                continuation.resume(returning: immediate)
                return
            }

            Task { [weak self] in
                let nanos = UInt64(clampedTimeout * 1_000_000_000)
                try? await Task.sleep(nanoseconds: nanos)
                guard let self else { return }
                let (timedOutWaiter, currentActive) = self.takeTimedOutLaunchWaiter(id: waiterID)
                timedOutWaiter?.resume(returning: currentActive)
            }
        }
    }

    private func takeTimedOutLaunchWaiter(id waiterID: UUID) -> (CheckedContinuation<Bool, Never>?, Bool) {
        lock.lock()
        defer { lock.unlock() }
        let waiter = launchWaiters.removeValue(forKey: waiterID)
        let active = sessionActive && activeTask != nil && activeTaskGrantsGPU
        return (waiter, active)
    }

    /// 处理系统后台任务到期回调：
    /// 1. 陈旧任务迟到回调仅完结旧任务自身，严禁误关新会话或触发 `onExpiration`；
    /// 2. 当前活跃任务立即撤销后台 GPU 豁免，异步等待 `await onExpiration()` 完成推理取消与 GPU 运行时卸载（带安全超时门闩），
    ///    严格在清理完成后才调用 `completeTask(true)` 交回系统完成信号。
    public func handleExpiration(
        for task: AnyObject,
        graceTimeout: TimeInterval = 2.5,
        completeTask: @escaping @Sendable (_ wasActiveTask: Bool) -> Void
    ) {
        lock.lock()
        let isActive = activeTask === task
        let callback = isActive ? _onExpiration : nil
        var waiters: [CheckedContinuation<Bool, Never>] = []
        if isActive {
            sessionActive = false
            activeTask = nil
            activeTaskGrantsGPU = false
            pendingRequestGrantsGPU = false
            pendingRequestIdentifier = nil
            waiters = Array(launchWaiters.values)
            launchWaiters.removeAll()
        }
        lock.unlock()

        for waiter in waiters {
            waiter.resume(returning: false)
        }

        guard isActive else {
            completeTask(false)
            return
        }

        guard let callback else {
            completeTask(true)
            return
        }

        let onceGate = OSAllocatedUnfairLock(initialState: false)
        let finishOnce: @Sendable () -> Void = {
            let shouldRun = onceGate.withLock { alreadyCompleted -> Bool in
                guard !alreadyCompleted else { return false }
                alreadyCompleted = true
                return true
            }
            if shouldRun {
                completeTask(true)
            }
        }

        let clampedGrace = min(max(graceTimeout, 0.05), 10.0)
        Task(priority: .userInitiated) {
            let timeoutTask = Task {
                let nanos = UInt64(clampedGrace * 1_000_000_000)
                try? await Task.sleep(nanoseconds: nanos)
                finishOnce()
            }
            await callback()
            timeoutTask.cancel()
            finishOnce()
        }
    }
}
