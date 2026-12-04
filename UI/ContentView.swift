import PhoneClawActivityContract
import PhoneClawCore
import PhoneClawRemoteProtocol
import SwiftUI
#if canImport(PhotosUI)
import PhotosUI
#endif
#if canImport(UIKit)
import UIKit
#endif

private extension ProcessInfo {
    var isRunningXCTest: Bool {
        environment["XCTestConfigurationFilePath"] != nil
            || environment["XCTestBundlePath"] != nil
            || environment["XCTestSessionIdentifier"] != nil
    }
}

extension View {
    @ViewBuilder
    func symbolReplaceTransition() -> some View {
        if #available(iOS 17.0, macOS 14.0, *) {
            self.contentTransition(.symbolEffect(.replace.downUp))
        } else {
            self
        }
    }
}

private extension ModelInstallState {
    var isTransientInstallState: Bool {
        switch self {
        case .checkingSource, .downloading:
            return true
        default:
            return false
        }
    }
}

// MARK: - 主界面共享状态类型

enum CaptureOrigin { case menu, holdToTalk }

struct TopStatusHint: Equatable {
    let id: String
    let text: String
    let symbolName: String?
    let showsProgress: Bool
    let isWarning: Bool
}

struct StarterAction: Identifiable {
    let id: String
    let title: String
    let prompt: String
    let symbolName: String
    let opensPhotoPicker: Bool
}

struct ScrollSignal: Equatable {
    let lastMessageID: UUID?
    let lastMessageRole: String?
    let messageCount: Int
    let lastMessageContentCount: Int
    let isProcessing: Bool
}

// MARK: - 主入口视图

struct ContentView: View {
    @Environment(\.colorScheme) var colorScheme
    @Environment(\.scenePhase) private var scenePhase
    @State var engine = AgentEngine()
    @State var audioCapture = AudioCaptureService()
    @State var inputText = ""
    @State var pendingContextFollowUpAct: DialogueAct?
    @State var pendingContextFollowUpDraft: String?
    @State var pendingContextFollowUpTargetItemID: UUID?
    @State var selectedImages: [UIImage] = []
    @State var selectedPhotoItem: PhotosPickerItem?
    @State var showConfigurations = false
    @State var showHistory = false
    @State private var showLiveMode = false
    @State private var showLiveLand = false
    @State private var pendingLiveLandEntryAfterModelLoad = false
    @State private var pendingVoiceEntryAfterModelLoad = false
    @State private var liveLandRuntime = LiveLandVoiceRuntime()
    @State var showModelSwitcher = false
    /// 记录每个技能卡片的展开状态
    @State var expandedSkills: Set<UUID> = []
    /// 记录每个思考卡片的展开状态
    @State var expandedThoughts: Set<UUID> = []
    @State var keyboardScrollTask: Task<Void, Never>?
    @State var shouldAutoFollowChat = true
    @FocusState var isInputFocused: Bool

    // MARK: - 语音输入状态
    @State var isVoiceInputMode = false
    @State var isHoldRecording = false
    @State var holdStartTask: Task<Bool, Never>?
    @State var holdASRWarmupTask: Task<Void, Never>?
    @State var captureOrigin: CaptureOrigin = .menu
    @State var showAttachmentTray = false
    @State var showPhotoPicker = false
    @State var showFilePicker = false
    @State var importedAudioSnapshot: AudioCaptureSnapshot?
    @State var importedAudioFilename: String?
    @State var holdToTalkASR = ASRService()
    /// 语音模型未就绪时弹出的应用内提示，引导用户前往设置页下载。
    @State private var showVoiceModelPrompt = false
    @State var transientTopNotice: TopStatusHint?
    @State private var topNoticeDismissTask: Task<Void, Never>?
    @State var asrIsWarming = false
    /// 持久持有的触觉反馈生成器，防止局部释放导致震动丢失。
    #if canImport(UIKit)
    @State var holdHaptic = UIImpactFeedbackGenerator(style: .medium)
    #endif
    @State var cachedDisplayItems: [DisplayItem] = []
    @State private var cachedDisplayMessageIDs: [UUID] = []

    init() {}

