import Foundation
import PhoneClawCore
import os
#if canImport(UIKit)
import UIKit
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

@MainActor
private final class InferenceGenerationBackendAdapter: GenerationBackendControlling {
    private let inference: InferenceService

    init(inference: InferenceService) {
        self.inference = inference
    }

    var isGenerating: Bool {
        inference.isGenerating
    }

    func cancel() {
        inference.cancel()
    }

    func resetKVSession() async {
        await inference.resetKVSession()
    }

    func abandonActiveRuntime(reason: String) async {
        await inference.abandonActiveRuntime(reason: reason)
    }

    func unloadAsync() async {
        await inference.unloadAsync()
    }
}

@Observable
@MainActor
public final class ModelRuntimeCoordinator {

    // MARK: - Three State Lines
    //
    // 注:InstallState (per-model) 在 plan §3.2 中是 Coordinator 的一条主线,
    // 但 v1.3 LiteRTModelStore 内部仍用 legacy `ModelInstallState` 维护安装状态,
    // UI 也直接读 `installer.installStates`。Coordinator 这里不重复持有,避免
    // 双源数据漂移。如果 v2 引入 SHA256 校验/verifying 中间态,会从这里收回。

    /// Active session 运行时状态（由共享包 `GenerationRecoveryCoordinator` 统一驱动）
    public private(set) var sessionState: RuntimeSessionState = .idle

    /// 当前生成事务 (nil = 无活跃生成)
    public private(set) var currentTransaction: GenerationTransaction?

    /// 当前会话对应的权威主后端（严格区分主推理后端与多模态视觉编码器 GPU）。
    public var activePrimaryBackend: String? {
        switch sessionState {
        case .ready(_, let backend):
            return backend
        case .switching(_, let target):
            return target.backend
        case .loading:
            return pendingLoadBackend
        case .generating:
            return recoveryCoordinator.lastKnownPrimaryBackend
        case .idle, .unloading, .failed:
            return nil
        }
    }

    // MARK: - Dependencies

    /// 底层推理服务
    private let inference: InferenceService

    /// 模型安装管理器 (用于查询安装状态)
    private let installer: ModelInstaller

    /// 指定模型是否必须先有本地资产才能 load。远程端点和系统模型不需要。
    private let requiresLocalArtifact: (String) -> Bool

    /// 共享包中的跨平台生成事务与卡死恢复状态机
    @ObservationIgnored
    private let recoveryCoordinator: GenerationRecoveryCoordinator

    private let generationTerminationTimeout: TimeInterval = 8

    /// 外部显式声明当前是否持有合法的后台 GPU 续期任务 (如 BGContinuedProcessingTask)。
    public var isBackgroundGPUContinuationActive: Bool = false

    /// 可选的后台推理豁免判定闭包，供宿主按需扩展自定义豁免规则。
    @ObservationIgnored
    public var backgroundExecutionExemption: (() -> Bool)?

    /// 测试可注入的后台状态覆盖值；为 `nil` 时在 iOS 上实时读取 `UIApplication.shared.applicationState` 与生命周期通知。
    @ObservationIgnored
    public var backgroundStateOverride: Bool?

    @ObservationIgnored
    public private(set) var isAppInBackground: Bool = false

    @ObservationIgnored
    private var notificationReportedBackground: Bool = false

    @ObservationIgnored
    private var pendingLoadBackend: String?

    @ObservationIgnored
    nonisolated(unsafe) private var lifecycleObserverTokens: [NSObjectProtocol] = []

    private let log = Logger(subsystem: "PhoneClaw", category: "Coordinator")

    public typealias CancelGenerationResult = GenerationCancelResult
    public typealias UnloadResult = GenerationUnloadResult

    // MARK: - Init

