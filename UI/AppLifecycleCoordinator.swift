import Foundation
import PDFKit
import PhoneClawActivityContract
import PhoneClawCore
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

// MARK: - 音频播放互斥通知

extension Notification.Name {
    /// 当进入 LiveLand / LIVE、开始麦克风录音或 App 进入后台时广播，立即停止聊天音频气泡播放。
    static let phoneClawStopChatAudioPlayback = Notification.Name("ai.phoneclaw.stopChatAudioPlayback")
}

// MARK: - 外部启动请求存储抽象（生产走 LiveLaunchRequestStore，单测可完全隔离）

protocol LiveLaunchRequestStoring {
    func requestLiveLandLaunch()
    func consumeLiveLandLaunchRequest() -> Bool
    func requestVoiceLaunch()
    func consumeVoiceLaunchRequest() -> Bool
}

struct DefaultLiveLaunchRequestStore: LiveLaunchRequestStoring {
    func requestLiveLandLaunch() {
        LiveLaunchRequestStore.requestLiveLandLaunch()
    }

    func consumeLiveLandLaunchRequest() -> Bool {
        LiveLaunchRequestStore.consumeLiveLandLaunchRequest()
    }

    func requestVoiceLaunch() {
        LiveLaunchRequestStore.requestVoiceLaunch()
    }

    func consumeVoiceLaunchRequest() -> Bool {
        LiveLaunchRequestStore.consumeVoiceLaunchRequest()
    }
}

private extension ModelInstallState {
    var isTransientInstallStateForUI: Bool {
        switch self {
        case .checkingSource, .downloading:
            return true
        default:
            return false
        }
    }
}

// MARK: - 主界面模式互斥、生命周期与外链协调器

@Observable
@MainActor
final class AppModeAndLifecycleCoordinator {
    var showConfigurations = false
    var showHistory = false
    var showLiveMode = false
    var showLiveLand = false
    var showModelSwitcher = false
    var showAttachmentTray = false
    var showVoiceModelPrompt = false
    var isVoiceInputMode = false
    var pendingLiveLandEntryAfterModelLoad = false
    var pendingVoiceEntryAfterModelLoad = false
    var transientTopNotice: TopStatusHint?
    private(set) var isTransitioningLiveMode = false
    private(set) var transitionGeneration: UInt64 = 0

    @ObservationIgnored private var topNoticeDismissTask: Task<Void, Never>?
    @ObservationIgnored private var activeTransitionTask: Task<Void, Never>?
    @ObservationIgnored private var activeTransitionTaskID: UInt64 = 0
    @ObservationIgnored private var launchRequestStore: any LiveLaunchRequestStoring

    @ObservationIgnored var liveVoiceModelsReadyProvider: () -> Bool
    @ObservationIgnored var stopChatAudioPlayback: () -> Void
    @ObservationIgnored var stopAudioCapture: () -> Void
    @ObservationIgnored var refreshAudioPermission: () -> Void
    @ObservationIgnored var dismissInputFocus: () -> Void
    @ObservationIgnored var startLiveLandRuntime: (AgentEngine) async -> Void
    @ObservationIgnored var stopLiveLandRuntime: (_ endLiveActivity: Bool) async -> Void
    @ObservationIgnored var prepareLiveLandForBackground: () -> Void
    @ObservationIgnored var restoreLiveLandForForeground: () async -> Void
    @ObservationIgnored var isLiveLandRuntimeActive: () -> Bool

    init(
        launchRequestStore: any LiveLaunchRequestStoring = DefaultLiveLaunchRequestStore(),
        liveVoiceModelsReadyProvider: @escaping () -> Bool = { LiveModelDefinition.isAvailable },
        stopChatAudioPlayback: @escaping () -> Void = {
            NotificationCenter.default.post(name: .phoneClawStopChatAudioPlayback, object: nil)
        },
        stopAudioCapture: @escaping () -> Void = {},
        refreshAudioPermission: @escaping () -> Void = {},
        dismissInputFocus: @escaping () -> Void = {},
        startLiveLandRuntime: @escaping (AgentEngine) async -> Void = { _ in },
        stopLiveLandRuntime: @escaping (_ endLiveActivity: Bool) async -> Void = { _ in },
        prepareLiveLandForBackground: @escaping () -> Void = {},
        restoreLiveLandForForeground: @escaping () async -> Void = {},
        isLiveLandRuntimeActive: @escaping () -> Bool = { false }
    ) {
        self.launchRequestStore = launchRequestStore
        self.liveVoiceModelsReadyProvider = liveVoiceModelsReadyProvider
        self.stopChatAudioPlayback = stopChatAudioPlayback
        self.stopAudioCapture = stopAudioCapture
        self.refreshAudioPermission = refreshAudioPermission
        self.dismissInputFocus = dismissInputFocus
        self.startLiveLandRuntime = startLiveLandRuntime
        self.stopLiveLandRuntime = stopLiveLandRuntime
        self.prepareLiveLandForBackground = prepareLiveLandForBackground
        self.restoreLiveLandForForeground = restoreLiveLandForForeground
        self.isLiveLandRuntimeActive = isLiveLandRuntimeActive
    }

