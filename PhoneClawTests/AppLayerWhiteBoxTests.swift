import AVFoundation
import Foundation
import PDFKit
import PhoneClawActivityContract
import PhoneClawCore
import PhoneClawRemoteProtocol
import SwiftUI
import UIKit
import XCTest
@testable import PhoneClaw

// MARK: - Test Helpers for App-Layer White-Box Tests

private final class InMemoryLaunchRequestStore: LiveLaunchRequestStoring {
    var pendingLiveLand = false
    var pendingVoice = false

    func requestLiveLandLaunch() { pendingLiveLand = true }

    func consumeLiveLandLaunchRequest() -> Bool {
        guard pendingLiveLand else { return false }
        pendingLiveLand = false
        return true
    }

    func requestVoiceLaunch() { pendingVoice = true }

    func consumeVoiceLaunchRequest() -> Bool {
        guard pendingVoice else { return false }
        pendingVoice = false
        return true
    }
}

@MainActor
private final class MockAudioPlaybackDriver: AudioPlaybackDriver {
    var currentTime: TimeInterval = 0
    var duration: TimeInterval
    var playReturnValue: Bool
    private(set) var prepareCount = 0
    private(set) var playCount = 0
    private(set) var pauseCount = 0
    private(set) var stopCount = 0

    init(duration: TimeInterval = 4.0, playReturnValue: Bool = true) {
        self.duration = duration
        self.playReturnValue = playReturnValue
    }

    func prepareToPlay() { prepareCount += 1 }

    func play() -> Bool {
        playCount += 1
        return playReturnValue
    }

    func pause() { pauseCount += 1 }
    func stop() { stopCount += 1 }
}

private func writePCM16WAV(
    to url: URL,
    sampleRate: Double,
    channels: Int,
    durationSeconds: Double
) throws {
    let format = AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: sampleRate,
        channels: AVAudioChannelCount(channels),
        interleaved: false
    )!
    let frameCount = AVAudioFrameCount((sampleRate * durationSeconds).rounded())
    let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount)!
    buffer.frameLength = frameCount
    if let channelData = buffer.floatChannelData {
        for ch in 0..<channels {
            for i in 0..<Int(frameCount) {
                let phase = 2.0 * Double.pi * 440.0 * Double(i) / sampleRate
                channelData[ch][i] = Float(sin(phase) * 0.25)
            }
        }
    }
    let settings: [String: Any] = [
        AVFormatIDKey: Int(kAudioFormatLinearPCM),
        AVSampleRateKey: sampleRate,
        AVNumberOfChannelsKey: channels,
        AVLinearPCMBitDepthKey: 16,
        AVLinearPCMIsFloatKey: false,
        AVLinearPCMIsBigEndianKey: false
    ]
    let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
    try file.write(from: buffer)
}

private func writeMultipagePDF(to url: URL, pages: [String]) throws {
    let bounds = CGRect(x: 0, y: 0, width: 320, height: 240)
    let renderer = UIGraphicsPDFRenderer(bounds: bounds)
    let data = renderer.pdfData { ctx in
        for pageText in pages {
            ctx.beginPage()
            if !pageText.isEmpty {
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: UIFont.systemFont(ofSize: 12),
                    .foregroundColor: UIColor.black
                ]
                (pageText as NSString).draw(in: bounds.insetBy(dx: 16, dy: 16), withAttributes: attrs)
            }
        }
    }
    try data.write(to: url, options: .atomic)
}

// MARK: - Application-Layer White-Box Test Suite

@MainActor
final class AppLayerWhiteBoxTests: XCTestCase {

    private var tempDirs: [URL] = []
    private var isolatedSuites: [String] = []
    private var savedSelectedModel: String?
    private var savedPreferredBackend: String?
    private var savedEnableThinking: Any?
    private var savedSpeculative: Any?
    private var savedLanguage: AppLanguage = .auto

    override func setUp() {
        super.setUp()
        savedSelectedModel = UserDefaults.standard.string(forKey: ModelConfig.selectedModelDefaultsKey)
        savedPreferredBackend = UserDefaults.standard.string(forKey: ModelConfig.preferredBackendDefaultsKey)
        savedEnableThinking = UserDefaults.standard.object(forKey: ModelConfig.enableThinkingDefaultsKey)
        savedSpeculative = UserDefaults.standard.object(forKey: ModelConfig.enableSpeculativeDecodingDefaultsKey)
        savedLanguage = LanguageService.shared.current.raw
        LanguageService.shared.setTemporaryLanguageForCurrentProcess(.zhHans)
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
        if let savedPreferredBackend {
            UserDefaults.standard.set(savedPreferredBackend, forKey: ModelConfig.preferredBackendDefaultsKey)
        } else {
            UserDefaults.standard.removeObject(forKey: ModelConfig.preferredBackendDefaultsKey)
        }
        if let savedEnableThinking {
            UserDefaults.standard.set(savedEnableThinking, forKey: ModelConfig.enableThinkingDefaultsKey)
        } else {
            UserDefaults.standard.removeObject(forKey: ModelConfig.enableThinkingDefaultsKey)
        }
        if let savedSpeculative {
            UserDefaults.standard.set(savedSpeculative, forKey: ModelConfig.enableSpeculativeDecodingDefaultsKey)
        } else {
            UserDefaults.standard.removeObject(forKey: ModelConfig.enableSpeculativeDecodingDefaultsKey)
        }
        LanguageService.shared.setTemporaryLanguageForCurrentProcess(savedLanguage)
        super.tearDown()
    }

    private func makeTempDir(prefix: String = "AppLayerWhiteBox") throws -> URL {
        let dir = try TestTempDirectory.make(prefix: prefix)
        tempDirs.append(dir)
        return dir
    }

    private func makeIsolatedDefaults() -> UserDefaults {
        let suite = "ai.phoneclaw.tests.applayer.\(UUID().uuidString)"
        isolatedSuites.append(suite)
        return UserDefaults(suiteName: suite)!
    }

