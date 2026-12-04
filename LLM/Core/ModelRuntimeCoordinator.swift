import Foundation
import PhoneClawCore
import os
#if canImport(UIKit)
import UIKit
#endif
#if os(iOS) && canImport(AVFAudio)
import AVFAudio
#endif

// MARK: - ModelRuntimeCoordinator
//
// 组合编排 InstallState + RuntimeSessionState + GenerationTransaction。
// 不是全局大状态机，而是三条独立状态流的协调者。
//
// 设计约束:
//   - 不直接持有任何推理框架类型（只持有 InferenceService 协议引用）
//   - 所有状态变更通过显式方法，带 guard 前置条件
//   - @Observable 让 SwiftUI 可以直接绑定 sessionState
//   - 线程安全：所有状态变更在 @MainActor 上
//
// 迁移策略:
//   Phase 3a: 创建 Coordinator，AgentEngine 持有它但不用它          ✅
//   Phase 3b: AgentEngine.reloadModel() 开始委托给 Coordinator       ✅
//   Phase 3c: UI 层从 inference.isLoaded 迁移到 coordinator.sessionState ✅
//   Phase 4:  GenerationTransaction 接入生成流 + 取消安全             ✅
//
// 与 AgentEngine 的关系:
//   AgentEngine 当前是 God Class (2051行)。Coordinator 从中抽出:
//   - 模型 load/unload 编排
//   - 后端切换逻辑
//   - 生成事务管理
//   AgentEngine 保留: 路由、Prompt 构建、工具调用、UI 消息管理

@Observable
@MainActor
public final class ModelRuntimeCoordinator {

    // MARK: - Three State Lines
    //
    // 注:InstallState (per-model) 在 plan §3.2 中是 Coordinator 的一条主线,
    // 但 v1.3 LiteRTModelStore 内部仍用 legacy `ModelInstallState` 维护安装状态,
    // UI 也直接读 `installer.installStates`。Coordinator 这里不重复持有,避免
    // 双源数据漂移。如果 v2 引入 SHA256 校验/verifying 中间态,会从这里收回。

    /// Active session 运行时状态
    public private(set) var sessionState: RuntimeSessionState = .idle

    /// 当前生成事务 (nil = 无活跃生成)
    public private(set) var currentTransaction: GenerationTransaction?

    // MARK: - Dependencies

    /// 底层推理服务
    private let inference: InferenceService

    /// 模型安装管理器 (用于查询安装状态)
    private let installer: ModelInstaller

    /// 指定模型是否必须先有本地资产才能 load。远程端点和系统模型不需要。
    private let requiresLocalArtifact: (String) -> Bool

    /// 最后一次成功 load/switch 使用的 backend。
    /// 用于 generating → ready 和 cancel → ready 回退时恢复 backend 信息。
    private var lastKnownBackend: String = "cpu"

    private let generationTerminationTimeout: TimeInterval = 8

    /// 外部显式声明当前是否持有合法的后台 GPU 续期任务 (如 BGContinuedProcessingTask)。
    public var isBackgroundGPUContinuationActive: Bool = false

    /// 可选的后台推理豁免判定闭包，供宿主按需扩展自定义豁免规则。
    @ObservationIgnored
    public var backgroundExecutionExemption: (() -> Bool)?

    @ObservationIgnored
    private var isAppInBackground: Bool = false

    @ObservationIgnored
    nonisolated(unsafe) private var lifecycleObserverTokens: [NSObjectProtocol] = []

    private let log = Logger(subsystem: "PhoneClaw", category: "Coordinator")

    public enum CancelGenerationResult: Equatable, Sendable {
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

    public enum UnloadResult: Equatable, Sendable {
        case noActiveRuntime
        case unloaded
        case deferred(CancelGenerationResult)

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

    // MARK: - Init

    public init(
        inference: InferenceService,
        installer: ModelInstaller,
        requiresLocalArtifact: @escaping (String) -> Bool = { !$0.hasPrefix("remote::") }
    ) {
        self.inference = inference
        self.installer = installer
        self.requiresLocalArtifact = requiresLocalArtifact
        configureLifecycleObservers()
    }

    deinit {
        for token in lifecycleObserverTokens {
            NotificationCenter.default.removeObserver(token)
        }
    }

    // MARK: - Load Model