    var liveVoiceModelsReady: Bool {
        liveVoiceModelsReadyProvider()
    }

    var hasMutuallyExclusiveModes: Bool {
        !(showLiveMode && showLiveLand)
    }

    /// 等待当前排队中的异步模式切换/停机任务完成（用于确定性测试与有序收尾）。
    func waitForPendingTransitions() async {
        while let task = activeTransitionTask {
            await task.value
            if activeTransitionTask == nil {
                break
            }
        }
    }

    // MARK: - 模型状态与能力门控

    func hasNoUsableModel(engine: AgentEngine) -> Bool {
        if engine.isModelLoaded { return false }
        let id = engine.config.selectedModelID
        if engine.modelCanLoad(id) { return false }
        if id.hasPrefix("remote::") { return false }
        let state = engine.installer.installState(for: id)
        return state != .downloaded && state != .bundled
    }

    func selectedModelCanRun(engine: AgentEngine) -> Bool {
        engine.modelCanLoad(engine.config.selectedModelID)
    }

    func modelUnavailableNoticeText(engine: AgentEngine) -> String {
        if let risk = engine.modelLoadRiskMessage(for: engine.config.selectedModelID) {
            return risk
        }
        return hasNoUsableModel(engine: engine)
            ? tr("请先下载模型", "Download a model first", "先にモデルをダウンロード")
            : tr("模型加载中，请稍候", "Model is loading, please wait", "モデルを読み込み中です")
    }

    func currentModelCapabilities(engine: AgentEngine) -> ModelCapabilities {
        guard let desc = engine.availableModels.first(where: { $0.id == engine.config.selectedModelID }) else {
            return ModelCapabilities()
        }
        return desc.capabilities
    }

    func canEnterLiveMode(engine: AgentEngine) -> Bool {
        engine.isModelReady && currentModelCapabilities(engine: engine).supportsLive && liveVoiceModelsReady
    }

    func currentModelSupportsThinking(engine: AgentEngine) -> Bool {
        currentModelCapabilities(engine: engine).supportsThinking
    }

    func canCancelGeneration(engine: AgentEngine) -> Bool {
        engine.hasActiveGeneration
    }

    // MARK: - 顶部提示