    private static let simulatorLiveCapableModel = ModelDescriptor(
        id: "remote::sim-live::gemma-4-live",
        displayName: "Simulator Live Model",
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

    private func makeReadyEngine(
        models: [ModelDescriptor] = [.gemma4E2B, .gemma4E4B],
        installedIDs: [String] = [ModelDescriptor.gemma4E2B.id],
        useLiveCapableRemoteModel: Bool = false,
        loadInitialModel: Bool = true,
        persistenceEnabled: Bool = false
    ) async throws -> (
        engine: AgentEngine,
        inference: ScriptedInferenceService,
        catalog: InMemoryModelCatalog,
        installer: InMemoryModelInstaller,
        sessionStore: ChatSessionStore
    ) {
        let inference = ScriptedInferenceService()
        let catalog = InMemoryModelCatalog(localModels: models)
        if useLiveCapableRemoteModel {
            catalog.setRemoteModels([Self.simulatorLiveCapableModel])
        }
        let installer = InMemoryModelInstaller()
        for id in installedIDs {
            installer.setInstalled(modelID: id)
        }
        let lan = LANConnectionManager(
            bindings: BindingStore(defaults: makeIsolatedDefaults(), credentialStore: InMemoryCredentialStore()),
            session: StubURLProtocol.makeSession()
        )
        let sessionDir = try makeTempDir(prefix: "Sessions")
        let sessionStore = ChatSessionStore(
            sessionsDirectory: sessionDir,
            defaults: makeIsolatedDefaults()
        )
        let engine = AgentEngine(
            inference: inference,
            catalog: catalog,
            installer: installer,
            lan: lan,
            sessionStore: sessionStore
        )
        engine.setSessionPersistenceEnabled(persistenceEnabled)
        let initialID = useLiveCapableRemoteModel
            ? Self.simulatorLiveCapableModel.id
            : (installedIDs.first ?? models.first?.id ?? ModelDescriptor.gemma4E2B.id)
        engine.config.selectedModelID = initialID
        engine.config.preferredBackend = "cpu"
        engine.config.enableThinking = false
        _ = catalog.select(modelID: initialID)
        if loadInitialModel && (useLiveCapableRemoteModel || installedIDs.contains(initialID)) {
            try await engine.coordinator.load(modelID: initialID, backend: "cpu")
            let loadedDesc = useLiveCapableRemoteModel
                ? Self.simulatorLiveCapableModel
                : (models.first(where: { $0.id == initialID }) ?? .gemma4E2B)
            catalog.markLoaded(loadedDesc)
        }
        return (engine, inference, catalog, installer, sessionStore)
    }

    // MARK: - Suite A: ContentView ScenePhase / Deep-Link / LiveLand ↔ LIVE Mutual Exclusion (P1-31 & P1-32)

    func testP1_32_ScenePhaseInactiveFlushesSessionWithoutCancellingGenerationOrAudioCapture() async throws {
        let (engine, inference, _, _, sessionStore) = try await makeReadyEngine(persistenceEnabled: true)
        let txn = try XCTUnwrap(engine.coordinator.beginGenerationIfPossible())
        txn.begin()
        inference.isGenerating = true
        engine.isProcessing = true
        let userMsg = ChatMessage(role: .user, content: "帮我写首诗")
        let assistantMsg = ChatMessage(role: .assistant, content: "▍")
        engine.messages = [userMsg, assistantMsg]
        engine.enqueueStreamingMessageContentUpdate(at: 1, content: "床前明月光▍")

        var captureStopCount = 0
        var playbackStopCount = 0
        let coordinator = AppModeAndLifecycleCoordinator(
            launchRequestStore: InMemoryLaunchRequestStore(),
            liveVoiceModelsReadyProvider: { true },
            stopChatAudioPlayback: { playbackStopCount += 1 },
            stopAudioCapture: { captureStopCount += 1 }
        )

        // 模拟下拉控制中心 / 通知中心 / FaceID 触发 .inactive
        coordinator.handleScenePhaseChange(to: .inactive, engine: engine)

        // 严禁取消活跃生成、严禁停止麦克风录音、严禁停音频播放
        XCTAssertTrue(engine.isProcessing, ".inactive must NOT cancel active chat generation")
        XCTAssertEqual(inference.cancelCount, 0, ".inactive must NOT call inference.cancel()")
        XCTAssertEqual(captureStopCount, 0, ".inactive must NOT stop active mic recording")
        XCTAssertEqual(playbackStopCount, 0)
        // 但必须把节流缓冲刷盘，确保若系统随后挂起也不会丢最新流式内容
        XCTAssertEqual(engine.messages[1].content, "床前明月光▍")
        let persisted = sessionStore.loadPersistedSessions()
        XCTAssertEqual(persisted.last?.content, "床前明月光")

        // 释放事务防止 teardown 残留
        inference.isGenerating = false
        txn.commit()
        engine.coordinator.completeGeneration()
        engine.isProcessing = false
    }

    func testP1_32_ScenePhaseBackgroundCancelsChatUnlessLiveModeOrLiveLandIsActive() async throws {
        let (engine, inference, _, _, _) = try await makeReadyEngine()
        var captureStopCount = 0
        var playbackStopCount = 0
        var liveLandBackgroundPrepCount = 0
        var liveLandRestoreCount = 0
        var permissionRefreshCount = 0

        let coordinator = AppModeAndLifecycleCoordinator(
            launchRequestStore: InMemoryLaunchRequestStore(),
            liveVoiceModelsReadyProvider: { true },
            stopChatAudioPlayback: { playbackStopCount += 1 },
            stopAudioCapture: { captureStopCount += 1 },
            refreshAudioPermission: { permissionRefreshCount += 1 },
            prepareLiveLandForBackground: { liveLandBackgroundPrepCount += 1 },
            restoreLiveLandForForeground: { liveLandRestoreCount += 1 }
        )

        // 1) 普通聊天场景进 .background：必须取消生成、停录音、停气泡播放
        let txn = try XCTUnwrap(engine.coordinator.beginGenerationIfPossible())
        txn.begin()
        inference.isGenerating = true
        engine.isProcessing = true
        coordinator.handleScenePhaseChange(to: .background, engine: engine)

        XCTAssertFalse(engine.isProcessing)
        XCTAssertEqual(inference.cancelCount, 1)
        XCTAssertEqual(captureStopCount, 1)
        XCTAssertEqual(playbackStopCount, 1)
        XCTAssertEqual(liveLandBackgroundPrepCount, 0)

        inference.isGenerating = false
        txn.markTerminated(reason: .userCancelled)
        await engine.coordinator.cancelCurrentGeneration()

        // 2) LiveLand 活跃期间进 .background：保留音频与推理并调用 prepareLiveLandForBackground
        coordinator.showLiveLand = true
        coordinator.handleScenePhaseChange(to: .background, engine: engine)
        XCTAssertEqual(liveLandBackgroundPrepCount, 1)
        XCTAssertEqual(captureStopCount, 1, "Background during LiveLand must preserve LiveLand audio")

        // 回到 .active 时刷新权限并恢复 LiveLand 前台运行时
        coordinator.handleScenePhaseChange(to: .active, engine: engine)
        await coordinator.waitForPendingTransitions()
        XCTAssertEqual(permissionRefreshCount, 1)
        XCTAssertEqual(liveLandRestoreCount, 1)

        // 3) LiveMode 活跃期间进 .background：保留 Live 音频不强停
        coordinator.showLiveLand = false
        coordinator.showLiveMode = true
        coordinator.handleScenePhaseChange(to: .background, engine: engine)
        XCTAssertEqual(captureStopCount, 1)
        XCTAssertEqual(playbackStopCount, 1)
    }

    func testP1_31_LiveLandToLiveModeDeepLinkAndDirectEntryAwaitFullStopBeforeOpeningLiveMode() async throws {
        let (engine, _, _, _, _) = try await makeReadyEngine(useLiveCapableRemoteModel: true)
        let store = InMemoryLaunchRequestStore()

        let stopEntered = AsyncSignal()
        let releaseStop = AsyncSignal()
        var liveLandRunning = true
        var timeline: [String] = []
        var playbackStopCount = 0
        var restoreForegroundCount = 0

        let coordinator = AppModeAndLifecycleCoordinator(
            launchRequestStore: store,
            liveVoiceModelsReadyProvider: { true },
            stopChatAudioPlayback: { playbackStopCount += 1 },
            startLiveLandRuntime: { _ in
                liveLandRunning = true
                timeline.append("liveland_started")
            },
            stopLiveLandRuntime: { endLiveActivity in
                timeline.append("liveland_stop_begin:\(endLiveActivity)")
                stopEntered.signal()
                await releaseStop.wait()
                liveLandRunning = false
                timeline.append("liveland_stop_end")
            },
            restoreLiveLandForForeground: {
                restoreForegroundCount += 1
            },
            isLiveLandRuntimeActive: { liveLandRunning }
        )

        coordinator.showLiveLand = true
        coordinator.showHistory = true
        coordinator.showModelSwitcher = true

        // 通过 phoneclaw://live?mode=voice 切向 LIVE（复现原 P1-31 提前置 showLiveLand=false 短路 stop 的缺陷）
        let route = coordinator.handleExternalLaunchURL(LiveLaunchRoute.voiceURL, engine: engine)
        XCTAssertEqual(route, .voice)

        // 等待进入 stopLiveLandRuntime
        await stopEntered.wait()

        // 模拟真实 iOS deep link 紧随其后的 scenePhase = .active：绝不能递增 transitionGeneration 杀掉本次切换或卡死 isTransitioningLiveMode！
        coordinator.handleScenePhaseChange(to: .active, engine: engine)

        // 关键不变量：在 LiveLand 停机尚未完成前，绝不能打开 LIVE，也不得同时为 true！
        XCTAssertFalse(coordinator.showLiveMode, "LiveMode MUST NOT open before LiveLand stop finishes")
        XCTAssertTrue(coordinator.isTransitioningLiveMode)
        XCTAssertTrue(coordinator.hasMutuallyExclusiveModes)
        XCTAssertFalse(coordinator.showHistory)
        XCTAssertFalse(coordinator.showModelSwitcher)
        XCTAssertGreaterThanOrEqual(playbackStopCount, 1)

        // 即使停机期间 LiveLand 触发 onDismissRequested，也不得取消本次向 LIVE 的交接
        coordinator.handleLiveLandDismissRequested()
        XCTAssertFalse(coordinator.showLiveMode)

        // 放行停机完成
        releaseStop.signal()
        await coordinator.waitForPendingTransitions()

        XCTAssertFalse(liveLandRunning)
        XCTAssertFalse(coordinator.showLiveLand)
        XCTAssertTrue(coordinator.showLiveMode)
        XCTAssertFalse(coordinator.isTransitioningLiveMode)
        XCTAssertTrue(coordinator.hasMutuallyExclusiveModes)
        XCTAssertEqual(restoreForegroundCount, 0, ".active during LiveLand->LIVE handoff must not restore LiveLand")
        XCTAssertEqual(timeline, ["liveland_stop_begin:true", "liveland_stop_end"])
    }

    func testScenePhaseActiveDuringEnterLiveLandAndInFlightTaskSerializationAndStartupFailure() async throws {
        let (engine, _, _, _, _) = try await makeReadyEngine(useLiveCapableRemoteModel: true)

        // 1) .active 在 enterLiveLand 异步启动窗口内到达时，绝不能触发 generation 失配误杀刚启动的 LiveLand
        let startEntered = AsyncSignal()
        let releaseStart = AsyncSignal()
        var liveLandRunning = false
        var stopCount = 0
        var restoreCount = 0

        let coordinator = AppModeAndLifecycleCoordinator(
            launchRequestStore: InMemoryLaunchRequestStore(),
            liveVoiceModelsReadyProvider: { true },
            startLiveLandRuntime: { _ in
                startEntered.signal()
                await releaseStart.wait()
                liveLandRunning = true
            },
            stopLiveLandRuntime: { _ in
                stopCount += 1
                liveLandRunning = false
            },
            restoreLiveLandForForeground: {
                restoreCount += 1
            },
            isLiveLandRuntimeActive: { liveLandRunning }
        )

        _ = coordinator.handleExternalLaunchURL(LiveLaunchRoute.liveLandURL, engine: engine)
        await startEntered.wait()
        coordinator.handleScenePhaseChange(to: .active, engine: engine)
        releaseStart.signal()
        await coordinator.waitForPendingTransitions()

        XCTAssertTrue(coordinator.showLiveLand, ".active during LiveLand startup must NOT kill LiveLand")
        XCTAssertTrue(liveLandRunning)
        XCTAssertEqual(stopCount, 0)
        XCTAssertEqual(restoreCount, 1)

        // 2) LiveLand 启动在途 + handleLiveLandDismissRequested(showLiveLand=false) + 立即 enterLiveMode：
        //    即使 showLiveLand==false 且 liveLandRunning==false，也必须串行等待在途启动/停机任务完成再打开 LIVE
        coordinator.stopLiveLand(endLiveActivity: true)
        await coordinator.waitForPendingTransitions()
        XCTAssertFalse(liveLandRunning)

        let start2Entered = AsyncSignal()
        let releaseStart2 = AsyncSignal()
        var order: [String] = []
        let coordinator2 = AppModeAndLifecycleCoordinator(
            launchRequestStore: InMemoryLaunchRequestStore(),
            liveVoiceModelsReadyProvider: { true },
            startLiveLandRuntime: { _ in
                order.append("start_begin")
                start2Entered.signal()
                await releaseStart2.wait()
                liveLandRunning = true
                order.append("start_end")
            },
            stopLiveLandRuntime: { _ in
                order.append("stop")
                liveLandRunning = false
            },
            isLiveLandRuntimeActive: { liveLandRunning }
        )
        coordinator2.enterLiveLand(engine: engine, showLoadingNotice: false)
        await start2Entered.wait()
        // 此时 liveLandRunning 仍为 false，dismiss 把 showLiveLand 置 false，但 start task 仍在运行
        coordinator2.handleLiveLandDismissRequested()
        XCTAssertFalse(coordinator2.showLiveLand)
        XCTAssertFalse(liveLandRunning)

        coordinator2.enterLiveMode(engine: engine, showLoadingNotice: false)
        XCTAssertFalse(coordinator2.showLiveMode, "enterLiveMode must wait for in-flight startLiveLandRuntime task")
        XCTAssertTrue(coordinator2.isTransitioningLiveMode)

        releaseStart2.signal()
        await coordinator2.waitForPendingTransitions()
        XCTAssertFalse(liveLandRunning)
        XCTAssertFalse(coordinator2.showLiveLand)
        XCTAssertTrue(coordinator2.showLiveMode)
        XCTAssertFalse(coordinator2.isTransitioningLiveMode)
        XCTAssertEqual(order, ["start_begin", "start_end", "stop"])

        // 3) startLiveLandRuntime 启动失败（返回后 isLiveLandRuntimeActive() == false）必须自动清除 showLiveLand
        var captureStopCount = 0
        let failingCoordinator = AppModeAndLifecycleCoordinator(
            launchRequestStore: InMemoryLaunchRequestStore(),
            liveVoiceModelsReadyProvider: { true },
            stopAudioCapture: { captureStopCount += 1 },
            startLiveLandRuntime: { _ in /* simulate failStartup leaving runtime inactive */ },
            stopLiveLandRuntime: { _ in },
            isLiveLandRuntimeActive: { false }
        )
        failingCoordinator.enterLiveLand(engine: engine, showLoadingNotice: false)
        await failingCoordinator.waitForPendingTransitions()
        XCTAssertFalse(failingCoordinator.showLiveLand, "Failed LiveLand startup must reset showLiveLand to false")
        let captureStopsBeforeBackground = captureStopCount
        failingCoordinator.handleScenePhaseChange(to: .background, engine: engine)
        XCTAssertEqual(captureStopCount, captureStopsBeforeBackground + 1, "Background after failed LiveLand startup must still cancel chat audio capture")

        // 4) LiveLand->LIVE 切换在途退后台，绝不能在后台弹出 LiveMode
        let bgStopEntered = AsyncSignal()
        let bgReleaseStop = AsyncSignal()
        var bgLiveLandRunning = true
        let bgCoordinator = AppModeAndLifecycleCoordinator(
            launchRequestStore: InMemoryLaunchRequestStore(),
            liveVoiceModelsReadyProvider: { true },
            stopLiveLandRuntime: { _ in
                bgStopEntered.signal()
                await bgReleaseStop.wait()
                bgLiveLandRunning = false
            },
            isLiveLandRuntimeActive: { bgLiveLandRunning }
        )
        bgCoordinator.showLiveLand = true
        bgCoordinator.enterLiveMode(engine: engine, showLoadingNotice: false)
        await bgStopEntered.wait()
        bgCoordinator.handleScenePhaseChange(to: .background, engine: engine)
        bgReleaseStop.signal()
        await bgCoordinator.waitForPendingTransitions()
        XCTAssertFalse(bgCoordinator.showLiveMode, "LiveMode must NEVER open after app transitioned to .background")
        XCTAssertFalse(bgCoordinator.showLiveLand)
        XCTAssertFalse(bgCoordinator.isTransitioningLiveMode)
    }

    func testP1_31_RapidAlternatingLiveLandAndLiveModeTransitionsKeepMutualExclusionAndLastIntentWins() async throws {
        let (engine, _, _, _, _) = try await makeReadyEngine(useLiveCapableRemoteModel: true)
        let store = InMemoryLaunchRequestStore()

        let stopBarrier = AsyncSignal()
        let stopEntered = AsyncSignal()
        var liveLandRunning = true
        var stopCount = 0
        var startCount = 0

        let coordinator = AppModeAndLifecycleCoordinator(
            launchRequestStore: store,
            liveVoiceModelsReadyProvider: { true },
            startLiveLandRuntime: { _ in
                startCount += 1
                liveLandRunning = true
            },
            stopLiveLandRuntime: { _ in
                stopCount += 1
                if stopCount == 1 {
                    stopEntered.signal()
                    await stopBarrier.wait()
                }
                liveLandRunning = false
            },
            isLiveLandRuntimeActive: { liveLandRunning }
        )

        coordinator.showLiveLand = true
        // 1) 请求进入 LIVE（卡在 stopLiveLandRuntime）
        coordinator.enterLiveMode(engine: engine, showLoadingNotice: false)
        await stopEntered.wait()
        XCTAssertFalse(coordinator.showLiveMode)

        // 2) 在停机尚未结束前，用户反悔又触发 LiveLand deep link → 最终意图为 LiveLand，严禁过期 LIVE 任务反客为主！
        _ = coordinator.handleExternalLaunchURL(LiveLaunchRoute.liveLandURL, engine: engine)
        XCTAssertTrue(coordinator.hasMutuallyExclusiveModes)

        stopBarrier.signal()
        await coordinator.waitForPendingTransitions()

        XCTAssertTrue(coordinator.hasMutuallyExclusiveModes)
        XCTAssertFalse(coordinator.showLiveMode, "Superseded enterLiveMode must not open after newer enterLiveLand")
        XCTAssertTrue(coordinator.showLiveLand)
        XCTAssertTrue(liveLandRunning)
        XCTAssertEqual(startCount, 1)
    }

    func testPendingModelLoadEntryEntersAutomaticallyOnReadyAndClearsOnFailure() async throws {
        let (engine, _, _, _, _) = try await makeReadyEngine(useLiveCapableRemoteModel: true, loadInitialModel: false)
        var liveLandStartCount = 0
        var liveLandActive = false

        let coordinator = AppModeAndLifecycleCoordinator(
            launchRequestStore: InMemoryLaunchRequestStore(),
            liveVoiceModelsReadyProvider: { true },
            startLiveLandRuntime: { _ in
                liveLandStartCount += 1
                liveLandActive = true
            },
            stopLiveLandRuntime: { _ in liveLandActive = false },
            isLiveLandRuntimeActive: { liveLandActive }
        )

        // 1) 模型未加载时请求 LIVE → 记为 pendingVoiceEntryAfterModelLoad
        coordinator.enterLiveMode(engine: engine, showLoadingNotice: true)
        XCTAssertFalse(coordinator.showLiveMode)
        XCTAssertTrue(coordinator.pendingVoiceEntryAfterModelLoad)

        // 若模型加载失败，必须清空挂起的自动入场标记并展示失败提示
        coordinator.handleRuntimeStateChange(
            .failed(RuntimeError.from(NSError(domain: "Test", code: 1, userInfo: [NSLocalizedDescriptionKey: "load failed"]))),
            engine: engine
        )
        XCTAssertFalse(coordinator.pendingVoiceEntryAfterModelLoad)
        XCTAssertFalse(coordinator.pendingLiveLandEntryAfterModelLoad)
        XCTAssertEqual(coordinator.transientTopNotice?.isWarning, true)

        // 2) 模型加载完成后自动消费 pendingLiveLandEntryAfterModelLoad
        coordinator.enterLiveLand(engine: engine, showLoadingNotice: false)
        XCTAssertTrue(coordinator.pendingLiveLandEntryAfterModelLoad)

        try await engine.coordinator.load(modelID: Self.simulatorLiveCapableModel.id, backend: "cpu")
        coordinator.handleRuntimeStateChange(.ready(modelID: Self.simulatorLiveCapableModel.id, backend: "cpu"), engine: engine)
        await coordinator.waitForPendingTransitions()

        XCTAssertFalse(coordinator.pendingLiveLandEntryAfterModelLoad)
        XCTAssertTrue(coordinator.showLiveLand)
        XCTAssertEqual(liveLandStartCount, 1)
    }

    func testP1_32_ThinkingModeToggleBlockedDuringActiveGenerationAndSucceedsWhenIdle() async throws {
        let (engine, inference, _, _, _) = try await makeReadyEngine()
        let coordinator = AppModeAndLifecycleCoordinator(launchRequestStore: InMemoryLaunchRequestStore())

        // 生成中尝试切换思考模式 → 拒绝并保留原开关与 KV 会话
        let txn = try XCTUnwrap(engine.coordinator.beginGenerationIfPossible())
        txn.begin()
        inference.isGenerating = true
        engine.isProcessing = true
        let initialThinking = engine.config.enableThinking
        let initialKVResets = inference.resetKVCount

        let toggledWhileBusy = coordinator.toggleThinkingMode(engine: engine)
        XCTAssertFalse(toggledWhileBusy)
        XCTAssertEqual(engine.config.enableThinking, initialThinking)
        XCTAssertEqual(inference.resetKVCount, initialKVResets, "Must NOT reset KV mid-generation")
        XCTAssertEqual(coordinator.transientTopNotice?.isWarning, true)

        // 生成结束后切换思考模式 → 成功切换并异步重置 KV
        inference.isGenerating = false
        txn.commit()
        engine.coordinator.completeGeneration()
        engine.isProcessing = false

        let toggledWhenIdle = coordinator.toggleThinkingMode(engine: engine)
        XCTAssertTrue(toggledWhenIdle)
        XCTAssertEqual(engine.config.enableThinking, !initialThinking)
        XCTAssertEqual(UserDefaults.standard.bool(forKey: ModelConfig.enableThinkingDefaultsKey), !initialThinking)
        // 等待异步 resetKVSession 完成
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(inference.resetKVCount, initialKVResets + 1)
    }

    func testExternalLaunchURLIgnoresInvalidSchemesAndShowsVoiceModelPromptWhenVoiceModelsMissing() async throws {
        let (engine, _, _, _, _) = try await makeReadyEngine()
        let coordinator = AppModeAndLifecycleCoordinator(
            launchRequestStore: InMemoryLaunchRequestStore(),
            liveVoiceModelsReadyProvider: { false }
        )

        XCTAssertNil(coordinator.handleExternalLaunchURL(URL(string: "https://example.com/live")!, engine: engine))
        XCTAssertNil(coordinator.handleExternalLaunchURL(URL(string: "phoneclaw://settings")!, engine: engine))
        XCTAssertFalse(coordinator.showVoiceModelPrompt)

        let route = coordinator.handleExternalLaunchURL(LiveLaunchRoute.voiceURL, engine: engine)
        XCTAssertEqual(route, .voice)
        XCTAssertTrue(coordinator.showVoiceModelPrompt, "Missing voice models should show download prompt")
        XCTAssertFalse(coordinator.showLiveMode)
    }

    // MARK: - Suite B: Composer & AudioUI Bounded Async Import, Voice Policy & Audio Arbitration (P1-33 & P1-31)

    func testP1_33_ComposerFileImporterTextCapsReadBytesAndPreservesMultibyteUTF8Boundary() async throws {
        let dir = try makeTempDir(prefix: "TextImport")
        let fileURL = dir.appendingPathComponent("huge_log.txt")
        // 写入重复的 3 字节中文 + 4 字节 Emoji，总计 ~140 KB
        let chunk = "中文日志记录😀"
        let fullText = String(repeating: chunk, count: 10_000)
        try fullText.write(to: fileURL, atomically: true, encoding: .utf8)

        // 故意设定会导致落在多字节 UTF-8 中间的字节上限（例如 100 字节）
        let limits = ComposerFileImporter.Limits(
            maxTextReadBytes: 100,
            maxPDFFileBytes: 1024 * 1024,
            maxPDFPages: 10,
            maxAudioFileBytes: 1024 * 1024,
            maxAudioDurationSeconds: 60,
            maxExtractedChars: 500
        )

        let outcome = await ComposerFileImporter.importFile(
            at: fileURL,
            requiresSecurityScope: false,
            limits: limits,
            language: .zhHans
        )

        guard case .appendedText(let appended) = outcome else {
            return XCTFail("Expected appendedText outcome, got \(outcome)")
        }
        XCTAssertTrue(appended.contains("huge_log.txt"))
        XCTAssertTrue(appended.contains("...(已截断)"))
        XCTAssertFalse(appended.contains("\u{FFFD}"), "Truncated UTF-8 boundary must not produce replacement chars")
        XCTAssertLessThan(appended.count, 200)

        // 直接验证任意字节边界（1..30 字节）解码均不产生 U+FFFD
        let sampleBytes = Data("你好世界🚀测试".utf8)
        for cut in 1...sampleBytes.count {
            let decoded = ComposerFileImporter.decodeBoundedUTF8Prefix(from: Data(sampleBytes.prefix(cut)))
            XCTAssertFalse(decoded.contains("\u{FFFD}"), "Cut at byte \(cut) produced invalid UTF-8 replacement")
        }
    }

    func testP1_33_ComposerFileImporterPDFEarlyStopsAtPageAndCharCapsAndHandlesEmptyOrCorrupt() async throws {
        let dir = try makeTempDir(prefix: "PDFImport")

        // 1) 多页 PDF：12 页，限制 maxPDFPages = 3 与 maxExtractedChars = 80
        let multiPageURL = dir.appendingPathComponent("report.pdf")
        let pages = (1...12).map { "Page \($0): " + String(repeating: "AlphaBeta ", count: 12) }
        try writeMultipagePDF(to: multiPageURL, pages: pages)

        let tightLimits = ComposerFileImporter.Limits(
            maxTextReadBytes: 64 * 1024,
            maxPDFFileBytes: 5 * 1024 * 1024,
            maxPDFPages: 3,
            maxAudioFileBytes: 5 * 1024 * 1024,
            maxAudioDurationSeconds: 60,
            maxExtractedChars: 80
        )
        let multiOutcome = await ComposerFileImporter.importFile(
            at: multiPageURL,
            requiresSecurityScope: false,
            limits: tightLimits,
            language: .en
        )
        guard case .appendedText(let extracted) = multiOutcome else {
            return XCTFail("Expected appendedText for valid PDF, got \(multiOutcome)")
        }
        XCTAssertTrue(extracted.contains("Page 1:"))
        XCTAssertTrue(extracted.contains("...(truncated)"))
        XCTAssertFalse(extracted.contains("Page 5:"), "Must stop early before scanning later pages")

        // 2) 无文字 PDF（空白页）
        let blankPDFURL = dir.appendingPathComponent("scan.pdf")
        try writeMultipagePDF(to: blankPDFURL, pages: [""])
        let blankOutcome = await ComposerFileImporter.importFile(
            at: blankPDFURL,
            requiresSecurityScope: false,
            limits: tightLimits,
            language: .zhHans
        )
        guard case .appendedText(let blankMsg) = blankOutcome else {
            return XCTFail("Expected appendedText fallback for empty-text PDF")
        }
        XCTAssertTrue(blankMsg.contains("无法提取文字"))

        // 3) 损坏 PDF 文件
        let corruptPDFURL = dir.appendingPathComponent("broken.pdf")
        try Data("NOT A PDF".utf8).write(to: corruptPDFURL)
        let corruptOutcome = await ComposerFileImporter.importFile(
            at: corruptPDFURL,
            requiresSecurityScope: false,
            limits: tightLimits,
            language: .zhHans
        )
        guard case .failed(_, let fallback) = corruptOutcome else {
            return XCTFail("Expected .failed for corrupt PDF")
        }
        XCTAssertTrue(fallback?.contains("PDF 打开失败") == true)

        // 4) 超大 PDF 字节上限拦截
        let tinyByteLimit = ComposerFileImporter.Limits(
            maxTextReadBytes: 1024,
            maxPDFFileBytes: 16,
            maxPDFPages: 10,
            maxAudioFileBytes: 16,
            maxAudioDurationSeconds: 60,
            maxExtractedChars: 4000
        )
        let oversizedOutcome = await ComposerFileImporter.importFile(
            at: multiPageURL,
            requiresSecurityScope: false,
            limits: tinyByteLimit,
            language: .zhHans
        )
        guard case .failed(let notice, let fallbackText) = oversizedOutcome else {
            return XCTFail("Expected .failed for oversized PDF")
        }
        XCTAssertTrue(notice.contains("PDF 文件过大"))
        XCTAssertTrue(fallbackText?.contains("过大") == true)
    }

    func testP1_33_ComposerFileImporterAudioResamplingOneShotConverterAndDurationCap() async throws {
        let dir = try makeTempDir(prefix: "AudioImport")

        // 1) 44.1 kHz 立体声 1.0s WAV → 重采样为 16 kHz 单声道，验证单次供给哨兵不会重复循环或长度翻倍
        let wavURL = dir.appendingPathComponent("tone_44k.wav")
        try writePCM16WAV(to: wavURL, sampleRate: 44_100, channels: 2, durationSeconds: 1.0)

        let okOutcome = await ComposerFileImporter.importFile(
            at: wavURL,
            requiresSecurityScope: false,
            limits: .default,
            language: .zhHans
        )
        guard case .audio(let snapshot, let filename) = okOutcome else {
            return XCTFail("Expected decoded audio snapshot, got \(okOutcome)")
        }
        XCTAssertEqual(filename, "tone_44k.wav")
        XCTAssertEqual(snapshot.sampleRate, 16_000)
        XCTAssertEqual(snapshot.channelCount, 1)
        XCTAssertGreaterThan(snapshot.duration, 0.90)
        XCTAssertLessThan(snapshot.duration, 1.15, "One-shot AVAudioConverter sentinel must not duplicate input buffer")

        // 1B) 跨 65,536 帧分块边界的 44.1 kHz 立体声 2.0s WAV（88,200 帧）→ 验证流式分块重采样既不截断也不翻倍
        let multiChunkURL = dir.appendingPathComponent("tone_44k_2s.wav")
        try writePCM16WAV(to: multiChunkURL, sampleRate: 44_100, channels: 2, durationSeconds: 2.0)
        let multiChunkOutcome = await ComposerFileImporter.importFile(
            at: multiChunkURL,
            requiresSecurityScope: false,
            limits: .default,
            language: .zhHans
        )
        guard case .audio(let multiSnapshot, _) = multiChunkOutcome else {
            return XCTFail("Expected decoded audio snapshot for multi-chunk wav, got \(multiChunkOutcome)")
        }
        XCTAssertGreaterThan(multiSnapshot.duration, 1.90)
        XCTAssertLessThan(multiSnapshot.duration, 2.15, "Chunked audio decode must preserve full duration across 65536-frame boundaries")

        // 2) 超出时长上限（例如 maxAudioDurationSeconds = 0.5s）→ 拒绝防止 Jetsam OOM
        let shortCapLimits = ComposerFileImporter.Limits(
            maxTextReadBytes: 1024,
            maxPDFFileBytes: 1024 * 1024,
            maxPDFPages: 10,
            maxAudioFileBytes: 10 * 1024 * 1024,
            maxAudioDurationSeconds: 0.5,
            maxExtractedChars: 4000
        )
        let tooLongOutcome = await ComposerFileImporter.importFile(
            at: wavURL,
            requiresSecurityScope: false,
            limits: shortCapLimits,
            language: .zhHans
        )
        guard case .failed(_, let fallback) = tooLongOutcome else {
            return XCTFail("Expected .failed when audio duration exceeds limit")
        }
        XCTAssertTrue(fallback?.contains("音频解码失败") == true)

        // 3) 损坏音频文件拒绝
        let badWavURL = dir.appendingPathComponent("corrupt.wav")
        try Data("not-a-wav".utf8).write(to: badWavURL)
        let badOutcome = await ComposerFileImporter.importFile(
            at: badWavURL,
            requiresSecurityScope: false,
            limits: .default,
            language: .en
        )
        guard case .failed(_, let badFallback) = badOutcome else {
            return XCTFail("Expected .failed for corrupt wav")
        }
        XCTAssertTrue(badFallback?.contains("audio decode failed") == true)
    }

    func testComposerVoicePolicyDurationBlankMarkersAndSafeImageRemoval() {
        XCTAssertFalse(ComposerVoicePolicy.isLongEnough(duration: 0.44))
        XCTAssertFalse(ComposerVoicePolicy.isLongEnough(duration: .nan))
        XCTAssertFalse(ComposerVoicePolicy.isLongEnough(duration: .infinity))
        XCTAssertTrue(ComposerVoicePolicy.isLongEnough(duration: 0.45))

        for blank in ["", "   \n ", "[BLANK_AUDIO]", "[blank_audio]", "(silence)", "(no speech)", "[音乐]", "[Music]", "[ Music ]", "(Music)"] {
            XCTAssertNil(ComposerVoicePolicy.usableHoldToTalkTranscript(from: blank), "Blank marker '\(blank)' must be filtered")
        }
        XCTAssertEqual(ComposerVoicePolicy.usableHoldToTalkTranscript(from: "  明天下午三点开会 \n"), "明天下午三点开会")

        var items = ["img0", "img1"]
        XCTAssertTrue(ComposerVoicePolicy.removeImageSafely(at: 1, from: &items))
        XCTAssertEqual(items, ["img0"])
        XCTAssertFalse(ComposerVoicePolicy.removeImageSafely(at: 1, from: &items), "Rapid double-tap out-of-bounds must safely return false")
        XCTAssertFalse(ComposerVoicePolicy.removeImageSafely(at: -1, from: &items))
    }

    func testP1_31_AudioAttachmentPlayerArbitrationBlocksDuringLiveVoiceAndStopsOnNotification() {
        let center = NotificationCenter()
        var liveVoiceActive = false
        var activateCount = 0
        var deactivateCount = 0
        var createdDrivers: [MockAudioPlaybackDriver] = []

        let player = AudioAttachmentPlayer(
            isLiveVoiceSessionActive: { liveVoiceActive },
            activatePlaybackSession: { activateCount += 1 },
            deactivatePlaybackSession: { deactivateCount += 1 },
            makeDriver: { _, _ in
                let driver = MockAudioPlaybackDriver(duration: 5.0)
                createdDrivers.append(driver)
                return driver
            },
            notificationCenter: center
        )

        let clipA = Data("clip-A-wav".utf8)
        let clipB = Data("clip-B-wav".utf8)

        // 1) LiveLand / LIVE 活跃时严禁抢占 AVAudioSession
        liveVoiceActive = true
        player.togglePlayback(data: clipA)
        XCTAssertFalse(player.isPlaying)
        XCTAssertTrue(player.blockedByLiveVoiceSession)
        XCTAssertEqual(activateCount, 0, "Must NEVER touch AVAudioSession while LiveLand/LIVE is active")
        XCTAssertEqual(deactivateCount, 0)
        XCTAssertTrue(createdDrivers.isEmpty)

        // 2) Live 结束后正常播放 → 暂停 → 恢复 → 换 clip → 通知强停
        liveVoiceActive = false
        player.togglePlayback(data: clipA)
        XCTAssertTrue(player.isPlaying)
        XCTAssertFalse(player.blockedByLiveVoiceSession)
        XCTAssertEqual(activateCount, 1)
        XCTAssertEqual(createdDrivers.count, 1)

        // 进度同步 + 暂停
        createdDrivers[0].currentTime = 2.5
        player.togglePlayback(data: clipA)
        XCTAssertFalse(player.isPlaying)
        XCTAssertEqual(player.progress, 0.5, accuracy: 0.001)

        // 暂停态若突然进入 LiveLand，恢复播放必须被拦截且不调用 deactivatePlaybackSession
        liveVoiceActive = true
        player.togglePlayback(data: clipA)
        XCTAssertFalse(player.isPlaying)
        XCTAssertTrue(player.blockedByLiveVoiceSession)
        XCTAssertEqual(deactivateCount, 0, "Must NEVER deactivate AVAudioSession while live voice is active")

        // 退出 Live 后重新播放 clipA，再切换到不同 clipB
        liveVoiceActive = false
        player.togglePlayback(data: clipA)
        XCTAssertTrue(player.isPlaying)
        player.togglePlayback(data: clipA) // pause
        player.togglePlayback(data: clipB) // switch clip
        XCTAssertTrue(player.isPlaying)
        XCTAssertEqual(createdDrivers.count, 3)

        // 收到全局停播通知（如进入 LiveLand / 开始录音 / 进后台）后立即停播
        let exp = expectation(description: "stop notification handled on main queue")
        center.post(name: .phoneClawStopChatAudioPlayback, object: nil)
        DispatchQueue.main.async {
            exp.fulfill()
        }
        wait(for: [exp], timeout: 1.0)
        XCTAssertFalse(player.isPlaying)
        XCTAssertGreaterThanOrEqual(deactivateCount, 1)
    }

    func testP1_31_AudioAttachmentPlayerPeerMutualExclusionSwitchWhilePlayingAndResumeReactivatesSession() {
        let center = NotificationCenter()
        var activate1 = 0
        var activate2 = 0

        let player1 = AudioAttachmentPlayer(
            isLiveVoiceSessionActive: { false },
            activatePlaybackSession: { activate1 += 1 },
            deactivatePlaybackSession: {},
            makeDriver: { _, _ in MockAudioPlaybackDriver(duration: 4.0) },
            notificationCenter: center
        )
        let player2 = AudioAttachmentPlayer(
            isLiveVoiceSessionActive: { false },
            activatePlaybackSession: { activate2 += 1 },
            deactivatePlaybackSession: {},
            makeDriver: { _, _ in MockAudioPlaybackDriver(duration: 4.0) },
            notificationCenter: center
        )

        let clipA = Data("clip-A".utf8)
        let clipB = Data("clip-B".utf8)
        let clipC = Data("clip-C".utf8)

        // 1) 播放 clipA 时直接切播 clipB → 立即切换并保持播放（不能只是暂停 clipA）
        player1.togglePlayback(data: clipA)
        XCTAssertTrue(player1.isPlaying)
        player1.togglePlayback(data: clipB)
        XCTAssertTrue(player1.isPlaying, "Switching to a different clip while playing must start the new clip")
        XCTAssertEqual(activate1, 2)

        // 2) 暂停后再恢复 → 必须重新激活 playback 会话，防止中途录音/其他气泡停用后无声
        player1.togglePlayback(data: clipB) // pause
        XCTAssertFalse(player1.isPlaying)
        player1.togglePlayback(data: clipB) // resume
        XCTAssertTrue(player1.isPlaying)
        XCTAssertEqual(activate1, 3, "Resuming playback must reactivate AVAudioSession")

        // 3) 聊天列表第二个音频气泡开始播放 → 第一个气泡必须立即停播，不能叠加双播
        player2.togglePlayback(data: clipC)
        XCTAssertTrue(player2.isPlaying)
        XCTAssertFalse(player1.isPlaying, "Starting a peer AudioAttachmentPlayer must stop the currently playing bubble")
        XCTAssertEqual(activate2, 1)

        player2.stop()
    }

    func testDisplayItemsIncrementalUpdaterMatchesFullRebuildAcrossMutations() {
        var updater = DisplayItemsIncrementalUpdater()

        let u1 = ChatMessage(role: .user, content: "第一轮")
        let s1 = ChatMessage(role: .system, content: "executing:contacts-search", skillName: "通讯录")
        var a1 = ChatMessage(role: .assistant, content: "▍")
        let u2 = ChatMessage(role: .user, content: "第二轮")
        var a2 = ChatMessage(role: .assistant, content: "正在回答")

        let snapshots: [([ChatMessage], Bool)] = [
            ([], false),
            ([u1], true),
            ([u1, s1], true),
            ([u1, s1, a1], true),
            ({ a1.update(content: "已查到张总电话"); return ([u1, s1, a1], false) }()),
            ([u1, s1, a1, u2], true),
            ([u1, s1, a1, u2, a2], true),
            ({ a2.update(content: "[[PHONECLAW_THINK]]先思考[[/PHONECLAW_THINK]]最终结论"); return ([u1, s1, a1, u2, a2], false) }()),
            // 改写更早消息内容（验证指纹检测会回退全量重建而不留脏缓存）
            ({ a1.update(content: "更早轮次被修改"); return ([u1, s1, a1, u2, a2], false) }()),
            // 重试截断
            ([u1, s1, a1], false),
            // 新会话清空
            ([], false)
        ]

        for (index, (messages, processing)) in snapshots.enumerated() {
            let incremental = updater.update(messages: messages, isProcessing: processing)
            let full = buildDisplayItems(from: messages, isProcessing: processing)
            XCTAssertEqual(incremental.count, full.count, "Step \(index) count mismatch")
            for (lhs, rhs) in zip(incremental, full) {
                XCTAssertEqual(lhs.id, rhs.id, "Step \(index) id mismatch")
                switch (lhs, rhs) {
                case (.user(let m1), .user(let m2)):
                    XCTAssertEqual(m1.content, m2.content, "Step \(index) user content mismatch")
                case (.response(let b1), .response(let b2)):
                    XCTAssertEqual(b1, b2, "Step \(index) response block mismatch")
                default:
                    XCTFail("Step \(index) item kind mismatch")
                }
            }
        }
    }

    // MARK: - Suite C: ModelSwitcherSheet / RemoteMacSettingsView Atomic Selection & Rollback (P1-35 & P1-14)

    func testP1_35_AtomicModelSelectionRollsBackOnUninstalledModelWithoutMutatingDefaults() async throws {
        let (engine, _, catalog, _, _) = try await makeReadyEngine(
            models: [.gemma4E2B, .gemma4E4B],
            installedIDs: [ModelDescriptor.gemma4E2B.id]
        )
        UserDefaults.standard.set(ModelDescriptor.gemma4E2B.id, forKey: ModelConfig.selectedModelDefaultsKey)

        // 尝试切到未安装的 E4B → 必须同步拒绝且 selectedModelID / catalog / UserDefaults 全保持 E2B
        let outcome = engine.selectAndReloadModel(modelID: ModelDescriptor.gemma4E4B.id)
        guard case .rejected(let message) = outcome else {
            return XCTFail("Expected .rejected for uninstalled model, got \(outcome)")
        }
        XCTAssertFalse(message.isEmpty)
        XCTAssertEqual(engine.config.selectedModelID, ModelDescriptor.gemma4E2B.id)
        XCTAssertEqual(catalog.selectedModel.id, ModelDescriptor.gemma4E2B.id)
        XCTAssertEqual(UserDefaults.standard.string(forKey: ModelConfig.selectedModelDefaultsKey), ModelDescriptor.gemma4E2B.id)
    }

    func testP1_35_AtomicModelSelectionRollsBackOnAsyncCoordinatorLoadFailure() async throws {
        let failingRemote = ModelDescriptor(
            id: "remote::mac-fail::ollama/qwen3:32b",
            displayName: "Qwen3 32B",
            family: .gemma4,
            artifactKind: .remoteEndpoint,
            downloadURLs: [],
            fileName: "",
            expectedFileSize: 0,
            capabilities: ModelCapabilities(supportsLive: false, supportsThinking: false),
            runtimeProfile: MLXModelProfiles.gemma4_e2b
        )
        let (engine, inference, catalog, _, _) = try await makeReadyEngine(
            models: [.gemma4E2B, .gemma4E4B],
            installedIDs: [ModelDescriptor.gemma4E2B.id]
        )
        catalog.setRemoteModels([failingRemote])
        UserDefaults.standard.set(ModelDescriptor.gemma4E2B.id, forKey: ModelConfig.selectedModelDefaultsKey)

        inference.loadHandler = { modelID, _ in
            if modelID == failingRemote.id {
                throw NSError(domain: "TestLoad", code: 503, userInfo: [NSLocalizedDescriptionKey: "Simulated Remote Failure"])
            }
        }

        let outcome = engine.selectAndReloadModel(modelID: failingRemote.id)
        XCTAssertEqual(outcome, .started)

        await engine.activeModelReloadTask?.value

        // 异步加载失败后，selectedModelID、catalog 与真实运行时都必须原子回滚回原先已就绪的 E2B，且 UserDefaults 不被污染
        XCTAssertEqual(engine.config.selectedModelID, ModelDescriptor.gemma4E2B.id)
        XCTAssertEqual(catalog.selectedModel.id, ModelDescriptor.gemma4E2B.id)
        XCTAssertEqual(UserDefaults.standard.string(forKey: ModelConfig.selectedModelDefaultsKey), ModelDescriptor.gemma4E2B.id)
        XCTAssertTrue(engine.isModelReady, "Atomic rollback must reload the previously loaded model back to .ready")
        XCTAssertEqual(engine.coordinator.sessionState, .ready(modelID: ModelDescriptor.gemma4E2B.id, backend: "cpu"))
    }

    func testP1_14_SelectAndReloadModelWaitsForStartupTaskAndSessionTransitionSerializesKVReset() async throws {
        // 1) startupTask 正在冷启加载期间切换模型：reloadModel 必须等待 startupTask 结束，严禁抛 invalidStateTransition
        let altRemote = ModelDescriptor(
            id: "remote::mac-boot::ollama/qwen3:8b",
            displayName: "Boot Switch Remote",
            family: .gemma4,
            artifactKind: .remoteEndpoint,
            downloadURLs: [],
            fileName: "",
            expectedFileSize: 0,
            capabilities: ModelCapabilities(supportsLive: false, supportsThinking: false),
            runtimeProfile: MLXModelProfiles.gemma4_e2b
        )
        let (engine, inference, catalog, _, _) = try await makeReadyEngine(loadInitialModel: false)
        catalog.setRemoteModels([altRemote])

        let startupEntered = AsyncSignal()
        let releaseStartup = AsyncSignal()
        inference.loadHandler = { modelID, _ in
            if modelID == ModelDescriptor.gemma4E2B.id {
                startupEntered.signal()
                await releaseStartup.wait()
            }
        }
        engine.startupTask = Task {
            try? await engine.coordinator.load(modelID: ModelDescriptor.gemma4E2B.id, backend: "cpu")
        }
        await startupEntered.wait()

        // 在冷启加载未结束时发起切换
        XCTAssertEqual(engine.selectAndReloadModel(modelID: altRemote.id), .started)
        releaseStartup.signal()
        await engine.activeModelReloadTask?.value

        XCTAssertEqual(engine.config.selectedModelID, altRemote.id)
        XCTAssertEqual(engine.coordinator.sessionState, .ready(modelID: altRemote.id, backend: "cpu"))

        // 2) 生成中调用 startNewSession()：必须等待旧生成事务真正排空后再调用 resetKVSession，绝不并发竞态
        // 配置 cancelHandler 保持 isGenerating=true 直到显式终止，真实模拟慢排空原生引擎
        inference.cancelHandler = {}
        let txn = try XCTUnwrap(engine.coordinator.beginGenerationIfPossible())
        txn.begin()
        inference.isGenerating = true
        engine.isProcessing = true
        let kvBefore = inference.resetKVCount

        engine.startNewSession()
        // 此时事务尚未终止，绝不允许抢跑 resetKVSession
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertEqual(inference.resetKVCount, kvBefore, "startNewSession must NOT reset KV while generation is still draining")

        inference.isGenerating = false
        txn.markTerminated(reason: .userCancelled)
        let deadline = Date().addingTimeInterval(2.0)
        while Date() < deadline && inference.resetKVCount == kvBefore {
            try await Task.sleep(for: .milliseconds(15))
        }
        XCTAssertGreaterThan(inference.resetKVCount, kvBefore, "KV reset must run after generation drain finishes")
        XCTAssertEqual(engine.coordinator.sessionState, .ready(modelID: altRemote.id, backend: "cpu"))
    }

    func testP1_14_ConcurrentModelReloadsSerializeCleanlyAndSupersededFailureDoesNotRollbackNewerSelection() async throws {
        let slowFailingRemote = ModelDescriptor(
            id: "remote::mac-1::ollama/slow-fail",
            displayName: "Slow Failing",
            family: .gemma4,
            artifactKind: .remoteEndpoint,
            downloadURLs: [],
            fileName: "",
            expectedFileSize: 0,
            capabilities: ModelCapabilities(supportsLive: false, supportsThinking: false),
            runtimeProfile: MLXModelProfiles.gemma4_e2b
        )
        let healthyRemote = ModelDescriptor(
            id: "remote::mac-1::ollama/qwen3:8b",
            displayName: "Qwen3 8B",
            family: .gemma4,
            artifactKind: .remoteEndpoint,
            downloadURLs: [],
            fileName: "",
            expectedFileSize: 0,
            capabilities: ModelCapabilities(supportsLive: false, supportsThinking: false),
            runtimeProfile: MLXModelProfiles.gemma4_e2b
        )
        let (engine, inference, catalog, _, _) = try await makeReadyEngine(
            models: [.gemma4E2B, .gemma4E4B],
            installedIDs: [ModelDescriptor.gemma4E2B.id]
        )
        catalog.setRemoteModels([slowFailingRemote, healthyRemote])

        let slowEntered = AsyncSignal()
        let releaseSlow = AsyncSignal()
        inference.loadHandler = { modelID, _ in
            if modelID == slowFailingRemote.id {
                slowEntered.signal()
                await releaseSlow.wait()
                throw NSError(domain: "Test", code: 1, userInfo: [NSLocalizedDescriptionKey: "Slow remote failed"])
            }
        }

        // 先切向 slowFailingRemote（挂起且最终失败）
        XCTAssertEqual(engine.selectAndReloadModel(modelID: slowFailingRemote.id), .started)
        await slowEntered.wait()

        // 挂起期间用户又切换到 healthyRemote → 串行等待前序任务收敛后加载 healthyRemote，且绝不被旧代际失败回滚
        XCTAssertEqual(engine.selectAndReloadModel(modelID: healthyRemote.id), .started)
        releaseSlow.signal()

        await engine.activeModelReloadTask?.value

        XCTAssertEqual(engine.config.selectedModelID, healthyRemote.id)
        XCTAssertEqual(catalog.selectedModel.id, healthyRemote.id)
        XCTAssertEqual(engine.coordinator.sessionState, .ready(modelID: healthyRemote.id, backend: "cpu"))
        XCTAssertEqual(UserDefaults.standard.string(forKey: ModelConfig.selectedModelDefaultsKey), healthyRemote.id)

        // 再次点击当前已加载的相同模型 → .unchanged，不触发多余 load
        let loadCountBefore = inference.loadedModelIDs.count
        XCTAssertEqual(engine.selectAndReloadModel(modelID: healthyRemote.id), .unchanged)
        XCTAssertEqual(inference.loadedModelIDs.count, loadCountBefore)
    }

    // MARK: - Suite D: SkillsManagerView Identity Safety, SkillRegistry Save Validation & i18n Isolation (P1-34)

    func testP1_34_SkillRegistrySaveSkillValidatesBeforeDiskWriteAndRejectsInvalidFormatToolsAndTraversal() throws {
        let overridesDir = try makeTempDir(prefix: "SkillValidation")
        let registry = SkillRegistry(
            userDefaults: makeIsolatedDefaults(),
            overridesDirectory: overridesDir,
            registerBuiltIns: true
        )
        let originalBody = try XCTUnwrap(registry.loadBody(skillId: "calendar"))

        // 1) 缺 YAML frontmatter → 抛出 invalidFormat 且绝不写入磁盘
        XCTAssertThrowsError(try registry.saveSkill(skillId: "calendar", content: "No frontmatter at all")) { error in
            XCTAssertEqual(error as? SkillSaveError, .invalidFormat)
        }
        let targetFile = registry.overrideFileURL(for: "calendar", language: .zhHans)
        XCTAssertFalse(FileManager.default.fileExists(atPath: targetFile.path), "Invalid skill MUST NOT be written to disk")
        XCTAssertEqual(registry.loadBody(skillId: "calendar"), originalBody)

        // 2) 引用未注册工具 → 抛出 unknownAllowedTools 且绝不写入磁盘
        let badToolSkill = """
        ---
        name: Calendar Broken Tool
        type: device
        allowed-tools:
          - calendar-query-events
          - nonexistent-danger-tool
        ---
        Body text
        """
        XCTAssertThrowsError(try registry.saveSkill(skillId: "calendar", content: badToolSkill)) { error in
            XCTAssertEqual(error as? SkillSaveError, .unknownAllowedTools(["nonexistent-danger-tool"]))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: targetFile.path))

        // 3) 路径穿越 skillId → 抛出 invalidSkillID
        XCTAssertThrowsError(try registry.saveSkill(skillId: "../escape", content: badToolSkill)) { error in
            XCTAssertEqual(error as? SkillSaveError, .invalidSkillID("../escape"))
        }
        XCTAssertThrowsError(try registry.saveSkill(skillId: "a/b", content: badToolSkill)) { error in
            XCTAssertEqual(error as? SkillSaveError, .invalidSkillID("a/b"))
        }

        // 4) 先保存合法版本，再保存非法版本 → 磁盘原合法文件与内存定义保持完好无损
        let validSkill = """
        ---
        name: Calendar Valid V1
        name-zh: 日历自定义
        type: device
        allowed-tools:
          - calendar-query-events
        ---
        VALID V1 BODY
        """
        try registry.saveSkill(skillId: "calendar", content: validSkill)
        XCTAssertEqual(registry.loadBody(skillId: "calendar"), "VALID V1 BODY")

        XCTAssertThrowsError(try registry.saveSkill(skillId: "calendar", content: "---\nname:\n---\n"))
        XCTAssertEqual(registry.loadBody(skillId: "calendar"), "VALID V1 BODY")
        XCTAssertEqual(try String(contentsOf: targetFile, encoding: .utf8), validSkill)
    }

