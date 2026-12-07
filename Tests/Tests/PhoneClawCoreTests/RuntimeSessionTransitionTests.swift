import XCTest
@testable import PhoneClawCore

// MARK: - RuntimeSessionTransition tests
//
// Plan §3.2 / §4.2 — validate the transition whitelist.
//
// Methodology: the transition table is a closed, finite set. We assert:
//   1. Every documented legal transition returns nil (allowed)
//   2. A representative sample of illegal transitions returns non-nil (rejected)
//   3. activeModelID/activeBackend/canGenerate/isGenerating/isLoading helpers
//      report correctly for each state shape

final class RuntimeSessionTransitionTests: XCTestCase {
    private struct FixedMemorySampler: MemorySampler {
        let sample: RuntimeMemorySample

        func currentSample() -> RuntimeMemorySample {
            sample
        }
    }

    private final class GuardedMockInferenceBackend {
        private let sampler: any MemorySampler
        private let profile: RuntimeMemoryAdmissionModelProfile
        private(set) var loadedModels: [String] = []
        private(set) var multimodalCallCount = 0
        private(set) var liveEnterCount = 0

        init(profile: RuntimeMemoryAdmissionModelProfile, sampler: any MemorySampler) {
            self.profile = profile
            self.sampler = sampler
        }

        func loadModel(context: RuntimeMemoryAdmissionContext, currentlyLoaded: RuntimeMemoryAdmissionModelProfile? = nil) throws {
            try RuntimeMemoryAdmission.preflight(
                model: profile,
                context: context,
                currentlyLoadedModel: currentlyLoaded,
                sampler: sampler
            )
            loadedModels.append(profile.displayName)
        }

        func runMultimodal() throws {
            try RuntimeMemoryAdmission.preflight(
                model: profile,
                context: .multimodalInput,
                currentlyLoadedModel: profile,
                sampler: sampler
            )
            multimodalCallCount += 1
        }

        func enterLive() throws {
            try RuntimeMemoryAdmission.preflight(
                model: profile,
                context: .enterLive,
                currentlyLoadedModel: profile,
                sampler: sampler
            )
            liveEnterCount += 1
        }
    }

    // MARK: - Legal transitions (per plan §4.2 state diagram)

    func testLegalTransitions() {
        let m = "model-a"
        let legal: [(RuntimeSessionState, RuntimeSessionState)] = [
            (.idle, .loading(modelID: m, phase: .loadingWeights)),
            (.loading(modelID: m, phase: .loadingWeights), .ready(modelID: m, backend: "cpu")),
            (.loading(modelID: m, phase: .loadingWeights), .failed(.init(message: "x", category: .other))),
            (.loading(modelID: m, phase: .loadingWeights), .unloading(modelID: m)),
            (.ready(modelID: m, backend: "cpu"), .generating(modelID: m, txnID: UUID())),
            (.ready(modelID: m, backend: "cpu"), .switching(
                from: BackendSwitch(modelID: m, backend: "cpu"),
                to: BackendSwitch(modelID: m, backend: "gpu")
            )),
            (.ready(modelID: m, backend: "cpu"), .unloading(modelID: m)),
            (.generating(modelID: m, txnID: UUID()), .ready(modelID: m, backend: "cpu")),
            (.generating(modelID: m, txnID: UUID()), .failed(.init(message: "oom", category: .outOfMemory))),
            (.switching(
                from: BackendSwitch(modelID: m, backend: "cpu"),
                to: BackendSwitch(modelID: m, backend: "gpu")
            ), .loading(modelID: m, phase: .loadingWeights)),
            (.switching(
                from: BackendSwitch(modelID: m, backend: "cpu"),
                to: BackendSwitch(modelID: m, backend: "gpu")
            ), .failed(.init(message: "engine", category: .engineCreationFailed))),
            (.switching(
                from: BackendSwitch(modelID: m, backend: "cpu"),
                to: BackendSwitch(modelID: m, backend: "gpu")
            ), .unloading(modelID: m)),
            (.unloading(modelID: m), .idle),
            (.failed(.init(message: "x", category: .other)), .idle),
            (.failed(.init(message: "x", category: .other)), .loading(modelID: m, phase: .loadingWeights)),
            (.failed(.init(message: "x", category: .other)), .unloading(modelID: m)),
        ]
        for (from, to) in legal {
            XCTAssertNil(
                RuntimeSessionTransition.validate(from: from, to: to),
                "transition should be allowed: \(from) → \(to)"
            )
        }
    }