    func showTransientTopNotice(
        _ text: String,
        symbolName: String = "info.circle",
        isWarning: Bool = false,
        durationNanoseconds: UInt64 = 2_800_000_000
    ) {
        topNoticeDismissTask?.cancel()

        let notice = TopStatusHint(
            id: "notice-\(UUID().uuidString)",
            text: text,
            symbolName: symbolName,
            showsProgress: false,
            isWarning: isWarning
        )
        transientTopNotice = notice

        topNoticeDismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: durationNanoseconds)
            guard let self, !Task.isCancelled, self.transientTopNotice == notice else { return }
            self.transientTopNotice = nil
        }
    }

    func dismissTransientTopNotice() {
        topNoticeDismissTask?.cancel()
        topNoticeDismissTask = nil
        transientTopNotice = nil
    }

    func cancelTimers() {
        topNoticeDismissTask?.cancel()
        topNoticeDismissTask = nil
    }

    // MARK: - 思考模式切换（修复 P1-32：生成中/切模中禁止中途重置 KV）

    @discardableResult
    func toggleThinkingMode(engine: AgentEngine) -> Bool {
        guard engine.isModelLoaded else {
            showTransientTopNotice(modelUnavailableNoticeText(engine: engine))
            return false
        }
        guard currentModelSupportsThinking(engine: engine) else {
            showTransientTopNotice(
                tr("当前模型不支持思考模式", "Current model does not support Thinking mode", "現在のモデルは思考モードに非対応")
            )
            return false
        }
        guard !canCancelGeneration(engine: engine),
              engine.coordinator.sessionState.isStable else {
            showTransientTopNotice(
                tr(
                    "请等待当前生成完成后再切换思考模式",
                    "Wait for the current response to finish before toggling Thinking mode",
                    "現在の応答が完了してから思考モードを切り替えてください"
                ),
                symbolName: "hourglass",
                isWarning: true
            )
            return false
        }

        engine.config.enableThinking.toggle()
        engine.applySamplingConfig()
        showTransientTopNotice(
            engine.config.enableThinking
                ? tr("思考模式已开启", "Thinking mode on", "思考モードをオン")
                : tr("思考模式已关闭", "Thinking mode off", "思考モードをオフ")
        )
        // 切换思考开关会改变系统提示词标签，需清 KV 缓存避免复用旧前缀。
        Task { await engine.resetKVSession() }
        return true
    }

    // MARK: - ScenePhase 生命周期（修复 P1-32：.inactive 不中断生成或录音）

    func handleScenePhaseChange(to newPhase: ScenePhase, engine: AgentEngine) {
        switch newPhase {
        case .active:
            refreshAudioPermission()
            // 前台恢复不得推进 transitionGeneration：否则冷/热 deep link 到达时紧随其后的 .active
            // 会误杀正在执行的 enterLiveLand / enterLiveMode 切换并卡死 isTransitioningLiveMode。
            if showLiveLand && !isTransitioningLiveMode {
                let currentGen = transitionGeneration
                enqueueSerializedTransition(preservingGeneration: currentGen) { [weak self] activeGen in
                    guard let self,
                          self.transitionGeneration == activeGen,
                          self.showLiveLand,
                          !self.isTransitioningLiveMode else { return }
                    await self.restoreLiveLandForForeground()
                }
            }
            if !consumePendingLiveLandLaunchIfNeeded(engine: engine) {
                _ = consumePendingLiveLaunchIfNeeded(engine: engine)
            }

        case .inactive:
            // 下拉控制中心、通知中心、FaceID 或切换器预览只会触发 .inactive：
            // 仅刷新会话持久化，严禁打断正在流式生成的聊天回复或按住说话录音。
            engine.flushPendingSessionSave()

        case .background:
            engine.flushPendingSessionSave()
            if showLiveLand && !isTransitioningLiveMode {
                prepareLiveLandForBackground()
                return
            }
            if showLiveMode {
                return
            }
            // 若正在从 LiveLand 切向 LiveMode 或等待取消生成进入 LiveMode 时退到后台，
            // 必须中止即将打开 LiveMode 的过渡并完整收敛 LiveLand，严禁在后台弹出 LiveMode。
            if isTransitioningLiveMode {
                isTransitioningLiveMode = false
                transitionGeneration &+= 1
                if showLiveLand || isLiveLandRuntimeActive() {
                    stopLiveLand(endLiveActivity: true)
                }
            } else if activeTransitionTask != nil {
                transitionGeneration &+= 1
            }
            engine.cancelActiveGeneration()
            stopAudioCapture()
            stopChatAudioPlayback()

        @unknown default:
            engine.flushPendingSessionSave()
        }
    }

    // MARK: - 安装态 & 运行态响应

    func handleInstallStateChange(
        from oldStates: [String: ModelInstallState],
        to newStates: [String: ModelInstallState],
        engine: AgentEngine
    ) {
        for (modelID, newState) in newStates where oldStates[modelID] != newState {
            guard !newState.isTransientInstallStateForUI else { continue }
            if newState == .downloaded || newState == .bundled {
                loadInstalledSelectedModelIfNeeded(modelID, engine: engine)
            }
            if case .failed = newState {
                showTransientTopNotice(
                    tr("模型下载失败", "Model download failed", "モデルのダウンロードに失敗"),
                    symbolName: "exclamationmark.circle",
                    isWarning: true
                )
            }
        }
    }

    private func loadInstalledSelectedModelIfNeeded(_ modelID: String, engine: AgentEngine) {
        // 设置页打开时不抢跑加载大模型，等待关闭后再加载。
        guard modelID == engine.config.selectedModelID,
              !showConfigurations,
              !engine.isModelLoaded else {
            return
        }

        engine.loadSelectedModelIfInstalled(refreshInstallStates: false)
    }

    func handleRuntimeStateChange(_ state: RuntimeSessionState, engine: AgentEngine) {
        if case .failed = state {
            pendingLiveLandEntryAfterModelLoad = false
            pendingVoiceEntryAfterModelLoad = false
            showTransientTopNotice(
                tr("模型加载失败", "Model load failed", "モデルの読み込みに失敗"),
                symbolName: "exclamationmark.circle",
                isWarning: true
            )
            return
        }

        if case .ready = state {
            if pendingLiveLandEntryAfterModelLoad {
                pendingLiveLandEntryAfterModelLoad = false
                dismissTransientTopNotice()
                enterLiveLand(engine: engine)
                return
            }
            if pendingVoiceEntryAfterModelLoad {
                pendingVoiceEntryAfterModelLoad = false
                dismissTransientTopNotice()
                enterLiveMode(engine: engine)
                return
            }
        }
    }

    // MARK: - 实时对话与 LiveLand 严格互斥切换（修复 P1-31）

    func enterLiveMode(engine: AgentEngine, showLoadingNotice: Bool = true) {
        guard liveVoiceModelsReady else {
            showVoiceModelPrompt = true
            return
        }

        if canCancelGeneration(engine: engine) {
            showTransientTopNotice(
                tr(
                    "正在停止上一轮生成...",
                    "Stopping the current response...",
                    "前の応答を停止しています..."
                ),
                symbolName: "hourglass",
                isWarning: true
            )
            enqueueSerializedTransition { [weak self] gen in
                guard let self else { return }
                let result = await engine.cancelActiveGenerationAndWait()
                guard self.transitionGeneration == gen else { return }
                guard result.canStartNewRuntime else {
                    self.showTransientTopNotice(
                        tr(
                            "上一轮生成仍在停止中，请稍后或重启 App 后再试。",
                            "The previous response is still stopping. Try again shortly or restart the app.",
                            "前の応答を停止中です。しばらくしてから、またはアプリ再起動後にお試しください。"
                        ),
                        symbolName: "exclamationmark.triangle",
                        isWarning: true
                    )
                    return
                }
                self.enterLiveModeAfterGenerationCheck(engine: engine, showLoadingNotice: false, expectedGeneration: gen)
            }
            return
        }

        transitionGeneration &+= 1
        let gen = transitionGeneration
        enterLiveModeAfterGenerationCheck(engine: engine, showLoadingNotice: showLoadingNotice, expectedGeneration: gen)
    }

    private func enterLiveModeAfterGenerationCheck(
        engine: AgentEngine,
        showLoadingNotice: Bool,
        expectedGeneration gen: UInt64
    ) {
        guard engine.isModelReady else {
            if selectedModelCanRun(engine: engine) {
                pendingVoiceEntryAfterModelLoad = true
            }
            if showLoadingNotice || hasNoUsableModel(engine: engine) {
                showTransientTopNotice(modelUnavailableNoticeText(engine: engine))
            }
            return
        }
        pendingVoiceEntryAfterModelLoad = false
        pendingLiveLandEntryAfterModelLoad = false

        guard currentModelCapabilities(engine: engine).supportsLive else {
            showTransientTopNotice(
                tr("当前模型不支持 LIVE", "Current model does not support LIVE", "現在のモデルは LIVE に非対応")
            )
            return
        }
        if let risk = engine.runtimeMemoryRiskMessage(for: engine.config.selectedModelID, context: .enterLive) {
            showTransientTopNotice(risk, symbolName: "memorychip", isWarning: true)
            return
        }

        stopAudioCapture()
        stopChatAudioPlayback()
        dismissInputFocus()
        showAttachmentTray = false
        isVoiceInputMode = false

        let needsSerializedTeardown = showLiveLand || isLiveLandRuntimeActive() || activeTransitionTask != nil
        if needsSerializedTeardown {
            isTransitioningLiveMode = true
            enqueueSerializedTransition(preservingGeneration: gen) { [weak self] activeGen in
                guard let self else { return }
                defer {
                    if self.transitionGeneration == activeGen {
                        self.isTransitioningLiveMode = false
                    }
                }
                if self.showLiveLand || self.isLiveLandRuntimeActive() {
                    await self.stopLiveLandRuntime(true)
                }
                guard self.transitionGeneration == activeGen else { return }
                self.showLiveLand = false
                guard engine.isModelReady, !self.canCancelGeneration(engine: engine) else { return }
                self.stopAudioCapture()
                self.stopChatAudioPlayback()
                self.showLiveMode = true
            }
            return
        }

        showLiveLand = false
        showLiveMode = true
    }

    func enterLiveLand(engine: AgentEngine, showLoadingNotice: Bool = true) {
        guard liveVoiceModelsReady else {
            showVoiceModelPrompt = true
            return
        }
        guard engine.isModelLoaded else {
            if selectedModelCanRun(engine: engine) {
                pendingLiveLandEntryAfterModelLoad = true
            }
            if showLoadingNotice || hasNoUsableModel(engine: engine) {
                showTransientTopNotice(modelUnavailableNoticeText(engine: engine))
            }
            return
        }
        pendingLiveLandEntryAfterModelLoad = false
        pendingVoiceEntryAfterModelLoad = false

        if canCancelGeneration(engine: engine) {
            showTransientTopNotice(
                tr(
                    "正在停止上一轮生成...",
                    "Stopping the current response...",
                    "前の応答を停止しています..."
                ),
                symbolName: "hourglass",
                isWarning: true
            )
            enqueueSerializedTransition { [weak self] gen in
                guard let self else { return }
                let result = await engine.cancelActiveGenerationAndWait()
                guard self.transitionGeneration == gen else { return }
                guard result.canStartNewRuntime else {
                    self.showTransientTopNotice(
                        tr(
                            "上一轮生成仍在停止中，请稍后或重启 App 后再试。",
                            "The previous response is still stopping. Try again shortly or restart the app.",
                            "前の応答を停止中です。しばらくしてから、またはアプリ再起動後にお試しください。"
                        ),
                        symbolName: "exclamationmark.triangle",
                        isWarning: true
                    )
                    return
                }
                self.beginLiveLandSession(engine: engine, expectedGeneration: gen)
            }
            return
        }

        transitionGeneration &+= 1
        let gen = transitionGeneration
        beginLiveLandSession(engine: engine, expectedGeneration: gen)
    }

    private func beginLiveLandSession(engine: AgentEngine, expectedGeneration gen: UInt64) {
        if let risk = engine.runtimeMemoryRiskMessage(for: engine.config.selectedModelID, context: .enterLive) {
            showTransientTopNotice(risk, symbolName: "memorychip", isWarning: true)
            return
        }
        if showLiveLand && isLiveLandRuntimeActive() && !isTransitioningLiveMode && activeTransitionTask == nil {
            return
        }

        // 严格互斥：先退出 LIVE、解除正在切向 LIVE 的过渡标记并清理所有音频占用，再启动 LiveLand。
        isTransitioningLiveMode = false
        showLiveMode = false
        showAttachmentTray = false
        isVoiceInputMode = false
        dismissInputFocus()
        stopAudioCapture()
        stopChatAudioPlayback()
        showLiveLand = true

        enqueueSerializedTransition(preservingGeneration: gen) { [weak self] activeGen in
            guard let self else { return }
            guard self.transitionGeneration == activeGen, self.showLiveLand else { return }
            // 在异步启动窗口前后再次停掉聊天音频与录音，封堵用户在此挂起窗口内点击播放气泡造成的并发音频竞争。
            self.stopAudioCapture()
            self.stopChatAudioPlayback()
            await self.startLiveLandRuntime(engine)
            if self.transitionGeneration != activeGen || !self.showLiveLand {
                if self.isLiveLandRuntimeActive() {
                    await self.stopLiveLandRuntime(true)
                }
                if self.transitionGeneration == activeGen {
                    self.showLiveLand = false
                }
            } else if !self.isLiveLandRuntimeActive() {
                // LiveLand 启动失败（例如麦克风权限/硬件错误或语音模型缺失）时及时复位 showLiveLand，
                // 防止后续退后台时误判 LiveLand 仍在运行而漏掉聊天生成/录音取消。
                self.showLiveLand = false
            } else {
                self.stopChatAudioPlayback()
            }
        }
    }

    func stopLiveLand(endLiveActivity: Bool = true) {
        guard showLiveLand || isLiveLandRuntimeActive() || isTransitioningLiveMode else { return }
        isTransitioningLiveMode = false
        enqueueSerializedTransition { [weak self] activeGen in
            guard let self else { return }
            await self.stopLiveLandRuntime(endLiveActivity)
            if self.transitionGeneration == activeGen {
                self.showLiveLand = false
            }
        }
    }

    func handleLiveLandDismissRequested() {
        showLiveLand = false
        guard !isTransitioningLiveMode else { return }
        if isLiveLandRuntimeActive() {
            stopLiveLand(endLiveActivity: true)
        }
    }

    // MARK: - 外部 Deep Link 路由

    @discardableResult
    func handleExternalLaunchURL(_ url: URL, engine: AgentEngine) -> LiveLaunchRoute? {
        switch LiveLaunchRoute.parse(url) {
        case .liveLand:
            launchRequestStore.requestLiveLandLaunch()
            _ = consumePendingLiveLandLaunchIfNeeded(engine: engine)
            return .liveLand
        case .voice:
            launchRequestStore.requestVoiceLaunch()
            _ = consumePendingLiveLaunchIfNeeded(engine: engine)
            return .voice
        case nil:
            return nil
        }
    }

    @discardableResult
    func consumePendingLiveLandLaunchIfNeeded(engine: AgentEngine) -> Bool {
        guard launchRequestStore.consumeLiveLandLaunchRequest() else { return false }
        showHistory = false
        showConfigurations = false
        showModelSwitcher = false
        showAttachmentTray = false
        isVoiceInputMode = false
        enterLiveLand(engine: engine, showLoadingNotice: false)
        return true
    }

    @discardableResult
    func consumePendingLiveLaunchIfNeeded(engine: AgentEngine) -> Bool {
        guard launchRequestStore.consumeVoiceLaunchRequest() else { return false }
        showHistory = false
        showConfigurations = false
        showModelSwitcher = false
        showAttachmentTray = false
        isVoiceInputMode = false
        // 注意：绝不提前将 showLiveLand 置 false，必须交由 enterLiveMode 先 await 完整停机再打开 LIVE。
        enterLiveMode(engine: engine, showLoadingNotice: false)
        return true
    }

    // MARK: - 串行过渡队列

    private func enqueueSerializedTransition(
        preservingGeneration existingGen: UInt64? = nil,
        operation: @escaping @MainActor (UInt64) async -> Void
    ) {
        let gen: UInt64
        if let existingGen {
            gen = existingGen
        } else {
            transitionGeneration &+= 1
            gen = transitionGeneration
        }

        let previous = activeTransitionTask
        activeTransitionTaskID &+= 1
        let taskID = activeTransitionTaskID
        let task = Task { @MainActor [weak self] in
            if let previous {
                await previous.value
            }
            guard let self else { return }
            await operation(gen)
            if self.activeTransitionTaskID == taskID {
                self.activeTransitionTask = nil
            }
        }
        activeTransitionTask = task
    }
}

