import Foundation
import PhoneClawActivityContract
import PhoneClawCore
import PhoneClawRemoteProtocol
import SwiftUI
import XCTest
@testable import PhoneClaw

// MARK: - 确定性伪随机数生成器（SplitMix64，保证任意种子 100% 可复现）

private struct SeededPRNG {
    private var state: UInt64

    init(seed: UInt64) {
        self.state = seed
    }

    mutating func nextUInt64() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    mutating func nextInt(upperBound: Int) -> Int {
        precondition(upperBound > 0)
        return Int(nextUInt64() % UInt64(upperBound))
    }

    mutating func nextBool() -> Bool {
        (nextUInt64() & 1) == 1
    }
}

private final class FuzzLaunchStore: LiveLaunchRequestStoring {
    var pendingLiveLand = false
    var pendingVoice = false

    func requestLiveLandLaunch() { pendingLiveLand = true }
    func consumeLiveLandLaunchRequest() -> Bool {
        defer { pendingLiveLand = false }
        return pendingLiveLand
    }
    func requestVoiceLaunch() { pendingVoice = true }
    func consumeVoiceLaunchRequest() -> Bool {
        defer { pendingVoice = false }
        return pendingVoice
    }
}

@MainActor
private final class FuzzAudioDriver: AudioPlaybackDriver {
    var currentTime: TimeInterval = 0
    var duration: TimeInterval = 3.0
    func prepareToPlay() {}
    func play() -> Bool { true }
    func pause() {}
    func stop() {}
}

// MARK: - 应用层状态机不变量与 Fuzz 测试套件

@MainActor
final class AppLayerStateMachineFuzzTests: XCTestCase {

    private var tempDirs: [URL] = []
    private var isolatedSuites: [String] = []
    private var savedSelectedModel: String?
    private var savedEnableThinking: Any?

    override func setUp() {
        super.setUp()
        savedSelectedModel = UserDefaults.standard.string(forKey: ModelConfig.selectedModelDefaultsKey)
        savedEnableThinking = UserDefaults.standard.object(forKey: ModelConfig.enableThinkingDefaultsKey)
    }

    override func tearDown() {
        for dir in tempDirs {
            try? FileManager.default.removeItem(at: dir)
        }
        tempDirs.removeAll()
        for suite in isolatedSuites {
            UserDefaults.standard.removePersistentDomain(forName: suite)
        }
        isolatedSuites.removeAll()
        if let savedSelectedModel {
            UserDefaults.standard.set(savedSelectedModel, forKey: ModelConfig.selectedModelDefaultsKey)
        } else {
            UserDefaults.standard.removeObject(forKey: ModelConfig.selectedModelDefaultsKey)
        }
        if let savedEnableThinking {
            UserDefaults.standard.set(savedEnableThinking, forKey: ModelConfig.enableThinkingDefaultsKey)
        } else {
            UserDefaults.standard.removeObject(forKey: ModelConfig.enableThinkingDefaultsKey)
        }
        super.tearDown()
    }

    private func makeIsolatedDefaults() -> UserDefaults {
        let suite = "ai.phoneclaw.tests.fuzz.\(UUID().uuidString)"
        isolatedSuites.append(suite)
        return UserDefaults(suiteName: suite)!
    }

    private func makeEngine(
        models: [ModelDescriptor] = [.gemma4E2B, .gemma4E4B],
        installedIDs: [String] = [ModelDescriptor.gemma4E2B.id],
        persistenceEnabled: Bool = false
    ) async throws -> (
        engine: AgentEngine,
        inference: ScriptedInferenceService,
        catalog: InMemoryModelCatalog,
        sessionStore: ChatSessionStore
    ) {
        let dir = try TestTempDirectory.make(prefix: "StateMachineFuzz")
        tempDirs.append(dir)
        let inference = ScriptedInferenceService()
        let catalog = InMemoryModelCatalog(localModels: models)
        let installer = InMemoryModelInstaller()
        for id in installedIDs {
            installer.setInstalled(modelID: id)
        }
        let lan = LANConnectionManager(
            bindings: BindingStore(defaults: makeIsolatedDefaults(), credentialStore: InMemoryCredentialStore()),
            session: StubURLProtocol.makeSession()
        )
        let sessionStore = ChatSessionStore(sessionsDirectory: dir, defaults: makeIsolatedDefaults())
        let engine = AgentEngine(
            inference: inference,
            catalog: catalog,
            installer: installer,
            lan: lan,
            sessionStore: sessionStore
        )
        engine.setSessionPersistenceEnabled(persistenceEnabled)
        engine.config.selectedModelID = ModelDescriptor.gemma4E2B.id
        engine.config.preferredBackend = "cpu"
        engine.config.enableThinking = false
        _ = catalog.select(modelID: ModelDescriptor.gemma4E2B.id)
        try await engine.coordinator.load(modelID: ModelDescriptor.gemma4E2B.id, backend: "cpu")
        catalog.markLoaded(.gemma4E2B)
        return (engine, inference, catalog, sessionStore)
    }