    // MARK: - Illegal transitions (representative sample)

    func testIllegalTransitionsRejected() {
        let m = "model-a"
        let txnID = UUID()
        let illegal: [(RuntimeSessionState, RuntimeSessionState)] = [
            // idle cannot skip loading to ready
            (.idle, .ready(modelID: m, backend: "cpu")),
            // idle cannot go straight to generating
            (.idle, .generating(modelID: m, txnID: txnID)),
            // ready cannot loop back to itself
            (.ready(modelID: m, backend: "cpu"), .ready(modelID: m, backend: "gpu")),
            // generating cannot directly load
            (.generating(modelID: m, txnID: txnID), .loading(modelID: m, phase: .loadingWeights)),
            // generating cannot directly switch
            (.generating(modelID: m, txnID: txnID), .switching(
                from: BackendSwitch(modelID: m, backend: "cpu"),
                to: BackendSwitch(modelID: m, backend: "gpu")
            )),
            // unloading must go to idle, not directly back to loading
            (.unloading(modelID: m), .loading(modelID: m, phase: .loadingWeights)),
            // failed cannot directly generate (must recover first)
            (.failed(.init(message: "x", category: .other)), .generating(modelID: m, txnID: txnID)),
        ]
        for (from, to) in illegal {
            XCTAssertNotNil(
                RuntimeSessionTransition.validate(from: from, to: to),
                "transition should be rejected: \(from) → \(to)"
            )
        }
    }

    // MARK: - Query helpers

    func testActiveModelIDExtraction() {
        let m = "model-x"
        XCTAssertNil(RuntimeSessionState.idle.activeModelID)
        XCTAssertEqual(RuntimeSessionState.loading(modelID: m, phase: .loadingWeights).activeModelID, m)
        XCTAssertEqual(RuntimeSessionState.ready(modelID: m, backend: "cpu").activeModelID, m)
        XCTAssertEqual(RuntimeSessionState.generating(modelID: m, txnID: UUID()).activeModelID, m)
        XCTAssertEqual(RuntimeSessionState.unloading(modelID: m).activeModelID, m)
        // switching reports the target modelID (new session being prepared)
        XCTAssertEqual(
            RuntimeSessionState.switching(
                from: BackendSwitch(modelID: m, backend: "cpu"),
                to: BackendSwitch(modelID: m, backend: "gpu")
            ).activeModelID,
            m
        )
        XCTAssertNil(RuntimeSessionState.failed(.init(message: "x", category: .other)).activeModelID)
    }

    func testActiveBackendOnlyOnReady() {
        let m = "model"
        XCTAssertEqual(RuntimeSessionState.ready(modelID: m, backend: "gpu").activeBackend, "gpu")
        XCTAssertNil(RuntimeSessionState.idle.activeBackend)
        XCTAssertNil(RuntimeSessionState.loading(modelID: m, phase: .loadingWeights).activeBackend)
        XCTAssertNil(RuntimeSessionState.generating(modelID: m, txnID: UUID()).activeBackend)
    }

    func testIsStablePredicate() {
        let m = "model"
        XCTAssertTrue(RuntimeSessionState.idle.isStable)
        XCTAssertTrue(RuntimeSessionState.ready(modelID: m, backend: "cpu").isStable)
        XCTAssertTrue(RuntimeSessionState.failed(.init(message: "x", category: .other)).isStable)
        // Transient states are not stable
        XCTAssertFalse(RuntimeSessionState.loading(modelID: m, phase: .loadingWeights).isStable)
        XCTAssertFalse(RuntimeSessionState.generating(modelID: m, txnID: UUID()).isStable)
        XCTAssertFalse(RuntimeSessionState.unloading(modelID: m).isStable)
    }

    func testCanGenerateOnlyOnReady() {
        let m = "model"
        XCTAssertTrue(RuntimeSessionState.ready(modelID: m, backend: "cpu").canGenerate)
        XCTAssertFalse(RuntimeSessionState.idle.canGenerate)
        XCTAssertFalse(RuntimeSessionState.generating(modelID: m, txnID: UUID()).canGenerate)
        XCTAssertFalse(RuntimeSessionState.failed(.init(message: "x", category: .other)).canGenerate)
    }

    func testIsGeneratingOnlyOnGenerating() {
        let m = "model"
        XCTAssertTrue(RuntimeSessionState.generating(modelID: m, txnID: UUID()).isGenerating)
        XCTAssertFalse(RuntimeSessionState.ready(modelID: m, backend: "cpu").isGenerating)
        XCTAssertFalse(RuntimeSessionState.idle.isGenerating)
    }