// MARK: - 附件导入器（修复 P1-33：后台异步 + 体积/页数/时长上限）

enum ComposerFileImporter {
    struct Limits: Sendable, Equatable {
        let maxTextReadBytes: Int
        let maxPDFFileBytes: Int
        let maxPDFPages: Int
        let maxAudioFileBytes: Int
        let maxAudioDurationSeconds: TimeInterval
        let maxExtractedChars: Int

        static let `default` = Limits(
            maxTextReadBytes: 256 * 1024,
            maxPDFFileBytes: 50 * 1024 * 1024,
            maxPDFPages: 100,
            maxAudioFileBytes: 50 * 1024 * 1024,
            maxAudioDurationSeconds: 600,
            maxExtractedChars: 4000
        )
    }

    enum ImportOutcome: Sendable {
        case audio(snapshot: AudioCaptureSnapshot, filename: String)
        case appendedText(String)
        case failed(notice: String, fallbackText: String?)
    }

    static let audioExtensions: Set<String> = ["wav", "mp3", "m4a", "aac", "caf", "flac", "ogg"]
    static let textExtensions: Set<String> = ["txt", "md", "json", "csv", "xml", "html", "swift", "py", "js"]

    private static func localized(
        _ zh: String,
        _ en: String,
        _ ja: String,
        language: AppLanguage
    ) -> String {
        switch language {
        case .zhHans: return zh
        case .ja: return ja
        default: return en
        }
    }