    public init(
        inference: InferenceService,
        installer: ModelInstaller,
        requiresLocalArtifact: @escaping (String) -> Bool = { !$0.hasPrefix("remote::") }
    ) {
        self.inference = inference
        self.installer = installer
        self.requiresLocalArtifact = requiresLocalArtifact
        let adapter = InferenceGenerationBackendAdapter(inference: inference)
        self.recoveryCoordinator = GenerationRecoveryCoordinator(
            backend: adapter,
            terminationTimeout: generationTerminationTimeout
        )
        configureRecoveryCoordinatorCallbacks()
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

        // Guard: 后台非豁免状态下禁止加载本地 Metal GPU 后端
        if refreshAppBackgroundState(),
           targetUsesLocalMetalGPU(modelID: modelID, backend: backend),
           !shouldAllowBackgroundGPUExecution(requiresMetalGPU: true) {
            log.error("load(\(modelID, privacy: .public), backend=\(backend, privacy: .public)) rejected: background Metal GPU execution disallowed")
            throw CoordinatorError.backgroundGPUExecutionDisallowed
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

        // 卸载异步等待结束后再次校验后台 Metal GPU 门禁，防止在 unload 挂起窗口内进入后台。
        if refreshAppBackgroundState(),
           targetUsesLocalMetalGPU(modelID: modelID, backend: backend),
           !shouldAllowBackgroundGPUExecution(requiresMetalGPU: true) {
            log.error("load(\(modelID, privacy: .public), backend=\(backend, privacy: .public)) aborted after unload: background Metal GPU execution disallowed")
            throw CoordinatorError.backgroundGPUExecutionDisallowed
        }

        switch sessionState {
        case .idle, .failed:
            break
        default:
            log.error("load(\(modelID, privacy: .public)) rejected: sessionState=\(String(describing: self.sessionState), privacy: .public)")
            throw CoordinatorError.invalidStateTransition("Cannot load from \(sessionState)")
        }

        // Transition: idle | failed → loading（绑定单调递增代际，阻断并发 unload / 二次 load 交错覆盖）
        let operationGeneration = recoveryCoordinator.bumpLifecycleGeneration()
        pendingLoadBackend = backend
        defer {
            if recoveryCoordinator.currentLifecycleGeneration == operationGeneration {
                pendingLoadBackend = nil
            }
        }
        transition(to: .loading(modelID: modelID, phase: .loadingWeights))
        PCLog.modelLoadStarted(modelID: modelID, backend: backend)
        log.info("load(\(modelID, privacy: .public), backend=\(backend, privacy: .public)) started")

        do {
            inference.setPreferredBackend(backend)
            try await inference.load(modelID: modelID)

            // 如果在异步加载期间已被并发操作取代：
            // - 若存在新代际接管，严禁调用 unloadAsync() 误卸新模型；
            // - 仅当协调器已停在 .idle（无新代际接管）且底层后端残留孤儿加载态时才执行回收。
            guard recoveryCoordinator.ownsCompletedLoad(
                operationGeneration: operationGeneration,
                expectedModelID: modelID
            ) else {
                if recoveryCoordinator.shouldTeardownOrphanedLoad(operationGeneration: operationGeneration),
                   inference.isLoaded {
                    await inference.unloadAsync()
                }
                throw CoordinatorError.invalidStateTransition("Load superseded while in \(sessionState)")
            }

            if refreshAppBackgroundState(),
               targetUsesLocalMetalGPU(modelID: modelID, backend: backend),
               !shouldAllowBackgroundGPUExecution(requiresMetalGPU: true) {
                log.warning("load(\(modelID, privacy: .public)) entered background without GPU exemption; unloading immediately")
                await inference.unloadAsync()
                let disallowedError = CoordinatorError.backgroundGPUExecutionDisallowed
                if recoveryCoordinator.currentLifecycleGeneration == operationGeneration,
                   case .loading = sessionState {
                    transition(to: .failed(RuntimeError.from(disallowedError, backend: backend)))
                }
                throw disallowedError
            }

            // Transition: loading → ready
            transition(to: .ready(modelID: modelID, backend: backend), lastKnownBackend: backend)
            log.info("load(\(modelID, privacy: .public)) → ready")
        } catch {
            // 仅当操作代际未变且仍处于本轮 .loading 态时迁移至 .failed，绝不覆盖并发 unload 的 .unloading / .idle 状态。
            if recoveryCoordinator.ownsCompletedLoad(
                operationGeneration: operationGeneration,
                expectedModelID: modelID
            ) {
                let runtimeError = RuntimeError.from(error, backend: backend)
                transition(to: .failed(runtimeError))
            }
            log.error("load(\(modelID, privacy: .public)) failed: \(error.localizedDescription, privacy: .public)")
            throw error
        }
    }

    // MARK: - Switch Backend

    /// 切换到指定模型与目标后端。当模型与当前就绪模型相同时走 `switchBackend(to:)`，否则走完整 `load(modelID:backend:)`。
    public func switchBackend(toModelID modelID: String, backend newBackend: String) async throws {
        if refreshAppBackgroundState(),
           targetUsesLocalMetalGPU(modelID: modelID, backend: newBackend),
           !shouldAllowBackgroundGPUExecution(requiresMetalGPU: true) {
            log.error("switchBackend(toModelID=\(modelID, privacy: .public), backend=\(newBackend, privacy: .public)) rejected: background Metal GPU execution disallowed")
            throw CoordinatorError.backgroundGPUExecutionDisallowed
        }
        if case .ready(let activeModelID, _) = sessionState, activeModelID == modelID {
            try await switchBackend(to: newBackend)
        } else {
            try await load(modelID: modelID, backend: newBackend)
        }
    }

    /// 切换后端 (CPU↔GPU)。
    ///
    /// 前置条件: sessionState == .ready
    /// 状态流: ready → switching → loading → ready | failed
    public func switchBackend(to newBackend: String) async throws {
        guard case .ready(let modelID, let currentBackend) = sessionState else {
            throw CoordinatorError.invalidStateTransition("switchBackend requires .ready state")
        }
        if refreshAppBackgroundState(),
           targetUsesLocalMetalGPU(modelID: modelID, backend: newBackend),
           !shouldAllowBackgroundGPUExecution(requiresMetalGPU: true) {
            log.error("switchBackend(\(currentBackend, privacy: .public) → \(newBackend, privacy: .public)) rejected: background Metal GPU execution disallowed")
            throw CoordinatorError.backgroundGPUExecutionDisallowed
        }
        guard newBackend != currentBackend else {
            log.info("switchBackend: already on \(newBackend, privacy: .public), no-op")
            return
        }

        // Transition: ready → switching（绑定操作代际）
        let operationGeneration = recoveryCoordinator.bumpLifecycleGeneration()
        transition(to: .switching(
            from: BackendSwitch(modelID: modelID, backend: currentBackend),
            to: BackendSwitch(modelID: modelID, backend: newBackend)
        ))
        log.info("switchBackend(\(currentBackend, privacy: .public) → \(newBackend, privacy: .public))")

        // Synchronous teardown of old engine — must complete before new engine creation
        await inference.unloadAsync()

        // 挂起等待旧引擎销毁期间若被并发 unload() 打断，必须立即中止切换，严禁从 .unloading/.idle 非法跳转或诈尸重载！
        guard recoveryCoordinator.currentLifecycleGeneration == operationGeneration,
              case .switching = sessionState else {
            throw CoordinatorError.invalidStateTransition("Backend switch superseded during unload while in \(sessionState)")
        }

        if refreshAppBackgroundState(),
           targetUsesLocalMetalGPU(modelID: modelID, backend: newBackend),
           !shouldAllowBackgroundGPUExecution(requiresMetalGPU: true) {
            let disallowedError = CoordinatorError.backgroundGPUExecutionDisallowed
            let runtimeError = RuntimeError(
                message: disallowedError.localizedDescription,
                category: .backendNotAvailable,
                recoveryOptions: [.switchBackend(currentBackend), .retry]
            )
            transition(to: .failed(runtimeError))
            throw disallowedError
        }

        // Transition: switching → loading
        pendingLoadBackend = newBackend
        defer {
            if recoveryCoordinator.currentLifecycleGeneration == operationGeneration {
                pendingLoadBackend = nil
            }
        }
        transition(to: .loading(modelID: modelID, phase: .loadingWeights))

        do {
            inference.setPreferredBackend(newBackend)
            try await inference.load(modelID: modelID)

            guard recoveryCoordinator.ownsCompletedLoad(
                operationGeneration: operationGeneration,
                expectedModelID: modelID
            ) else {
                if recoveryCoordinator.shouldTeardownOrphanedLoad(operationGeneration: operationGeneration),
                   inference.isLoaded {
                    await inference.unloadAsync()
                }
                throw CoordinatorError.invalidStateTransition("Backend switch superseded while in \(sessionState)")
            }

            if refreshAppBackgroundState(),
               targetUsesLocalMetalGPU(modelID: modelID, backend: newBackend),
               !shouldAllowBackgroundGPUExecution(requiresMetalGPU: true) {
                await inference.unloadAsync()
                throw CoordinatorError.backgroundGPUExecutionDisallowed
            }

            transition(to: .ready(modelID: modelID, backend: newBackend), lastKnownBackend: newBackend)
            log.info("switchBackend → ready on \(newBackend, privacy: .public)")
        } catch {
            // Switch failed — 仅在本代际仍处于 .loading 时迁移至 .failed
            if recoveryCoordinator.ownsCompletedLoad(
                operationGeneration: operationGeneration,
                expectedModelID: modelID
            ) {
                let category: RuntimeError.ErrorCategory = (error as? CoordinatorError) == .backgroundGPUExecutionDisallowed
                    ? .backendNotAvailable
                    : .engineCreationFailed
                let runtimeError = RuntimeError(
                    message: "\(newBackend.uppercased()) engine creation failed",
                    category: category,
                    recoveryOptions: [.switchBackend(currentBackend), .retry]
                )
                transition(to: .failed(runtimeError))
            }
            log.error("switchBackend failed: \(error.localizedDescription, privacy: .public)")
            throw error
        }
    }

    // MARK: - Begin Generation

    /// 校验当前是否允许开启生成事务；若处于后台且无 Metal GPU 豁免则抛出 `CoordinatorError.backgroundGPUExecutionDisallowed`。
    public func validateCanBeginGeneration() throws {
        guard case .ready = sessionState else {
            throw CoordinatorError.invalidStateTransition("beginGeneration requires .ready state, got \(sessionState)")
        }
        if let currentTransaction, !currentTransaction.isTerminal {
            throw CoordinatorError.transactionStillActive
        }
        if refreshAppBackgroundState(), !shouldAllowBackgroundGPUExecution() {
            throw CoordinatorError.backgroundGPUExecutionDisallowed
        }
    }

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
        let inBackground = refreshAppBackgroundState()
        precondition(
            !inBackground || shouldAllowBackgroundGPUExecution(),
            "Background Metal GPU execution is disallowed"
        )

        let txn = recoveryCoordinator.beginGeneration(modelID: modelID)
        log.info("beginGeneration txn=\(txn.id.uuidString.prefix(8), privacy: .public)")
        return txn
    }