    // MARK: - RuntimeError recovery semantics

    func testRuntimeErrorEqualsByValue() {
        let a = RuntimeError(message: "x", category: .engineCreationFailed, recoveryOptions: [.retry])
        let b = RuntimeError(message: "x", category: .engineCreationFailed, recoveryOptions: [.retry])
        XCTAssertEqual(a, b)
    }

    func testRecoveryOptionsAreOrderedAndUnique() {
        let err = RuntimeError(
            message: "gpu failed",
            category: .engineCreationFailed,
            recoveryOptions: [.switchBackend("cpu"), .retry]
        )
        XCTAssertEqual(err.recoveryOptions.count, 2)
        XCTAssertEqual(err.recoveryOptions[0], .switchBackend("cpu"))
        XCTAssertEqual(err.recoveryOptions[1], .retry)
    }

    // MARK: - Runtime memory admission (behavior & protocol doubles)

    func testRuntimeMemoryAdmissionCoversLowRAME2BAndE4BAcrossAllFourContexts() {
        XCTAssertEqual(RuntimeMemoryAdmission.lowRAMDevicePhysicalMB, 6_500)
        XCTAssertTrue(RuntimeMemorySample(physicalMemoryMB: 6_500, availableMemoryMB: 8_000).isLowRAMDevice)
        XCTAssertTrue(RuntimeMemorySample(physicalMemoryMB: 5_800, availableMemoryMB: 8_000).isLowRAMDevice)
        XCTAssertFalse(RuntimeMemorySample(physicalMemoryMB: 8_000, availableMemoryMB: 8_000).isLowRAMDevice)
        XCTAssertFalse(RuntimeMemorySample(physicalMemoryMB: 0, availableMemoryMB: 8_000).isLowRAMDevice)

        let e2b = RuntimeMemoryAdmissionModelProfile(
            displayName: "Gemma 4 E2B",
            requiresLocalArtifact: true,
            runtimeProfile: ModelRuntimeProfiles.gemma4_e2b
        )
        let e4b = RuntimeMemoryAdmissionModelProfile(
            displayName: "Gemma 4 E4B",
            requiresLocalArtifact: true,
            runtimeProfile: ModelRuntimeProfiles.gemma4_e4b
        )
        let cloudStub = RuntimeMemoryAdmissionModelProfile(
            displayName: "Remote Model",
            requiresLocalArtifact: false,
            runtimeProfile: ModelRuntimeProfiles.gemma4_e4b
        )

        let lowRAMHighHeadroom = RuntimeMemorySample(physicalMemoryMB: 6_000, availableMemoryMB: 7_000)
        XCTAssertNil(RuntimeMemoryAdmission.rejection(for: e2b, context: .loadText, sample: lowRAMHighHeadroom))
        XCTAssertEqual(
            RuntimeMemoryAdmission.rejection(for: e2b, context: .loadMultimodal, sample: lowRAMHighHeadroom)?.reason,
            .lowRAMMultimodal
        )
        XCTAssertEqual(
            RuntimeMemoryAdmission.rejection(for: e2b, context: .multimodalInput, sample: lowRAMHighHeadroom)?.reason,
            .lowRAMMultimodal
        )
        XCTAssertEqual(
            RuntimeMemoryAdmission.rejection(for: e2b, context: .enterLive, sample: lowRAMHighHeadroom)?.reason,
            .lowRAMLive
        )

        XCTAssertEqual(
            RuntimeMemoryAdmission.rejection(for: e4b, context: .loadText, sample: lowRAMHighHeadroom)?.reason,
            .lowRAMTextLoad
        )
        XCTAssertEqual(
            RuntimeMemoryAdmission.rejection(for: e4b, context: .loadMultimodal, sample: lowRAMHighHeadroom)?.reason,
            .lowRAMMultimodal
        )
        XCTAssertEqual(
            RuntimeMemoryAdmission.rejection(for: e4b, context: .enterLive, sample: lowRAMHighHeadroom)?.reason,
            .lowRAMLive
        )

        // 非本地产物模型不受本地内存准入限制
        for context: RuntimeMemoryAdmissionContext in [.loadText, .loadMultimodal, .multimodalInput, .enterLive] {
            XCTAssertNil(RuntimeMemoryAdmission.rejection(for: cloudStub, context: context, sample: lowRAMHighHeadroom))
        }
    }