    func testP1_34_SkillRegistryLocaleIsolatedOverridesDoNotClobberEnglishOrJapanese() throws {
        let overridesDir = try makeTempDir(prefix: "SkillLocale")
        let defaults = makeIsolatedDefaults()

        LanguageService.shared.setTemporaryLanguageForCurrentProcess(.zhHans)
        let registry = SkillRegistry(
            userDefaults: defaults,
            overridesDirectory: overridesDir,
            registerBuiltIns: true
        )

        // 在中文下保存自定义 override（写入 SKILL.md）
        let zhOverride = """
        ---
        name: Calendar
        name-zh: 中文定制日历
        description: 中文定制描述
        type: device
        allowed-tools:
          - calendar-query-events
        ---
        ZH_CUSTOM_OVERRIDE_BODY
        """
        try registry.saveSkill(skillId: "calendar", content: zhOverride)
        XCTAssertEqual(registry.loadBody(skillId: "calendar"), "ZH_CUSTOM_OVERRIDE_BODY")
        XCTAssertTrue(FileManager.default.fileExists(atPath: overridesDir.appendingPathComponent("calendar/SKILL.md").path))

        // 切到英文并重载 → 绝不被中文 override 劫持，应加载英文 bundle
        LanguageService.shared.setTemporaryLanguageForCurrentProcess(.en)
        _ = registry.reloadAll()
        let enBody = try XCTUnwrap(registry.loadBody(skillId: "calendar"))
        XCTAssertNotEqual(enBody, "ZH_CUSTOM_OVERRIDE_BODY", "Chinese override must NOT shadow English skill")

        // 在英文下保存英文 override（写入 SKILL.en.md）
        let enOverride = """
        ---
        name: Calendar Custom EN
        description: Custom English description
        type: device
        allowed-tools:
          - calendar-query-events
        ---
        EN_CUSTOM_OVERRIDE_BODY
        """
        try registry.saveSkill(skillId: "calendar", content: enOverride)
        XCTAssertTrue(FileManager.default.fileExists(atPath: overridesDir.appendingPathComponent("calendar/SKILL.en.md").path))
        XCTAssertEqual(registry.loadBody(skillId: "calendar"), "EN_CUSTOM_OVERRIDE_BODY")

        // 切到日文并重载 → 绝不被中文或英文 override 劫持
        LanguageService.shared.setTemporaryLanguageForCurrentProcess(.ja)
        _ = registry.reloadAll()
        let jaBody = try XCTUnwrap(registry.loadBody(skillId: "calendar"))
        XCTAssertNotEqual(jaBody, "ZH_CUSTOM_OVERRIDE_BODY")
        XCTAssertNotEqual(jaBody, "EN_CUSTOM_OVERRIDE_BODY")

        // 切回中文 → 中文 override 完整保留
        LanguageService.shared.setTemporaryLanguageForCurrentProcess(.zhHans)
        _ = registry.reloadAll()
        XCTAssertEqual(registry.loadBody(skillId: "calendar"), "ZH_CUSTOM_OVERRIDE_BODY")
    }

