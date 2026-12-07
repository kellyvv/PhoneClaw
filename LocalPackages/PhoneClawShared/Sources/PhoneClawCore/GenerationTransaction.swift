import Foundation
import os

// MARK: - GenerationTransaction
//
// 单次生成的完整生命周期管理。解决取消安全和 KV 状态一致性问题。
//
// 核心约束:
//   - cancel 不是瞬时操作 — 必须等底层 stream 真正终止后才能 reset KV
//   - 一个 transaction 必须走到 terminal state 后才能创建下一个
//   - RuntimeSessionState 只在 transaction 到达 terminal state 后才回到 ready
//
// 取消流程（安全版）:
//   1. 用户按取消
//   2. coordinator.cancelCurrentGeneration()
//   3.   → transaction.cancel()              // state = .cancelling
//   4.   → inference.cancel()                // 设底层 cancelled flag
//   5.   → await transaction.termination     // ← 关键：等底层 stream 真正结束
//   6.   → transaction.markTerminated()      // state = .terminated
//   7.   → resetKVSession()                  // ← 现在安全了，stream 已终止
//   8.   → runtimeState = .ready
//
// 对比旧方案:
//   旧方案 cancel → resetKVSession → ready，中间没有 await stream termination。
//   如果 LiteRT C 层还在写 KV cache 就 reset，下一轮 KV 会脏。

/// 单次推理生成事务。管理从 stream 开始到结束的完整生命周期。
public final class GenerationTransaction: @unchecked Sendable {

    // MARK: - State

    /// 事务状态
    public enum State: Equatable, Sendable {
        /// 刚创建，尚未开始 stream
        case created
        /// stream 活跃中，正在接收 token
        case streaming
        /// 正常完成 — terminal state
        case committed
        /// 已请求取消，等待底层 stream 终止
        case cancelling
        /// 取消/错误后 stream 已终止 — terminal state
        case terminated(reason: TerminationReason)
    }

    /// 终止原因
    public enum TerminationReason: Equatable, Sendable {
        /// 用户主动取消
        case userCancelled
        /// 推理错误
        case error(String)
        /// 内存不足紧急终止
        case memoryPressure
    }

    /// Result of a bounded wait for terminal state.
    public enum WaitForTerminationResult: Equatable, Sendable {
        /// The transaction reached a terminal state before the timeout.
        case terminated
        /// The timeout elapsed while the transaction was still non-terminal.
        case timedOut
        /// The task awaiting termination was cancelled before timeout elapsed.
        case cancelled
    }

    // MARK: - Properties

    /// 事务唯一 ID
    public let id: UUID

    /// 关联的模型 ID
    public let modelID: String

    /// 事务创建时间
    public let createdAt: Date

    /// 当前状态 — 通过 unfair lock 保护并发访问
    public var state: State {
        stateLock.withLock { $0.state }
    }

    /// 若当前事务已进入 `.terminated(reason:)` 终态，返回对应的终止原因。
    public var terminationReason: TerminationReason? {
        if case .terminated(let reason) = state {
            return reason
        }
        return nil
    }

    /// Whether `begin()` was successfully called (stream was started).
    ///
    /// Used by `ModelRuntimeCoordinator.cancelCurrentGeneration()` to distinguish
    /// "cancelled before stream started" (no one will call markTerminated, so
    /// coordinator must do it directly) from "cancelled during active stream"
    /// (onComplete → finishTurn() will call markTerminated, so coordinator
    /// should await termination).
    ///
    /// Once cancel() changes state to .cancelling, the original pre-cancel
    /// state (.created vs .streaming) is lost. This flag preserves that info.
    public var didBeginStreaming: Bool {
        stateLock.withLock { $0.didBeginStreaming }
    }

    /// Whether the stream has yielded at least one token to the app layer.
    ///
    /// `didBeginStreaming` is set before the backend enters prefill. A user can
    /// cancel during a healthy but slow prefill window, before cancellation can
    /// be observed by native code. This flag lets the coordinator distinguish
    /// that path from an in-flight stream that has already emitted output.
    public var didReceiveFirstToken: Bool {
        stateLock.withLock { $0.didReceiveFirstToken }
    }

    // MARK: - Private

    private struct LockedState {
        var state: State = .created
        var didBeginStreaming: Bool = false
        var didReceiveFirstToken: Bool = false
    }