    /// 加载模型。
    ///
    /// 前置条件:
    ///   - 模型已安装 (installer.installState == .downloaded/.bundled)
    ///   - sessionState 为 idle 或 ready（ready 时先 unload）
    ///
    /// 状态流: idle → loading → ready | failed
    public func load(modelID: String, backend: String) async throws {
        // Guard: LiteRT bootstrap 必须已完成
        if !LiteRTBootstrap.isBootstrapped {
            log.fault("load() called before LiteRTBootstrap.bootstrap()! GPU may not work.")
            assertionFailure("LiteRTBootstrap.bootstrap() must be called in @main init() before any load()")
        }

        // Guard: 模型必须已安装 (远程端点 / 系统模型无本地资产, 跳过此门禁)。
        if requiresLocalArtifact(modelID) {
            let state = installer.installState(for: modelID)
            guard state == .downloaded || state == .bundled else {
                log.error("load(\(modelID, privacy: .public)) rejected: not installed (state=\(String(describing: state), privacy: .public))")
                throw CoordinatorError.modelNotInstalled(modelID)
            }
        }

        // Guard: 如果有 active session，先 unload
        if case .ready = sessionState {
            let unloadResult = await unload()
            guard unloadResult.canStartNewRuntime else {
                throw CoordinatorError.invalidStateTransition("Cannot load after unload result \(unloadResult)")
            }
        } else if case .generating = sessionState {
            let cancelResult = await cancelCurrentGeneration()
            guard cancelResult.canStartNewRuntime else {
                log.warning("load(\(modelID, privacy: .public)) deferred: active generation cancellation result=\(String(describing: cancelResult), privacy: .public)")
                throw CoordinatorError.invalidStateTransition("Cannot load while generation cancellation is \(cancelResult)")
            }
            let unloadResult = await unload()
            guard unloadResult.canStartNewRuntime else {
                throw CoordinatorError.invalidStateTransition("Cannot load after unload result \(unloadResult)")
            }
        }

        guard sessionState == .idle || sessionState.isStable else {
            log.error("load(\(modelID, privacy: .public)) rejected: sessionState=\(String(describing: self.sessionState), privacy: .public)")
            throw CoordinatorError.invalidStateTransition("Cannot load from \(sessionState)")
        }

        // Transition: idle → loading
        transition(to: .loading(modelID: modelID, phase: .loadingWeights))
        PCLog.modelLoadStarted(modelID: modelID, backend: backend)
        log.info("load(\(modelID, privacy: .public), backend=\(backend, privacy: .public)) started")

        do {
            inference.setPreferredBackend(backend)
            try await inference.load(modelID: modelID)

            // Transition: loading → ready
            lastKnownBackend = backend
            transition(to: .ready(modelID: modelID, backend: backend))
            log.info("load(\(modelID, privacy: .public)) → ready")
        } catch {
            // Transition: loading → failed
            let runtimeError = RuntimeError.from(error, backend: backend)
            transition(to: .failed(runtimeError))
            log.error("load(\(modelID, privacy: .public)) failed: \(error.localizedDescription, privacy: .public)")
            throw error
        }
    }

    // MARK: - Switch Backend

    /// 切换后端 (CPU↔GPU)。
    ///
    /// 前置条件: sessionState == .ready
    /// 状态流: ready → switching → loading → ready | failed
    public func switchBackend(to newBackend: String) async throws {
        guard case .ready(let modelID, let currentBackend) = sessionState else {
            throw CoordinatorError.invalidStateTransition("switchBackend requires .ready state")
        }
        guard newBackend != currentBackend else {
            log.info("switchBackend: already on \(newBackend, privacy: .public), no-op")
            return
        }

        // Transition: ready → switching
        transition(to: .switching(
            from: BackendSwitch(modelID: modelID, backend: currentBackend),
            to: BackendSwitch(modelID: modelID, backend: newBackend)
        ))
        log.info("switchBackend(\(currentBackend, privacy: .public) → \(newBackend, privacy: .public))")

        // Synchronous teardown of old engine — must complete before new engine creation
        await inference.unloadAsync()

        // Transition: switching → loading
        transition(to: .loading(modelID: modelID, phase: .loadingWeights))

        do {
            inference.setPreferredBackend(newBackend)
            try await inference.load(modelID: modelID)
            lastKnownBackend = newBackend
            transition(to: .ready(modelID: modelID, backend: newBackend))
            log.info("switchBackend → ready on \(newBackend, privacy: .public)")
        } catch {
            // Switch failed — offer recovery to original backend
            let runtimeError = RuntimeError(
                message: "\(newBackend.uppercased()) engine creation failed",
                category: .engineCreationFailed,
                recoveryOptions: [.switchBackend(currentBackend), .retry]
            )
            transition(to: .failed(runtimeError))
            log.error("switchBackend failed: \(error.localizedDescription, privacy: .public)")
            throw error
        }
    }

