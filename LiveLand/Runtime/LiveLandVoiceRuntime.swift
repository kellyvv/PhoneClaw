import Foundation
import PhoneClawCore

@MainActor
final class LiveLandVoiceRuntime {
    struct DwellTimings: Sendable {
        let shortPromptDwell: Duration
        let resultDwell: Duration
        let acceptedPromptDelay: Duration
        let minimumDwellSeconds: TimeInterval
        let startupConfirmationDwell: Duration
        let backgroundGPULaunchWaitTimeout: TimeInterval

        static let production = DwellTimings(
            shortPromptDwell: .milliseconds(Int(LiveLandSkillPromptPolicy.shortPromptDwellSeconds * 1000)),
            resultDwell: .seconds(Int(LiveLandSkillPromptPolicy.resultDwellSeconds)),
            acceptedPromptDelay: .milliseconds(Int(LiveLandSkillPromptPolicy.acceptedPromptDelaySeconds * 1000)),
            minimumDwellSeconds: LiveLandSkillPromptPolicy.minimumDwellSeconds,
            startupConfirmationDwell: .milliseconds(900),
            backgroundGPULaunchWaitTimeout: 0.45
        )
    }

    enum Phase: Equatable {
        case idle
        case starting
        case listening
        case recording
        case processing
        case stopping
    }

    private typealias IslandStatus = LiveLandIslandStatus
    private typealias SkillPrompt = LiveLandSkillPrompt

    var onStatusChanged: ((String) -> Void)?
    var onTranscriptChanged: ((String) -> Void)?
    var onResultChanged: ((String) -> Void)?
    var onDismissRequested: (() -> Void)?

    var asrTranscribeOverride: (([Float]) async -> String)?
    var asrBeginStreamingOverride: (() -> Void)?
    var asrAppendStreamingOverride: (([Float]) -> ASRService.StreamingResult)?
    var asrEndStreamingOverride: (() -> ASRService.StreamingResult)?
    var asrCancelStreamingOverride: (() -> Void)?
    var onLiveActivityEventForTesting: ((String, String, String?) -> Void)?

    private let liveActivity = LiveLandActivityBridge()
    private let backgroundContinuation: LiveLandBackgroundContinuation
    private let skillPromptHaptics = LiveLandSkillPromptHaptics()
    private let vad = VADService(logTag: "[LiveLandVAD]")
    private let asr = ASRService()
    private let turnController: VoiceTurnController
    private let timings: DwellTimings
    private weak var agentEngine: AgentEngine?
    private var audioIO: LiveAudioIO?
    private(set) var phase: Phase = .idle
    private(set) var turnGeneration: UInt64 = 0
    private var listeningRefreshTask: Task<Void, Never>?
    private var dismissalTask: Task<Void, Never>?
    private var backgroundPreparationTask: Task<Bool, Never>?
    private(set) var preLiveLandBackend: String?
    private var hasLiveActivitySession = false
    private(set) var isAppInBackground = false
    private var isStreamingASRTurnActive = false
    private var streamingTranscript = ""
    private var streamingPartialRevisionCount = 0
    private(set) var liveActivitySkillSignalSeen = false
    private(set) var hasVisibleSkillPresentation = false
    private var pendingSkillPrompt: SkillPrompt?
    private var skillPromptTask: Task<Void, Never>?
    private var visibleSkillPromptStartedAt: Date?
    private(set) var isRunning = false

    init(
        backgroundContinuation: LiveLandBackgroundContinuation = .shared,
        turnController: VoiceTurnController = VoiceTurnController(),
        timings: DwellTimings = .production
    ) {
        self.backgroundContinuation = backgroundContinuation
        self.turnController = turnController
        self.timings = timings
    }

    func activateListeningForTesting(agentEngine: AgentEngine?) {
        self.agentEngine = agentEngine
        isRunning = true
        isAppInBackground = false
        liveActivitySkillSignalSeen = false
        hasVisibleSkillPresentation = false
        preLiveLandBackend = nil
        resetSkillPromptState()
        wireCallbacks()
        phase = .listening
    }