    static func importFile(
        at url: URL,
        requiresSecurityScope: Bool = true,
        limits: Limits = .default,
        language: AppLanguage? = nil
    ) async -> ImportOutcome {
        let filename = url.lastPathComponent
        let ext = url.pathExtension.lowercased()
        let resolvedLanguage: AppLanguage
        if let language {
            resolvedLanguage = language
        } else {
            resolvedLanguage = await MainActor.run { LanguageService.shared.current.resolved }
        }

        return await Task.detached(priority: .userInitiated) { () -> ImportOutcome in
            var hasScope = false
            if requiresSecurityScope {
                hasScope = url.startAccessingSecurityScopedResource()
                guard hasScope else {
                    return .failed(
                        notice: localized(
                            "无法访问所选文件：\(filename)",
                            "Cannot access selected file: \(filename)",
                            "選択したファイルにアクセスできません：\(filename)",
                            language: resolvedLanguage
                        ),
                        fallbackText: nil
                    )
                }
            }
            defer {
                if hasScope {
                    url.stopAccessingSecurityScopedResource()
                }
            }

            let fileSize = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0

            if audioExtensions.contains(ext) {
                if fileSize > limits.maxAudioFileBytes {
                    let mb = limits.maxAudioFileBytes / (1024 * 1024)
                    return .failed(
                        notice: localized(
                            "音频文件过大（上限 \(mb) MB）",
                            "Audio file is too large (limit \(mb) MB)",
                            "音声ファイルが大きすぎます（上限 \(mb) MB）",
                            language: resolvedLanguage
                        ),
                        fallbackText: localized(
                            "[附件: \(filename) — 音频文件过大]",
                            "[Attachment: \(filename) — audio file too large]",
                            "[添付: \(filename) — 音声ファイルが大きすぎます]",
                            language: resolvedLanguage
                        )
                    )
                }
                do {
                    let snapshot = try AudioCaptureService.decodeAudioFile(
                        url: url,
                        maxDurationSeconds: limits.maxAudioDurationSeconds
                    )
                    return .audio(snapshot: snapshot, filename: filename)
                } catch {
                    return .failed(
                        notice: localized(
                            "音频解码失败：\(filename)",
                            "Audio decode failed: \(filename)",
                            "音声のデコードに失敗：\(filename)",
                            language: resolvedLanguage
                        ),
                        fallbackText: localized(
                            "[附件: \(filename) — 音频解码失败]",
                            "[Attachment: \(filename) — audio decode failed]",
                            "[添付: \(filename) — 音声のデコードに失敗]",
                            language: resolvedLanguage
                        )
                    )
                }
            }

            if ext == "pdf" {
                if fileSize > limits.maxPDFFileBytes {
                    let mb = limits.maxPDFFileBytes / (1024 * 1024)
                    return .failed(
                        notice: localized(
                            "PDF 文件过大（上限 \(mb) MB）",
                            "PDF file is too large (limit \(mb) MB)",
                            "PDF ファイルが大きすぎます（上限 \(mb) MB）",
                            language: resolvedLanguage
                        ),
                        fallbackText: localized(
                            "[附件: \(filename) — PDF 文件过大]",
                            "[Attachment: \(filename) — PDF file too large]",
                            "[添付: \(filename) — PDF ファイルが大きすぎます]",
                            language: resolvedLanguage
                        )
                    )
                }
                guard let pdfDoc = PDFDocument(url: url) else {
                    return .failed(
                        notice: localized(
                            "PDF 打开失败：\(filename)",
                            "Couldn't open PDF: \(filename)",
                            "PDF を開けません：\(filename)",
                            language: resolvedLanguage
                        ),
                        fallbackText: localized(
                            "[附件: \(filename) — PDF 打开失败]",
                            "[Attachment: \(filename) — couldn't open PDF]",
                            "[添付: \(filename) — PDF を開けません]",
                            language: resolvedLanguage
                        )
                    )
                }

                let pageCount = min(pdfDoc.pageCount, limits.maxPDFPages)
                var pdfText = ""
                var truncated = pdfDoc.pageCount > limits.maxPDFPages
                for pageIndex in 0..<pageCount {
                    if let pageString = pdfDoc.page(at: pageIndex)?.string, !pageString.isEmpty {
                        pdfText += pageString
                        pdfText += "\n"
                        if pdfText.count > limits.maxExtractedChars {
                            truncated = true
                            break
                        }
                    }
                }
                let trimmed = pdfText.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.isEmpty {
                    return .appendedText(
                        localized(
                            "[附件: \(filename) — PDF 无法提取文字]",
                            "[Attachment: \(filename) — couldn't extract text from PDF]",
                            "[添付: \(filename) — PDF からテキストを抽出できません]",
                            language: resolvedLanguage
                        )
                    )
                }
                let content = (trimmed.count > limits.maxExtractedChars || truncated)
                    ? String(trimmed.prefix(limits.maxExtractedChars)) + localized("\n...(已截断)", "\n...(truncated)", "\n...(省略)", language: resolvedLanguage)
                    : trimmed
                return .appendedText(
                    localized(
                        "以下是 \(filename) 的内容:\n\(content)",
                        "Contents of \(filename):\n\(content)",
                        "\(filename) の内容:\n\(content)",
                        language: resolvedLanguage
                    )
                )
            }

            if textExtensions.contains(ext) {
                do {
                    let handle = try FileHandle(forReadingFrom: url)
                    defer { try? handle.close() }
                    let rawData = try handle.read(upToCount: limits.maxTextReadBytes + 1) ?? Data()
                    let hitByteLimit = rawData.count > limits.maxTextReadBytes
                    let boundedData = hitByteLimit ? rawData.prefix(limits.maxTextReadBytes) : rawData[...]
                    let content = decodeBoundedUTF8Prefix(from: Data(boundedData))
                    let truncated = hitByteLimit || content.count > limits.maxExtractedChars
                    let trimmed = truncated
                        ? String(content.prefix(limits.maxExtractedChars)) + localized("\n...(已截断)", "\n...(truncated)", "\n...(省略)", language: resolvedLanguage)
                        : content
                    return .appendedText(
                        localized(
                            "以下是 \(filename) 的内容:\n\(trimmed)",
                            "Contents of \(filename):\n\(trimmed)",
                            "\(filename) の内容:\n\(trimmed)",
                            language: resolvedLanguage
                        )
                    )
                } catch {
                    return .failed(
                        notice: localized(
                            "读取文本文件失败：\(filename)",
                            "Failed to read text file: \(filename)",
                            "テキストファイルの読み込みに失敗：\(filename)",
                            language: resolvedLanguage
                        ),
                        fallbackText: nil
                    )
                }
            }

            return .appendedText(
                localized("[附件: \(filename)]", "[Attachment: \(filename)]", "[添付: \(filename)]", language: resolvedLanguage)
            )
        }.value
    }