    /// Non-crashing generation entry for user-facing paths.
    ///
    /// A stale UI tap or a model autoload race can reach the generation path
    /// while the coordinator is no longer `.ready`. In TestFlight/release that
    /// must be a rejected turn, not a process abort.
    public func beginGenerationIfPossible() -> GenerationTransaction? {
        _ = refreshAppBackgroundState()
        guard let txn = recoveryCoordinator.beginGenerationIfPossible() else {
            if case .ready = sessionState {
                if let currentTransaction, !currentTransaction.isTerminal {
                    log.warning("beginGeneration rejected: transaction \(currentTransaction.id.uuidString.prefix(8), privacy: .public) still active")
                } else if isAppInBackground, !shouldAllowBackgroundGPUExecution() {
                    log.warning("beginGeneration rejected: background Metal GPU execution is not exempt")
                }
            } else {
                log.warning("beginGeneration rejected: sessionState=\(String(describing: self.sessionState), privacy: .public)")
            }
            return nil
        }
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
        guard let txn = await recoveryCoordinator.recoverStuckGenerationIfBackendIdle(
            minimumAge: minimumAge,
            reason: reason
        ) else {
            return nil
        }

        if case .ready = sessionState {
            log.warning("recovered stuck transaction \(txn.id.uuidString.prefix(8), privacy: .public), reason=\(reason, privacy: .public)")
        } else if case .failed = sessionState {
            log.error("recoverStuckGenerationIfBackendIdle reason=\(reason, privacy: .public) timed out for txn=\(txn.id.uuidString.prefix(8), privacy: .public); runtime isolated")
        } else {
            log.warning("recoverStuckGenerationIfBackendIdle cancelled while backend is still generating; leaving txn=\(txn.id.uuidString.prefix(8), privacy: .public) active")
        }
        return txn
    }

