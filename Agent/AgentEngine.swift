import CoreImage
import Foundation
import Observation
import PhoneClawCore
import PhoneClawRemoteProtocol
#if canImport(UIKit)
import UIKit
// 跨平台 image 类型别名 —— iOS 真编 UIKit 路径, macOS CLI 自动走 CIImage.
// AgentEngine 的 processInput(images:) 签名用这个别名, 调用端在各自平台用
// 自己的自然类型; iOS 二进制行为零改变 (UIImage == PlatformImage).
typealias PlatformImage = UIImage
#else
// macOS CLI: 不测图像输入场景, PlatformImage 只是签名占位.
typealias PlatformImage = CIImage
#endif

/// Agent 层的 free-form 日志入口。
/// 转发到 PCLog.debug(走 os.Logger),不再用裸 print。
/// 想细分级别的调用点可以直接换成 PCLog.warn/event/error。
/// 见 Docs/RUNTIME_ARCHITECTURE_PLAN.md §3.2 DiagnosticsLogger。
func log(_ message: String) {
    PCLog.debug(message)
}

struct AgentActivityEvent: Sendable, Equatable {
    enum Phase: String, Sendable {
        case accepted
        case searching
        case executing
        case processing
        case summarizing
    }

    let phase: Phase
    let headline: String
    let detail: String
    let skillID: String?
    let skillName: String?
    let toolName: String?
}

struct GenerationTurnContext: Sendable, Equatable {
    let turnID: UUID
    let sessionID: UUID
    let transactionID: UUID
    let userMessageID: UUID
    let createdAt: Date
}

// MARK: - Agent Engine
//
// 核心类: 持有所有运行时依赖 (inference / catalog / coordinator / sessionStore),
// 声明 @Observable 属性供 SwiftUI 绑定。
//
// 实际逻辑分布在多个 extension 文件中:
//   - EngineLifecycle.swift:         setup / config / session / cancel / retry
//   - ProcessInput.swift:            processInput / streamLLM / generation tracking
//   - PromptPipelineHelpers.swift:   prompt shape / plan / budget / observation
//   - ImageFollowUp.swift:           image follow-up routing + repair
//   - ToolChain.swift:               tool call execution chain
//   - Planner.swift:                 multi-skill planning
//   - Router.swift:                  skill matching / routing
//   - OutputCleaner.swift:           streaming output cleanup
//   - ToolCallParser.swift:          tool_call XML parsing
//   - ChatAttachments.swift:         attachment encoding helpers

@Observable
@MainActor
class AgentEngine {

    // MARK: - Core Dependencies

    let inference: InferenceService
    let catalog: ModelCatalog
    let installer: ModelInstaller
    let coordinator: ModelRuntimeCoordinator
    let sessionStore: ChatSessionStore
    /// 局域网发现 + 绑定 (远程 Mac 推理)。UI 用它发现/配对;dispatcher 的 remote backend 用它解析 endpoint。
    let lan: LANConnectionManager

    // MARK: - Observable State

    var messages: [ChatMessage] = [] {
        didSet {
            messagesRevision &+= 1
            if isSessionPersistenceEnabled {
                sessionStore.scheduleSave { [weak self] in
                    self?.messagesForPersistence() ?? []
                }
            }
        }
    }
    var messagesRevision = 0
    var isProcessing = false
    var didSetup = false
    var config: ModelConfig
    let userDefaults: UserDefaults

    @ObservationIgnored private var pendingStreamingContentByMessageID: [UUID: String] = [:]
    @ObservationIgnored private var streamingUIFlushTask: Task<Void, Never>?
    @ObservationIgnored private var isSessionPersistenceEnabled = true
    @ObservationIgnored var activeTurnContext: GenerationTurnContext?
    @ObservationIgnored var activeTurnTask: Task<Void, Never>?
    @ObservationIgnored var startupTask: Task<Void, Never>?
    @ObservationIgnored var modelReloadGeneration: UInt64 = 0
    @ObservationIgnored var activeModelReloadTask: Task<Void, Never>?
    @ObservationIgnored var isLiveLandTurnActive = false
    @ObservationIgnored var activityEventSink: ((AgentActivityEvent) async -> Void)?
    @ObservationIgnored var toolCallTraceSink: ((RuntimeToolCall) async -> Void)?

    // MARK: - Skill System

    let skillRegistry: SkillRegistry
    let toolRegistry = ToolRegistry.shared
    let toolResultCanonicalizer: ToolResultCanonicalizer
    var skillEntries: [SkillEntry] = []