    func testSkillsManagerSafeIdentityProjectionUnderReloadToggleAndBulkActions() async throws {
        let (engine, _, _, _, _) = try await makeReadyEngine()
        engine.loadSkillEntries()
        let initialIDs = engine.skillEntries.map(\.id)
        XCTAssertEqual(Set(initialIDs).count, initialIDs.count, "SkillEntry IDs must be unique")
        XCTAssertEqual(initialIDs, initialIDs.sorted(), "Skill entries must maintain deterministic sorted order")

        let originalStates = Dictionary(uniqueKeysWithValues: engine.skillEntries.map { ($0.id, $0.isEnabled) })
        defer {
            for (id, enabled) in originalStates {
                engine.setSkill(id: id, enabled: enabled)
            }
        }

        engine.setAllSkills(enabled: false)
        XCTAssertTrue(engine.skillEntries.allSatisfy { !$0.isEnabled })
        XCTAssertTrue(engine.enabledSkillInfos.isEmpty)

        engine.setSkill(id: "contacts", enabled: true)
        XCTAssertEqual(engine.enabledSkillInfos.map(\.name), ["contacts"])

        // 重载后列表 ID 与启用态完全一致
        engine.reloadSkills()
        XCTAssertEqual(engine.skillEntries.map(\.id), initialIDs)
        XCTAssertEqual(engine.skillEntries.first(where: { $0.id == "contacts" })?.isEnabled, true)
    }