    // MARK: - Begin Generation

    /// 创建一个新的生成事务。
    ///
    /// 前置条件: sessionState == .ready, 无活跃 transaction
    /// 状态流: ready → generating
    ///
    /// 返回 transaction 对象，调用方负责:
    ///   1. 调 txn.begin() 当 stream 开始产出
    ///   2. 调 txn.commit() 当 stream 正常结束
    ///   3. 或调 txn.cancel() + await txn.termination 当需要取消
    public func beginGeneration() -> GenerationTransaction {
        guard case .ready(let modelID, _) = sessionState else {
            fatalError("beginGeneration() called in wrong state: \(sessionState)")
        }
        precondition(
            currentTransaction == nil || currentTransaction!.isTerminal,
            "Previous transaction \(currentTransaction?.id.uuidString ?? "?") still active"
        )

        let txn = GenerationTransaction(modelID: modelID)
        currentTransaction = txn
        transition(to: .generating(modelID: modelID, txnID: txn.id))
        log.info("beginGeneration txn=\(txn.id.uuidString.prefix(8), privacy: .public)")
        return txn
    }

    /// Non-crashing generation entry for user-facing paths.
    ///
    /// A stale UI tap or a model autoload race can reach the generation path
    /// while the coordinator is no longer `.ready`. In TestFlight/release that
    /// must be a rejected turn, not a process abort.
    public func beginGenerationIfPossible() -> GenerationTransaction? {
        guard case .ready(let modelID, _) = sessionState else {
            log.warning("beginGeneration rejected: sessionState=\(String(describing: self.sessionState), privacy: .public)")
            return nil
        }
        if let currentTransaction, !currentTransaction.isTerminal {
            log.warning("beginGeneration rejected: transaction \(currentTransaction.id.uuidString.prefix(8), privacy: .public) still active")
            return nil
        }
        if isAppInBackground, !shouldAllowBackgroundGPUExecution() {
            log.warning("beginGeneration rejected: background Metal GPU execution is not exempt")
            return nil
        }

        let txn = GenerationTransaction(modelID: modelID)
        currentTransaction = txn
        transition(to: .generating(modelID: modelID, txnID: txn.id))
        log.info("beginGeneration txn=\(txn.id.uuidString.prefix(8), privacy: .public)")
        return txn
    }

    /// Recover a non-terminal transaction when the backend has stopped or failed
    /// to honor cancellation within a bounded wait.
    ///
    /// This handles the no-answer failure mode where an owner path returned before
    /// `finishTurn()`, leaving the coordinator in `.generating` even though no
    /// inference stream is active. If the backend is still generating, we request
    /// cancellation and only reset KV after termination. A timeout isolates the
    /// runtime instead of returning to `.ready` with unknown native state.
    public func recoverStuckGenerationIfBackendIdle(
        minimumAge: TimeInterval,
        reason: String
    ) async -> GenerationTransaction? {
        guard let txn = currentTransaction,
              !txn.isTerminal,
              txn.elapsed >= minimumAge else {
            return nil
        }

        if inference.isGenerating {
            inference.cancel()
            let terminationResult = await txn.waitForTerminationResult(timeout: generationTerminationTimeout)
            switch terminationResult {
            case .terminated:
                break
            case .timedOut:
                if !inference.isGenerating {
                    txn.markTerminated(reason: .error(reason))
                    break
                }
                let timeoutResult = await waitOneMoreWindowIfStillPrefilling(
                    txn,
                    operation: "recoverStuckGenerationIfBackendIdle"
                )
                if timeoutResult == .terminated {
                    break
                }
                if timeoutResult == .cancelled {
                    if !inference.isGenerating {
                        txn.markTerminated(reason: .error(reason))
                        break
                    }
                    log.warning("recoverStuckGenerationIfBackendIdle cancelled while backend is still generating; leaving txn=\(txn.id.uuidString.prefix(8), privacy: .public) active")
                    return txn
                }
                if !inference.isGenerating {
                    txn.markTerminated(reason: .error(reason))
                    break
                }
                await abandonTimedOutGeneration(
                    txn,
                    message: "Generation timed out and the runtime was isolated. Restart the app before retrying.",
                    logDetail: "recoverStuckGenerationIfBackendIdle reason=\(reason)"
                )
                return txn
            case .cancelled:
                if !inference.isGenerating {
                    txn.markTerminated(reason: .error(reason))
                    break
                }
                log.warning("recoverStuckGenerationIfBackendIdle cancelled while backend is still generating; leaving txn=\(txn.id.uuidString.prefix(8), privacy: .public) active")
                return txn
            }
        } else {
            txn.markTerminated(reason: .error(reason))
        }

        if txn.didBeginStreaming {
            await inference.resetKVSession()
        }
        if case .generating(let modelID, _) = sessionState {
            transition(to: .ready(modelID: modelID, backend: lastKnownBackend))
        }
        log.warning("recovered stuck transaction \(txn.id.uuidString.prefix(8), privacy: .public), reason=\(reason, privacy: .public)")
        return txn
    }