    /// 校验指定事务在当前会话与活跃轮次上下文中是否仍处于未终结的可延续状态。
    public func isTurnContinuationValid(
        transactionID: UUID,
        activeTurnTransactionID: UUID?,
        isCurrentSession: Bool
    ) -> Bool {
        recoveryCoordinator.isTurnContinuationValid(
            transactionID: transactionID,
            activeTurnTransactionID: activeTurnTransactionID,
            isCurrentSession: isCurrentSession
        )
    }

    /// 当前 transaction 完成后，回到 ready。
    ///
    /// 调用方在 stream 结束后调用此方法。内部会检查 transaction 是否已 terminal。
    public func completeGeneration() {
        guard recoveryCoordinator.completeGeneration() else {
            if let txn = currentTransaction, !txn.isTerminal {
                log.warning("completeGeneration() called but transaction not terminal")
            } else {
                log.warning("completeGeneration() called in wrong state: \(String(describing: self.sessionState), privacy: .public)")
            }
            return
        }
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
        let result = await recoveryCoordinator.cancelCurrentGeneration()
        switch result {
        case .noActiveTransaction:
            break
        case .completed:
            log.info("cancelCurrentGeneration complete")
        case .deferred:
            log.warning("cancelCurrentGeneration wait cancelled while backend is still generating")
        case .isolated:
            log.error("cancelCurrentGeneration timed out; runtime isolated")
        }
        return result
    }