    /// 安全解码按字节上限截断的 UTF-8 数据：自动剥离末尾不完整的多字节 UTF-8 残留字节。
    static func decodeBoundedUTF8Prefix(from data: Data) -> String {
        guard !data.isEmpty else { return "" }
        if let direct = String(data: data, encoding: .utf8) {
            return direct
        }
        // 最多回退 3 个字节即可去掉任意被拦腰截断的 UTF-8 字符
        let maxDrop = min(3, data.count)
        for drop in 1...maxDrop {
            let sliced = data.dropLast(drop)
            if let decoded = String(data: sliced, encoding: .utf8) {
                return decoded
            }
        }
        return String(decoding: data, as: UTF8.self)
    }
}

// MARK: - 语音输入与附件策略辅助

enum ComposerVoicePolicy {
    static let minimumHoldDuration: TimeInterval = 0.45

    private static let blankMarkersLowercased: Set<String> = [
        "",
        "[blank_audio]",
        "(silence)",
        "(no speech)",
        "[音乐]",
        "[music]",
        "[ music ]",
        "(music)",
        "(音乐)"
    ]

    static func isLongEnough(duration: TimeInterval) -> Bool {
        duration.isFinite && duration >= minimumHoldDuration
    }

    static func usableHoldToTalkTranscript(from raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !blankMarkersLowercased.contains(trimmed.lowercased()) else {
            return nil
        }
        return trimmed
    }