    func start(agentEngine: AgentEngine) async {
        guard !isRunning else { return }
        isRunning = true
        self.agentEngine = agentEngine
        isAppInBackground = false
        liveActivitySkillSignalSeen = false
        hasVisibleSkillPresentation = false
        resetSkillPromptState()
        phase = .starting
        setStatus(tr("正在启动 LiveLand", "Starting LiveLand", "LiveLand を起動中"))
        setTranscript("")
        setResult("")
        skillPromptHaptics.prepare()

        backgroundContinuation.end(success: true)
        agentEngine.coordinator.isBackgroundGPUContinuationActive = false
        await liveActivity.startSession(headline: "LiveLand", entryPoint: "liveLand")
        guard isRunning, phase == .starting else {
            await liveActivity.endSession(headline: "LiveLand", entryPoint: "liveLand")
            return
        }
        hasLiveActivitySession = true
        observeLiveActivityDismissal()
        await liveActivity.update(
            phase: "starting",
            headline: "LiveLand",
            detail: tr("正在启动麦克风监听", "Starting microphone", "マイクを起動中")
        )
        guard isRunning, phase == .starting else { return }

        let io = LiveAudioIO(configuration: .inputOnlyMeasurement)
        do {
            try await io.startForLiveLand()
            guard isRunning, phase == .starting else {
                io.stop()
                return
            }
            skillPromptHaptics.prepare()
        } catch {
            let message = tr(
                "麦克风启动失败：\(error.localizedDescription)",
                "Failed to start microphone: \(error.localizedDescription)",
                "マイクの起動に失敗しました：\(error.localizedDescription)"
            )
            await showFinalResult(message, success: false, status: message)
            await failStartup(message, stopAudio: false)
            return
        }
        audioIO = io

        wireCallbacks()
        await vad.initialize()
        guard isRunning, phase == .starting else {
            io.stop()
            if audioIO === io { audioIO = nil }
            return
        }
        await asr.initialize()
        guard isRunning, phase == .starting else {
            io.stop()
            if audioIO === io { audioIO = nil }
            return
        }

        guard vad.isAvailable, asr.isAvailable else {
            let message = tr(
                "LiveLand 语音模型未就绪，请先在设置里下载 LIVE 语音模型。",
                "LiveLand speech models are not ready. Please download the LIVE voice models in Settings.",
                "LiveLand 音声モデルの準備ができていません。設定から LIVE 音声モデルをダウンロードしてください。"
            )
            await showFinalResult(message, success: false, status: message)
            await failStartup(message, stopAudio: true)
            return
        }

        phase = .listening
        await vad.startListening(audioIO: io)
        guard isRunning else {
            vad.stopListening()
            io.stop()
            if audioIO === io { audioIO = nil }
            return
        }
        print("[LiveLand] microphone listening ready (VAD active, ASR initialized)")
        await showStartupConfirmationThenListen()
    }

    func prepareForAppBackground() {
        guard isRunning, let agentEngine else { return }
        isAppInBackground = true
        if preLiveLandBackend == nil {
            preLiveLandBackend = LiveLandSkillPromptPolicy.preBackgroundBackendToRestore(
                sessionState: agentEngine.coordinator.sessionState,
                activePrimaryBackend: agentEngine.coordinator.activePrimaryBackend,
                preferredBackend: agentEngine.config.preferredBackend,
                usesMetalGPU: agentEngine.inference.usesMetalGPU
            )
        }
        if backgroundContinuation.supportsBackgroundGPU {
            backgroundContinuation.begin(
                title: "PhoneClaw LiveLand",
                subtitle: tr("正在聆听", "Listening", "聞き取り中")
            )
        }
        agentEngine.coordinator.isBackgroundGPUContinuationActive = backgroundContinuation.isGPUContinuationActive
        startBackgroundRuntimePreparation(agentEngine: agentEngine)
    }

    func restoreRuntimeForForeground() async {
        guard isRunning else { return }
        isAppInBackground = false
        backgroundContinuation.end(success: true)
        agentEngine?.coordinator.isBackgroundGPUContinuationActive = false
        let preparationTask = backgroundPreparationTask
        backgroundPreparationTask = nil
        if let preparationTask {
            _ = await preparationTask.value
        }
        await restoreRuntimeAfterLiveLand(agentEngine: agentEngine)
    }