    /// Lock protecting mutable state and streaming progress flags atomically.
    private let stateLock = OSAllocatedUnfairLock(initialState: LockedState())

    /// Tagged waiter: pairs a unique ID with a resume callback so individual
    /// timed/cancelled waiters can remove only their own entry without touching
    /// other `termination` awaiters.
    private struct Waiter: Sendable {
        let id: UInt64
        let resume: @Sendable () -> Void
    }

    /// Monotonic counter for waiter IDs.
    private let nextWaiterID = OSAllocatedUnfairLock(initialState: UInt64(0))

    /// Continuations waiting for terminal state.
    private let contLock = OSAllocatedUnfairLock(initialState: [Waiter]())

    private let log = Logger(subsystem: "PhoneClaw", category: "GenTxn")

    // MARK: - Init

    public init(modelID: String) {
        self.id = UUID()
        self.modelID = modelID
        self.createdAt = .now
        log.info("[\(self.id.uuidString.prefix(8), privacy: .public)] created for model=\(modelID, privacy: .public)")
    }

    // MARK: - Lifecycle Transitions

    /// created → streaming. Call when the first inference stream attempt starts.
    public func begin() {
        beginStreamAttempt()
    }

    /// Mark that a backend stream attempt has started for this transaction.
    ///
    /// A single user turn can call the model more than once (for example after
    /// tool execution). `didReceiveFirstToken` is scoped to the current stream
    /// attempt so the slow-prefill cancellation grace applies to each attempt,
    /// not only to the first model call in the transaction.
    public func beginStreamAttempt() {
        let ok = stateLock.withLock { (s: inout LockedState) -> Bool in
            switch s.state {
            case .created:
                s.state = .streaming
            case .streaming:
                break
            default:
                return false
            }
            s.didBeginStreaming = true
            s.didReceiveFirstToken = false
            return true
        }
        if ok {
            log.info("[\(self.id.uuidString.prefix(8), privacy: .public)] stream attempt started")
        } else {
            log.warning("[\(self.id.uuidString.prefix(8), privacy: .public)] beginStreamAttempt() in wrong state: \(String(describing: self.state), privacy: .public)")
        }
    }

    /// Mark that the backend produced at least one token for this transaction.
    public func markFirstTokenReceived() {
        let transitioned = stateLock.withLock { (s: inout LockedState) -> Bool in
            guard s.state == .streaming || s.state == .cancelling else { return false }
            guard !s.didReceiveFirstToken else { return false }
            s.didReceiveFirstToken = true
            return true
        }
        guard transitioned else { return }
        log.info("[\(self.id.uuidString.prefix(8), privacy: .public)] first token received")
    }

    /// streaming → committed. Call when the full response has been received.
    public func commit() {
        let ok = stateLock.withLock { (s: inout LockedState) -> Bool in
            guard s.state == .streaming else { return false }
            s.state = .committed
            return true
        }
        if ok {
            log.info("[\(self.id.uuidString.prefix(8), privacy: .public)] committed")
            resumeAllWaiters()
        } else {
            log.warning("[\(self.id.uuidString.prefix(8), privacy: .public)] commit() in wrong state: \(String(describing: self.state), privacy: .public)")
        }
    }

    /// created|streaming → cancelling. Call when cancel is requested.
    /// After this, the caller MUST await `termination` before touching KV state.
    ///
    /// Accepts `.created` too — if cancel arrives before the stream starts,
    /// we still need a path to terminal (via `markTerminated`). Without this,
    /// `await termination` would deadlock on a `.created` transaction.
    public func cancel() {
        let ok = stateLock.withLock { (s: inout LockedState) -> Bool in
            guard s.state == .created || s.state == .streaming else { return false }
            s.state = .cancelling
            return true
        }
        if ok {
            log.info("[\(self.id.uuidString.prefix(8), privacy: .public)] cancelling — awaiting stream termination")
        } else {
            log.warning("[\(self.id.uuidString.prefix(8), privacy: .public)] cancel() in wrong state: \(String(describing: self.state), privacy: .public)")
        }
    }