    func testRuntimeMemoryAdmissionHeadroomAndReleasedModelAccounting() {
        let e2b = RuntimeMemoryAdmissionModelProfile(
            displayName: "Gemma 4 E2B",
            requiresLocalArtifact: true,
            runtimeProfile: ModelRuntimeProfiles.gemma4_e2b
        )
        let e4b = RuntimeMemoryAdmissionModelProfile(
            displayName: "Gemma 4 E4B",
            requiresLocalArtifact: true,
            runtimeProfile: ModelRuntimeProfiles.gemma4_e4b
        )

        // E4B 文本加载需要 4900 MB + 250 MB floor = 5150 MB
        let tightSample = RuntimeMemorySample(physicalMemoryMB: 8_192, availableMemoryMB: 2_200)
        let rejected = RuntimeMemoryAdmission.rejection(for: e4b, context: .loadText, sample: tightSample)
        XCTAssertEqual(rejected?.reason, .insufficientHeadroom)
        XCTAssertEqual(rejected?.headroomMB, 0)

        // 若当前在载 E2B (释放 3100 MB), 投影余量 = 2200 + 3100 - 4900 = 400 MB >= 250 MB，应当放行
        XCTAssertNil(
            RuntimeMemoryAdmission.rejection(
                for: e4b,
                context: .loadText,
                currentlyLoadedModel: e2b,
                sample: tightSample
            )
        )
    }

    func testRuntimeMemoryAdmissionGatesMockBackendBeforeExecution() throws {
        let e4b = RuntimeMemoryAdmissionModelProfile(
            displayName: "Gemma 4 E4B",
            requiresLocalArtifact: true,
            runtimeProfile: ModelRuntimeProfiles.gemma4_e4b
        )

        // 低可用内存拦截：不得调用底层加载、多模态或实时语音入口
        let blockedBackend = GuardedMockInferenceBackend(
            profile: e4b,
            sampler: FixedMemorySampler(sample: RuntimeMemorySample(physicalMemoryMB: 8_192, availableMemoryMB: 1_000))
        )
        XCTAssertThrowsError(try blockedBackend.loadModel(context: .loadText)) { error in
            XCTAssertEqual((error as? RuntimeMemoryAdmissionRejection)?.reason, .insufficientHeadroom)
        }
        XCTAssertThrowsError(try blockedBackend.runMultimodal())
        XCTAssertThrowsError(try blockedBackend.enterLive())
        XCTAssertTrue(blockedBackend.loadedModels.isEmpty)
        XCTAssertEqual(blockedBackend.multimodalCallCount, 0)
        XCTAssertEqual(blockedBackend.liveEnterCount, 0)

        // 充足可用内存放行：正常进入加载、多模态与实时语音路径
        let healthyBackend = GuardedMockInferenceBackend(
            profile: e4b,
            sampler: FixedMemorySampler(sample: RuntimeMemorySample(physicalMemoryMB: 12_288, availableMemoryMB: 8_000))
        )
        try healthyBackend.loadModel(context: .loadText)
        try healthyBackend.runMultimodal()
        try healthyBackend.enterLive()
        XCTAssertEqual(healthyBackend.loadedModels, ["Gemma 4 E4B"])
        XCTAssertEqual(healthyBackend.multimodalCallCount, 1)
        XCTAssertEqual(healthyBackend.liveEnterCount, 1)
    }

    // MARK: - 对抗回归：后台语音注册表、并发双取消与加载态卸载（P0-1 & P0-4）

    func testBackgroundVoiceActivityRegistryReleasesCleanlyAcrossConcurrentSessions() async {
        let registry = BackgroundVoiceActivityRegistry()
        XCTAssertFalse(registry.hasActiveVoiceSession)
        XCTAssertEqual(registry.activeSessionCount, 0)

        let ids = (0..<16).map { _ in UUID() }
        await withTaskGroup(of: Void.self) { group in
            for id in ids {
                group.addTask {
                    registry.acquireSession(id: id)
                }
            }
        }
        XCTAssertTrue(registry.hasActiveVoiceSession)
        XCTAssertEqual(registry.activeSessionCount, 16)

        await withTaskGroup(of: Void.self) { group in
            for id in ids {
                group.addTask {
                    registry.releaseSession(id: id)
                }
            }
        }
        XCTAssertFalse(registry.hasActiveVoiceSession)
        XCTAssertEqual(registry.activeSessionCount, 0)
        let liveID = UUID()
        let liveLandID = UUID()
        registry.acquireSession(id: liveLandID, grantsBackgroundGPUExemption: false)
        XCTAssertTrue(registry.hasActiveVoiceSession)
        XCTAssertFalse(
            registry.hasActiveBackgroundGPUVoiceSession,
            "灵动岛纯采集模式不得授予无条件后台 Metal GPU 豁免"
        )
        registry.acquireSession(id: liveID, grantsBackgroundGPUExemption: true)
        XCTAssertTrue(registry.hasActiveBackgroundGPUVoiceSession)
        registry.releaseSession(id: liveID)
        XCTAssertFalse(registry.hasActiveBackgroundGPUVoiceSession)
        XCTAssertTrue(registry.hasActiveVoiceSession)
        registry.releaseSession(id: liveLandID)
        XCTAssertFalse(registry.hasActiveVoiceSession)
    }