    func stop(endLiveActivity: Bool = true) async {
        guard isRunning || hasLiveActivitySession || audioIO != nil else { return }
        let engine = agentEngine
        isRunning = false
        phase = .stopping
        listeningRefreshTask?.cancel()
        listeningRefreshTask = nil
        resetSkillPromptState()
        dismissalTask?.cancel()
        dismissalTask = nil
        let preparationTask = backgroundPreparationTask
        backgroundPreparationTask = nil
        preparationTask?.cancel()
        cancelStreamingASRTurn()
        vad.stopListening()
        turnController.reset()
        await cancelActiveAgentWork(agentEngine: engine)
        audioIO?.stop()
        audioIO = nil
        if endLiveActivity, hasLiveActivitySession {
            await liveActivity.endSession(headline: "LiveLand", entryPoint: "liveLand")
        }
        hasLiveActivitySession = false
        backgroundContinuation.end(success: true)
        engine?.coordinator.isBackgroundGPUContinuationActive = false
        if let preparationTask {
            _ = await preparationTask.value
        }
        await restoreRuntimeAfterLiveLand(agentEngine: engine)
        isAppInBackground = false
        phase = .idle
    }

    private func wireCallbacks() {
        turnController.onTurnStarted = { [weak self] in
            Task { @MainActor in
                await self?.handleTurnStarted()
            }
        }
        turnController.onTurnConfirmed = { [weak self] samples in
            Task { @MainActor in
                await self?.handleTurnConfirmed(samples)
            }
        }
        turnController.onTurnCancelled = { [weak self] in
            Task { @MainActor in
                await self?.handleTurnCancelled()
            }
        }
        vad.onSpeechStart = { [weak self] in
            Task { @MainActor in
                self?.handleSpeechStart()
            }
        }
        vad.onSpeechEnd = { [weak self] samples in
            Task { @MainActor in
                self?.handleSpeechEnd(samples)
            }
        }
        vad.onSpeechChunk = { [weak self] chunk in
            Task { @MainActor in
                await self?.handleSpeechChunk(chunk)
            }
        }
    }

    func handleSpeechStart() {
        guard isRunning else { return }
        switch phase {
        case .listening, .recording:
            turnController.handleSpeechStart()
        case .starting, .processing, .stopping, .idle:
            break
        }
    }

    func handleSpeechEnd(_ samples: [Float]) {
        guard isRunning else { return }
        guard phase == .recording else { return }
        turnController.handleSpeechEnd(samples: samples)
    }

    func handleTurnStarted() async {
        guard isRunning else { return }
        let generation = turnGeneration
        listeningRefreshTask?.cancel()
        listeningRefreshTask = nil
        if hasVisibleSkillPresentation {
            await updateListening()
            guard isRunning, turnGeneration == generation else { return }
        }
        liveActivitySkillSignalSeen = false
        resetSkillPromptState()
        beginStreamingASRTurn()
        phase = .recording
        setStatus(tr("正在聆听", "Listening", "聞き取り中"))
        setTranscript("")
        setResult("")
    }

    func handleTurnConfirmed(_ samples: [Float]) async {
        guard isRunning else { return }
        let streamingTranscript = finishStreamingASRTurn()
        turnGeneration &+= 1
        let generation = turnGeneration
        phase = .processing
        setStatus(tr("正在转录", "Transcribing", "文字起こし中"))
        await processAudio(samples, generation: generation, streamingTranscript: streamingTranscript)
    }

    func handleTurnCancelled() async {
        guard isRunning else { return }
        cancelStreamingASRTurn()
        returnToListeningSilently()
    }

    func handleSpeechChunk(_ chunk: [Float]) async {
        guard isRunning, phase == .recording, isStreamingASRTurnActive else { return }

        let result = asrAppendStreamingOverride?(chunk) ?? asr.appendStreaming(samples: chunk)
        let text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text != streamingTranscript else { return }

        let previousTranscript = streamingTranscript
        streamingTranscript = text
        setTranscript(text)
        streamingPartialRevisionCount += 1
        if previousTranscript.isEmpty {
            print("[LiveLand] ASR partial: #\(streamingPartialRevisionCount) \"\(text)\"")
        } else {
            print("[LiveLand] ASR partial correction: #\(streamingPartialRevisionCount) \"\(previousTranscript)\" -> \"\(text)\"")
        }
    }