    /// 当前 transaction 完成后，回到 ready。
    ///
    /// 调用方在 stream 结束后调用此方法。内部会检查 transaction 是否已 terminal。
    public func completeGeneration() {
        guard let txn = currentTransaction, txn.isTerminal else {
            log.warning("completeGeneration() called but transaction not terminal")
            return
        }
        guard case .generating(let modelID, _) = sessionState else {
            log.warning("completeGeneration() called in wrong state: \(String(describing: self.sessionState), privacy: .public)")
            return
        }

        transition(to: .ready(modelID: modelID, backend: lastKnownBackend))
        log.info("completeGeneration → ready")
    }

    // MARK: - Cancel Generation

    /// 取消当前生成。等待底层 stream 真正终止后才允许 reset KV。
    ///
    /// 安全保证: await 返回时，底层 stream 已完全停止，可以安全 reset KV session。
    ///
    /// 调用方式 (Phase 4):
    ///   AgentEngine.cancelActiveGeneration() 先同步调 txn.cancel() + inference.cancel()
    ///   以保证 UI 即时响应，然后 Task 调此方法做异步清理。因此此方法需要处理:
    ///   - txn 已经是 .cancelling (AgentEngine 预先设置)
    ///   - txn 已经是 terminal (onComplete 中 finishTurn() 先于本方法执行)
    @discardableResult
    public func cancelCurrentGeneration() async -> CancelGenerationResult {
        guard let txn = currentTransaction else { return .noActiveTransaction }

        if txn.isTerminal {
            // onComplete → finishTurn() 已经 terminated 了 txn.
            // 仍然 reset KV 以确保安全 — stream 此时必定已停止.
            await inference.resetKVSession()
        } else {
            // 判断是否有活跃 stream 需要等待。
            //
            // 关键：不能用 txn.state 判断，因为 AgentEngine 的 split-cancel 模式
            // 会在此方法执行前同步调 txn.cancel()，把 .created/.streaming 都变成
            // .cancelling。用 didBeginStreaming 区分：
            //   - true:  begin() 曾被调用 → inference.generate() 已跑 → onComplete
            //            最终会触发 finishTurn() → markTerminated() → 解除 await
            //   - false: begin() 从未调用 → stream 从未开始 → 不会有 onComplete →
            //            必须直接 markTerminated()，否则 await txn.termination 永远挂起
            let didBeginStreaming = txn.didBeginStreaming
            let needsStreamWait = didBeginStreaming && inference.isGenerating

            if txn.state != .cancelling {
                txn.cancel()
            }

            if needsStreamWait {
                inference.cancel()

                // 关键：等待 stream 真正终止。若底层不回调, 不能无限挂起。
                // onComplete → finishTurn() 会 markTerminated(), 解除此 await。
                let terminationResult = await txn.waitForTerminationResult(timeout: generationTerminationTimeout)
                switch terminationResult {
                case .terminated:
                    break
                case .timedOut:
                    if !inference.isGenerating {
                        txn.markTerminated(reason: .userCancelled)
                        break
                    }
                    let timeoutResult = await waitOneMoreWindowIfStillPrefilling(
                        txn,
                        operation: "cancelCurrentGeneration"
                    )
                    if timeoutResult == .terminated {
                        break
                    }
                    if timeoutResult == .cancelled {
                        if !inference.isGenerating {
                            txn.markTerminated(reason: .userCancelled)
                            break
                        }
                        log.warning("cancelCurrentGeneration wait cancelled while backend is still generating; leaving txn=\(txn.id.uuidString.prefix(8), privacy: .public) active")
                        return .deferred
                    }
                    if !inference.isGenerating {
                        txn.markTerminated(reason: .userCancelled)
                        break
                    }
                    await abandonTimedOutGeneration(
                        txn,
                        message: "Generation cancellation timed out and the runtime was isolated. Restart the app before retrying.",
                        logDetail: "cancelCurrentGeneration"
                    )
                    return .isolated
                case .cancelled:
                    if !inference.isGenerating {
                        txn.markTerminated(reason: .userCancelled)
                        break
                    }
                    log.warning("cancelCurrentGeneration wait cancelled while backend is still generating; leaving txn=\(txn.id.uuidString.prefix(8), privacy: .public) active")
                    return .deferred
                }

                // stream 已终止，reset KV
                await inference.resetKVSession()
            } else {
                // Stream never started, or the backend already stopped before the
                // coordinator observed completion — mark terminated directly.
                txn.markTerminated(reason: .userCancelled)
                if didBeginStreaming {
                    await inference.resetKVSession()
                }
            }
        }

        if case .generating(let modelID, _) = sessionState {
            transition(to: .ready(modelID: modelID, backend: lastKnownBackend))
        }
        log.info("cancelCurrentGeneration complete")
        return .completed
    }