    // MARK: - Fuzz 1: AppModeAndLifecycleCoordinator + AudioAttachmentPlayer 500 步不变量压测

    func testAppModeAndLifecycleCoordinatorInvariantFuzz500Steps() async throws {
        let liveModel = ModelDescriptor(
            id: "remote::fuzz-live::gemma-4",
            displayName: "Fuzz Live Model",
            family: .gemma4,
            artifactKind: .remoteEndpoint,
            downloadURLs: [],
            fileName: "",
            expectedFileSize: 0,
            capabilities: ModelCapabilities(
                supportsVision: true,
                supportsAudio: true,
                supportsLive: true,
                supportsThinking: true
            ),
            runtimeProfile: MLXModelProfiles.gemma4_e2b
        )
        let (engine, inference, catalog, _) = try await makeEngine()
        catalog.setRemoteModels([liveModel])
        engine.config.selectedModelID = liveModel.id
        _ = catalog.select(modelID: liveModel.id)
        try await engine.coordinator.load(modelID: liveModel.id, backend: "cpu")
        catalog.markLoaded(liveModel)

        var rng = SeededPRNG(seed: 0x5EED_2026_0001)

        let center = NotificationCenter()
        let launchStore = FuzzLaunchStore()
        var voiceModelsReady = true
        var liveLandRunning = false
        var liveLandStartCount = 0
        var liveModeObservedCount = 0
        var thinkingToggledCount = 0
        var activeTxn: GenerationTransaction?

        var coordinatorRef: AppModeAndLifecycleCoordinator?
        let isAnyLiveVoiceActive: () -> Bool = {
            liveLandRunning || (coordinatorRef?.showLiveMode ?? false)
        }

        let audioPlayer = AudioAttachmentPlayer(
            isLiveVoiceSessionActive: isAnyLiveVoiceActive,
            activatePlaybackSession: {},
            deactivatePlaybackSession: {
                XCTAssertFalse(
                    isAnyLiveVoiceActive(),
                    "AudioAttachmentPlayer must NEVER deactivate AVAudioSession while LiveLand or LiveMode is active"
                )
            },
            makeDriver: { _, _ in FuzzAudioDriver() },
            notificationCenter: center
        )

        let coordinator = AppModeAndLifecycleCoordinator(
            launchRequestStore: launchStore,
            liveVoiceModelsReadyProvider: { voiceModelsReady },
            stopChatAudioPlayback: {
                center.post(name: .phoneClawStopChatAudioPlayback, object: nil)
            },
            stopAudioCapture: {},
            startLiveLandRuntime: { _ in
                await Task.yield()
                liveLandStartCount += 1
                liveLandRunning = true
            },
            stopLiveLandRuntime: { _ in
                await Task.yield()
                liveLandRunning = false
            },
            prepareLiveLandForBackground: {},
            restoreLiveLandForForeground: {},
            isLiveLandRuntimeActive: { liveLandRunning }
        )
        coordinatorRef = coordinator

        let sampleClip = Data("fuzz-audio-clip".utf8)

        func assertCoreInvariants(step: Int) {
            XCTAssertTrue(
                coordinator.hasMutuallyExclusiveModes,
                "Step \(step): showLiveMode and showLiveLand must NEVER both be true"
            )
            XCTAssertFalse(
                coordinator.showLiveMode && liveLandRunning,
                "Step \(step): LiveMode must NEVER be shown while LiveLand runtime is active"
            )
            if liveLandRunning || coordinator.showLiveMode {
                XCTAssertFalse(
                    audioPlayer.isPlaying,
                    "Step \(step): Chat AudioAttachmentPlayer must NEVER play concurrently with LiveLand or LiveMode"
                )
            }
        }

        for step in 0..<500 {
            let op = rng.nextInt(upperBound: 14)
            switch op {
            case 0:
                coordinator.enterLiveMode(engine: engine, showLoadingNotice: false)
            case 1:
                coordinator.enterLiveLand(engine: engine, showLoadingNotice: false)
            case 2:
                coordinator.stopLiveLand(endLiveActivity: true)
            case 3:
                coordinator.showLiveMode = false
            case 4:
                _ = coordinator.handleExternalLaunchURL(LiveLaunchRoute.liveLandURL, engine: engine)
            case 5:
                _ = coordinator.handleExternalLaunchURL(LiveLaunchRoute.voiceURL, engine: engine)
            case 6:
                coordinator.handleScenePhaseChange(to: .active, engine: engine)
            case 7:
                let wasGenerating = engine.isProcessing
                let cancelBefore = inference.cancelCount
                coordinator.handleScenePhaseChange(to: .inactive, engine: engine)
                if wasGenerating {
                    XCTAssertTrue(engine.isProcessing, "Step \(step): .inactive must never cancel active generation")
                    XCTAssertEqual(inference.cancelCount, cancelBefore, "Step \(step): .inactive must never call inference.cancel()")
                }
            case 8:
                coordinator.handleScenePhaseChange(to: .background, engine: engine)
                if let txn = activeTxn, !coordinator.showLiveLand, !coordinator.showLiveMode {
                    inference.isGenerating = false
                    txn.markTerminated(reason: .userCancelled)
                    activeTxn = nil
                }
            case 9:
                let wasBusy = coordinator.canCancelGeneration(engine: engine)
                let beforeThinking = engine.config.enableThinking
                let toggled = coordinator.toggleThinkingMode(engine: engine)
                if wasBusy {
                    XCTAssertFalse(toggled, "Step \(step): thinking toggle must be blocked while generating")
                    XCTAssertEqual(engine.config.enableThinking, beforeThinking)
                } else if toggled {
                    thinkingToggledCount += 1
                }
            case 10:
                if activeTxn == nil, !coordinator.showLiveLand, !coordinator.showLiveMode,
                   let txn = engine.coordinator.beginGenerationIfPossible() {
                    txn.begin()
                    inference.isGenerating = true
                    engine.isProcessing = true
                    activeTxn = txn
                }
            case 11:
                if let txn = activeTxn {
                    inference.isGenerating = false
                    txn.commit()
                    engine.coordinator.completeGeneration()
                    engine.isProcessing = false
                    activeTxn = nil
                }
            case 12:
                voiceModelsReady.toggle()
            default:
                audioPlayer.togglePlayback(data: sampleClip)
            }

            if coordinator.showLiveMode {
                liveModeObservedCount += 1
            }
            assertCoreInvariants(step: step)

            // 每隔 5 步排空过渡队列后再次校验稳态不变量（含 .active 不卡死 isTransitioningLiveMode 且 showLiveLand 与运行时一致）
            if step % 5 == 0 {
                if let txn = activeTxn, txn.state == .cancelling {
                    inference.isGenerating = false
                    txn.markTerminated(reason: .userCancelled)
                    activeTxn = nil
                }
                await coordinator.waitForPendingTransitions()
                XCTAssertFalse(
                    coordinator.isTransitioningLiveMode,
                    "Step \(step): isTransitioningLiveMode must never remain wedged true after transitions settle"
                )
                XCTAssertEqual(
                    coordinator.showLiveLand,
                    liveLandRunning,
                    "Step \(step): showLiveLand must stay in sync with LiveLand runtime after transitions settle"
                )
                if coordinator.showLiveMode {
                    liveModeObservedCount += 1
                }
                assertCoreInvariants(step: step)
            }
        }

        // 最终收尾排空
        if let txn = activeTxn {
            inference.isGenerating = false
            txn.commit()
            engine.coordinator.completeGeneration()
            engine.isProcessing = false
            activeTxn = nil
        }
        await coordinator.waitForPendingTransitions()
        assertCoreInvariants(step: 500)
        // 反自证断言：确认 Fuzz 确实多次真实进入了 LiveMode、LiveLand 与 Thinking 切换路径，而非被门禁静默短路
        XCTAssertGreaterThan(liveLandStartCount, 10, "Fuzz must actually exercise LiveLand starts")
        XCTAssertGreaterThan(liveModeObservedCount, 10, "Fuzz must actually exercise LiveMode entries")
        XCTAssertGreaterThan(thinkingToggledCount, 5, "Fuzz must actually exercise Thinking mode toggles")
        audioPlayer.stop()
    }