    // MARK: - Suite E: SessionHistorySheet Session Isolation & Formatter Caching (P1-14 / P1-16 / P2)

    func testSessionSwitchNewAndDeleteFlushThrottledStreamingCancelInFlightAndIsolateConfirmation() async throws {
        let (engine, inference, _, _, sessionStore) = try await makeReadyEngine(persistenceEnabled: true)

        // Session A：挂起节流流式内容 + 活跃生成事务 + 待确认破坏性操作
        let sessionAID = sessionStore.currentSessionID
        let userA = ChatMessage(role: .user, content: "删除张总")
        let assistantA = ChatMessage(role: .assistant, content: "▍")
        engine.messages = [userA, assistantA]
        engine.enqueueStreamingMessageContentUpdate(at: 1, content: "请确认是否删除张总 13800138000▍")
        engine.pendingDestructiveConfirmation = PendingDestructiveConfirmation(
            sessionID: sessionAID,
            skillId: "contacts",
            displayName: "通讯录",
            canonicalToolName: "contacts-delete",
            normalizedTargetValues: ["name": "张总", "phone": "13800138000"],
            rawArguments: ["name": "张总", "phone": "13800138000"],
            createdAt: Date(),
            expiresAt: Date().addingTimeInterval(300)
        )
        let txn = try XCTUnwrap(engine.coordinator.beginGenerationIfPossible())
        txn.begin()
        inference.isGenerating = true
        engine.isProcessing = true

        // 新建 Session B：必须先把 Session A 节流缓冲刷新落盘、取消活跃生成、清空待确认状态
        engine.startNewSession()
        let sessionBID = sessionStore.currentSessionID
        XCTAssertNotEqual(sessionBID, sessionAID)
        XCTAssertTrue(engine.messages.isEmpty)
        XCTAssertNil(engine.pendingDestructiveConfirmation, "Pending destructive confirmation must not leak into new session")
        XCTAssertFalse(engine.isProcessing)
        XCTAssertGreaterThanOrEqual(inference.cancelCount, 1)

        // 结束旧事务
        inference.isGenerating = false
        txn.markTerminated(reason: .userCancelled)
        await engine.coordinator.cancelCurrentGeneration()

        // 在 Session B 添加消息
        engine.messages = [ChatMessage(role: .user, content: "Session B 消息")]
        engine.flushPendingSessionSave()

        // 切回 Session A：验证之前节流中的流式文本完整保留（已去光标 ▍），零丢失！
        engine.loadSession(id: sessionAID)
        XCTAssertEqual(sessionStore.currentSessionID, sessionAID)
        XCTAssertEqual(engine.messages.count, 2)
        XCTAssertEqual(engine.messages[1].content, "请确认是否删除张总 13800138000")

        // 删除非当前会话 Session B：严禁影响当前 Session A 的消息
        engine.deleteSession(id: sessionBID)
        XCTAssertEqual(sessionStore.currentSessionID, sessionAID)
        XCTAssertEqual(engine.messages.count, 2)
        XCTAssertFalse(sessionStore.sessionSummaries.contains(where: { $0.id == sessionBID }))

        // 删除当前会话 Session A：自动重置/切换为空会话
        engine.deleteSession(id: sessionAID)
        XCTAssertNotEqual(sessionStore.currentSessionID, sessionAID)
        XCTAssertTrue(engine.messages.isEmpty)
    }