    // MARK: - Unload

    /// 卸载当前模型。
    ///
    /// 状态流: ready → unloading → idle
    @discardableResult
    public func unload() async -> UnloadResult {
        switch sessionState {
        case .idle:
            return .noActiveRuntime
        case .generating:
            let cancelResult = await cancelCurrentGeneration()
            guard cancelResult.canStartNewRuntime else {
                log.warning("unload deferred: active generation cancellation result=\(String(describing: cancelResult), privacy: .public)")
                return .deferred(cancelResult)
            }
        default:
            break
        }

        if let modelID = sessionState.activeModelID {
            transition(to: .unloading(modelID: modelID))
        }

        await inference.unloadAsync()
        transition(to: .idle)
        log.info("unload → idle")
        return .unloaded
    }

    // MARK: - Recovery

    /// 从 failed 状态恢复。
    public func recover(option: RuntimeError.RecoveryOption) async throws {
        guard case .failed(let error) = sessionState else {
            throw CoordinatorError.invalidStateTransition("recover requires .failed state")
        }

        switch option {
        case .retry:
            // 回到 idle，让调用方重新 load
            transition(to: .idle)

        case .switchBackend(let backend):
            transition(to: .idle)
            // 调用方需要重新 load with new backend
            log.info("recover: will switch to \(backend, privacy: .public)")

        case .redownloadModel:
            transition(to: .idle)
            log.info("recover: user will redownload model")

        case .reduceKVCache:
            transition(to: .idle)
            log.info("recover: user will reduce KV cache")
        }

        _ = error // suppress unused warning
    }

    // MARK: - Private

    private func transition(to newState: RuntimeSessionState) {
        if let error = RuntimeSessionTransition.validate(from: sessionState, to: newState) {
            log.fault("Invalid state transition: \(String(describing: self.sessionState), privacy: .public) → \(String(describing: newState), privacy: .public): \(error, privacy: .public)")
            assertionFailure(error)
            // In release, force the transition anyway to avoid deadlocking
        }
        sessionState = newState
    }

    private func abandonTimedOutGeneration(
        _ txn: GenerationTransaction,
        message: String,
        logDetail: String
    ) async {
        let runtimeError = RuntimeError(
            message: message,
            category: .other,
            recoveryOptions: []
        )

        if currentTransaction?.id == txn.id {
            currentTransaction = nil
        }
        if case .generating = sessionState {
            transition(to: .failed(runtimeError))
        }

        await inference.abandonActiveRuntime(reason: message)
        log.error("\(logDetail, privacy: .public) timed out for txn=\(txn.id.uuidString.prefix(8), privacy: .public); runtime isolated")
    }