    func processAudio(
        _ samples: [Float],
        generation: UInt64,
        streamingTranscript: String
    ) async {
        let partialTranscript = streamingTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        let asrStart = CFAbsoluteTimeGetCurrent()
        print("[LiveLand] ASR full-turn start: \(samples.count) samples (\(String(format: "%.2f", Double(samples.count) / 16000.0))s)")
        let rawFinalTranscript: String
        if let override = asrTranscribeOverride {
            rawFinalTranscript = await override(samples)
        } else {
            rawFinalTranscript = await asr.transcribe(samples: samples)
        }
        let finalTranscript = rawFinalTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        let asrMs = (CFAbsoluteTimeGetCurrent() - asrStart) * 1000
        let transcript = finalTranscript.isEmpty ? partialTranscript : finalTranscript
        print("[LiveLand] ASR full-turn done: \(String(format: "%.0f", asrMs))ms, final=\"\(finalTranscript)\", partial=\"\(partialTranscript)\", using=\"\(transcript)\"")
        if !finalTranscript.isEmpty, finalTranscript != partialTranscript {
            print("[LiveLand] ASR full-turn correction: streaming=\"\(partialTranscript)\" -> final=\"\(finalTranscript)\"")
        }
        guard isRunning, phase == .processing, turnGeneration == generation else { return }

        guard !transcript.isEmpty else {
            setTranscript("")
            returnToListeningSilently()
            return
        }

        setTranscript(transcript)

        guard let agentEngine else {
            let message = tr(
                "LiveLand 尚未连接到 PhoneClaw Agent。",
                "LiveLand is not connected to the PhoneClaw Agent yet.",
                "LiveLand はまだ PhoneClaw Agent に接続されていません。"
            )
            await showFinalResult(message, success: false, status: message)
            guard isRunning, phase == .processing, turnGeneration == generation else { return }
            phase = .listening
            scheduleListeningRefresh(after: generation, delay: timings.resultDwell)
            return
        }

        if isAppInBackground {
            let preparedForBackground = await ensureRuntimeReadyForLiveLandAgent(agentEngine: agentEngine)
            guard isRunning, phase == .processing, turnGeneration == generation else { return }
            guard preparedForBackground else {
                let message = tr(
                    "LiveLand 后台语音运行无法切换到 CPU backend，请稍后再试。",
                    "LiveLand could not switch to the CPU backend in the background. Please try again shortly.",
                    "バックグラウンドの LiveLand は CPU バックエンドに切り替えられませんでした。しばらくしてからお試しください。"
                )
                await showFinalResult(message, success: false, status: message)
                guard isRunning, phase == .processing, turnGeneration == generation else { return }
                phase = .listening
                scheduleListeningRefresh(after: generation, delay: timings.resultDwell)
                return
            }
        }

        setStatus(tr("正在理解", "Understanding", "理解中"))
        liveActivitySkillSignalSeen = false
        let previousActivityEventSink = agentEngine.activityEventSink
        agentEngine.activityEventSink = { [weak self] event in
            await self?.scheduleSkillPrompt(for: event, generation: generation)
        }
        defer {
            agentEngine.activityEventSink = previousActivityEventSink
        }

        let liveLandMessages = await agentEngine.processLiveLandCommand(transcript)
        guard isRunning, phase == .processing, turnGeneration == generation else { return }

        let result = summarize(messages: liveLandMessages)
        cancelPendingSkillPrompt()
        guard await waitForVisibleSkillPromptMinimumDwell(generation: generation) else { return }

        let resultDialog = islandResultDialog(for: result)
        await showFinalResult(
            resultDialog,
            success: result.success,
            skillID: result.skillID,
            skillName: result.skillID,
            toolName: result.toolName
        )
        guard isRunning, phase == .processing, turnGeneration == generation else { return }
        phase = .listening
        scheduleListeningRefresh(after: generation, delay: timings.resultDwell)
    }