    @discardableResult
    static func removeImageSafely<T>(at index: Int, from images: inout [T]) -> Bool {
        guard images.indices.contains(index) else { return false }
        images.remove(at: index)
        return true
    }
}

// MARK: - 聊天列表增量缓存一致性更新器

struct DisplayItemsIncrementalUpdater {
    private struct MessageFingerprint: Equatable {
        let id: UUID
        let role: ChatMessage.Role
        let content: String
        let skillName: String?
        let imageCount: Int
        let audioCount: Int
    }

    private(set) var items: [DisplayItem] = []
    private var fingerprints: [MessageFingerprint] = []

    @discardableResult
    mutating func update(messages: [ChatMessage], isProcessing: Bool) -> [DisplayItem] {
        let nextFingerprints = messages.map {
            MessageFingerprint(
                id: $0.id,
                role: $0.role,
                content: $0.content,
                skillName: $0.skillName,
                imageCount: $0.images.count,
                audioCount: $0.audios.count
            )
        }
        defer {
            fingerprints = nextFingerprints
        }

        if let lastUserIndex = messages.lastIndex(where: { $0.role == .user }),
           lastUserIndex < fingerprints.count,
           fingerprints[lastUserIndex] == nextFingerprints[lastUserIndex],
           fingerprints.prefix(lastUserIndex + 1).elementsEqual(nextFingerprints.prefix(lastUserIndex + 1)),
           let displayCutIndex = items.lastIndex(where: { $0.id == messages[lastUserIndex].id }) {
            let tailStart = messages.index(after: lastUserIndex)
            let tailMessages = tailStart < messages.endIndex ? Array(messages[tailStart...]) : []
            let tailItems = buildDisplayItems(from: tailMessages, isProcessing: isProcessing)
            items = Array(items.prefix(displayCutIndex + 1)) + tailItems
            return items
        }

        items = buildDisplayItems(from: messages, isProcessing: isProcessing)
        return items
    }
}

// MARK: - 会话时间格式化缓存（消除 SessionHistorySheet 每行重复分配）

@MainActor
final class SessionRelativeDateFormatterCache {
    static let shared = SessionRelativeDateFormatterCache()

    private var formattersByLocaleID: [String: RelativeDateTimeFormatter] = [:]

    func formatter(for language: LocalizationContext = LanguageService.shared.current) -> RelativeDateTimeFormatter {
        let localeID = language.localeIdentifier
        if let cached = formattersByLocaleID[localeID] {
            return cached
        }
        let formatter = RelativeDateTimeFormatter()
        formatter.locale = Locale(identifier: localeID)
        formatter.unitsStyle = .short
        formattersByLocaleID[localeID] = formatter
        return formatter
    }

    var cachedLocaleCount: Int {
        formattersByLocaleID.count
    }
}