    private func waitOneMoreWindowIfStillPrefilling(
        _ txn: GenerationTransaction,
        operation: String
    ) async -> GenerationTransaction.WaitForTerminationResult {
        guard !txn.didReceiveFirstToken else {
            return .timedOut
        }

        log.warning("\(operation, privacy: .public) timed out before first token for txn=\(txn.id.uuidString.prefix(8), privacy: .public); waiting one more bounded window")
        return await txn.waitForTerminationResult(timeout: generationTerminationTimeout)
    }

    // MARK: - Background GPU Guard (Live & LiveLand Exempt)

    private func configureLifecycleObservers() {
        #if canImport(UIKit)
        let center = NotificationCenter.default
        isAppInBackground = UIApplication.shared.applicationState == .background

        lifecycleObserverTokens = [
            center.addObserver(
                forName: UIApplication.didEnterBackgroundNotification,
                object: nil,
                queue: nil
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.handleApplicationDidEnterBackground()
                }
            },
            center.addObserver(
                forName: UIApplication.willEnterForegroundNotification,
                object: nil,
                queue: nil
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.isAppInBackground = false
                }
            },
            center.addObserver(
                forName: UIApplication.didBecomeActiveNotification,
                object: nil,
                queue: nil
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.isAppInBackground = false
                }
            }
        ]
        #endif
    }

    private func handleApplicationDidEnterBackground() {
        isAppInBackground = true
        guard !shouldAllowBackgroundGPUExecution() else {
            log.info("didEnterBackground: background inference exempt (non-Metal or active Live/LiveLand session)")
            return
        }

        guard let txn = currentTransaction, !txn.isTerminal else { return }
        log.warning("didEnterBackground: cancelling non-exempt Metal GPU generation txn=\(txn.id.uuidString.prefix(8), privacy: .public)")
        inference.cancel()
        Task { @MainActor [weak self] in
            _ = await self?.cancelCurrentGeneration()
        }
    }

    /// 判断当前是否允许在后台执行推理：
    /// 1. 非本进程 Metal GPU 后端 (CPU / Remote / FoundationModels) 天然安全放行；
    /// 2. 持有外部后台 GPU 续期标志、自定义豁免闭包或处于 Live 持久化会话时豁免；
    /// 3. iOS 处于活跃的 `.playAndRecord` 后台语音链路 (Live 锁屏语音 / LiveLand 灵动岛后台技能) 时豁免。
    private func shouldAllowBackgroundGPUExecution() -> Bool {
        guard inference.usesMetalGPU else { return true }
        if isBackgroundGPUContinuationActive
            || backgroundExecutionExemption?() == true
            || inference.isLiveSessionActive {
            return true
        }
        #if os(iOS) && canImport(AVFAudio)
        let audioSession = AVAudioSession.sharedInstance()
        if audioSession.category == .playAndRecord, !audioSession.currentRoute.inputs.isEmpty {
            return true
        }
        #endif
        return false
    }

}

// MARK: - CoordinatorError

public enum CoordinatorError: LocalizedError {
    case modelNotInstalled(String)
    case invalidStateTransition(String)
    case transactionStillActive

    public var errorDescription: String? {
        switch self {
        case .modelNotInstalled(let id):
            return "Model '\(id)' is not installed"
        case .invalidStateTransition(let detail):
            return "Invalid state transition: \(detail)"
        case .transactionStillActive:
            return "Previous generation transaction is still active"
        }
    }
}

// MARK: - RuntimeError Factory

public extension RuntimeError {
    /// Create a RuntimeError from a raw Error, inferring category and recovery options.
    static func from(_ error: Error, backend: String = "cpu") -> RuntimeError {
        let message = error.localizedDescription

        // Classify the error
        if message.contains("engine_create returned NULL") || message.contains("engine init failed") {
            return RuntimeError(
                message: message,
                category: .engineCreationFailed,
                recoveryOptions: backend == "gpu"
                    ? [.switchBackend("cpu"), .retry]
                    : [.retry, .reduceKVCache]
            )
        }

        if message.contains("memory") || message.contains("jetsam") || message.contains("Metal") {
            return RuntimeError(
                message: message,
                category: .outOfMemory,
                recoveryOptions: [.switchBackend("cpu"), .reduceKVCache]
            )
        }

        if message.contains("corrupt") || message.contains("file size") {
            return RuntimeError(
                message: message,
                category: .modelFileCorrupt,
                recoveryOptions: [.redownloadModel]
            )
        }

        return RuntimeError(
            message: message,
            category: .other,
            recoveryOptions: [.retry]
        )
    }
}