    // MARK: - Unload

    /// 卸载当前模型。
    ///
    /// 状态流: ready → unloading → idle
    @discardableResult
    public func unload() async -> UnloadResult {
        let result = await recoveryCoordinator.unload()
        switch result {
        case .noActiveRuntime:
            break
        case .unloaded:
            log.info("unload → idle")
        case .deferred(let cancelResult):
            log.warning("unload deferred: active generation cancellation result=\(String(describing: cancelResult), privacy: .public)")
        }
        return result
    }

    // MARK: - Recovery

    /// 从 failed 状态恢复。
    public func recover(option: RuntimeError.RecoveryOption) async throws {
        guard case .failed(let error) = sessionState else {
            throw CoordinatorError.invalidStateTransition("recover requires .failed state")
        }
        _ = recoveryCoordinator.bumpLifecycleGeneration()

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

    private func configureRecoveryCoordinatorCallbacks() {
        recoveryCoordinator.canBeginGeneration = { [weak self] in
            guard let self else { return false }
            let inBackground = self.refreshAppBackgroundState()
            return !inBackground || self.shouldAllowBackgroundGPUExecution()
        }
        recoveryCoordinator.onStateWillTransition = { [weak self] oldState, newState in
            guard let self else { return }
            if let error = RuntimeSessionTransition.validate(from: oldState, to: newState) {
                self.log.fault("Invalid state transition: \(String(describing: oldState), privacy: .public) → \(String(describing: newState), privacy: .public): \(error, privacy: .public)")
                assertionFailure(error)
                // In release, force the transition anyway to avoid deadlocking
            }
        }
        recoveryCoordinator.onStateDidChange = { [weak self] newState, txn in
            guard let self else { return }
            self.sessionState = newState
            self.currentTransaction = txn
        }
    }

    private func transition(to newState: RuntimeSessionState, lastKnownBackend: String? = nil) {
        recoveryCoordinator.transitionSessionState(to: newState, lastKnownBackend: lastKnownBackend)
    }

    // MARK: - Background GPU Guard (Live & LiveLand Exempt)

    @discardableResult
    private func refreshAppBackgroundState() -> Bool {
        if let override = backgroundStateOverride {
            isAppInBackground = override
            return override
        }
        #if canImport(UIKit)
        let systemBackground = UIApplication.shared.applicationState == .background
        isAppInBackground = systemBackground || notificationReportedBackground
        #else
        isAppInBackground = notificationReportedBackground
        #endif
        return isAppInBackground
    }

    private func targetUsesLocalMetalGPU(modelID: String, backend: String) -> Bool {
        let normalizedModelID = modelID.lowercased()
        if normalizedModelID.hasPrefix("remote::")
            || normalizedModelID.hasPrefix("apple-foundation")
            || normalizedModelID.contains("foundation-models")
            || !requiresLocalArtifact(modelID) {
            return false
        }
        return backend.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "gpu"
    }

    private func configureLifecycleObservers() {
        #if canImport(UIKit)
        let center = NotificationCenter.default
        notificationReportedBackground = UIApplication.shared.applicationState == .background
        _ = refreshAppBackgroundState()

        lifecycleObserverTokens = [
            center.addObserver(
                forName: UIApplication.didEnterBackgroundNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                if Thread.isMainThread {
                    MainActor.assumeIsolated {
                        self?.handleApplicationDidEnterBackground()
                    }
                } else {
                    Task { @MainActor [weak self] in
                        self?.handleApplicationDidEnterBackground()
                    }
                }
            },
            center.addObserver(
                forName: UIApplication.willEnterForegroundNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                if Thread.isMainThread {
                    MainActor.assumeIsolated {
                        self?.handleApplicationDidLeaveBackground()
                    }
                } else {
                    Task { @MainActor [weak self] in
                        self?.handleApplicationDidLeaveBackground()
                    }
                }
            },
            center.addObserver(
                forName: UIApplication.didBecomeActiveNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                if Thread.isMainThread {
                    MainActor.assumeIsolated {
                        self?.handleApplicationDidLeaveBackground()
                    }
                } else {
                    Task { @MainActor [weak self] in
                        self?.handleApplicationDidLeaveBackground()
                    }
                }
            }
        ]
        #endif
    }

    private func handleApplicationDidLeaveBackground() {
        notificationReportedBackground = false
        _ = refreshAppBackgroundState()
    }

    private func handleApplicationDidEnterBackground() {
        notificationReportedBackground = true
        _ = refreshAppBackgroundState()
        interruptDisallowedBackgroundGPUWork(trigger: "didEnterBackground")
    }

    /// 当后台 GPU 续期任务（如 `BGContinuedProcessingTask`）被系统宣布到期时调用。
    /// 若当前处于后台且无其他合法后台豁免，立即取消活跃的本地 Metal GPU 推理或加载。
    public func handleBackgroundExpiration() {
        isBackgroundGPUContinuationActive = false
        guard refreshAppBackgroundState() else { return }
        interruptDisallowedBackgroundGPUWork(trigger: "backgroundContinuationExpired")
    }

    /// 供 `BGContinuedProcessingTask(.gpu)` 到期回调异步等待调用：
    /// 严格在向系统交回 `setTaskCompleted(success: false)` 之前，完成在途推理取消排空并卸载本地 Metal GPU 运行时。
    public func cancelAndUnloadForBackgroundExpiration() async {
        isBackgroundGPUContinuationActive = false
        guard refreshAppBackgroundState() else { return }
        guard !shouldAllowBackgroundGPUExecution(requiresMetalGPU: true) else {
            log.info("backgroundContinuationExpired: exempt session remains active; keeping runtime")
            return
        }

        let requiresTeardown: Bool = {
            if inference.usesMetalGPU {
                return true
            }
            switch sessionState {
            case .loading(let modelID, _):
                return targetUsesLocalMetalGPU(modelID: modelID, backend: pendingLoadBackend ?? "cpu")
            case .switching(_, let target):
                return targetUsesLocalMetalGPU(modelID: target.modelID, backend: target.backend)
            default:
                return false
            }
        }()

        if let txn = currentTransaction, !txn.isTerminal, requiresTeardown {
            log.warning("backgroundContinuationExpired: draining active Metal GPU transaction txn=\(txn.id.uuidString.prefix(8), privacy: .public)")
            if txn.state != .cancelling {
                txn.cancel()
            }
            inference.cancel()
            _ = await cancelCurrentGeneration()
        }

        guard refreshAppBackgroundState(), !shouldAllowBackgroundGPUExecution(requiresMetalGPU: true) else {
            return
        }

        if requiresTeardown || inference.usesMetalGPU {
            log.warning("backgroundContinuationExpired: unloading local Metal GPU runtime before returning BGTask completion")
            _ = await unload()
        }
    }

    private func interruptDisallowedBackgroundGPUWork(trigger: String) {
        if let txn = currentTransaction, !txn.isTerminal {
            guard !shouldAllowBackgroundGPUExecution() else {
                log.info("\(trigger, privacy: .public): background inference exempt (non-Metal or active Live/LiveLand session)")
                return
            }
            log.warning("\(trigger, privacy: .public): cancelling non-exempt Metal GPU generation txn=\(txn.id.uuidString.prefix(8), privacy: .public)")
            if txn.state != .cancelling {
                txn.cancel()
            }
            inference.cancel()
            Task { @MainActor [weak self] in
                _ = await self?.cancelCurrentGeneration()
            }
            return
        }

        switch sessionState {
        case .loading(let modelID, _):
            let requiresGPU = inference.usesMetalGPU
                || targetUsesLocalMetalGPU(modelID: modelID, backend: pendingLoadBackend ?? "cpu")
            if !shouldAllowBackgroundGPUExecution(requiresMetalGPU: requiresGPU) {
                log.warning("\(trigger, privacy: .public): interrupting non-exempt background load for model=\(modelID, privacy: .public)")
                inference.cancel()
            }
        case .switching(_, let target):
            let requiresGPU = inference.usesMetalGPU || targetUsesLocalMetalGPU(modelID: target.modelID, backend: target.backend)
            if !shouldAllowBackgroundGPUExecution(requiresMetalGPU: requiresGPU) {
                log.warning("\(trigger, privacy: .public): interrupting non-exempt background switch to \(target.backend, privacy: .public)")
                inference.cancel()
            }
        default:
            break
        }
    }

    /// 判断当前是否允许在后台执行推理：
    /// 1. 非本进程 Metal GPU 后端 (CPU / Remote / FoundationModels) 天然安全放行；
    /// 2. 持有外部后台 GPU 续期标志、自定义豁免闭包、处于 Live 持久化会话，
    ///    或在 `BackgroundVoiceActivityRegistry` 中存在活跃持续后台语音引擎会话时豁免。
    private func shouldAllowBackgroundGPUExecution(requiresMetalGPU: Bool? = nil) -> Bool {
        let usesMetal = requiresMetalGPU ?? inference.usesMetalGPU
        guard usesMetal else { return true }
        return isBackgroundGPUContinuationActive
            || backgroundExecutionExemption?() == true
            || inference.isLiveSessionActive
            || BackgroundVoiceActivityRegistry.shared.hasActiveBackgroundGPUVoiceSession
    }

}

// MARK: - CoordinatorError

public enum CoordinatorError: LocalizedError, Equatable, Sendable {
    case modelNotInstalled(String)
    case invalidStateTransition(String)
    case transactionStillActive
    case backgroundGPUExecutionDisallowed

    public var errorDescription: String? {
        switch self {
        case .modelNotInstalled(let id):
            return "Model '\(id)' is not installed"
        case .invalidStateTransition(let detail):
            return "Invalid state transition: \(detail)"
        case .transactionStillActive:
            return "Previous generation transaction is still active"
        case .backgroundGPUExecutionDisallowed:
            return "Metal GPU execution is not allowed while the application is in the background without an active exemption"
        }
    }
}

// MARK: - RuntimeError Factory

public extension RuntimeError {
    /// Create a RuntimeError from a raw Error, inferring category and recovery options.
    static func from(_ error: Error, backend: String = "cpu") -> RuntimeError {
        if let coordinatorError = error as? CoordinatorError,
           coordinatorError == .backgroundGPUExecutionDisallowed {
            return RuntimeError(
                message: coordinatorError.localizedDescription,
                category: .backendNotAvailable,
                recoveryOptions: [.switchBackend("cpu"), .retry]
            )
        }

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

        if message.contains("memory")
            || message.contains("内存")
            || message.contains("jetsam")
            || message.contains("Metal") {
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