    @MainActor
    func testLateConcurrentCancelNeverClobbersSubsequentTransactionOrResetsNewKV() async {
        let backend = MockControllableGenerationBackend()
        backend.isGenerating = true
        let coordinator = GenerationRecoveryCoordinator(backend: backend, terminationTimeout: 2.0)
        coordinator.setReady(modelID: "gemma-4-e2b", backend: "gpu")

        let firstTxn = coordinator.beginGeneration(modelID: "gemma-4-e2b")
        firstTxn.begin()
        firstTxn.beginStreamAttempt()

        // 启动第一个取消协程，它将在 waitForTerminationResult 处挂起
        let firstCancelTask = Task { @MainActor in
            await coordinator.cancelCurrentGeneration()
        }

        // 让第一个取消进入等待后，模拟新事务已接管，随后旧事务才延迟结束
        await Task.yield()
        let secondTxn = coordinator.beginGeneration(modelID: "gemma-4-e2b")
        secondTxn.begin()
        let resetsBeforeLateWake = backend.resetKVCallCount

        firstTxn.markTerminated(reason: .userCancelled)
        _ = await firstCancelTask.value

        // 断言：迟到的旧取消绝不能将第二个活跃事务改回 .ready，也不能重置新事务的 KV 缓存
        XCTAssertEqual(coordinator.currentTransaction?.id, secondTxn.id)
        XCTAssertEqual(coordinator.sessionState, .generating(modelID: "gemma-4-e2b", txnID: secondTxn.id))
        XCTAssertEqual(backend.resetKVCallCount, resetsBeforeLateWake)
    }

    @MainActor
    func testUnloadFromLoadingAndSwitchingStatesValidatesTransitionsAndReachesIdle() async {
        let backend = MockControllableGenerationBackend()
        let coordinator = GenerationRecoveryCoordinator(backend: backend, terminationTimeout: 1.0)
        coordinator.onStateWillTransition = { from, to in
            XCTAssertNil(
                RuntimeSessionTransition.validate(from: from, to: to),
                "状态机转移必须通过 RuntimeSessionTransition.validate 合法表校验: \(from) -> \(to)"
            )
        }

        coordinator.transitionSessionState(to: .loading(modelID: "gemma-4-e4b", phase: .loadingWeights), lastKnownBackend: "gpu")

        let result = await coordinator.unload()
        XCTAssertEqual(result, .unloaded)
        XCTAssertEqual(backend.cancelCallCount, 1)
        XCTAssertEqual(backend.unloadAsyncCallCount, 1)
        XCTAssertEqual(coordinator.sessionState, .idle)

        coordinator.transitionSessionState(to: .loading(modelID: "gemma-4-e2b", phase: .loadingWeights), lastKnownBackend: "cpu")
        coordinator.setReady(modelID: "gemma-4-e2b", backend: "cpu")
        coordinator.transitionSessionState(
            to: .switching(
                from: BackendSwitch(modelID: "gemma-4-e2b", backend: "cpu"),
                to: BackendSwitch(modelID: "gemma-4-e2b", backend: "gpu")
            ),
            lastKnownBackend: "cpu"
        )
        let switchUnloadResult = await coordinator.unload()
        XCTAssertEqual(switchUnloadResult, .unloaded)
        XCTAssertEqual(backend.cancelCallCount, 2)
        XCTAssertEqual(backend.unloadAsyncCallCount, 2)
        XCTAssertEqual(coordinator.sessionState, .idle)
    }