    var displayItems: [DisplayItem] {
        cachedDisplayItems
    }

    var visibleConversationIsEmpty: Bool {
        engine.messages.isEmpty
    }

    var body: some View {
        VStack(spacing: 0) {
            topBar

            ZStack {
                chatList
                    .opacity(visibleConversationIsEmpty ? 0 : 1)
                    .allowsHitTesting(!visibleConversationIsEmpty)
                    .accessibilityHidden(visibleConversationIsEmpty)

                welcomeView
                    .opacity(visibleConversationIsEmpty ? 1 : 0)
                    .scaleEffect(visibleConversationIsEmpty ? 1 : 0.985)
                    .allowsHitTesting(visibleConversationIsEmpty)
                    .accessibilityHidden(!visibleConversationIsEmpty)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipped()

            composerDock
        }
        .background(Theme.bg.ignoresSafeArea())
        .animation(.easeInOut(duration: 0.28), value: visibleConversationIsEmpty)
        .overlay {
            voiceModelPromptOverlay
        }
        .task {
            guard !ProcessInfo.processInfo.isRunningXCTest else { return }
            engine.setup()
            refreshDisplayItems()
            if !consumePendingLiveLandLaunchIfNeeded() {
                _ = consumePendingLiveLaunchIfNeeded()
            }
        }
        .task(id: selectedPhotoItem) {
            await loadSelectedPhoto()
        }
        .onChange(of: scenePhase) { _, newPhase in
            if newPhase == .active {
                audioCapture.refreshPermissionStatus()
                if showLiveLand {
                    Task {
                        await liveLandRuntime.restoreRuntimeForForeground()
                    }
                }
                if !consumePendingLiveLandLaunchIfNeeded() {
                    _ = consumePendingLiveLaunchIfNeeded()
                }
                return
            }
            engine.flushPendingSessionSave()
            if showLiveLand {
                if newPhase == .background {
                    liveLandRuntime.prepareForAppBackground()
                }
                print("[UI] Scene inactive while LiveLand is running; preserving audio and inference session")
                return
            }
            if showLiveMode {
                print("[UI] Scene inactive while live audio is running; preserving audio and inference session")
                return
            }
            engine.cancelActiveGeneration()
            _ = audioCapture.stopCapture()
        }
        .onOpenURL { url in
            handleExternalLaunchURL(url)
        }
        .onChange(of: engine.messages.isEmpty) { wasEmpty, isEmpty in
            // 仅在有消息切回空会话时卸载按住说话 ASR 释放内存。
            if isEmpty && !wasEmpty {
                print("[UI] New session detected → unloading ASR")
                holdASRWarmupTask?.cancel()
                holdASRWarmupTask = nil
                holdToTalkASR.unload()
            }
        }
        .onChange(of: engine.messagesRevision) { _, _ in
            refreshDisplayItems()
        }
        .onChange(of: engine.isProcessing) { _, _ in
            refreshDisplayItems()
        }
        .onChange(of: isInputFocused) { _, focused in
            if focused {
                showAttachmentTray = false
                #if canImport(UIKit)
                NotificationCenter.default.post(name: .dismissAssistantTextSelection, object: nil)
                #endif
            }
        }
        .onChange(of: engine.installer.installStates) { oldStates, newStates in
            handleInstallStateChange(from: oldStates, to: newStates)
        }
        .onChange(of: engine.coordinator.sessionState) { _, newState in
            handleRuntimeStateChange(newState)
        }
        .onDisappear {
            topNoticeDismissTask?.cancel()
            topNoticeDismissTask = nil
        }
        .fullScreenCover(isPresented: $showHistory) {
            SessionHistorySheet(engine: engine)
        }
        .fullScreenCover(isPresented: $showLiveMode) {
            LiveModeView(
                isPresented: $showLiveMode,
                inference: engine.inference,
                catalog: engine.catalog,
                userSystemPrompt: engine.config.systemPrompt
            )
        }
        .fullScreenCover(isPresented: $showConfigurations, onDismiss: {
            engine.loadSelectedModelIfInstalled()
        }) {
            ConfigurationsView(engine: engine)
        }
        .sheet(isPresented: $showModelSwitcher) {
            ModelSwitcherSheet(engine: engine)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
    }

    private func refreshDisplayItems() {
        let messages = engine.messages
        let messageIDs = messages.map(\.id)

        defer {
            cachedDisplayMessageIDs = messageIDs
        }

        if let lastUserIndex = messages.lastIndex(where: { $0.role == .user }),
           let cachedUserIndex = cachedDisplayMessageIDs.lastIndex(of: messages[lastUserIndex].id),
           cachedUserIndex == lastUserIndex,
           cachedDisplayMessageIDs.prefix(cachedUserIndex + 1).elementsEqual(messageIDs.prefix(lastUserIndex + 1)),
           let displayCutIndex = cachedDisplayItems.lastIndex(where: { $0.id == messages[lastUserIndex].id }) {
            let tailStart = messages.index(after: lastUserIndex)
            let tailMessages = tailStart < messages.endIndex ? Array(messages[tailStart...]) : []
            let tailItems = buildDisplayItems(
                from: tailMessages,
                isProcessing: engine.isProcessing
            )
            cachedDisplayItems = Array(cachedDisplayItems.prefix(displayCutIndex + 1)) + tailItems
            return
        }

        cachedDisplayItems = buildDisplayItems(
            from: engine.messages,
            isProcessing: engine.isProcessing
        )
    }

    // MARK: - 语音模型未就绪提示遮罩

    @ViewBuilder
    private var voiceModelPromptOverlay: some View {
        if showVoiceModelPrompt {
            ZStack {
                Color.black.opacity(0.42)
                    .ignoresSafeArea()
                    .onTapGesture {
                        dismissVoiceModelPrompt()
                    }

                VStack(alignment: .leading, spacing: 18) {
                    VStack(alignment: .leading, spacing: 7) {
                        Text(tr("语音模型未就绪", "Voice models not ready", "音声モデルが未準備"))
                            .font(.system(size: 17, weight: .semibold))
                            .foregroundStyle(Theme.textPrimary)

                        Text({
                            let mb = LiveModelDefinition.estimatedSizeMB
                            return tr(
                                "首次使用语音输入或 LIVE 需要下载语音模型，约 \(mb) MB。",
                                "Voice input and LIVE need a voice model download, about \(mb) MB.",
                                "音声入力や LIVE を初めて使うには音声モデルのダウンロードが必要です（約 \(mb) MB）。"
                            )
                        }())
                        .font(.system(size: 14, weight: .regular))
                        .foregroundStyle(Theme.textSecondary)
                        .lineSpacing(3)
                        .fixedSize(horizontal: false, vertical: true)
                    }

                    HStack(spacing: 10) {
                        voicePromptButton(
                            title: tr("稍后", "Not now", "あとで"),
                            isPrimary: false
                        ) {
                            dismissVoiceModelPrompt()
                        }

                        voicePromptButton(
                            title: tr("下载", "Download", "ダウンロード"),
                            isPrimary: true
                        ) {
                            dismissVoiceModelPrompt()
                            showConfigurations = true
                        }
                    }
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 18)
                .frame(maxWidth: 330)
                .background(
                    Theme.bgElevated.opacity(0.98),
                    in: RoundedRectangle(cornerRadius: 18, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .strokeBorder(Theme.border.opacity(0.86), lineWidth: 1)
                        .allowsHitTesting(false)
                )
                .shadow(color: Color.black.opacity(0.24), radius: 22, x: 0, y: 14)
                .padding(.horizontal, 28)
            }
            .transition(.opacity.combined(with: .scale(scale: 0.985)))
            .zIndex(20)
        }
    }

    private func voicePromptButton(
        title: String,
        isPrimary: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 15, weight: isPrimary ? .semibold : .medium))
                .foregroundStyle(isPrimary ? Theme.bg : Theme.textPrimary)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 11)
                .background(
                    isPrimary ? Theme.textPrimary : Theme.bgHover,
                    in: Capsule()
                )
        }
        .buttonStyle(.plain)
    }

    private func dismissVoiceModelPrompt() {
        withAnimation(.easeInOut(duration: 0.16)) {
            showVoiceModelPrompt = false
        }
    }

    func showVoiceModelsRequiredPrompt() {
        withAnimation(.easeInOut(duration: 0.16)) {
            showVoiceModelPrompt = true
        }
    }

    // MARK: - 模型状态与能力门控

    var hasNoUsableModel: Bool {
        if engine.isModelLoaded { return false }
        let id = engine.config.selectedModelID
        if engine.modelCanLoad(id) { return false }
        if id.hasPrefix("remote::") { return false }
        let state = engine.installer.installState(for: id)
        return state != .downloaded && state != .bundled
    }

    var selectedModelCanRun: Bool {
        engine.modelCanLoad(engine.config.selectedModelID)
    }

    var modelUnavailableNoticeText: String {
        if let risk = engine.modelLoadRiskMessage(for: engine.config.selectedModelID) {
            return risk
        }
        return hasNoUsableModel
            ? tr("请先下载模型", "Download a model first", "先にモデルをダウンロード")
            : tr("模型加载中，请稍候", "Model is loading, please wait", "モデルを読み込み中です")
    }

    var currentModelCapabilities: ModelCapabilities {
        guard let desc = engine.availableModels.first(where: { $0.id == engine.config.selectedModelID }) else {
            return ModelCapabilities()
        }
        return desc.capabilities
    }

    var canEnterLiveMode: Bool {
        engine.isModelReady && currentModelCapabilities.supportsLive && liveVoiceModelsReady
    }

    var liveVoiceModelsReady: Bool {
        LiveModelDefinition.isAvailable
    }

    var currentModelSupportsThinking: Bool {
        currentModelCapabilities.supportsThinking
    }

    var canCancelGeneration: Bool {
        engine.isProcessing || engine.isModelGenerating
    }

    // MARK: - 顶部提示与运行时协调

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

        topNoticeDismissTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: durationNanoseconds)
            guard !Task.isCancelled, transientTopNotice == notice else { return }
            transientTopNotice = nil
        }
    }

    private func dismissTransientTopNotice() {
        topNoticeDismissTask?.cancel()
        topNoticeDismissTask = nil
        transientTopNotice = nil
    }

    private func handleInstallStateChange(
        from oldStates: [String: ModelInstallState],
        to newStates: [String: ModelInstallState]
    ) {
        for (modelID, newState) in newStates where oldStates[modelID] != newState {
            guard !newState.isTransientInstallState else { continue }
            if newState == .downloaded || newState == .bundled {
                loadInstalledSelectedModelIfNeeded(modelID)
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

    private func loadInstalledSelectedModelIfNeeded(_ modelID: String) {
        // 设置页打开时不抢跑加载大模型，等待关闭后再加载。
        guard modelID == engine.config.selectedModelID,
              !showConfigurations,
              !engine.isModelLoaded else {
            return
        }

        engine.loadSelectedModelIfInstalled(refreshInstallStates: false)
    }

    private func handleRuntimeStateChange(_ state: RuntimeSessionState) {
        if case .failed = state {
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
                enterLiveLand()
                return
            }
            if pendingVoiceEntryAfterModelLoad {
                pendingVoiceEntryAfterModelLoad = false
                dismissTransientTopNotice()
                enterLiveMode()
                return
            }
        }
    }

    // MARK: - 实时对话与外链入口

    func enterLiveMode(showLoadingNotice: Bool = true) {
        guard liveVoiceModelsReady else {
            showVoiceModelsRequiredPrompt()
            return
        }
        if canCancelGeneration {
            showTransientTopNotice(
                tr(
                    "正在停止上一轮生成...",
                    "Stopping the current response...",
                    "前の応答を停止しています..."
                ),
                symbolName: "hourglass",
                isWarning: true
            )
            Task { @MainActor in
                let result = await engine.cancelActiveGenerationAndWait()
                guard result.canStartNewRuntime else {
                    showTransientTopNotice(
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
                enterLiveMode(showLoadingNotice: false)
            }
            return
        }
        guard engine.isModelReady else {
            if selectedModelCanRun {
                pendingVoiceEntryAfterModelLoad = true
            }
            if showLoadingNotice || hasNoUsableModel {
                showTransientTopNotice(modelUnavailableNoticeText)
            }
            return
        }
        pendingVoiceEntryAfterModelLoad = false
        guard currentModelCapabilities.supportsLive else {
            showTransientTopNotice(tr("当前模型不支持 LIVE", "Current model does not support LIVE", "現在のモデルは LIVE に非対応"))
            return
        }
        if let risk = engine.runtimeMemoryRiskMessage(for: engine.config.selectedModelID, context: .enterLive) {
            showTransientTopNotice(risk, symbolName: "memorychip", isWarning: true)
            return
        }

        stopLiveLand()
        showLiveMode = true

        if audioCapture.isCapturing {
            _ = audioCapture.stopCapture()
        }
        _ = audioCapture.consumeLatestSnapshot()
        isInputFocused = false
        showAttachmentTray = false
    }

    private func enterLiveLand(showLoadingNotice: Bool = true) {
        guard liveVoiceModelsReady else {
            showVoiceModelsRequiredPrompt()
            return
        }
        guard engine.isModelLoaded else {
            if selectedModelCanRun {
                pendingLiveLandEntryAfterModelLoad = true
            }
            if showLoadingNotice || hasNoUsableModel {
                showTransientTopNotice(modelUnavailableNoticeText)
            }
            return
        }
        pendingLiveLandEntryAfterModelLoad = false
        if canCancelGeneration {
            showTransientTopNotice(
                tr(
                    "正在停止上一轮生成...",
                    "Stopping the current response...",
                    "前の応答を停止しています..."
                ),
                symbolName: "hourglass",
                isWarning: true
            )
            Task { @MainActor in
                let result = await engine.cancelActiveGenerationAndWait()
                guard result.canStartNewRuntime else {
                    showTransientTopNotice(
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
                enterLiveLand(showLoadingNotice: false)
            }
            return
        }
        if let risk = engine.runtimeMemoryRiskMessage(for: engine.config.selectedModelID, context: .enterLive) {
            showTransientTopNotice(risk, symbolName: "memorychip", isWarning: true)
            return
        }
        guard !showLiveLand else { return }

        showLiveMode = false
        showLiveLand = true

        if audioCapture.isCapturing {
            _ = audioCapture.stopCapture()
        }
        _ = audioCapture.consumeLatestSnapshot()
        isInputFocused = false
        showAttachmentTray = false

        liveLandRuntime.onStatusChanged = nil
        liveLandRuntime.onTranscriptChanged = nil
        liveLandRuntime.onResultChanged = nil
        liveLandRuntime.onDismissRequested = {
            showLiveLand = false
        }
        Task {
            await liveLandRuntime.start(agentEngine: engine)
        }
    }

    private func stopLiveLand(endLiveActivity: Bool = true) {
        guard showLiveLand else { return }
        showLiveLand = false
        Task {
            await liveLandRuntime.stop(endLiveActivity: endLiveActivity)
        }
    }

    private func handleExternalLaunchURL(_ url: URL) {
        switch LiveLaunchRoute.parse(url) {
        case .liveLand:
            LiveLaunchRequestStore.requestLiveLandLaunch()
            consumePendingLiveLandLaunchIfNeeded()
        case .voice:
            LiveLaunchRequestStore.requestVoiceLaunch()
            consumePendingLiveLaunchIfNeeded()
        case nil:
            return
        }
    }

    @discardableResult
    private func consumePendingLiveLandLaunchIfNeeded() -> Bool {
        guard LiveLaunchRequestStore.consumeLiveLandLaunchRequest() else { return false }
        showHistory = false
        showConfigurations = false
        showModelSwitcher = false
        showAttachmentTray = false
        isVoiceInputMode = false
        enterLiveLand(showLoadingNotice: false)
        return true
    }

    @discardableResult
    private func consumePendingLiveLaunchIfNeeded() -> Bool {
        guard LiveLaunchRequestStore.consumeVoiceLaunchRequest() else { return false }
        showHistory = false
        showConfigurations = false
        showModelSwitcher = false
        showLiveLand = false
        enterLiveMode(showLoadingNotice: false)
        return true
    }
}