    // MARK: - Fuzz 2: DisplayItemsIncrementalUpdater 300 步与全量重建严格等价压测

    func testDisplayItemsIncrementalUpdaterEquivalenceFuzz300Steps() {
        var rng = SeededPRNG(seed: 0x5EED_2026_0002)
        var updater = DisplayItemsIncrementalUpdater()
        var messages: [ChatMessage] = []
        var isProcessing = false
        let skillNames = ["日历", "通讯录", "提醒事项", "健康数据"]

        for step in 0..<300 {
            let op = rng.nextInt(upperBound: 10)
            switch op {
            case 0, 1:
                messages.append(ChatMessage(role: .user, content: "用户消息-\(step)"))
            case 2:
                let name = skillNames[rng.nextInt(upperBound: skillNames.count)]
                let statuses = ["identified", "loaded", "executing:contacts-search", "done"]
                messages.append(ChatMessage(role: .system, content: statuses[rng.nextInt(upperBound: statuses.count)], skillName: name))
            case 3:
                let payloads = ["▍", "流式文本 \(step)▍", "[[PHONECLAW_THINK]]思考\(step)[[/PHONECLAW_THINK]]回答\(step)", "纯回复 \(step)"]
                messages.append(ChatMessage(role: .assistant, content: payloads[rng.nextInt(upperBound: payloads.count)]))
            case 4:
                messages.append(ChatMessage(role: .skillResult, content: "{\"ok\":true}", skillName: "contacts-search", skillResultKind: .toolExecution))
            case 5:
                if let idx = messages.lastIndex(where: { $0.role == .assistant }) {
                    messages[idx].update(content: messages[idx].content + "+\(step)")
                }
            case 6:
                if !messages.isEmpty {
                    let idx = rng.nextInt(upperBound: messages.count)
                    messages[idx].update(content: "回溯修改-\(step)")
                }
            case 7:
                if let lastUser = messages.lastIndex(where: { $0.role == .user }) {
                    messages.removeSubrange(lastUser...)
                }
            case 8:
                isProcessing.toggle()
            default:
                if rng.nextInt(upperBound: 4) == 0 {
                    messages.removeAll()
                } else if !messages.isEmpty {
                    messages.removeLast()
                }
            }

            let incremental = updater.update(messages: messages, isProcessing: isProcessing)
            let full = buildDisplayItems(from: messages, isProcessing: isProcessing)

            XCTAssertEqual(incremental.count, full.count, "Fuzz step \(step): item count mismatch")
            for (lhs, rhs) in zip(incremental, full) {
                XCTAssertEqual(lhs.id, rhs.id, "Fuzz step \(step): id mismatch")
                switch (lhs, rhs) {
                case (.user(let m1), .user(let m2)):
                    XCTAssertEqual(m1.content, m2.content, "Fuzz step \(step): user content mismatch")
                case (.response(let b1), .response(let b2)):
                    XCTAssertEqual(b1, b2, "Fuzz step \(step): ResponseBlock mismatch")
                default:
                    XCTFail("Fuzz step \(step): DisplayItem kind mismatch")
                }
            }
        }
    }