    func testMemoryGuardAbortErrorIsNeverSwallowedByUnderlyingCancellationError() {
        let memoryError = LiteRTMemoryGuardError.headroomExhausted(availableMB: 180, floorMB: 300)
        // 模拟底层 C 推理引擎被 cancel 后抛出的非 CancellationError（如 LiteRTLMError.inferenceFailure）
        let engineCancelledError = NSError(
            domain: "PhoneClawEngine.LiteRTLMError",
            code: 2,
            userInfo: [NSLocalizedDescriptionKey: "LiteRT-LM inference failed: CANCELLED"]
        )

        let resolvedFromEngineError = LiteRTMemoryGuardError.resolveStreamTerminalError(
            streamError: engineCancelledError,
            memoryAbortError: memoryError
        )
        XCTAssertEqual(
            resolvedFromEngineError as? LiteRTMemoryGuardError,
            memoryError,
            "触发内存护栏熔断后，底层 C 取消抛出的引擎错误严禁吞掉 LiteRTMemoryGuardError"
        )

        let resolvedFromNil = LiteRTMemoryGuardError.resolveStreamTerminalError(
            streamError: nil,
            memoryAbortError: memoryError
        )
        XCTAssertEqual(resolvedFromNil as? LiteRTMemoryGuardError, memoryError)

        let resolvedWithoutMemoryAbort = LiteRTMemoryGuardError.resolveStreamTerminalError(
            streamError: engineCancelledError,
            memoryAbortError: nil
        )
        XCTAssertEqual((resolvedWithoutMemoryAbort as NSError?)?.code, 2)
    }

    @MainActor
    func testConcurrentUnloadDuringGeneratingCancellationConvergesWithoutDoubleUnloadTransition() async {
        let backend = MockControllableGenerationBackend()
        let coordinator = GenerationRecoveryCoordinator(backend: backend, terminationTimeout: 1.0)
        var recordedTransitions: [(RuntimeSessionState, RuntimeSessionState)] = []
        coordinator.onStateWillTransition = { from, to in
            recordedTransitions.append((from, to))
            XCTAssertNil(
                RuntimeSessionTransition.validate(from: from, to: to),
                "并发 unload 期间状态转移必须 100% 合法: \(from) -> \(to)"
            )
        }

        coordinator.transitionSessionState(to: .loading(modelID: "gemma-4-e2b", phase: .loadingWeights), lastKnownBackend: "gpu")
        coordinator.setReady(modelID: "gemma-4-e2b", backend: "gpu")
        backend.isGenerating = true
        let txn = coordinator.beginGeneration(modelID: "gemma-4-e2b")
        txn.begin()

        // 并发启动两次 unload()：两者都会在等待当前活跃生成事务终止处挂起，随后第二个汇入第一个正在执行的 .unloading 等待卸载完成
        let unloadTask1 = Task { @MainActor in await coordinator.unload() }
        let unloadTask2 = Task { @MainActor in await coordinator.unload() }
        await Task.yield()

        // 唤醒底层生成事务取消完成
        backend.isGenerating = false
        txn.markTerminated(reason: .userCancelled)
        let outcome1 = await unloadTask1.value
        let outcome2 = await unloadTask2.value

        XCTAssertEqual(outcome1, .unloaded)
        XCTAssertEqual(outcome2, .unloaded)
        XCTAssertEqual(coordinator.sessionState, .idle)
        XCTAssertEqual(backend.unloadAsyncCallCount, 1, "并发 unload 在收敛后仅应执行一次底层卸载")
        XCTAssertFalse(recordedTransitions.isEmpty)
    }

