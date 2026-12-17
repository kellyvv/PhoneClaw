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
    var isRunningUITest: Bool {
        #if DEBUG
        arguments.contains("--uitesting")
        #else
        false
        #endif
    }

    var isRunningXCTest: Bool {
        if isRunningUITest {
            return false
        }
        return environment["XCTestConfigurationFilePath"] != nil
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
    @State var modeCoordinator = AppModeAndLifecycleCoordinator()
    @State var inputText = ""
    @State var pendingContextFollowUpAct: DialogueAct?
    @State var pendingContextFollowUpDraft: String?
    @State var pendingContextFollowUpTargetItemID: UUID?
    @State var selectedImages: [UIImage] = []
    @State var selectedPhotoItem: PhotosPickerItem?
    @State private var pendingOpenConfigurationsAfterHistoryDismiss = false
    @State private var liveLandRuntime = LiveLandVoiceRuntime()
    @State private var didWireCoordinatorHooks = false
    /// 记录每个技能卡片的展开状态
    @State var expandedSkills: Set<UUID> = []
    /// 记录每个思考卡片的展开状态
    @State var expandedThoughts: Set<UUID> = []
    @State var keyboardScrollTask: Task<Void, Never>?
    @State var shouldAutoFollowChat = true
    @FocusState var isInputFocused: Bool

    // MARK: - 语音输入状态
    @State var isHoldRecording = false
    @State var holdStartTask: Task<Bool, Never>?
    @State var holdASRWarmupTask: Task<Void, Never>?
    @State var fileImportTask: Task<Void, Never>?
    @State var captureOrigin: CaptureOrigin = .menu
    @State var showPhotoPicker = false
    @State var showFilePicker = false
    @State var importedAudioSnapshot: AudioCaptureSnapshot?
    @State var importedAudioFilename: String?
    @State var holdToTalkASR = ASRService()
    @State var asrIsWarming = false
    /// 持久持有的触觉反馈生成器，防止局部释放导致震动丢失。
    #if canImport(UIKit)
    @State var holdHaptic = UIImpactFeedbackGenerator(style: .medium)
    #endif
    @State var displayItemsUpdater = DisplayItemsIncrementalUpdater()

    init() {}

    init(engine: AgentEngine) {
        _engine = State(initialValue: engine)
    }

    var showConfigurations: Bool {
        get { modeCoordinator.showConfigurations }
        nonmutating set { modeCoordinator.showConfigurations = newValue }
    }

    var showHistory: Bool {
        get { modeCoordinator.showHistory }
        nonmutating set { modeCoordinator.showHistory = newValue }
    }

    var showModelSwitcher: Bool {
        get { modeCoordinator.showModelSwitcher }
        nonmutating set { modeCoordinator.showModelSwitcher = newValue }
    }

    var showAttachmentTray: Bool {
        get { modeCoordinator.showAttachmentTray }
        nonmutating set { modeCoordinator.showAttachmentTray = newValue }
    }

    var isVoiceInputMode: Bool {
        get { modeCoordinator.isVoiceInputMode }
        nonmutating set { modeCoordinator.isVoiceInputMode = newValue }
    }

    var transientTopNotice: TopStatusHint? {
        get { modeCoordinator.transientTopNotice }
        nonmutating set { modeCoordinator.transientTopNotice = newValue }
    }

    var displayItems: [DisplayItem] {
        displayItemsUpdater.items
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
        .onAppear {
            configureModeCoordinatorHooksIfNeeded()
        }
        .task {
            configureModeCoordinatorHooksIfNeeded()
            #if DEBUG
            if ProcessInfo.processInfo.isRunningUITest {
                if ProcessInfo.processInfo.arguments.contains("--uitesting-mock-ready-model"),
                   !engine.isModelReady {
                    try? await engine.coordinator.load(modelID: engine.config.selectedModelID, backend: "cpu")
                }
                refreshDisplayItems()
                return
            }
            #endif
            guard !ProcessInfo.processInfo.isRunningXCTest else { return }
            engine.setup()
            refreshDisplayItems()
            if !modeCoordinator.consumePendingLiveLandLaunchIfNeeded(engine: engine) {
                _ = modeCoordinator.consumePendingLiveLaunchIfNeeded(engine: engine)
            }
        }
        .task(id: selectedPhotoItem) {
            await loadSelectedPhoto()
        }
        .onChange(of: scenePhase) { _, newPhase in
            configureModeCoordinatorHooksIfNeeded()
            modeCoordinator.handleScenePhaseChange(to: newPhase, engine: engine)
        }
        .onOpenURL { url in
            configureModeCoordinatorHooksIfNeeded()
            _ = modeCoordinator.handleExternalLaunchURL(url, engine: engine)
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
            modeCoordinator.handleInstallStateChange(from: oldStates, to: newStates, engine: engine)
        }
        .onChange(of: engine.coordinator.sessionState) { _, newState in
            modeCoordinator.handleRuntimeStateChange(newState, engine: engine)
        }
        .onDisappear {
            modeCoordinator.cancelTimers()
            fileImportTask?.cancel()
            fileImportTask = nil
        }
        .fullScreenCover(
            isPresented: Binding(
                get: { modeCoordinator.showHistory },
                set: { modeCoordinator.showHistory = $0 }
            ),
            onDismiss: {
                if pendingOpenConfigurationsAfterHistoryDismiss {
                    pendingOpenConfigurationsAfterHistoryDismiss = false
                    modeCoordinator.showConfigurations = true
                }
            }
        ) {
            SessionHistorySheet(
                engine: engine,
                onOpenSettings: {
                    pendingOpenConfigurationsAfterHistoryDismiss = true
                }
            )
        }
        .fullScreenCover(
            isPresented: Binding(
                get: { modeCoordinator.showLiveMode },
                set: { modeCoordinator.showLiveMode = $0 }
            )
        ) {
            LiveModeView(
                isPresented: Binding(
                    get: { modeCoordinator.showLiveMode },
                    set: { modeCoordinator.showLiveMode = $0 }
                ),
                inference: engine.inference,
                catalog: engine.catalog,
                userSystemPrompt: engine.config.systemPrompt
            )
        }
        .fullScreenCover(
            isPresented: Binding(
                get: { modeCoordinator.showConfigurations },
                set: { modeCoordinator.showConfigurations = $0 }
            ),
            onDismiss: {
                engine.loadSelectedModelIfInstalled()
            }
        ) {
            ConfigurationsView(engine: engine)
        }
        .sheet(
            isPresented: Binding(
                get: { modeCoordinator.showModelSwitcher },
                set: { modeCoordinator.showModelSwitcher = $0 }
            )
        ) {
            ModelSwitcherSheet(engine: engine)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
    }

    private func configureModeCoordinatorHooksIfNeeded() {
        guard !didWireCoordinatorHooks else { return }
        didWireCoordinatorHooks = true

        modeCoordinator.refreshAudioPermission = {
            audioCapture.refreshPermissionStatus()
        }
        modeCoordinator.stopAudioCapture = {
            if isHoldRecording {
                isHoldRecording = false
                holdStartTask?.cancel()
                holdStartTask = nil
            }
            if audioCapture.isCapturing {
                _ = audioCapture.stopCapture()
            }
            _ = audioCapture.consumeLatestSnapshot()
        }
        modeCoordinator.dismissInputFocus = {
            isInputFocused = false
        }
        modeCoordinator.isLiveLandRuntimeActive = {
            liveLandRuntime.isRunning || liveLandRuntime.phase != .idle
        }
        modeCoordinator.startLiveLandRuntime = { activeEngine in
            liveLandRuntime.onStatusChanged = nil
            liveLandRuntime.onTranscriptChanged = nil
            liveLandRuntime.onResultChanged = nil
            liveLandRuntime.onDismissRequested = {
                modeCoordinator.handleLiveLandDismissRequested()
            }
            await liveLandRuntime.start(agentEngine: activeEngine)
        }
        modeCoordinator.stopLiveLandRuntime = { endLiveActivity in
            await liveLandRuntime.stop(endLiveActivity: endLiveActivity)
        }
        modeCoordinator.prepareLiveLandForBackground = {
            liveLandRuntime.prepareForAppBackground()
        }
        modeCoordinator.restoreLiveLandForForeground = {
            await liveLandRuntime.restoreRuntimeForForeground()
        }
    }

    private func refreshDisplayItems() {
        displayItemsUpdater.update(
            messages: engine.messages,
            isProcessing: engine.isProcessing
        )
    }

    // MARK: - 语音模型未就绪提示遮罩

    @ViewBuilder
    private var voiceModelPromptOverlay: some View {
        if modeCoordinator.showVoiceModelPrompt {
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
            modeCoordinator.showVoiceModelPrompt = false
        }
    }

    func showVoiceModelsRequiredPrompt() {
        withAnimation(.easeInOut(duration: 0.16)) {
            modeCoordinator.showVoiceModelPrompt = true
        }
    }

    // MARK: - 模型状态与能力门控

    var hasNoUsableModel: Bool {
        modeCoordinator.hasNoUsableModel(engine: engine)
    }

    var selectedModelCanRun: Bool {
        modeCoordinator.selectedModelCanRun(engine: engine)
    }

    var modelUnavailableNoticeText: String {
        modeCoordinator.modelUnavailableNoticeText(engine: engine)
    }

    var currentModelCapabilities: ModelCapabilities {
        modeCoordinator.currentModelCapabilities(engine: engine)
    }

    var canEnterLiveMode: Bool {
        modeCoordinator.canEnterLiveMode(engine: engine)
    }

    var liveVoiceModelsReady: Bool {
        modeCoordinator.liveVoiceModelsReady
    }

    var currentModelSupportsThinking: Bool {
        modeCoordinator.currentModelSupportsThinking(engine: engine)
    }

    var canCancelGeneration: Bool {
        modeCoordinator.canCancelGeneration(engine: engine)
    }

    // MARK: - 顶部提示与实时对话入口

    func showTransientTopNotice(
        _ text: String,
        symbolName: String = "info.circle",
        isWarning: Bool = false,
        durationNanoseconds: UInt64 = 2_800_000_000
    ) {
        modeCoordinator.showTransientTopNotice(
            text,
            symbolName: symbolName,
            isWarning: isWarning,
            durationNanoseconds: durationNanoseconds
        )
    }

    func enterLiveMode(showLoadingNotice: Bool = true) {
        configureModeCoordinatorHooksIfNeeded()
        modeCoordinator.enterLiveMode(engine: engine, showLoadingNotice: showLoadingNotice)
    }
}