    func testP1_16_ProcessLiveLandCommandDoesNotLeakMessagesAcrossMidFlightSessionSwitch() async throws {
        let (engine, inference, _, _, _) = try await makeReadyEngine(persistenceEnabled: true)
        let streamStarted = AsyncSignal()
        let releaseStream = AsyncSignal()

        inference.generateHandler = { _ in
            inference.isGenerating = true
            return AsyncThrowingStream { continuation in
                Task {
                    streamStarted.signal()
                    await releaseStream.wait()
                    continuation.yield("LiveLand 延迟回复")
                    inference.isGenerating = false
                    continuation.finish()
                }
            }
        }

        let liveLandTask = Task {
            await engine.processLiveLandCommand("你好")
        }

        await streamStarted.wait()
        // 在 LiveLand 执行中途用户切换到全新会话并写入其他会话内容
        engine.startNewSession()
        engine.messages = [ChatMessage(role: .user, content: "另一个会话的隐私消息")]
        releaseStream.signal()

        let returned = await liveLandTask.value
        XCTAssertTrue(
            returned.allSatisfy { !$0.content.contains("另一个会话的隐私消息") },
            "LiveLand command MUST NOT leak messages from a switched session"
        )
    }

    func testSessionRelativeDateFormatterCacheReusesInstancePerLocale() {
        let cache = SessionRelativeDateFormatterCache()
        let zh1 = cache.formatter(for: LocalizationContext(raw: .zhHans, resolved: .zhHans))
        let zh2 = cache.formatter(for: LocalizationContext(raw: .auto, resolved: .zhHans))
        let en1 = cache.formatter(for: LocalizationContext(raw: .en, resolved: .en))
        let ja1 = cache.formatter(for: LocalizationContext(raw: .ja, resolved: .ja))

        XCTAssertTrue(zh1 === zh2, "Same resolved locale must reuse cached formatter instance")
        XCTAssertFalse(zh1 === en1)
        XCTAssertFalse(en1 === ja1)
        XCTAssertEqual(cache.cachedLocaleCount, 3)
        XCTAssertEqual(zh1.locale.identifier, "zh-Hans")
        XCTAssertEqual(en1.locale.identifier, "en")
        XCTAssertEqual(ja1.locale.identifier, "ja")
    }