    func testBackgroundGPUContinuationGateAwaitsAsyncTeardownBeforeCompletionAndWakesLaunchWaiter() async {
        final class FakeTaskToken {}
        final class EventRecorder: @unchecked Sendable {
            private let lock = NSLock()
            private var items: [String] = []

            func append(_ item: String) {
                lock.lock()
                items.append(item)
                lock.unlock()
            }

            func snapshot() -> [String] {
                lock.lock()
                defer { lock.unlock() }
                return items
            }
        }

        let gate = BackgroundGPUContinuationGate()
        let recorder = EventRecorder()
        let staleTask = FakeTaskToken()
        let activeTask = FakeTaskToken()

        // 1. 退后台提交 .gpu 请求后、handle(task:) 尚未到达前 isGPUActive 为 false，
        //    但 waitForPendingGPULaunchIfNeeded 会等待系统唤醒并在任务启动瞬间返回 true（绝不提前误拆 GPU）。
        _ = gate.markSessionBeginning(canSubmit: true)
        gate.markRequestSubmitted(identifier: "com.phoneclaw.liveland", requestsGPU: true)
        XCTAssertFalse(gate.isGPUActive(supportsBackgroundGPU: true))

        let waitTask = Task {
            await gate.waitForPendingGPULaunchIfNeeded(supportsBackgroundGPU: true, timeout: 1.5)
        }
        try? await Task.sleep(nanoseconds: 30_000_000)
        let launched1 = gate.markTaskLaunched(
            staleTask,
            fallbackIdentifier: "com.phoneclaw.liveland",
            supportsBackgroundGPU: true
        )
        XCTAssertTrue(launched1.keepRunning)
        XCTAssertTrue(launched1.grantedGPU)
        let waitGranted = await waitTask.value
        XCTAssertTrue(waitGranted, "系统回调启动 .gpu 任务时必须立即唤醒后台等待器返回 true")
        XCTAssertTrue(gate.isGPUActive(supportsBackgroundGPU: true))

        // 2. 切换至新一轮活跃任务 activeTask 后，旧任务 staleTask 的迟到过期回调严禁触发 onExpiration 或关闭新会话。
        _ = gate.endSession()
        _ = gate.markSessionBeginning(canSubmit: true)
        gate.markRequestSubmitted(identifier: "com.phoneclaw.liveland", requestsGPU: true)
        _ = gate.markTaskLaunched(
            activeTask,
            fallbackIdentifier: "com.phoneclaw.liveland",
            supportsBackgroundGPU: true
        )
        XCTAssertTrue(gate.isGPUActive(supportsBackgroundGPU: true))

        gate.onExpiration = {
            recorder.append("teardown_started")
            try? await Task.sleep(nanoseconds: 60_000_000)
            recorder.append("gpu_unloaded")
        }

        let staleDone = expectation(description: "stale task completed without firing onExpiration")
        gate.handleExpiration(for: staleTask, graceTimeout: 1.0) { wasActive in
            XCTAssertFalse(wasActive)
            recorder.append("stale_completed")
            staleDone.fulfill()
        }
        await fulfillment(of: [staleDone], timeout: 1.0)
        XCTAssertEqual(recorder.snapshot(), ["stale_completed"])
        XCTAssertTrue(gate.isGPUActive(supportsBackgroundGPU: true), "陈旧任务过期回调严禁关闭当前活跃的 GPU 续期会话")

        // 3. 当前活跃任务到期时：立即撤销 GPU 豁免，严格等待异步 onExpiration 完成取消与 GPU 卸载后，最后才回调 setTaskCompleted！
        let activeDone = expectation(description: "active task completed strictly after async GPU unload")
        gate.handleExpiration(for: activeTask, graceTimeout: 2.0) { wasActive in
            XCTAssertTrue(wasActive)
            recorder.append("set_task_completed")
            activeDone.fulfill()
        }
        XCTAssertFalse(gate.isGPUActive(supportsBackgroundGPU: true), "到期瞬间必须立即撤销后台 GPU 豁免")

        try? await Task.sleep(nanoseconds: 15_000_000)
        XCTAssertFalse(
            recorder.snapshot().contains("set_task_completed"),
            "在异步 Metal GPU 卸载完成前严禁提前调用 setTaskCompleted"
        )

        await fulfillment(of: [activeDone], timeout: 2.0)
        XCTAssertEqual(
            recorder.snapshot(),
            ["stale_completed", "teardown_started", "gpu_unloaded", "set_task_completed"],
            "到期回调必须严格遵守 teardown_started -> gpu_unloaded -> set_task_completed 顺序"
        )

        // 4. 会话已结束 (!sessionActive) 时系统迟到唤醒 markTaskLaunched 严禁把无效任务写入 currentActiveTask
        _ = gate.endSession()
        let lateInactiveTask = FakeTaskToken()
        let inactiveLaunch = gate.markTaskLaunched(
            lateInactiveTask,
            fallbackIdentifier: "com.phoneclaw.liveland",
            supportsBackgroundGPU: true
        )
        XCTAssertFalse(inactiveLaunch.keepRunning)
        XCTAssertFalse(inactiveLaunch.grantedGPU)
        XCTAssertNil(gate.currentActiveTask, "非活跃会话下的迟到任务唤醒严禁短暂污染 currentActiveTask")
    }