    // MARK: - Prompt Pipeline State

    let plannerRevision = "planner-v3-local-selection"
    var lastTurnMatchedSkillIds: [String] = []
    var lastTurnRawModelOutputs: [String] = []
    /// 跨带界面/无界面流的中止界面结算幂等闸门，确保同一笔交易在取消或内存熔断下最多结算一次且不泄漏内部草稿。
    @ObservationIgnored var abortSettlementGate = HeadlessAbortSettlementGate()
    var lastTurnPromptDiagnostics: [String] = []
    var lastTurnStreamingPrompt: String?
    let legacyContextBudgetPlanner: ContextBudgetPlanner
    let hotfixContextBudgetPlanner: ContextBudgetPlanner
    var promptObservationBuffer = HotfixTurnObservationRingBuffer()
    var previousPromptShape: PromptShape?
    var previousSessionGroup: SessionGroup?
    var recentImageFollowUpContexts: [RecentImageFollowUpContext] = []
    /// Explicit one-shot confirmation context for `confirmation == .always` destructive tools (e.g. `contacts-delete`).
    @ObservationIgnored var pendingDestructiveConfirmation: PendingDestructiveConfirmation?
    /// Tracks the active callback-adapter stream consumer task for main text/multimodal streaming so cancellation propagates immediately.
    @ObservationIgnored var activeStreamConsumerTask: Task<Void, Never>?
    /// Observes backend drain completion when a cancelling stream's consumer exits before `inference.isGenerating` becomes `false`.
    @ObservationIgnored var cancelDrainObserverTask: Task<Void, Never>?

    // MARK: - Computed Properties

    var enabledSkillInfos: [SkillInfo] {
        // 绑定投影数组的观察信号以便 SwiftUI 在技能开关/重载后自动刷新，数据仍严格取自唯一事实源。
        _ = skillEntries.count
        return skillRegistry.enabledDefinitions().map(SkillInfo.init(from:))
    }

    // MARK: - Streaming UI Commit
    //
    // LLM token streams can arrive much faster than the display refresh budget.
    // Updating `messages` on every token forces SwiftUI to diff/layout the chat list
    // and reschedule session persistence for every tiny text append. Keep generation
    // lossless, but commit visible text to the observable array at a bounded cadence.