    private func showFinalResult(
        _ resultDialog: String,
        success: Bool,
        status: String? = nil,
        skillID: String? = nil,
        skillName: String? = nil,
        toolName: String? = nil
    ) async {
        let fallbackStatus = success
            ? tr(IslandStatus.result.rawValue, "Result", "結果表示")
            : tr("未完成", "Incomplete", "未完了")
        setStatus(status ?? fallbackStatus)
        setResult(resultDialog)
        hasVisibleSkillPresentation = true
        visibleSkillPromptStartedAt = nil

        onLiveActivityEventForTesting?("result", resultDialog, toolName)
        _ = await liveActivity.presentTransientResult(
            headline: "LiveLand",
            detail: resultDialog,
            skillID: skillID,
            skillName: skillName,
            toolName: toolName,
            success: success,
            entryPoint: "liveLand",
            allowTransientRequest: true
        )
        playSkillPromptHaptic(for: IslandStatus.result.rawValue)
    }

    private func beginStreamingASRTurn() {
        streamingTranscript = ""
        streamingPartialRevisionCount = 0
        isStreamingASRTurnActive = true
        if let override = asrBeginStreamingOverride {
            override()
        } else {
            asr.beginStreaming()
        }
        print("[LiveLand] ASR streaming start")
    }

    private func finishStreamingASRTurn() -> String {
        guard isStreamingASRTurnActive else { return streamingTranscript }
        let result = asrEndStreamingOverride?() ?? asr.endStreaming()
        let final = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !final.isEmpty {
            streamingTranscript = final
            setTranscript(final)
        }
        isStreamingASRTurnActive = false
        print("[LiveLand] ASR streaming final: \"\(streamingTranscript)\"")
        return streamingTranscript
    }

    private func cancelStreamingASRTurn() {
        guard isStreamingASRTurnActive || !streamingTranscript.isEmpty else { return }
        if let override = asrCancelStreamingOverride {
            override()
        } else {
            asr.cancelStreaming()
        }
        isStreamingASRTurnActive = false
        streamingTranscript = ""
        streamingPartialRevisionCount = 0
        print("[LiveLand] ASR streaming cancelled")
    }

    func scheduleSkillPrompt(for event: AgentActivityEvent, generation: UInt64) async {
        guard isRunning,
              phase == .processing,
              turnGeneration == generation
        else { return }

        let prompt = skillPrompt(from: event)
        if event.phase == .accepted {
            scheduleAcceptedPrompt(prompt, generation: generation)
            return
        }

        cancelPendingSkillPrompt()
        if event.phase == .summarizing {
            guard await waitForVisibleSkillPromptMinimumDwell(generation: generation) else { return }
        }

        await presentSkillPrompt(
            prompt,
            generation: generation,
            markSkillSignal: true,
            playHaptic: true
        )
    }