    @MainActor
    func testSupersededLoadGenerationLosesOwnershipAndTurnContinuationStopsAfterHeadlessAbort() async {
        let backend = MockControllableGenerationBackend()
        let coordinator = GenerationRecoveryCoordinator(backend: backend, terminationTimeout: 1.0)

        // 1. P1-1: 代际 1 load(model-a) 期间被 unload() (代际 2) 打断，紧接着代际 3 load(model-b) 接管并进入 .ready(model-b)
        let gen1 = coordinator.bumpLifecycleGeneration()
        coordinator.transitionSessionState(
            to: .loading(modelID: "model-a", phase: .loadingWeights),
            lastKnownBackend: "cpu"
        )
        XCTAssertTrue(coordinator.ownsCompletedLoad(operationGeneration: gen1, expectedModelID: "model-a"))

        _ = await coordinator.unload()
        XCTAssertEqual(coordinator.sessionState, .idle)
        XCTAssertTrue(
            coordinator.shouldTeardownOrphanedLoad(operationGeneration: gen1),
            "被并发 unload() 打断且协调器静止在 .idle（无新代际接管）时，必须允许回收迟到落地的孤儿后端实例"
        )

        let gen3 = coordinator.bumpLifecycleGeneration()
        coordinator.transitionSessionState(
            to: .loading(modelID: "model-b", phase: .loadingWeights),
            lastKnownBackend: "gpu"
        )
        XCTAssertFalse(
            coordinator.ownsCompletedLoad(operationGeneration: gen1, expectedModelID: "model-a"),
            "旧代际 gen1 在新代际 gen3 加载期间恢复时必须丧失归属，严禁卸载新代际引擎"
        )
        XCTAssertFalse(
            coordinator.shouldTeardownOrphanedLoad(operationGeneration: gen1),
            "一旦新代际 gen3 接管进入 .loading，旧代际 gen1 严禁触发孤儿卸载以免误杀新引擎"
        )
        XCTAssertTrue(coordinator.ownsCompletedLoad(operationGeneration: gen3, expectedModelID: "model-b"))

        coordinator.setReady(modelID: "model-b", backend: "gpu")
        XCTAssertFalse(
            coordinator.ownsCompletedLoad(operationGeneration: gen1, expectedModelID: "model-a"),
            "新代际已就绪为 .ready(model-b) 后，迟到的旧代际 gen1 必须判定为已取代"
        )
        XCTAssertFalse(
            coordinator.shouldTeardownOrphanedLoad(operationGeneration: gen1),
            "新代际已就绪为 .ready(model-b) 后，旧代际 gen1 严禁触发孤儿卸载"
        )

        // 2. P1-3: 活跃轮次中无界面推理因内存熔断或取消提前终结事务后，延续守卫必须立即返回 false 阻断无事务裸跑
        let txn = coordinator.beginGeneration(modelID: "model-b")
        txn.begin()
        XCTAssertTrue(
            coordinator.isTurnContinuationValid(
                transactionID: txn.id,
                activeTurnTransactionID: txn.id,
                isCurrentSession: true
            )
        )

        // 模拟无界面 streamLLM 触发内存熔断 finishTurn：事务标记为 .memoryPressure 终态且 activeTurnContext 清空
        txn.markTerminated(reason: .memoryPressure)
        _ = coordinator.completeGeneration()
        XCTAssertFalse(
            coordinator.isTurnContinuationValid(
                transactionID: txn.id,
                activeTurnTransactionID: nil,
                isCurrentSession: true
            ),
            "无界面流内存熔断结束事务并清空 activeTurnContext 后，工具链与规划器守卫必须阻断继续裸跑"
        )
        XCTAssertFalse(
            coordinator.isTurnContinuationValid(
                transactionID: txn.id,
                activeTurnTransactionID: txn.id,
                isCurrentSession: true
            ),
            "即使局部仍持有旧 transactionID，只要事务已进入终态也必须拒绝继续执行"
        )
    }
}

@MainActor
private final class MockControllableGenerationBackend: GenerationBackendControlling {
    var isGenerating: Bool = false
    var cancelCallCount: Int = 0
    var resetKVCallCount: Int = 0
    var abandonCallCount: Int = 0
    var unloadAsyncCallCount: Int = 0

    func cancel() {
        cancelCallCount += 1
    }

    func resetKVSession() async {
        resetKVCallCount += 1
    }

    func abandonActiveRuntime(reason: String) async {
        abandonCallCount += 1
    }

    func unloadAsync() async {
        unloadAsyncCallCount += 1
        await Task.yield()
    }
}