    func enqueueStreamingMessageContentUpdate(at index: Int, content: String) {
        guard messages.indices.contains(index),
              messages[index].role == .assistant else { return }

        let messageID = messages[index].id
        pendingStreamingContentByMessageID[messageID] = content

        guard streamingUIFlushTask == nil else { return }
        streamingUIFlushTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(42))
            self?.flushPendingStreamingMessageContentUpdates()
        }
    }

    func setStreamingMessageContent(at index: Int, content: String) {
        guard messages.indices.contains(index) else { return }

        let messageID = messages[index].id
        pendingStreamingContentByMessageID.removeValue(forKey: messageID)
        messages[index].update(content: content)
    }

    func flushPendingStreamingMessageContentUpdates() {
        streamingUIFlushTask?.cancel()
        streamingUIFlushTask = nil

        guard !pendingStreamingContentByMessageID.isEmpty else { return }
        let pending = pendingStreamingContentByMessageID
        pendingStreamingContentByMessageID.removeAll(keepingCapacity: true)

        for (messageID, content) in pending {
            guard let index = messages.firstIndex(where: { $0.id == messageID }),
                  messages[index].role == .assistant else { continue }
            messages[index].update(content: content)
        }
    }

    func messagesForPersistence() -> [ChatMessage] {
        messages.map { message in
            guard message.role == .assistant else { return message }
            let stripped = ChatSessionContentSanitizer.strippingStreamingCursor(from: message.content)
            guard stripped != message.content else { return message }
            var cleaned = message
            cleaned.update(content: stripped)
            return cleaned
        }
    }

    func setSessionPersistenceEnabled(_ enabled: Bool) {
        isSessionPersistenceEnabled = enabled
        if !enabled {
            sessionStore.cancelPendingSave()
        }
    }

    func processLiveLandCommand(_ text: String) async -> [ChatMessage] {
        guard !isProcessing else {
            return liveLandSystemMessages("LiveLand 正在处理上一条指令，请稍后再试。")
        }

        if let modelIssue = await ensureLiveLandModelReady() {
            return liveLandSystemMessages(modelIssue)
        }

        let targetSessionID = sessionStore.currentSessionID
        let startIndex = messages.count

        isLiveLandTurnActive = true
        defer {
            flushPendingStreamingMessageContentUpdates()
            isLiveLandTurnActive = false
        }

        await processInput(text)
        await waitForLiveLandCommandCompletion()
        flushPendingStreamingMessageContentUpdates()
        // 防止在 LiveLand 异步执行期间用户切到其他会话后错切另一个会话的消息返回。
        guard sessionStore.currentSessionID == targetSessionID else {
            return []
        }
        let safeStart = min(startIndex, messages.count)
        return Array(messages.dropFirst(safeStart))
    }

    private func liveLandSystemMessages(_ content: String) -> [ChatMessage] {
        [ChatMessage(role: .system, content: content)]
    }

    private func ensureLiveLandModelReady() async -> String? {
        if coordinator.sessionState.canGenerate { return nil }

        installer.refreshInstallStates()
        _ = reconcileSelectedModelIfUnavailable()
        _ = applyModelSelection()

        if config.selectedModelID.hasPrefix("remote::"),
           !selectedModelCanLoad() {
            if !lan.bindings.all().isEmpty {
                await refreshRemoteModels(autoReload: false)
                _ = applyModelSelection()
            }
            guard selectedModelCanLoad() else {
                log("[LiveLand] remote model unavailable: \(config.selectedModelID)")
                return "当前远程 Mac 模型不可用，请确认 Mac 网关在线后再试。"
            }
        } else if !config.selectedModelID.hasPrefix("remote::") {
            let state = installer.installState(for: config.selectedModelID)
            guard state == .downloaded || state == .bundled else {
                log("[LiveLand] model unavailable: \(config.selectedModelID) state=\(state)")
                return "请先在设置里下载模型，LiveLand 需要模型才能调用技能。"
            }
        }

        if await waitForLiveLandModelReadyIfLoading() {
            return nil
        }

        guard coordinator.sessionState.isStable else {
            log("[LiveLand] model runtime busy: \(coordinator.sessionState)")
            return "模型正在切换或加载，请稍后再试。"
        }

        do {
            try await coordinator.load(
                modelID: config.selectedModelID,
                backend: config.preferredBackend
            )
            return nil
        } catch {
            log("[LiveLand] model load failed: \(error.localizedDescription)")
            return "模型启动失败：\(error.localizedDescription)"
        }
    }

    private func waitForLiveLandModelReadyIfLoading(timeout: TimeInterval = 20) async -> Bool {
        guard !coordinator.sessionState.canGenerate,
              !coordinator.sessionState.isStable else {
            return coordinator.sessionState.canGenerate
        }

        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if coordinator.sessionState.canGenerate {
                return true
            }
            if coordinator.sessionState.isStable {
                return false
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return coordinator.sessionState.canGenerate
    }

    private func waitForLiveLandCommandCompletion(timeout: TimeInterval = 180) async {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            guard isProcessing || isModelGenerating || inference.isGenerating else {
                return
            }
            try? await Task.sleep(for: .milliseconds(100))
        }

        log("[LiveLand] main Agent turn timed out after \(Int(timeout))s")
        _ = await cancelActiveGenerationAndWait()
    }

    func publishSkillActivityEvent(
        skillID: String?,
        skillName: String?,
        toolName: String?,
        phase: AgentActivityEvent.Phase
    ) async {
        guard let activityEventSink else { return }

        let normalizedToolName = toolName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedSkillID = skillID?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedSkillName = skillName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawDetail = skillActivityDetail(
            skillID: normalizedSkillID,
            skillName: normalizedSkillName,
            toolName: normalizedToolName,
            phase: phase
        )
        let detail = localizedSkillActivityDetail(rawDetail)

        await activityEventSink(
            AgentActivityEvent(
                phase: phase,
                headline: tr("正在执行", "Executing", "実行中"),
                detail: detail,
                skillID: normalizedSkillID?.isEmpty == false ? normalizedSkillID : nil,
                skillName: normalizedSkillName?.isEmpty == false ? normalizedSkillName : nil,
                toolName: normalizedToolName?.isEmpty == false ? normalizedToolName : nil
            )
        )
    }

    private func skillActivityDetail(
        skillID: String?,
        skillName: String?,
        toolName: String?,
        phase: AgentActivityEvent.Phase
    ) -> String {
        switch phase {
        case .accepted:
            return "已收到，正在理解"
        case .searching:
            return "正在查询"
        case .processing:
            return "正在处理"
        case .summarizing:
            return "正在整理结果"
        case .executing:
            return executingSkillActivityDetail(
                skillID: skillID,
                skillName: skillName,
                toolName: toolName
            )
        }
    }

    private func executingSkillActivityDetail(
        skillID: String?,
        skillName: String?,
        toolName: String?
    ) -> String {
        if let toolName,
           let contract = toolRegistry.phoneGroundContract(for: toolName),
           let evidenceType = contract.evidenceTypes.first {
            switch evidenceType {
            case .web:
                return "正在查询网页"
            case .health:
                return "正在读取健康数据"
            case .calendar:
                return "正在处理日历"
            case .contacts:
                return "正在处理联系人"
            case .reminders:
                return "正在处理提醒事项"
            case .clipboard:
                return "正在处理剪贴板"
            case .file:
                return "正在处理文件"
            case .system:
                return "正在处理系统数据"
            }
        }

        if let skillID,
           let definition = skillRegistry.getDefinition(skillID) {
            switch definition.metadata.type {
            case .network:
                return "正在查询"
            case .content:
                return "正在处理内容"
            case .device:
                let displayName = (skillName?.isEmpty == false ? skillName : nil)
                    ?? definition.metadata.displayName
                return displayName.isEmpty ? "正在执行" : "正在执行\(displayName)"
            }
        }

        return "正在执行"
    }

    private func localizedSkillActivityDetail(_ detail: String) -> String {
        switch detail {
        case "已收到，正在理解":
            return tr("已收到，正在理解", "Received, understanding", "受信しました、内容を確認中")
        case "正在查询":
            return tr("正在查询", "Searching", "検索中")
        case "正在处理":
            return tr("正在处理", "Processing", "処理中")
        case "正在整理结果":
            return tr("正在整理结果", "Summarizing results", "結果を整理中")
        case "正在查询网页":
            return tr("正在查询网页", "Searching the web", "ウェブを検索中")
        case "正在读取健康数据":
            return tr("正在读取健康数据", "Reading Health data", "ヘルスデータを読み取り中")
        case "正在处理日历":
            return tr("正在处理日历", "Processing Calendar", "カレンダーを処理中")
        case "正在处理联系人":
            return tr("正在处理联系人", "Processing Contacts", "連絡先を処理中")
        case "正在处理提醒事项":
            return tr("正在处理提醒事项", "Processing Reminders", "リマインダーを処理中")
        case "正在处理剪贴板":
            return tr("正在处理剪贴板", "Processing Clipboard", "クリップボードを処理中")
        case "正在处理文件":
            return tr("正在处理文件", "Processing files", "ファイルを処理中")
        case "正在处理系统数据":
            return tr("正在处理系统数据", "Processing system data", "システムデータを処理中")
        case "正在处理内容":
            return tr("正在处理内容", "Processing content", "コンテンツを処理中")
        case "正在执行":
            return tr("正在执行", "Executing", "実行中")
        default:
            if detail.hasPrefix("正在执行") {
                let target = String(detail.dropFirst("正在执行".count))
                if !target.isEmpty {
                    return tr(detail, "Executing \(target)", "\(target)を実行中")
                }
            }
            return detail
        }
    }

    var availableModels: [ModelDescriptor] {
        catalog.availableModels
    }

    // MARK: - Coordinator Convenience (Phase 3c)

    /// Model is loaded and ready to accept generation requests.
    /// Replaces UI reads of `inference.isLoaded` — driven by coordinator's
    /// validated state machine rather than raw inference-layer booleans.
    var isModelReady: Bool {
        coordinator.sessionState.canGenerate
    }

    /// Model weights/session are loaded. This remains true while a generation
    /// is running, unlike `isModelReady` which means "can accept a new request".
    var isModelLoaded: Bool {
        switch coordinator.sessionState {
        case .ready, .generating:
            return true
        default:
            return false
        }
    }

    /// A generation is in progress (coordinator has an active transaction).
    /// Replaces UI reads of `inference.isGenerating`.
    var isModelGenerating: Bool {
        coordinator.sessionState.isGenerating
    }

    // MARK: - UI Status Bridge
    //
    // UI 通过这几个 wrapper 读/写状态消息和触发 KV reset, 不再直接碰 inference
    // 协议. Plan §3.1 想要的"单向数据流"在这里兑现 —— UI 只透过 AgentEngine
    // 接口操作运行时, AgentEngine 自己路由到 inference/coordinator。

    /// 当前底层后端的状态消息 (用于 UI 显示 "加载中" / "推理中" 之类的提示文案)。
    var statusMessage: String {
        inference.statusMessage
    }

    /// 设置状态消息文案。供 UI 在用户操作 (e.g. 取消下载) 时给出即时反馈。
    func setStatusMessage(_ message: String) {
        inference.statusMessage = message
    }

    /// 重置 KV session — 用户主动 (e.g. ContentView 长按重置) 触发的清理入口。
    /// 内部转发到 inference。
    func resetKVSession() async {
        await inference.resetKVSession()
    }

    // MARK: - Init

    init(
        inference: InferenceService? = nil,
        catalog: ModelCatalog? = nil,
        installer: ModelInstaller? = nil,
        lan: LANConnectionManager? = nil,
        sessionStore: ChatSessionStore? = nil,
        skillRegistry: SkillRegistry? = nil,
        userDefaults: UserDefaults = .standard
    ) {
        self.userDefaults = userDefaults
        self.config = ModelConfig(userDefaults: userDefaults)
        self.skillRegistry = skillRegistry ?? SkillRegistry(userDefaults: userDefaults)
        // LiteRT 是 iOS-only (xcframework 没有 macOS slice)。Mac harness / CLI
        // 编译时 LiteRTLMSwift 不在作用域, 相应的 LiteRTCatalog / LiteRTBackend /
        // LiteRTModelStore 也被 SwiftPM target 配置 exclude。
        //
        // iOS 分支: 默认 fallback 创建 LiteRT 实例 (历史行为不变)。
        // 非 iOS 分支: 要求调用方必须显式注入 catalog/installer/inference,
        //              CLI 本来就总是注入, 不受影响。
        #if canImport(PhoneClawEngine)
        let resolvedCatalog: ModelCatalog = catalog ?? LiteRTCatalog()
        let resolvedInstaller: ModelInstaller = installer ?? LiteRTModelStore()
        #else
        guard let resolvedCatalog = catalog,
              let resolvedInstaller = installer else {
            fatalError("AgentEngine: non-LiteRT build requires explicit catalog + installer injection")
        }
        #endif
        self.catalog = resolvedCatalog
        self.installer = resolvedInstaller
        self.legacyContextBudgetPlanner = LegacyBudgetPlanner()
        self.hotfixContextBudgetPlanner = HotfixBudgetPlanner()
        self.toolResultCanonicalizer = LegacyToolCanonicalizer()
        let lan = lan ?? LANConnectionManager()
        self.lan = lan

        if let inference {
            self.inference = inference
        } else {
            #if canImport(PhoneClawEngine)
            let liteRT = LiteRTBackend(
                modelPathResolver: { modelID in
                    guard let desc = resolvedCatalog.availableModels.first(where: { $0.id == modelID }) else { return nil }
                    return resolvedInstaller.artifactPath(for: desc)
                },
                onModelLoaded: { [weak resolvedCatalog] modelID in
                    if let cat = resolvedCatalog,
                       let desc = cat.availableModels.first(where: { $0.id == modelID }) {
                        cat.markLoaded(desc)
                    }
                },
                onModelUnloaded: { [weak resolvedCatalog] in
                    resolvedCatalog?.markUnloaded()
                }
            )

            // MiniCPM-V backend: bundleResolver 从 descriptor.companionFiles 找
            // 真实文件名 (按 CompanionRole 查), 不再硬编码命名约定。
            let miniCPMV = MiniCPMVBackend(
                bundleResolver: { modelID in
                    guard let desc = resolvedCatalog.availableModels.first(where: { $0.id == modelID }),
                          desc.artifactKind == .ggufBundle,
                          let llmPath = resolvedInstaller.artifactPath(for: desc) else {
                        return nil
                    }
                    let baseDir = llmPath.deletingLastPathComponent()

                    guard let mmprojCompanion = desc.companionFiles.first(where: { $0.role == .multimodalProjector }) else {
                        return nil
                    }
                    let mmprojCanonicalPath = baseDir.appendingPathComponent(mmprojCompanion.localResourceName)

                    // Backward compat: legacy sideload name vs canonical OBS name.
                    let mmprojLegacyPath = baseDir.appendingPathComponent("MiniCPM-V-4_6-mmproj-f16.gguf")
                    let mmprojPath: URL
                    if FileManager.default.fileExists(atPath: mmprojCanonicalPath.path) {
                        mmprojPath = mmprojCanonicalPath
                    } else if FileManager.default.fileExists(atPath: mmprojLegacyPath.path) {
                        mmprojPath = mmprojLegacyPath
                    } else {
                        return nil
                    }

                    let resolvedCoreml: URL? = desc.companionFiles
                        .first(where: { $0.role == .coreMLVisionEncoder })
                        .map { baseDir.appendingPathComponent($0.localResourceName) }
                        .flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil }

                    return MTMDPathBundle(
                        modelPath: llmPath,
                        mmprojPath: mmprojPath,
                        coremlPath: resolvedCoreml
                    )
                },
                onModelLoaded: { [weak resolvedCatalog] modelID in
                    if let cat = resolvedCatalog,
                       let desc = cat.availableModels.first(where: { $0.id == modelID }) {
                        cat.markLoaded(desc)
                    }
                },
                onModelUnloaded: { [weak resolvedCatalog] in
                    resolvedCatalog?.markUnloaded()
                }
            )

            let remote = RemoteInferenceService()
            remote.endpointResolver = { [lan] modelID in await lan.resolveRemoteModel(modelID) }
            let foundationModels: (any InferenceService)?
            #if canImport(FoundationModels, _version: 2.0) && canImport(CoreAI)
            if #available(iOS 27.0, macOS 27.0, *) {
                foundationModels = FoundationModelsInferenceService()
            } else {
                foundationModels = nil
            }
            #else
            foundationModels = nil
            #endif
            self.inference = BackendDispatcher(
                liteRT: liteRT,
                miniCPMV: miniCPMV,
                remote: remote,
                foundationModels: foundationModels,
                catalog: resolvedCatalog,
                modelLookup: { modelID in
                    resolvedCatalog.availableModels.first(where: { $0.id == modelID })
                }
            )
            #else
            fatalError("AgentEngine: non-LiteRT build requires explicit inference injection")
            #endif
        }

        self.coordinator = ModelRuntimeCoordinator(
            inference: self.inference,
            installer: resolvedInstaller,
            requiresLocalArtifact: { modelID in
                resolvedCatalog.availableModels.first(where: { $0.id == modelID })?.requiresLocalArtifact
                    ?? !modelID.hasPrefix("remote::")
            }
        )
        self.sessionStore = sessionStore ?? ChatSessionStore()

        self.coordinator.backgroundExecutionExemption = {
            LiveLandBackgroundContinuation.shared.isGPUContinuationActive
        }
        let engineInference = self.inference
        LiveLandBackgroundContinuation.shared.onExpiration = { [weak self, engineInference] in
            // 第一时间在当前回调线程向底层 C/C++ 推理引擎发出取消信号，随后异步等待生成事务排空与本地 Metal GPU 卸载完成后再交回 setTaskCompleted。
            engineInference.cancel()
            guard let self else { return }
            await self.coordinator.cancelAndUnloadForBackgroundExpiration()
        }

        loadSkillEntries()
    }

    /// 把所有已绑定 Mac 的远程模型刷进 catalog (UI 配对后 / 启动后调用)。
    func refreshRemoteModels(autoReload: Bool = true) async {
        var all: [ModelDescriptor] = []
        var modelsByMacID: [String: [ModelDescriptor]] = [:]
        for binding in lan.bindings.all() {
            let models = await lan.remoteModels(for: binding)
            modelsByMacID[binding.macID] = models
            all += models
        }
        catalog.setRemoteModels(all)
        guard config.selectedModelID.hasPrefix("remote::"),
              !all.contains(where: { $0.id == config.selectedModelID }) else {
            return
        }

        let replacement: ModelDescriptor?
        if let selectedMacID = remoteMacID(from: config.selectedModelID),
           lan.bindings.binding(macID: selectedMacID) != nil {
            // 已绑定目标 Mac 仍在线但不再提供原模型 → 仅切到同机替代模型；
            // 若目标 Mac 暂时离线（返回空列表），绝不静默切到另一台 Mac 并覆写用户偏好。
            replacement = modelsByMacID[selectedMacID]?.first
        } else {
            // 目标 Mac 已解除绑定 → 允许回退到其他仍在线的已绑定 Mac 模型。
            replacement = all.first
        }

        if let replacement {
            config.selectedModelID = replacement.id
            _ = catalog.select(modelID: replacement.id)
            if autoReload {
                reloadModel()
            }
        }
    }
}
