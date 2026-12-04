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
}