    private func scheduleAcceptedPrompt(_ prompt: SkillPrompt, generation: UInt64) {
        cancelPendingSkillPrompt()
        pendingSkillPrompt = prompt
        let delay = timings.acceptedPromptDelay
        skillPromptTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: delay)
            guard let self,
                  !Task.isCancelled,
                  self.pendingSkillPrompt == prompt
            else { return }
            await self.presentSkillPrompt(
                prompt,
                generation: generation,
                markSkillSignal: false,
                playHaptic: false
            )
        }
    }

    private func presentSkillPrompt(
        _ prompt: SkillPrompt,
        generation: UInt64,
        markSkillSignal: Bool,
        playHaptic: Bool
    ) async {
        guard isRunning,
              phase == .processing,
              turnGeneration == generation
        else { return }

        if markSkillSignal {
            liveActivitySkillSignalSeen = true
        }
        pendingSkillPrompt = prompt
        hasVisibleSkillPresentation = true
        visibleSkillPromptStartedAt = Date()
        setStatus(prompt.detail)
        if playHaptic {
            skillPromptHaptics.prepare()
        }
        onLiveActivityEventForTesting?(prompt.phase, prompt.detail, prompt.toolName)
        await liveActivity.update(
            phase: prompt.phase,
            headline: "LiveLand",
            detail: prompt.detail,
            skillID: prompt.skillID,
            skillName: prompt.skillName,
            toolName: prompt.toolName
        )
        if playHaptic {
            playSkillPromptHaptic(for: prompt.detail)
        }
    }

    private func cancelPendingSkillPrompt() {
        skillPromptTask?.cancel()
        skillPromptTask = nil
        pendingSkillPrompt = nil
    }

    private func resetSkillPromptState() {
        cancelPendingSkillPrompt()
        visibleSkillPromptStartedAt = nil
    }

    private func waitForVisibleSkillPromptMinimumDwell(generation: UInt64) async -> Bool {
        let now = Date()
        let remaining: TimeInterval
        if timings.minimumDwellSeconds == LiveLandSkillPromptPolicy.minimumDwellSeconds {
            remaining = LiveLandSkillPromptPolicy.remainingDwellSeconds(
                visibleStartedAt: visibleSkillPromptStartedAt,
                now: now
            )
        } else if let visibleSkillPromptStartedAt {
            remaining = max(0, timings.minimumDwellSeconds - now.timeIntervalSince(visibleSkillPromptStartedAt))
        } else {
            remaining = 0
        }
        if remaining > 0 {
            try? await Task.sleep(for: .milliseconds(Int(ceil(remaining * 1000))))
        }

        return isRunning && phase == .processing && turnGeneration == generation
    }

    func skillPrompt(from event: AgentActivityEvent) -> LiveLandSkillPrompt {
        let mappedPhase: LiveLandActivityPhase
        switch event.phase {
        case .accepted: mappedPhase = .accepted
        case .searching: mappedPhase = .searching
        case .processing: mappedPhase = .processing
        case .summarizing: mappedPhase = .summarizing
        case .executing: mappedPhase = .executing
        }
        return LiveLandSkillPromptPolicy.makeSkillPrompt(
            phase: mappedPhase,
            detail: event.detail,
            skillID: event.skillID,
            skillName: event.skillName,
            toolName: event.toolName
        )
    }

    private func playSkillPromptHaptic(for detail: String) {
        let phase = (detail == IslandStatus.result.rawValue)
            ? IslandStatus.result.activityPhase
            : pendingSkillPrompt?.phase
        skillPromptHaptics.play(for: detail, phase: phase)
    }

    private func showStartupConfirmationThenListen() async {
        guard isRunning else { return }
        let generation = turnGeneration
        phase = .listening
        let startedMessage = tr("LiveLand 已启动", "LiveLand is ready", "LiveLand 起動完了")
        setStatus(startedMessage)
        await liveActivity.update(
            phase: "starting",
            headline: "LiveLand",
            detail: startedMessage
        )
        try? await Task.sleep(for: timings.startupConfirmationDwell)
        guard isRunning, phase == .listening, turnGeneration == generation else { return }
        await updateListening()
    }

    private func updateListening() async {
        guard isRunning else { return }
        phase = .listening
        setStatus("")
        hasVisibleSkillPresentation = false
        resetSkillPromptState()
        await liveActivity.startSession(headline: "LiveLand", detail: "", entryPoint: "liveLand")
        await liveActivity.update(
            phase: "listening",
            headline: "LiveLand",
            detail: ""
        )
    }

    private func returnToListeningSilently() {
        guard isRunning else { return }
        phase = .listening
        setStatus("")
        setResult("")
        resetSkillPromptState()
    }

    private func scheduleListeningRefresh(
        after generation: UInt64,
        delay: Duration? = nil
    ) {
        listeningRefreshTask?.cancel()
        let refreshDelay = delay ?? timings.shortPromptDwell
        let liveActivity = self.liveActivity
        listeningRefreshTask = Task { [weak self, liveActivity] in
            try? await Task.sleep(for: refreshDelay)
            let shouldRefresh = await MainActor.run {
                guard let self,
                      self.isRunning,
                      self.phase == .listening,
                      self.turnGeneration == generation
                else { return false }
                self.setStatus("")
                self.setResult("")
                self.hasVisibleSkillPresentation = false
                self.resetSkillPromptState()
                return true
            }
            guard shouldRefresh else { return }
            await liveActivity.startSession(headline: "LiveLand", detail: "", entryPoint: "liveLand")
            await liveActivity.update(
                phase: "listening",
                headline: "LiveLand",
                detail: ""
            )
        }
    }

    private func observeLiveActivityDismissal() {
        dismissalTask?.cancel()
        let liveActivity = self.liveActivity
        dismissalTask = Task { [weak self] in
            let dismissed = await liveActivity.waitForDismissal()
            guard dismissed else { return }
            await MainActor.run {
                self?.onDismissRequested?()
            }
            await self?.stop(endLiveActivity: false)
        }
    }

    private func failStartup(_ message: String, stopAudio: Bool) async {
        listeningRefreshTask?.cancel()
        listeningRefreshTask = nil
        resetSkillPromptState()
        let preparationTask = backgroundPreparationTask
        backgroundPreparationTask = nil
        preparationTask?.cancel()
        cancelStreamingASRTurn()
        vad.stopListening()
        turnController.reset()
        if stopAudio {
            audioIO?.stop()
            audioIO = nil
        }
        backgroundContinuation.end(success: false)
        agentEngine?.coordinator.isBackgroundGPUContinuationActive = false
        if let preparationTask {
            _ = await preparationTask.value
        }
        await restoreRuntimeAfterLiveLand(agentEngine: agentEngine)
        isRunning = false
        isAppInBackground = false
        phase = .idle
    }

    private func startBackgroundRuntimePreparation(agentEngine: AgentEngine) {
        guard backgroundPreparationTask == nil else { return }
        backgroundPreparationTask = Task { [weak self, weak agentEngine] in
            guard let self, let agentEngine else { return false }
            return await self.prepareRuntimeForBackgroundLiveLand(agentEngine: agentEngine)
        }
    }

    func ensureRuntimeReadyForLiveLandAgent(agentEngine: AgentEngine) async -> Bool {
        if let existingTask = backgroundPreparationTask {
            let prepared = await existingTask.value
            // 若在后台期间系统未授予或已收回 BGContinuedProcessingTask(.gpu) 续期，
            // 不能沿用旧的 true 缓存跳过 CPU 降级，必须重新挂载到 backgroundPreparationTask 执行。
            if !isAppInBackground || backgroundContinuation.isGPUContinuationActive {
                return prepared
            }
            self.backgroundPreparationTask = nil
        }
        startBackgroundRuntimePreparation(agentEngine: agentEngine)
        guard let activeTask = backgroundPreparationTask else { return false }
        return await activeTask.value
    }

    func prepareRuntimeForBackgroundLiveLand(agentEngine: AgentEngine) async -> Bool {
        guard isRunning else { return false }
        guard isAppInBackground else { return true }
        let gpuGranted = await backgroundContinuation.waitForPendingGPULaunchIfNeeded(timeout: timings.backgroundGPULaunchWaitTimeout)
        guard isRunning else { return false }
        guard isAppInBackground else { return true }
        let hasActiveGPU = gpuGranted || backgroundContinuation.isGPUContinuationActive
        agentEngine.coordinator.isBackgroundGPUContinuationActive = hasActiveGPU
        guard !hasActiveGPU else { return true }

        if case .unloading = agentEngine.coordinator.sessionState {
            _ = await agentEngine.coordinator.unload()
            guard isRunning, isAppInBackground else { return !isAppInBackground }
        } else if case .failed = agentEngine.coordinator.sessionState {
            try? await agentEngine.coordinator.recover(option: .switchBackend("cpu"))
            guard isRunning, isAppInBackground else { return !isAppInBackground }
        }

        switch agentEngine.coordinator.sessionState {
        case .ready(_, let backend):
            guard backend == "gpu" else {
                print("[LiveLand] background GPU unavailable; LiveLand runtime already backend=\(backend)")
                return true
            }
            if preLiveLandBackend == nil {
                preLiveLandBackend = backend
            }
            print("[LiveLand] background GPU unavailable; switching LiveLand runtime gpu -> cpu to keep microphone -> agent running in background")
            do {
                try await agentEngine.coordinator.switchBackend(to: "cpu")
                return true
            } catch {
                if case .ready(_, let remainingBackend) = agentEngine.coordinator.sessionState,
                   remainingBackend == backend {
                    preLiveLandBackend = nil
                }
                print("[LiveLand] CPU backend switch for background LiveLand failed: \(error.localizedDescription)")
                return false
            }

        case .idle:
            // 若后台续期到期已将本地 Metal GPU 运行时卸载至 .idle，当后续后台语音轮次需要推理时按 CPU 重新加载模型保持不断流。
            let targetModelID = agentEngine.config.selectedModelID
            if preLiveLandBackend == nil, agentEngine.config.preferredBackend == "gpu" {
                preLiveLandBackend = "gpu"
            }
            print("[LiveLand] runtime idle in background after GPU teardown; loading \(targetModelID) on cpu")
            do {
                try await agentEngine.coordinator.load(modelID: targetModelID, backend: "cpu")
                return true
            } catch {
                print("[LiveLand] background CPU load failed: \(error.localizedDescription)")
                return false
            }

        default:
            print("[LiveLand] background GPU unavailable and coordinator is not .ready (\(agentEngine.coordinator.sessionState))")
            return false
        }
    }

    func restoreRuntimeAfterLiveLand(agentEngine: AgentEngine?) async {
        guard let backend = preLiveLandBackend else { return }
        guard let agentEngine else {
            preLiveLandBackend = nil
            return
        }
        if case .unloading = agentEngine.coordinator.sessionState {
            _ = await agentEngine.coordinator.unload()
        } else if case .failed = agentEngine.coordinator.sessionState {
            try? await agentEngine.coordinator.recover(option: .switchBackend(backend))
        }
        switch agentEngine.coordinator.sessionState {
        case .ready(_, let currentBackend):
            guard currentBackend != backend else {
                preLiveLandBackend = nil
                return
            }
            print("[LiveLand] restoring runtime backend \(currentBackend) -> \(backend)")
            do {
                try await agentEngine.coordinator.switchBackend(to: backend)
                preLiveLandBackend = nil
            } catch {
                print("[LiveLand] restore backend failed: \(error.localizedDescription)")
            }
        case .idle:
            let modelID = agentEngine.config.selectedModelID
            print("[LiveLand] reloading runtime \(modelID) on \(backend) after foreground restore")
            do {
                try await agentEngine.coordinator.load(modelID: modelID, backend: backend)
                preLiveLandBackend = nil
            } catch {
                print("[LiveLand] reload backend failed: \(error.localizedDescription)")
            }
        default:
            return
        }
    }

    private func cancelActiveAgentWork(agentEngine: AgentEngine?) async {
        guard let agentEngine, agentEngine.hasActiveGeneration else {
            return
        }

        _ = await agentEngine.cancelActiveGenerationAndWait()
    }

    func summarize(messages: [ChatMessage]) -> LiveLandAgentResult {
        if let error = messages.last(where: {
            $0.role == .system
                && $0.skillName == nil
                && !$0.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }) {
            return .init(
                success: false,
                dialog: normalizedForDialog(error.content),
                skillID: error.skillName,
                toolName: nil
            )
        }

        let tool = messages.last(where: {
            $0.role == .skillResult && $0.skillResultKind == .toolExecution
        })
        let assistant = messages.last(where: {
            $0.role == .assistant
                && !$0.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && $0.content.trimmingCharacters(in: .whitespacesAndNewlines) != "▍"
        })
        let content = assistant?.content
            ?? tool?.content
            ?? ""
        let toolName = tool?.skillName
        let skillID = toolName ?? assistant?.skillName ?? messages.compactMap(\.skillName).last
        let dialog = normalizedForDialog(content)
        guard !dialog.isEmpty else {
            return .init(
                success: false,
                dialog: tr(
                    "LiveLand 没有得到可显示的结果。",
                    "LiveLand did not receive a displayable result.",
                    "LiveLand に表示できる結果がありませんでした。"
                ),
                skillID: skillID,
                toolName: toolName
            )
        }
        return .init(
            success: true,
            dialog: dialog,
            skillID: skillID,
            toolName: toolName
        )
    }

    func islandResultDialog(for result: LiveLandAgentResult) -> String {
        LiveLandSkillPromptPolicy.formatResultDialog(
            result.dialog,
            success: result.success,
            incompletePrefix: tr("未完成", "Incomplete", "未完了")
        )
    }

    private func setStatus(_ value: String) {
        onStatusChanged?(value)
    }

    private func setTranscript(_ value: String) {
        onTranscriptChanged?(value)
    }

    private func setResult(_ value: String) {
        onResultChanged?(value)
    }

    func normalizedForDialog(_ value: String) -> String {
        value
            .replacingOccurrences(of: "\n\n", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func clipped(_ value: String, limit: Int) -> String {
        guard limit > 0 else { return "" }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > limit else { return trimmed }
        return String(trimmed.prefix(limit - 1)) + "…"
    }
}