    // MARK: - Fuzz 3: Session 隔离与 Model 切换原子回滚 200 步压测

    func testSessionIsolationAndModelSwitchRollbackFuzz200Steps() async throws {
        let (engine, inference, catalog, sessionStore) = try await makeEngine(
            models: [.gemma4E2B, .gemma4E4B],
            installedIDs: [ModelDescriptor.gemma4E2B.id],
            persistenceEnabled: true
        )
        let validRemoteA = ModelDescriptor(
            id: "remote::mac-fuzz::ollama/qwen3:8b",
            displayName: "Qwen3 Fuzz",
            family: .gemma4,
            artifactKind: .remoteEndpoint,
            downloadURLs: [],
            fileName: "",
            expectedFileSize: 0,
            capabilities: ModelCapabilities(supportsLive: false, supportsThinking: false),
            runtimeProfile: MLXModelProfiles.gemma4_e2b
        )
        let validRemoteB = ModelDescriptor(
            id: "remote::mac-fuzz::ollama/gemma3:12b",
            displayName: "Gemma3 Fuzz",
            family: .gemma4,
            artifactKind: .remoteEndpoint,
            downloadURLs: [],
            fileName: "",
            expectedFileSize: 0,
            capabilities: ModelCapabilities(supportsLive: false, supportsThinking: false),
            runtimeProfile: MLXModelProfiles.gemma4_e2b
        )
        let failingRemote = ModelDescriptor(
            id: "remote::mac-fuzz::ollama/broken",
            displayName: "Broken Remote",
            family: .gemma4,
            artifactKind: .remoteEndpoint,
            downloadURLs: [],
            fileName: "",
            expectedFileSize: 0,
            capabilities: ModelCapabilities(supportsLive: false, supportsThinking: false),
            runtimeProfile: MLXModelProfiles.gemma4_e2b
        )
        catalog.setRemoteModels([validRemoteA, validRemoteB, failingRemote])

        inference.loadHandler = { modelID, _ in
            if modelID == failingRemote.id {
                throw NSError(domain: "FuzzLoad", code: 500, userInfo: [NSLocalizedDescriptionKey: "remote down"])
            }
        }

        var rng = SeededPRNG(seed: 0x5EED_2026_0003)

        for step in 0..<200 {
            let op = rng.nextInt(upperBound: 8)
            switch op {
            case 0:
                // 写入当前会话消息并附带一次待确认上下文
                engine.messages.append(ChatMessage(role: .user, content: "msg-\(step)"))
                engine.pendingDestructiveConfirmation = PendingDestructiveConfirmation(
                    sessionID: sessionStore.currentSessionID,
                    skillId: "contacts",
                    displayName: "通讯录",
                    canonicalToolName: "contacts-delete",
                    normalizedTargetValues: ["name": "张总", "phone": "13800138000"],
                    rawArguments: ["name": "张总", "phone": "13800138000"],
                    createdAt: Date(),
                    expiresAt: Date().addingTimeInterval(300)
                )
            case 1:
                engine.startNewSession()
                XCTAssertNil(engine.pendingDestructiveConfirmation, "Step \(step): new session must clear pending confirmation")
                XCTAssertTrue(engine.messages.isEmpty)
            case 2:
                let summaries = sessionStore.sessionSummaries
                if let pick = summaries.indices.isEmpty ? nil : summaries[rng.nextInt(upperBound: summaries.count)] {
                    let prevID = sessionStore.currentSessionID
                    engine.loadSession(id: pick.id)
                    if pick.id != prevID {
                        XCTAssertNil(engine.pendingDestructiveConfirmation, "Step \(step): session switch must clear pending confirmation")
                    }
                }
            case 3:
                let summaries = sessionStore.sessionSummaries
                if let pick = summaries.indices.isEmpty ? nil : summaries[rng.nextInt(upperBound: summaries.count)] {
                    let wasCurrent = (pick.id == sessionStore.currentSessionID)
                    engine.deleteSession(id: pick.id)
                    if wasCurrent {
                        XCTAssertNil(engine.pendingDestructiveConfirmation, "Step \(step): deleting active session must clear pending confirmation")
                    }
                }
            case 4:
                // 切向未安装模型（必须同步拒绝且 selectedModelID 绝不变成 E4B）
                let before = engine.config.selectedModelID
                let res = engine.selectAndReloadModel(modelID: ModelDescriptor.gemma4E4B.id)
                guard case .rejected = res else {
                    return XCTFail("Step \(step): uninstalled E4B must be rejected")
                }
                XCTAssertEqual(engine.config.selectedModelID, before)
            case 5:
                // 切向必然异步失败的远程模型 → 等待任务收敛后必须原子回滚，且运行时回到 .ready
                let before = engine.config.selectedModelID
                _ = engine.selectAndReloadModel(modelID: failingRemote.id)
                await engine.activeModelReloadTask?.value
                XCTAssertEqual(engine.config.selectedModelID, before, "Step \(step): failed async switch must rollback")
                XCTAssertTrue(engine.isModelReady, "Step \(step): failed async switch rollback must restore .ready runtime")
            case 6:
                _ = engine.selectAndReloadModel(modelID: validRemoteA.id)
                await engine.activeModelReloadTask?.value
                XCTAssertEqual(engine.config.selectedModelID, validRemoteA.id)
            default:
                _ = engine.selectAndReloadModel(modelID: validRemoteB.id)
                await engine.activeModelReloadTask?.value
                XCTAssertEqual(engine.config.selectedModelID, validRemoteB.id)
            }

            // 跨步全局不变量：任意挂起的破坏性确认必须属于当前会话，且 selectedModelID 绝非未安装/失败模型
            if let pending = engine.pendingDestructiveConfirmation {
                XCTAssertEqual(pending.sessionID, sessionStore.currentSessionID, "Step \(step): cross-session pending confirmation leak")
            }
            XCTAssertNotEqual(engine.config.selectedModelID, ModelDescriptor.gemma4E4B.id)
            XCTAssertNotEqual(engine.config.selectedModelID, failingRemote.id)
        }
    }
}