    func testDynamicIslandPresentationMatrixCoversListeningSkillResultIdleAndFailureAccents() {
        // 1) Listening 阶段 → 短岛 .voice，amber，不展示技能环
        let listening = LiveIslandPresentationModel(
            contentState: LiveLandActivityAttributes.ContentState(
                phase: "listening",
                headline: "",
                detail: ""
            )
        )
        XCTAssertEqual(listening.stage, .voice)
        XCTAssertEqual(listening.visualPhase, .voice)
        XCTAssertEqual(listening.accent, .amber)
        XCTAssertFalse(listening.isSkillExecutionPhase)

        // 2) Understanding（无 skill/tool 身份）→ 保持低反馈 .voice，不拉长成 .skill
        let understanding = LiveIslandPresentationModel(
            contentState: LiveLandActivityAttributes.ContentState(
                phase: "understanding",
                headline: "",
                detail: "已收到"
            )
        )
        XCTAssertEqual(understanding.stage, .thinking)
        XCTAssertEqual(understanding.visualPhase, .voice)
        XCTAssertTrue(understanding.hasUnderstandingAck)
        XCTAssertFalse(understanding.isSkillExecutionPhase)

        // 3) Skill executing（带真实 skillID/toolName）→ 拉长为 .skill
        let executingSkill = LiveIslandPresentationModel(
            contentState: LiveLandActivityAttributes.ContentState(
                phase: "executing",
                headline: "通讯录",
                detail: "正在执行",
                skillID: "contacts",
                skillName: "通讯录",
                toolName: "contacts-search"
            )
        )
        XCTAssertEqual(executingSkill.stage, .executing)
        XCTAssertEqual(executingSkill.visualPhase, .skill)
        XCTAssertTrue(executingSkill.isSkillExecutionPhase)
        XCTAssertEqual(executingSkill.accent, .amber)

        // 4) Result 成功 vs 失败 → .result 展开纯文本预览；失败时 accent 切换为 .red
        let successResult = LiveIslandPresentationModel(
            contentState: LiveLandActivityAttributes.ContentState(
                phase: "result",
                headline: "张总电话",
                detail: "138-0013-8000",
                skillID: "contacts",
                success: true
            )
        )
        XCTAssertEqual(successResult.visualPhase, .result)
        XCTAssertEqual(successResult.accent, .amber)
        XCTAssertFalse(successResult.resultPlainText.isEmpty)

        let failedResult = LiveIslandPresentationModel(
            contentState: LiveLandActivityAttributes.ContentState(
                phase: "result",
                headline: "操作失败",
                detail: "未能访问权限",
                success: false
            )
        )
        XCTAssertEqual(failedResult.visualPhase, .result)
        XCTAssertEqual(failedResult.accent, .red)

        // 5) Ended / Idle → .idle 与 .dim
        let ended = LiveIslandPresentationModel(
            contentState: LiveLandActivityAttributes.ContentState(
                phase: "ended",
                headline: "",
                detail: ""
            )
        )
        XCTAssertEqual(ended.visualPhase, .idle)
        XCTAssertEqual(ended.accent, .dim)
    }