    /// created|cancelling|streaming → terminated. Call when the underlying stream has ACTUALLY stopped.
    /// This is the signal that it's safe to reset KV / start a new generation.
    ///
    /// Accepts `.created` for the edge case where cancel arrives before any stream
    /// starts — the transaction was never streaming, so it can terminate directly.
    public func markTerminated(reason: TerminationReason = .userCancelled) {
        let ok = stateLock.withLock { (s: inout LockedState) -> Bool in
            guard s.state == .created || s.state == .cancelling || s.state == .streaming else { return false }
            s.state = .terminated(reason: reason)
            return true
        }
        if ok {
            log.info("[\(self.id.uuidString.prefix(8), privacy: .public)] terminated reason=\(String(describing: reason), privacy: .public)")
            resumeAllWaiters()
        } else {
            log.warning("[\(self.id.uuidString.prefix(8), privacy: .public)] markTerminated() in wrong state: \(String(describing: self.state), privacy: .public)")
        }
    }

    // MARK: - Await Termination

    /// Await until the transaction reaches a terminal state (committed or terminated).
    ///
    /// This is the critical safety mechanism for cancel flows:
    /// ```swift
    /// transaction.cancel()
    /// inference.cancel()
    /// await transaction.termination   // blocks until stream actually stops
    /// resetKVSession()                // now safe
    /// ```
    public var termination: Void {
        get async {
            // Fast path: already terminal
            let alreadyDone = stateLock.withLock { (s: inout LockedState) -> Bool in s.state.isTerminal }
            if alreadyDone { return }

            // Slow path: register continuation and suspend
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                // Check again under lock — might have transitioned while we were setting up
                let done = stateLock.withLock { (s: inout LockedState) -> Bool in s.state.isTerminal }
                if done {
                    continuation.resume()
                    return
                }

                // Assign a unique ID so we can remove exactly our own entry later
                let myID = nextWaiterID.withLock { (id: inout UInt64) -> UInt64 in
                    id += 1
                    return id
                }
                contLock.withLock { (conts: inout [Waiter]) in
                    conts.append(Waiter(id: myID, resume: { continuation.resume() }))
                }

                // Double-check after registration to avoid missed wakeup.
                // Between our append and this check, resumeAllWaiters() may have
                // already drained and resumed our continuation. Use the tagged ID
                // to remove exactly our entry — not someone else's.
                let doneFinal = stateLock.withLock { (s: inout LockedState) -> Bool in s.state.isTerminal }
                if doneFinal, removeWaiter(id: myID) {
                    continuation.resume()
                }
            }
        }
    }

    /// Await terminal state for a bounded time.
    ///
    /// Returns false when the transaction did not reach terminal state. Callers
    /// that need to distinguish timeout from task cancellation should use
    /// `waitForTerminationResult(timeout:)`.
    public func waitForTermination(timeout seconds: TimeInterval) async -> Bool {
        await waitForTerminationResult(timeout: seconds) == .terminated
    }

    /// Await terminal state for a bounded time, preserving cancellation cause.
    ///
    /// Uses continuation wakeup instead of sleep polling, while isolating its
    /// waiter entry so timeout or task cancellation never resumes unrelated
    /// `termination` awaiters.
    public func waitForTerminationResult(timeout seconds: TimeInterval) async -> WaitForTerminationResult {
        if isTerminal { return .terminated }
        if Task.isCancelled { return isTerminal ? .terminated : .cancelled }

        if seconds.isNaN || seconds <= 0 {
            return isTerminal ? .terminated : .timedOut
        }

        let myID = nextWaiterID.withLock { (id: inout UInt64) -> UInt64 in
            id += 1
            return id
        }
        let gate = TimedTerminationGate()

        // 防止超大超时值或 .infinity 在浮点转 UInt64 时发生运行时溢出崩溃：
        // 当超时为无穷大或换算后的纳秒数超过 UInt64.max / 2 安全上限时，不启动超时睡眠竞争。
        let maxSafeNanoseconds = UInt64.max / 2
        let timeoutNanoseconds: UInt64? = {
            guard seconds.isFinite else { return nil }
            let scaled = (seconds * 1_000_000_000).rounded(.up)
            guard scaled > 0, scaled < Double(maxSafeNanoseconds) else { return nil }
            return UInt64(scaled)
        }()

        let result = await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<WaitForTerminationResult, Never>) in
                if self.isTerminal {
                    continuation.resume(returning: .terminated)
                    return
                }
                guard gate.install(continuation) else {
                    return
                }

                self.contLock.withLock { (conts: inout [Waiter]) in
                    conts.append(Waiter(id: myID, resume: {
                        gate.resolve(.terminated)
                    }))
                }

                if self.isTerminal {
                    _ = self.removeWaiter(id: myID)
                    gate.resolve(.terminated)
                    return
                }

                if let timeoutNanoseconds {
                    let timerTask = Task.detached { [weak self] in
                        do {
                            try await Task.sleep(nanoseconds: timeoutNanoseconds)
                        } catch {
                            return
                        }
                        guard let self else {
                            gate.resolve(.timedOut)
                            return
                        }
                        _ = self.removeWaiter(id: myID)
                        gate.resolve(self.isTerminal ? .terminated : .timedOut)
                    }
                    gate.attachTimer(timerTask)
                }
            }
        } onCancel: {
            _ = self.removeWaiter(id: myID)
            gate.resolve(self.isTerminal ? .terminated : .cancelled)
        }

        gate.cancelTimer()
        return result
    }

    // MARK: - Queries

    /// Whether the transaction has reached a terminal state.
    public var isTerminal: Bool {
        state.isTerminal
    }

    /// Elapsed time since creation.
    public var elapsed: TimeInterval {
        Date.now.timeIntervalSince(createdAt)
    }

    // MARK: - Private Helpers

    @discardableResult
    private func removeWaiter(id: UInt64) -> Bool {
        contLock.withLock { (conts: inout [Waiter]) -> Bool in
            guard let idx = conts.firstIndex(where: { $0.id == id }) else { return false }
            conts.remove(at: idx)
            return true
        }
    }

    /// Resume all waiting continuations. Called after state becomes terminal.
    private func resumeAllWaiters() {
        let waiters = contLock.withLock { (conts: inout [Waiter]) -> [Waiter] in
            let copy = conts
            conts.removeAll()
            return copy
        }
        for w in waiters { w.resume() }
    }
}

