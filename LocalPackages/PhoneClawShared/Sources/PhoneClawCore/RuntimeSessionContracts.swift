import Foundation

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

    private let backend: any GenerationBackendControlling
    private let terminationTimeout: TimeInterval
    private var lastKnownBackend: String = "cpu"

    public init(
        backend: any GenerationBackendControlling,
        terminationTimeout: TimeInterval = 8
    ) {
        self.backend = backend
        self.terminationTimeout = terminationTimeout
    }

    public func setReady(modelID: String, backend backendName: String = "cpu") {
        lastKnownBackend = backendName
        sessionState = .ready(modelID: modelID, backend: backendName)
    }

    public func beginGenerationIfPossible() -> GenerationTransaction? {
        guard case .ready(let modelID, _) = sessionState else {
            return nil
        }
        if let currentTransaction, !currentTransaction.isTerminal {
            return nil
        }
        let txn = GenerationTransaction(modelID: modelID)
        currentTransaction = txn
        sessionState = .generating(modelID: modelID, txnID: txn.id)
        return txn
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
            switch terminationResult {
            case .terminated:
                break
            case .timedOut:
                if !backend.isGenerating {
                    txn.markTerminated(reason: .error(reason))
                    break
                }
                let timeoutResult = await waitOneMoreWindowIfStillPrefilling(txn)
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

        if txn.didBeginStreaming {
            await backend.resetKVSession()
        }
        if case .generating(let modelID, _) = sessionState {
            sessionState = .ready(modelID: modelID, backend: lastKnownBackend)
        }
        return txn
    }

    @discardableResult
    public func cancelCurrentGeneration() async -> GenerationCancelResult {
        guard let txn = currentTransaction else { return .noActiveTransaction }

        if txn.isTerminal {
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
                switch terminationResult {
                case .terminated:
                    break
                case .timedOut:
                    if !backend.isGenerating {
                        txn.markTerminated(reason: .userCancelled)
                        break
                    }
                    let timeoutResult = await waitOneMoreWindowIfStillPrefilling(txn)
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

                await backend.resetKVSession()
            } else {
                txn.markTerminated(reason: .userCancelled)
                if didBeginStreaming {
                    await backend.resetKVSession()
                }
            }
        }

        if case .generating(let modelID, _) = sessionState {
            sessionState = .ready(modelID: modelID, backend: lastKnownBackend)
        }
        return .completed
    }

    @discardableResult
    public func unload() async -> GenerationUnloadResult {
        switch sessionState {
        case .idle:
            return .noActiveRuntime
        case .generating:
            let cancelResult = await cancelCurrentGeneration()
            guard cancelResult.canStartNewRuntime else {
                return .deferred(cancelResult)
            }
        default:
            break
        }

        if let modelID = sessionState.activeModelID {
            sessionState = .unloading(modelID: modelID)
        }
        await backend.unloadAsync()
        sessionState = .idle
        return .unloaded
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
        let runtimeError = RuntimeError(
            message: message,
            category: .other,
            recoveryOptions: []
        )
        if currentTransaction?.id == txn.id {
            currentTransaction = nil
        }
        if case .generating = sessionState {
            sessionState = .failed(runtimeError)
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
}