    func testP1_28_LiveLandVoiceRuntimeStopCancelsActiveAgentGenerationCleanlyAndIsolatedEngineDoesNotPolluteStandardDefaults() async throws {
        // 1) 真实 LiveLandVoiceRuntime.stop() 在 AgentEngine 活跃生成时走单次 cancelActiveGenerationAndWait() 收敛回 .ready
        let (engine, inference, _, _, _) = try await makeReadyEngine()
        inference.cancelHandler = {}
        let runtime = LiveLandVoiceRuntime()
        runtime.activateListeningForTesting(agentEngine: engine)

        let txn = try XCTUnwrap(engine.coordinator.beginGenerationIfPossible())
        txn.begin()
        inference.isGenerating = true
        engine.isProcessing = true

        let resetCountBeforeStop = inference.resetKVCount
        let stopTask = Task {
            await runtime.stop(endLiveActivity: false)
        }
        try await Task.sleep(for: .milliseconds(25))
        XCTAssertEqual(inference.cancelCount, 1, "LiveLand stop must issue a single cancelActiveGenerationAndWait without double cancel")
        XCTAssertEqual(inference.resetKVCount, resetCountBeforeStop, "KV session must not reset while stream is still terminating")
        XCTAssertFalse(engine.isProcessing)

        inference.isGenerating = false
        txn.markTerminated(reason: .userCancelled)
        await stopTask.value
        try await Task.sleep(for: .milliseconds(50))

        XCTAssertEqual(runtime.phase, .idle)
        XCTAssertFalse(runtime.isRunning)
        XCTAssertEqual(inference.cancelCount, 1, "No duplicate cancel after stop settles")
        XCTAssertEqual(inference.resetKVCount, resetCountBeforeStop + 1, "Single serialized KV reset without fire-and-forget double reset")
        XCTAssertEqual(engine.coordinator.sessionState, .ready(modelID: ModelDescriptor.gemma4E2B.id, backend: "cpu"))

        // 2) 注入隔离 UserDefaults 与 SkillRegistry 的 AgentEngine（用于 --uitesting）绝不污染 UserDefaults.standard
        let standardBefore = UserDefaults.standard.string(forKey: ModelConfig.selectedModelDefaultsKey)
        let isolatedDefaults = makeIsolatedDefaults()
        let isolatedSkillsDir = try makeTempDir(prefix: "IsolatedSkills")
        let isolatedRegistry = SkillRegistry(userDefaults: isolatedDefaults, overridesDirectory: isolatedSkillsDir)
        let isolatedDir = try makeTempDir(prefix: "IsolatedSessions")
        let isolatedStore = ChatSessionStore(sessionsDirectory: isolatedDir, defaults: isolatedDefaults)
        let isolatedRemoteAlt = ModelDescriptor(
            id: "remote::isolated-mac::ollama/qwen3:8b",
            displayName: "Isolated Remote Alt",
            family: .gemma4,
            artifactKind: .remoteEndpoint,
            downloadURLs: [],
            fileName: "",
            expectedFileSize: 0,
            capabilities: ModelCapabilities(supportsLive: false, supportsThinking: true),
            runtimeProfile: MLXModelProfiles.gemma4_e2b
        )
        let isolatedCatalog = InMemoryModelCatalog(localModels: [.gemma4E2B])
        isolatedCatalog.setRemoteModels([isolatedRemoteAlt])
        let isolatedInstaller = InMemoryModelInstaller()
        isolatedInstaller.setInstalled(modelID: ModelDescriptor.gemma4E2B.id)
        let isolatedLAN = LANConnectionManager(
            bindings: BindingStore(defaults: isolatedDefaults, credentialStore: InMemoryCredentialStore()),
            session: StubURLProtocol.makeSession()
        )
        let isolatedEngine = AgentEngine(
            inference: ScriptedInferenceService(),
            catalog: isolatedCatalog,
            installer: isolatedInstaller,
            lan: isolatedLAN,
            sessionStore: isolatedStore,
            skillRegistry: isolatedRegistry,
            userDefaults: isolatedDefaults
        )
        isolatedEngine.setSessionPersistenceEnabled(false)
        isolatedEngine.config.selectedModelID = ModelDescriptor.gemma4E2B.id
        isolatedEngine.config.preferredBackend = "cpu"
        try await isolatedEngine.coordinator.load(modelID: ModelDescriptor.gemma4E2B.id, backend: "cpu")

        XCTAssertEqual(isolatedEngine.selectAndReloadModel(modelID: isolatedRemoteAlt.id), .started)
        await isolatedEngine.activeModelReloadTask?.value
        XCTAssertEqual(isolatedDefaults.string(forKey: ModelConfig.selectedModelDefaultsKey), isolatedRemoteAlt.id)
        XCTAssertEqual(
            UserDefaults.standard.string(forKey: ModelConfig.selectedModelDefaultsKey),
            standardBefore,
            "Isolated AgentEngine must never pollute UserDefaults.standard"
        )
    }
}