private final class TimedTerminationGate: @unchecked Sendable {
    private struct GateState {
        var continuation: CheckedContinuation<GenerationTransaction.WaitForTerminationResult, Never>?
        var pendingResult: GenerationTransaction.WaitForTerminationResult?
        var timerTask: Task<Void, Never>?
        var resolved = false
    }

    private let lock = OSAllocatedUnfairLock(initialState: GateState())

    func install(
        _ continuation: CheckedContinuation<GenerationTransaction.WaitForTerminationResult, Never>
    ) -> Bool {
        let earlyResult = lock.withLock { (s: inout GateState) -> GenerationTransaction.WaitForTerminationResult? in
            if let pending = s.pendingResult {
                s.resolved = true
                return pending
            }
            s.continuation = continuation
            return nil
        }
        if let earlyResult {
            continuation.resume(returning: earlyResult)
            return false
        }
        return true
    }

    func resolve(_ result: GenerationTransaction.WaitForTerminationResult) {
        let action = lock.withLock { (s: inout GateState) -> (
            CheckedContinuation<GenerationTransaction.WaitForTerminationResult, Never>?,
            Task<Void, Never>?
        ) in
            guard !s.resolved else { return (nil, nil) }
            if let cont = s.continuation {
                s.resolved = true
                s.continuation = nil
                let timer = s.timerTask
                s.timerTask = nil
                return (cont, timer)
            }
            s.pendingResult = result
            return (nil, nil)
        }
        action.1?.cancel()
        action.0?.resume(returning: result)
    }

    func attachTimer(_ task: Task<Void, Never>) {
        let shouldCancel = lock.withLock { (s: inout GateState) -> Bool in
            if s.resolved || s.pendingResult != nil {
                return true
            }
            s.timerTask = task
            return false
        }
        if shouldCancel {
            task.cancel()
        }
    }

    func cancelTimer() {
        let timer = lock.withLock { (s: inout GateState) -> Task<Void, Never>? in
            let existing = s.timerTask
            s.timerTask = nil
            return existing
        }
        timer?.cancel()
    }
}

// MARK: - State.isTerminal

public extension GenerationTransaction.State {
    var isTerminal: Bool {
        switch self {
        case .committed, .terminated: return true
        default: return false
        }
    }
}
