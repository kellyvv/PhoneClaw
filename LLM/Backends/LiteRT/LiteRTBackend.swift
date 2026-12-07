import Foundation
import CoreImage
import PhoneClawCore
import PhoneClawEngine
#if canImport(UIKit)
import UIKit
#endif

// MARK: - LiteRT Backend
//
// InferenceService conformer，内部持有 LiteRTLMEngine。
// CPU-only，无 GPU 分支。
//
// 推理路径:
//   - Chat 纯文本: persistent session + 增量 delta → KV cache 复用
//   - 单次多模态 (图/音): Conversation API → multimodal()
//   - Live: persistent multimodal conversation（文本/图像共用一份 KV cache）
//
// KV cache 复用: 模型加载后 openSession()，后续 generate() 只传增量 delta，
// KV cache 保留之前轮次的 context，TTFT 从 ~15-20s 降至 ~1-2s。
//
// 模型管理 (load/unload/select) 在这里实现。
// 资产管理 (download/install/path) 在 LiteRTModelStore 里。

@Observable
final class LiteRTBackend: InferenceService {

    // MARK: - State

    private(set) var isLoaded = false
    private(set) var isLoading = false
    private(set) var isGenerating = false
    var statusMessage = tr("等待加载模型...", "Waiting to load model...", "モデルの読み込みを待機中...")
    private(set) var stats = InferenceStats()
    var isLiveSessionActive: Bool { liveModeActive }
    /// 严格反映当前已驻留内存或正在加载/多模态升级中的底层引擎是否占用本地 Metal GPU，消除多模态懒升级重载期后台到期漏拆真空。
    var usesMetalGPU: Bool {
        (isLoaded && (loadedBackend == "gpu" || loadedVisionBackend == "gpu"))
            || isInFlightLoadUsingMetalGPU()
    }

    // MARK: - Sampling Config

    var samplingTopK: Int = 40
    var samplingTopP: Float = 0.95
    var samplingTemperature: Float = 1.0
    var maxOutputTokens: Int = 8192

    // MARK: - Engine Mode (Lazy Multimodal Loading)

    /// 控制底层 LiteRTLMEngine 加载哪些 encoder.
    ///
    /// - `textOnly`: `visionBackend: nil, audioBackend: nil`.
    ///   SigLIP 视觉 encoder + USM 音频 encoder + 各自的 XNNPack cache
    ///   **都不进内存**. 省 ~800 MB pinned memory, 纯 chat 场景的默认.
    ///
    /// - `multimodal`: `visionBackend: "gpu", audioBackend: "cpu"`.
    ///   vision / audio encoder 常驻内存, 能直接跑 `generateMultimodal` / Live.
    ///
    /// 切换模式需要完整 unload + reload 引擎, 成本 ~6-7s (跟首次 load 一样).
    /// 当前策略是 **sticky**: 首次多模态请求自动升级到 `multimodal`, 之后保持,
    /// 直到外部显式调用 `revertToTextOnly()` 或切模型.
    enum EngineMode: Equatable {
        case textOnly
        case multimodal
    }

    /// 当前 engine 的加载模式. 默认 textOnly.
    private(set) var currentEngineMode: EngineMode = .textOnly

    /// 用户选择的推理 backend (`"gpu"` / `"cpu"`), 默认 cpu.
    /// 通过 `setPreferredBackend(_:)` 更新 (ConfigurationsView 挂 UI).
    /// load() 时读取这个值构造 LiteRTLMEngine.
    /// 默认 CPU: Sideloadly 免费签名 App 内存上限较低, GPU + E4B 会 OOM.
    private(set) var preferredBackend: String = "cpu"

    /// Gemma 4 MTP speculative decoding 开关. 默认 false.
    /// 通过 `setEnableSpeculativeDecoding(_:)` 更新, load() 时透传给
    /// LiteRTLMEngine。开启后 drafter 占 ~300-400 MB pinned RAM。
    /// 当前 V1 sampler 仅 sequence_size=1 路径正确, sequence_size>1 时会
    /// 跑诊断 dump (一次性) 帮助定位 layout, 然后回退到单 position argmax
    /// (verifier 输出会乱)。等 V2 sampler 修。
    private(set) var enableSpeculativeDecoding: Bool = false

    // MARK: - Internal

    private var engine: LiteRTLMEngine?
    private var loadedModelID: String?
    private var loadedBackend: String?
    private var loadedVisionBackend: String?
    private var cancelled = false
    private var runtimePoisonedReason: String?
    private let loadLifecycleLock = NSLock()
    private var isLoadInFlight = false
    private var inFlightLoadUsesMetalGPU = false
    private var unloadRequestedDuringLoad = false
    private var liveSessionEpoch: UInt64 = 0
    private var activeLoadWaiters: [CheckedContinuation<Void, Never>] = []

    nonisolated private func tryBeginLoadLifecycle(usesMetalGPU: Bool) -> Bool {
        loadLifecycleLock.lock()
        defer { loadLifecycleLock.unlock() }
        guard !isLoadInFlight else { return false }
        isLoadInFlight = true
        inFlightLoadUsesMetalGPU = usesMetalGPU
        unloadRequestedDuringLoad = false
        return true
    }

    nonisolated private func updateInFlightLoadUsesMetalGPU(_ usesMetalGPU: Bool) {
        loadLifecycleLock.lock()
        if isLoadInFlight {
            inFlightLoadUsesMetalGPU = usesMetalGPU
        }
        loadLifecycleLock.unlock()
    }

    nonisolated private func isInFlightLoadUsingMetalGPU() -> Bool {
        loadLifecycleLock.lock()
        defer { loadLifecycleLock.unlock() }
        return isLoadInFlight && inFlightLoadUsesMetalGPU
    }

    nonisolated private func requestUnloadDuringLoadIfActive() {
        loadLifecycleLock.lock()
        if isLoadInFlight {
            unloadRequestedDuringLoad = true
        }
        loadLifecycleLock.unlock()
    }

    nonisolated private func isUnloadRequestedDuringLoad() -> Bool {
        loadLifecycleLock.lock()
        defer { loadLifecycleLock.unlock() }
        return unloadRequestedDuringLoad
    }

    @discardableResult
    nonisolated private func bumpLiveSessionEpoch() -> UInt64 {
        loadLifecycleLock.lock()
        defer { loadLifecycleLock.unlock() }
        liveSessionEpoch &+= 1
        return liveSessionEpoch
    }

    nonisolated private func currentLiveSessionEpoch() -> UInt64 {
        loadLifecycleLock.lock()
        defer { loadLifecycleLock.unlock() }
        return liveSessionEpoch
    }

    nonisolated private func finishLoadAndTakeWaiters() -> [CheckedContinuation<Void, Never>] {
        loadLifecycleLock.lock()
        defer { loadLifecycleLock.unlock() }
        isLoadInFlight = false
        inFlightLoadUsesMetalGPU = false
        unloadRequestedDuringLoad = false
        let waiters = activeLoadWaiters
        activeLoadWaiters.removeAll()
        return waiters
    }

    private func waitIfLoadingDuringUnload() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            loadLifecycleLock.lock()
            if isLoadInFlight {
                unloadRequestedDuringLoad = true
                cancelled = true
                activeLoadWaiters.append(continuation)
                loadLifecycleLock.unlock()
            } else {
                loadLifecycleLock.unlock()
                continuation.resume()
            }
        }
    }

    @MainActor
    private func isBackgroundMetalGPUAllowedNow() -> Bool {
        #if canImport(UIKit)
        guard UIApplication.shared.applicationState == .background else {
            return true
        }
        return LiveLandBackgroundContinuation.shared.isGPUContinuationActive
            || liveModeActive
            || BackgroundVoiceActivityRegistry.shared.hasActiveBackgroundGPUVoiceSession
        #else
        return true
        #endif
    }

    // MARK: - KV Cache Session State
    /// persistent session 是否已打开
    private(set) var kvSessionActive = false
    /// session 是否已有 context (已发过至少一次 input)
    /// 用于判断 delta vs 全量: session 有 context → 发 delta, 否则全量.
    private(set) var sessionHasContext = false
    /// LiteRT 单会话下，探针会占用并破坏主对话 KV，结束时须重置。
    var probeSharesPrimaryKVSession: Bool { true }
    /// 上一轮 model 输出 (用于拼 delta)。空 = 首轮。
    private(set) var lastModelOutput: String = ""
    /// Live 模式是否正在使用 persistent multimodal conversation。
    private(set) var liveModeActive = false
    private var liveSystemPrompt: String?
    /// 最近一轮 Session benchmark 里的 prefill token 数。
    private(set) var lastKVPrefillTokens: Int = 0
    /// text -> multimodal 后是否等待下次 text 生成时 lazy reopen text session。
    private var pendingTextSessionRestore = false
    /// 当前 multimodal turn 是否由 AgentEngine 的 session-group 编排接管。
    private var sessionGroupManagedMultimodal = false

    /// 模型文件路径解析 — 由外部 (ModelInstaller) 提供
    private let modelPathResolver: (String) -> URL?

    /// 加载成功后回调 (modelID) — 让 catalog 同步 loadedModel
    let onModelLoaded: ((String) -> Void)?
    /// 卸载后回调 — 让 catalog 清 loadedModel
    let onModelUnloaded: (() -> Void)?

    // MARK: - Init

    /// - Parameter modelPathResolver: 给定 modelID 返回 .litertlm 文件的 URL (nil = 未安装)
    init(
        modelPathResolver: @escaping (String) -> URL?,
        onModelLoaded: ((String) -> Void)? = nil,
        onModelUnloaded: (() -> Void)? = nil
    ) {
        self.modelPathResolver = modelPathResolver
        self.onModelLoaded = onModelLoaded
        self.onModelUnloaded = onModelUnloaded
        self.stats.backend = "litert-\(preferredBackend)"
    }

    /// 更新用户的推理 backend 偏好 ("gpu" / "cpu").
    /// **不会**立即 reload engine — 调用方在切换后需要显式 unload + load 来生效
    /// (通常通过 `AgentEngine.reloadModel()`).
    func setPreferredBackend(_ backend: String) {
        guard backend == "gpu" || backend == "cpu" else {
            PCLog.debug("[LiteRT] Ignoring invalid backend preference: \(backend)")
            return
        }
        guard self.preferredBackend != backend else { return }
        self.preferredBackend = backend
        self.stats.backend = "litert-\(backend)"
        PCLog.debug("[LiteRT] Preferred backend set to \(backend) (takes effect on next load)")
    }

    func setEnableSpeculativeDecoding(_ enabled: Bool) {
        guard self.enableSpeculativeDecoding != enabled else { return }
        self.enableSpeculativeDecoding = enabled
        PCLog.debug("[LiteRT] MTP speculative decoding \(enabled ? "enabled" : "disabled") (takes effect on next load)")
    }

    /// 便捷 init: 使用默认路径 (Documents/models/<fileName>)
    convenience init() {
        self.init { modelID in
            guard let descriptor = ModelDescriptor.allModels.first(where: { $0.id == modelID }) else {
                return nil
            }
            let modelsDir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
                .appendingPathComponent("models", isDirectory: true)
            let path = modelsDir.appendingPathComponent(descriptor.fileName)
            return FileManager.default.fileExists(atPath: path.path) ? path : nil
        }
    }

    private static func promptRequiresFreshKVSession(_ prompt: String) -> Bool {
        prompt.hasPrefix("<|turn>system\n")
    }

    // MARK: - InferenceService: Lifecycle

    func load(modelID: String) async throws {
        try await load(modelID: modelID, mode: .textOnly)
    }

    /// 加载指定模型, 可选择 engine mode (textOnly / multimodal).
    /// - 如果同一模型 + 同一 mode 已加载: no-op.
    /// - 如果同一模型但 mode 不同: unload + reload (~6-7s).
    /// - 如果不同模型: unload + reload.
    func load(modelID: String, mode: EngineMode, skipMemoryPreflight: Bool = false) async throws {
        if let error = runtimeAbandonedError() {
            statusMessage = error.localizedDescription
            throw error
        }
        if !isLoading, isLoaded, loadedModelID == modelID, currentEngineMode == mode { return }
        let wasHoldingMetalGPU = isLoaded && (loadedBackend == "gpu" || loadedVisionBackend == "gpu")
        guard !isLoading,
              tryBeginLoadLifecycle(usesMetalGPU: wasHoldingMetalGPU) else {
            throw CoordinatorError.invalidStateTransition("LiteRT model load is already in progress")
        }
        defer {
            let waiters = finishLoadAndTakeWaiters()
            for waiter in waiters {
                waiter.resume()
            }
        }

        // 已加载同一模型 **且** 同一 mode — no-op
        if isLoaded, loadedModelID == modelID, currentEngineMode == mode { return }

        if !skipMemoryPreflight,
           let descriptor = ModelDescriptor.allModels.first(where: { $0.id == modelID }) {
            let currentDescriptor = loadedModelID.flatMap { currentID in
                ModelDescriptor.allModels.first(where: { $0.id == currentID })
            }
            try RuntimeMemoryAdmission.preflight(
                model: descriptor,
                context: mode == .multimodal ? .loadMultimodal : .loadText,
                currentlyLoadedModel: currentDescriptor
            )
        }

        // 如果已加载 (不同模型 或 不同 mode), 在同一加载生命周期锁内同步销毁旧引擎，
        // 保持 inFlightLoadUsesMetalGPU 全程生效无真空期，且不误置 unloadRequestedDuringLoad。
        if isLoaded {
            teardownLoadedEngineForReload()
            updateInFlightLoadUsesMetalGPU(false)
            // 仅检查本轮加载周期内受锁保护的卸载/取消请求，严禁错读历史生成遗留的 cancelled 标志。
            if isUnloadRequestedDuringLoad() {
                statusMessage = tr("等待加载模型...", "Waiting to load model...", "モデルの読み込みを待機中...")
                throw CancellationError()
            }
        }

        guard let modelPath = modelPathResolver(modelID) else {
            let descriptor = ModelDescriptor.allModels.first { $0.id == modelID }
            let name = descriptor?.displayName ?? modelID
            statusMessage = tr(
                "请先在配置中下载 \(name) 模型",
                "Please download the \(name) model in Configuration first.",
                "先に設定で \(name) モデルをダウンロードしてください。"
            )
            throw ModelBackendError.modelFileMissing(name)
        }

        isLoading = true
        statusMessage = mode == .multimodal
            ? tr("正在加载多模态模型...", "Loading multimodal model...", "マルチモーダルモデルを読み込み中...")
            : tr("正在加载模型...", "Loading model...", "モデルを読み込み中...")
        cancelled = false

        let loadStart = CFAbsoluteTimeGetCurrent()

        do {
            let allowMetalGPU = await MainActor.run { self.isBackgroundMetalGPUAllowedNow() }
            let targetBackend = preferredBackend
            if targetBackend == "gpu" && !allowMetalGPU {
                throw CoordinatorError.backgroundGPUExecutionDisallowed
            }

            let maxKVTokens: Int = 4096
            let (visionBackend, audioBackend): (String?, String?) = {
                switch mode {
                case .textOnly:
                    return (nil, nil)
                case .multimodal:
                    // 若当前处于后台且无合法后台 GPU 豁免（如灵动岛失权降级为 CPU），
                    // 视觉编码器严禁硬编码走 "gpu"，回退为 "cpu" 以避免后台 Metal 编译违规被系统强杀。
                    let selectedVision = (targetBackend == "cpu" && !allowMetalGPU) ? "cpu" : "gpu"
                    return (selectedVision, "cpu")
                }
            }()
            updateInFlightLoadUsesMetalGPU(targetBackend == "gpu" || visionBackend == "gpu")

            let useSpeculativeDecoding = enableSpeculativeDecoding && mode == .textOnly
            let backendLabel = "litert-\(targetBackend)\(useSpeculativeDecoding ? "+mtp" : "")"
            PCLog.debug("[LiteRT] Loading model=\(modelID) backend=\(targetBackend) vision=\(visionBackend ?? "nil") mode=\(mode) mtp=\(useSpeculativeDecoding ? "on" : "off")")
            let newEngine = LiteRTLMEngine(
                modelPath: modelPath,
                backend: targetBackend,
                visionBackend: visionBackend,
                audioBackend: audioBackend,
                maxTokens: maxKVTokens,
                enableBenchmark: false,
                enableSpeculativeDecoding: useSpeculativeDecoding
            )
            try await newEngine.load()

            if isUnloadRequestedDuringLoad() || cancelled {
                newEngine.destroySynchronously()
                isLoading = false
                isLoaded = false
                throw CancellationError()
            }

            if (targetBackend == "gpu" || visionBackend == "gpu"),
               !(await MainActor.run { self.isBackgroundMetalGPUAllowedNow() }) {
                newEngine.destroySynchronously()
                isLoading = false
                isLoaded = false
                throw CoordinatorError.backgroundGPUExecutionDisallowed
            }

            // 在局部变量 newEngine 上完整完成持久化会话开启后再暴露给 self.engine 并翻转 isLoading，
            // 严禁在 openSession 异步挂起前提前置 isLoading = false 导致并发 unloadAsync 穿透把死引擎标记为就绪。
            try await newEngine.openSession(
                temperature: self.samplingTemperature,
                maxTokens: Int(self.maxOutputTokens)
            )
            if isUnloadRequestedDuringLoad() || cancelled {
                newEngine.destroySynchronously()
                self.isLoading = false
                self.isLoaded = false
                self.kvSessionActive = false
                throw CancellationError()
            }
            if (targetBackend == "gpu" || visionBackend == "gpu"),
               !(await MainActor.run { self.isBackgroundMetalGPUAllowedNow() }) {
                newEngine.destroySynchronously()
                self.isLoading = false
                self.isLoaded = false
                self.kvSessionActive = false
                throw CoordinatorError.backgroundGPUExecutionDisallowed
            }

            self.engine = newEngine
            self.loadedModelID = modelID
            self.loadedBackend = targetBackend
            self.loadedVisionBackend = visionBackend
            self.currentEngineMode = mode
            self.kvSessionActive = true
            self.isLoaded = true
            self.isLoading = false
            self.lastModelOutput = ""
            self.lastKVPrefillTokens = 0
            self.pendingTextSessionRestore = false
            self.sessionGroupManagedMultimodal = false
            PCLog.debug("[LiteRT] Persistent session opened for KV cache reuse (mode=\(mode))")

            let elapsed = (CFAbsoluteTimeGetCurrent() - loadStart) * 1000
            self.stats.loadTimeMs = elapsed
            self.stats.backend = backendLabel

            let descriptor = ModelDescriptor.allModels.first { $0.id == modelID }
            statusMessage = tr(
                "已加载 \(descriptor?.displayName ?? modelID)",
                "Loaded \(descriptor?.displayName ?? modelID)",
                "\(descriptor?.displayName ?? modelID) を読み込みました"
            )
            PCLog.modelLoaded(modelID: modelID, backend: backendLabel, loadMs: elapsed)
            onModelLoaded?(modelID)
        } catch {
            isLoading = false
            isLoaded = false
            if error is CancellationError || (error as? CoordinatorError) == .backgroundGPUExecutionDisallowed {
                statusMessage = tr("等待加载模型...", "Waiting to load model...", "モデルの読み込みを待機中...")
                throw error
            }

            let descriptor = ModelDescriptor.allModels.first { $0.id == modelID }
            let displayName = descriptor?.displayName ?? modelID
            PCLog.debug("[LiteRT] ❌ 加载 \(displayName) 失败: \(error.localizedDescription)")

            // 判断是否真的是文件问题 — 只有文件大小明显不对 (< 90% expectedFileSize)
            // 时才删除。GPU 引擎创建失败 (内存不足、Metal 初始化错误等) 不应该删除
            // 完好的模型文件, 否则用户切换 CPU↔GPU 失败后会被迫重新下载几 GB 模型。
            var shouldDeleteFile = false
            if let expected = descriptor?.expectedFileSize, expected > 0 {
                let attrs = try? FileManager.default.attributesOfItem(atPath: modelPath.path)
                let actualSize = (attrs?[.size] as? Int64) ?? 0
                if actualSize < expected * 9 / 10 {
                    shouldDeleteFile = true
                    PCLog.debug("[LiteRT] 文件大小异常 (\(actualSize)/\(expected)), 判定为损坏, 自动清理")
                }
            }

            if shouldDeleteFile {
                try? FileManager.default.removeItem(at: modelPath)
                PCLog.debug("[LiteRT] 已删除: \(modelPath.lastPathComponent)")
                NotificationCenter.default.post(
                    name: Notification.Name("LiteRTModelCorrupt"),
                    object: nil,
                    userInfo: ["modelID": modelID]
                )
                statusMessage = tr(
                    "❌ \(displayName) 文件损坏，请重新下载",
                    "❌ \(displayName) file is corrupt. Please download it again.",
                    "❌ \(displayName) のファイルが破損しています。もう一度ダウンロードしてください。"
                )
            } else {
                // 文件完好但引擎加载失败 — 可能是 GPU 不支持、内存不足等运行时问题,
                // 保留文件, 用户可以换回 CPU 或释放内存后重试。
                PCLog.debug("[LiteRT] 文件完好 (\(modelPath.lastPathComponent)), 保留不删除")
                let reason = error.localizedDescription
                if preferredBackend == "gpu" {
                    // GPU-specific guidance: the most common failure is Metal
                    // engine init failing due to memory or shader issues.
                    statusMessage = tr(
                        "❌ \(displayName) GPU 加载失败\nMetal 引擎初始化未成功，可能是设备内存不足。\n请切换到 CPU 模式重试。",
                        "❌ \(displayName) GPU load failed\nMetal engine init failed — likely insufficient memory.\nPlease switch to CPU mode.",
                        "❌ \(displayName) のGPU読み込みに失敗しました\nMetalエンジンの初期化に失敗しました。デバイスのメモリ不足の可能性があります。\nCPUモードに切り替えて再試行してください。"
                    )
                } else {
                    statusMessage = tr(
                        "❌ \(displayName) 加载失败: \(reason)\n模型文件已保留，可尝试切换到 CPU 重试。",
                        "❌ \(displayName) failed to load: \(reason)\nModel file kept. Try switching to CPU.",
                        "❌ \(displayName) の読み込みに失敗しました: \(reason)\nモデルファイルは保持されています。CPUに切り替えて再試行してください。"
                    )
                }
            }

            PCLog.modelLoadFailed(modelID: modelID, reason: error.localizedDescription)
            throw error
        }
    }

    /// Async unload — explicit completion semantics for Coordinator.switchBackend().
    /// 实际实现走同步路径 (`destroySynchronously()` 同步阻塞直到 C 层资源全释放),
    /// 但暴露 async 签名让 Coordinator 拿到明确的 "await unload 完成" 信号。
    /// 见 Docs/RUNTIME_ARCHITECTURE_PLAN.md §3.2 InferenceService 协议演进。
    func unloadAsync() async {
        await waitIfLoadingDuringUnload()
        unload()
    }

    func abandonActiveRuntime(reason: String) async {
        runtimePoisonedReason = reason
        cancelled = true
        _ = bumpLiveSessionEpoch()
        engine?.abandonAfterStuckGeneration(reason: reason)
        engine = nil
        resetStateAfterRuntimeAbandon(notifyCatalog: true)
        PCLog.debug("[LiteRT] Runtime isolated after stuck generation: \(reason)")
    }

    private func teardownLoadedEngineForReload() {
        _ = bumpLiveSessionEpoch()
        engine?.cancelSessionGeneration()
        engine?.cancelConversation()
        engine?.destroySynchronously()
        engine = nil

        kvSessionActive = false
        liveModeActive = false
        liveSystemPrompt = nil
        lastModelOutput = ""
        pendingTextSessionRestore = false
        sessionGroupManagedMultimodal = false
        currentEngineMode = .textOnly
        loadedModelID = nil
        loadedBackend = nil
        loadedVisionBackend = nil
        isLoaded = false
        isGenerating = false
        onModelUnloaded?()
        PCLog.modelUnloaded()
    }

    func unload() {
        if runtimePoisonedReason != nil {
            resetStateAfterRuntimeAbandon(notifyCatalog: false)
            PCLog.debug("[LiteRT] unload skipped because runtime is isolated")
            return
        }
        cancelled = true
        requestUnloadDuringLoadIfActive()
        teardownLoadedEngineForReload()
        statusMessage = tr("等待加载模型...", "Waiting to load model...", "モデルの読み込みを待機中...")
    }

    // MARK: - Engine Mode Switching (Lazy Multimodal Reload)

    /// 确保 engine 当前是 `target` mode. 如果当前 mode 不同, **unload + reload** (~6-7s).
    ///
    /// 副作用:
    /// - KV cache 丢失 (engine 重建). 调用方需要知道下一轮 text chat 会全量 prefill.
    /// - live / multimodal session 状态被清空.
    /// - `isGenerating` 会在 reload 期间短暂为 true.
    ///
    /// 典型调用点:
    /// - `generateMultimodal(...)` 开头 → `.multimodal`
    /// - `enterLiveMode(...)` 开头    → `.multimodal`
    /// - 外部 UI 主动调 `revertToTextOnly()` → `.textOnly` (省 800 MB)
    @MainActor
    func ensureEngineMode(_ target: EngineMode) async throws {
        if let error = runtimeAbandonedError() {
            throw error
        }
        guard isLoaded, let modelID = loadedModelID else {
            // 没加载模型, 无需切换 (下次 load 会按请求的 mode 走)
            return
        }
        guard currentEngineMode != target else { return }

        PCLog.debug("[LiteRT] Engine mode switch: \(currentEngineMode) → \(target) (reloading engine…)")
        let reloadStart = CFAbsoluteTimeGetCurrent()
        try await load(modelID: modelID, mode: target)
        let elapsed = (CFAbsoluteTimeGetCurrent() - reloadStart) * 1000
        PCLog.debug("[LiteRT] Engine mode switched to \(target) in \(Int(elapsed))ms")
    }

    /// 显式降级回 text-only. 省 ~800 MB pinned memory (SigLIP + USM encoder).
    /// 外部可以在"多模态对话结束 / 用户切回 chat"时调用.
    /// 如果当前已经是 textOnly, no-op.
    @MainActor
    func revertToTextOnly() async {
        do {
            try await ensureEngineMode(.textOnly)
        } catch {
            PCLog.debug("[LiteRT] revertToTextOnly failed: \(error.localizedDescription)")
        }
    }

    /// 重置 KV cache session (新对话 / 切换会话时调用)
    func resetKVSession() async {
        guard runtimePoisonedReason == nil else { return }
        guard let engine, isLoaded else { return }
        guard !liveModeActive else { return }
        engine.closeSession()
        kvSessionActive = false
        sessionHasContext = false
        lastModelOutput = ""
        lastKVPrefillTokens = 0
        pendingTextSessionRestore = false
        sessionGroupManagedMultimodal = false
        do {
            try await engine.openSession(
                temperature: samplingTemperature,
                maxTokens: Int(maxOutputTokens)
            )
            kvSessionActive = true
            PCLog.debug("[LiteRT] KV session reset")
        } catch {
            PCLog.debug("[LiteRT] KV session reset failed: \(error)")
        }
    }

    func enterLiveMode(systemPrompt: String?) async throws {
        if let error = runtimeAbandonedError() {
            throw error
        }
        // Lazy-reload to multimodal engine if still in text-only mode (~6-7s).
        // 首次进 Live 会触发. 后续 Live session 都用已加载的 multimodal engine.
        try await ensureEngineMode(.multimodal)

        // 原有逻辑完全不变: 重新 guard 一次, 拿到的是 (可能) reload 过的 engine.
        guard let engine, isLoaded else {
            throw ModelBackendError.modelNotLoaded
        }

        if liveModeActive {
            await exitLiveMode()
        }

        engine.closeConversation()
        if kvSessionActive {
            engine.closeSession()
        }

        kvSessionActive = false
        sessionHasContext = false
        lastModelOutput = ""
        pendingTextSessionRestore = false
        sessionGroupManagedMultimodal = false

        let targetLiveEpoch = bumpLiveSessionEpoch()
        PCLog.debug("[LiteRT] 📋 Live system prompt (\(systemPrompt?.count ?? 0) chars): \"\(systemPrompt?.prefix(200) ?? "nil")\"")
        try await engine.openConversation(
            systemMessage: systemPrompt,
            temperature: samplingTemperature,
            maxTokens: Int(maxOutputTokens)
        )
        // 若 openConversation 挂起期间被并发 exitLiveMode / unload / 新一轮 enterLiveMode 取代，立刻中止避免覆盖状态。
        guard currentLiveSessionEpoch() == targetLiveEpoch, isLoaded, self.engine === engine else {
            if isLoaded, self.engine === engine, !liveModeActive {
                engine.closeConversation()
                if kvSessionActive {
                    engine.closeSession()
                    invalidateKVSession()
                }
            }
            throw CancellationError()
        }
        liveSystemPrompt = systemPrompt
        liveModeActive = true
        PCLog.debug("[LiteRT] Persistent Live conversation opened")
    }

    func exitLiveMode() async {
        _ = bumpLiveSessionEpoch()
        liveSystemPrompt = nil
        guard let engine, isLoaded else {
            liveModeActive = false
            kvSessionActive = false
            sessionHasContext = false
            lastModelOutput = ""
            pendingTextSessionRestore = false
            sessionGroupManagedMultimodal = false
            return
        }

        if liveModeActive {
            engine.closeConversation()
        }
        liveModeActive = false
        kvSessionActive = false
        sessionHasContext = false
        lastModelOutput = ""
        pendingTextSessionRestore = false
        sessionGroupManagedMultimodal = false

        do {
            try await engine.openSession(
                temperature: samplingTemperature,
                maxTokens: Int(maxOutputTokens)
            )
            kvSessionActive = true
            PCLog.debug("[LiteRT] Persistent text session restored after Live")
        } catch {
            PCLog.debug("[LiteRT] Failed to restore text session after Live: \(error)")
        }
    }

    /// 标记 session 失效 (不操作引擎, 不阻塞 inferenceQueue).
    /// Live 退出时调用 — 此时 C API 可能仍在跑, 直接 closeSession 会死锁.
    /// 下次 generate() 检测到 !kvSessionActive 时自动重建.
    func invalidateKVSession() {
        kvSessionActive = false
        sessionHasContext = false
        lastModelOutput = ""
        pendingTextSessionRestore = false
        sessionGroupManagedMultimodal = false
    }

    func prepareForSessionGroupTransition(
        from previousGroup: SessionGroup?,
        to nextGroup: SessionGroup
    ) async {
        // live group 的进出由 enterLiveMode / exitLiveMode 独立处理。
        // hotfix 范围内的 session-group 编排只覆盖 text <-> multimodal。
        guard isLoaded, !liveModeActive else { return }

        switch (previousGroup, nextGroup) {
        case (_, .multimodal):
            sessionGroupManagedMultimodal = true
            if previousGroup == .text {
                pendingTextSessionRestore = true
            }
            if previousGroup == .text, kvSessionActive {
                engine?.closeSession()
                kvSessionActive = false
                sessionHasContext = false
                lastModelOutput = ""
                lastKVPrefillTokens = 0
                PCLog.debug("[LiteRT] Closed text session for multimodal group transition")
            }
        case (.multimodal, .text):
            if pendingTextSessionRestore {
                PCLog.debug("[LiteRT] Text session lazy reopen pending after multimodal")
            }
        default:
            break
        }
    }

    func cancel() {
        cancelled = true
        requestUnloadDuringLoadIfActive()
        guard runtimePoisonedReason == nil else { return }

        // 无条件向文本会话（含持久化与一次性 generateOneShot）及多模态对话（含持久化与一次性）发送取消信号：
        // 内部各自在会话锁内判空后纳秒级返回，确保即便通过 generateRaw / generateOneShot 调用亦不会被遗漏。
        engine?.cancelSessionGeneration()
        engine?.cancelConversation()
    }

    /// 恢复 persistent text session (multimodal 结束后调用).
    /// multimodalStreaming 内部会 close 自己创建的 conversation,
    /// 所以只需重新 openSession.
    private func restoreTextSession() async {
        guard let engine, isLoaded, !liveModeActive else { return }
        do {
            try await engine.openSession(
                temperature: samplingTemperature,
                maxTokens: Int(maxOutputTokens)
            )
            kvSessionActive = true
            pendingTextSessionRestore = false
            PCLog.debug("[LiteRT] Text session restored after multimodal")
        } catch {
            PCLog.debug("[LiteRT] Failed to restore text session: \(error)")
            // 下次 generate() 检测到 !kvSessionActive 会自动重建
        }
    }

    // MARK: - InferenceService: Text Generation

    func generate(prompt: String) -> AsyncThrowingStream<String, Error> {
        if let error = runtimeAbandonedError() {
            return AsyncThrowingStream { $0.finish(throwing: error) }
        }
        guard let engine, isLoaded else {
            return AsyncThrowingStream { $0.finish(throwing: ModelBackendError.modelNotLoaded) }
        }
        guard !liveModeActive else {
            return AsyncThrowingStream {
                $0.finish(throwing: LiteRTLMError.inferenceFailure("Live mode is active; use generateLive(...)"))
            }
        }

        isGenerating = true
        cancelled = false
        let startTime = CFAbsoluteTimeGetCurrent()

        return AsyncThrowingStream { [weak self] continuation in
            Task { [weak self] in
                guard let self else {
                    continuation.finish()
                    return
                }

                var tokenCount = 0
                var firstTokenTime: Double?
                var modelOutput = ""
                var streamError: Error?
                var memoryAbortError: LiteRTMemoryGuardError?

                do {
                    if self.pendingTextSessionRestore {
                        PCLog.debug("[LiteRT] Lazy reopening text session after multimodal group transition")
                    }

                    if self.pendingTextSessionRestore || !self.kvSessionActive {
                        await self.resetKVSession()
                    } else if self.sessionHasContext,
                              Self.promptRequiresFreshKVSession(prompt) {
                        PCLog.debug("[LiteRT] Full prompt with active KV session detected — resetting session before generation")
                        await self.resetKVSession()
                    }

                    let stream: AsyncThrowingStream<String, Error>
                    if self.kvSessionActive {
                        // Persistent session: prompt 是增量 delta，KV cache 复用
                        // 如果 prompt 是完整 system/history prompt，上面已经先重置 session，
                        // 避免把 full prompt 继续堆进旧 KV cache 造成 token 上限立刻耗尽。
                        stream = engine.sessionGenerateStreaming(input: prompt)
                        await MainActor.run { self.sessionHasContext = true }
                    } else {
                        // Fallback: one-shot (无 session)
                        stream = engine.generateStreaming(
                            prompt: prompt,
                            temperature: self.samplingTemperature,
                            maxTokens: self.maxOutputTokens
                        )
                    }

                    let headroomFloor = self.currentHeadroomFloorMB
                    for try await token in stream {
                        if self.cancelled { continue }
                        tokenCount += 1
                        if firstTokenTime == nil {
                            firstTokenTime = (CFAbsoluteTimeGetCurrent() - startTime) * 1000
                        }
                        modelOutput += token
                        continuation.yield(token)

                        if tokenCount % 32 == 0 {
                            let currentHeadroom = MemoryStats.headroomMB
                            if currentHeadroom < headroomFloor {
                                PCLog.debug("[MEM] ⚠️ LiteRT text headroom \(currentHeadroom) MB < floor \(headroomFloor) MB at chunk \(tokenCount), draining stream after cancel")
                                memoryAbortError = .headroomExhausted(availableMB: currentHeadroom, floorMB: headroomFloor)
                                self.cancel()
                                continue
                            }
                        }
                    }
                    streamError = nil
                } catch {
                    streamError = error
                }

                streamError = LiteRTMemoryGuardError.resolveStreamTerminalError(
                    streamError: streamError,
                    memoryAbortError: memoryAbortError
                )
                if memoryAbortError != nil, self.kvSessionActive {
                    engine.closeSession()
                    self.invalidateKVSession()
                }

                // 先翻转 isGenerating=false, 再 finish() 通知消费方.
                // AgentEngine 的 onComplete 在 finish 后同步 set isProcessing=false,
                // 如果 isGenerating 还是 true, 会出现 (!isProcessing, isGenerating) 的
                // 不一致中间态, UI 上的 "发送/停止" 按钮就会多滞留 ~百毫秒的 red state.
                let finalOutput = modelOutput
                let finalFirstTokenTime = firstTokenTime
                let finalTokenCount = tokenCount
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    self.lastModelOutput = finalOutput
                    self.lastKVPrefillTokens = engine.lastSessionBenchmarkSnapshot?.prefillTokenCounts.last ?? 0
                    self.isGenerating = false
                    if let ttft = finalFirstTokenTime {
                        self.stats.ttftMs = ttft
                    }
                    self.stats.totalChunks = finalTokenCount
                    let elapsed = CFAbsoluteTimeGetCurrent() - startTime
                    if elapsed > 0, finalTokenCount > 0 {
                        self.stats.chunksPerSec = Double(finalTokenCount) / elapsed
                    }
                    PCLog.perf(
                        ttftMs: Int(self.stats.ttftMs),
                        chunks: finalTokenCount,
                        chunksPerSec: self.stats.chunksPerSec,
                        headroomMB: MemoryStats.headroomMB
                    )
                }

                if let streamError {
                    continuation.finish(throwing: streamError)
                } else {
                    continuation.finish()
                }
            }
        }
    }

    // MARK: - InferenceService: Multimodal Generation

    /// 外部入口: 先 lazy-reload 到 multimodal engine (如需), 再委托给原有实现.
    ///
    /// 首次调用触发 engine unload + reload (~6-7s) 以加载 vision/audio encoder;
    /// 之后保持 multimodal mode (sticky), 直到外部显式 `revertToTextOnly()`.
    /// 原有多模态逻辑在 `_generateMultimodalUnchecked(...)` 里**完全不动**.
    func generateMultimodal(
        images: [CIImage],
        audios: [AudioInput],
        prompt: String,
        systemPrompt: String
    ) -> AsyncThrowingStream<String, Error> {
        cancelled = false
        return AsyncThrowingStream { [weak self] continuation in
            Task { [weak self] in
                guard let self else {
                    continuation.finish()
                    return
                }

                // 1. 确保 engine 在 multimodal mode (首次可能 reload 6-7s)
                do {
                    try await self.ensureEngineMode(.multimodal)
                } catch {
                    continuation.finish(throwing: error)
                    return
                }

                if self.cancelled || Task.isCancelled {
                    continuation.finish(throwing: CancellationError())
                    return
                }

                // 2. 委托给原有实现（不覆盖在 ensureEngineMode 切换窗口内可能刚到达的 cancelled 标记）
                let upstream = self._generateMultimodalUnchecked(
                    images: images,
                    audios: audios,
                    prompt: prompt,
                    systemPrompt: systemPrompt,
                    resetCancelledFlag: false
                )
                do {
                    for try await chunk in upstream {
                        continuation.yield(chunk)
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
        }
    }

    /// 原有多模态实现, 保持不变. 只改了方法名 (加 `_` 前缀 + Unchecked 后缀).
    /// 调用方必须先确保 engine 已在 multimodal mode, 否则 `engine.multimodalStreaming`
    /// 会因为 vision/audio encoder 没加载而失败.
    private func _generateMultimodalUnchecked(
        images: [CIImage],
        audios: [AudioInput],
        prompt: String,
        systemPrompt: String,
        resetCancelledFlag: Bool = true
    ) -> AsyncThrowingStream<String, Error> {
        if let error = runtimeAbandonedError() {
            return AsyncThrowingStream { $0.finish(throwing: error) }
        }
        guard let engine, isLoaded else {
            return AsyncThrowingStream { $0.finish(throwing: ModelBackendError.modelNotLoaded) }
        }
        if !resetCancelledFlag && cancelled {
            return AsyncThrowingStream { $0.finish(throwing: CancellationError()) }
        }

        let managedBySessionGroup = sessionGroupManagedMultimodal

        // LiteRT C API 同时只支持一个 session.
        // 当 AgentEngine 未启用 session-group 编排时，保持旧行为：
        // multimodalStreaming 内部会创建临时 conversation, 必须先关闭 persistent text session.
        if kvSessionActive {
            engine.closeSession()
            kvSessionActive = false
            sessionHasContext = false
            lastModelOutput = ""
            lastKVPrefillTokens = 0
            PCLog.debug("[LiteRT] Closed text session for multimodal inference")
        }

        isGenerating = true
        if resetCancelledFlag {
            cancelled = false
        }

        return AsyncThrowingStream { [weak self] continuation in
            Task { [weak self] in
                guard let self else {
                    continuation.finish()
                    return
                }

                var mmError: Error?
                var memoryAbortError: LiteRTMemoryGuardError?

                do {
                    // CIImage → JPEG Data
                    var imagesData: [Data] = []
                    for ciImage in images {
                        if let data = self.ciImageToJPEG(ciImage) {
                            imagesData.append(data)
                        }
                    }

                    // AudioInput → WAV Data (优先用原始文件字节，否则手动编码)
                    let audiosData = audios.map { audio -> Data in
                        if let raw = audio.rawFileData {
                            return raw
                        }
                        return audio.wavData
                    }

                    let fullPrompt = systemPrompt.isEmpty
                        ? prompt
                        : systemPrompt + "\n" + prompt

                    #if DEBUG
                    for (i, audio) in audios.enumerated() {
                        let isRaw = audio.rawFileData != nil
                        PCLog.debug("[LiteRT] audio[\(i)] source=\(isRaw ? "rawFile" : "pcmEncode") wavBytes=\(audiosData[i].count) dur=\(String(format: "%.2f", audio.sampleRate > 0 ? Double(max(audio.samples.count, audiosData[i].count / 2)) / audio.sampleRate : 0))s")
                    }
                    PCLog.debug("[LiteRT] images=\(imagesData.count) audios=\(audios.count) promptChars=\(fullPrompt.count) prompt=\"\(fullPrompt.prefix(120))\"")
                    #endif

                    // audio-only → engine.audio(format:.wav) 专用 API
                    // image / mixed → engine.multimodalStreaming

                    if imagesData.isEmpty, !audiosData.isEmpty {
                        let text = try await engine.audio(
                            audioData: audiosData[0],
                            prompt: fullPrompt,
                            format: .wav,
                            temperature: self.samplingTemperature,
                            maxTokens: Int(self.maxOutputTokens)
                        )
                        if !self.cancelled, !text.isEmpty {
                            continuation.yield(text)
                        }
                    } else {
                        let headroomFloor = self.currentHeadroomFloorMB
                        var chunkCount = 0
                        let stream = engine.multimodalStreaming(
                            audioData: audiosData,
                            imagesData: imagesData,
                            prompt: fullPrompt,
                            temperature: self.samplingTemperature,
                            maxTokens: self.maxOutputTokens
                        )
                        for try await chunk in stream {
                            if self.cancelled { continue }
                            chunkCount += 1
                            continuation.yield(chunk)

                            if chunkCount % 32 == 0 {
                                let currentHeadroom = MemoryStats.headroomMB
                                if currentHeadroom < headroomFloor {
                                    PCLog.debug("[MEM] ⚠️ LiteRT multimodal headroom \(currentHeadroom) MB < floor \(headroomFloor) MB at chunk \(chunkCount), draining stream after cancel")
                                    memoryAbortError = .headroomExhausted(availableMB: currentHeadroom, floorMB: headroomFloor)
                                    self.cancel()
                                    continue
                                }
                            }
                        }
                    }
                    mmError = nil
                } catch {
                    mmError = error
                }

                mmError = LiteRTMemoryGuardError.resolveStreamTerminalError(
                    streamError: mmError,
                    memoryAbortError: memoryAbortError
                )

                // 翻转 isGenerating BEFORE finish() — 跟 text 路径对齐, 避免 onComplete 误判为仍在生成.
                await MainActor.run { [weak self] in
                    self?.isGenerating = false
                    self?.sessionGroupManagedMultimodal = false
                }

                if let mmError {
                    continuation.finish(throwing: mmError)
                } else {
                    continuation.finish()
                }

                // session-group 编排启用时，multimodal -> text 采用 lazy reopen：
                // 下一次 text generate 前再重开 persistent session。
                if !managedBySessionGroup {
                    await self.restoreTextSession()
                }
            }
        }
    }

    func generateLive(
        prompt: String,
        images: [CIImage],
        audios: [AudioInput]
    ) -> AsyncThrowingStream<String, Error> {
        if let error = runtimeAbandonedError() {
            return AsyncThrowingStream { $0.finish(throwing: error) }
        }
        guard let engine, isLoaded else {
            return AsyncThrowingStream { $0.finish(throwing: ModelBackendError.modelNotLoaded) }
        }
        guard liveModeActive else {
            return AsyncThrowingStream {
                $0.finish(throwing: LiteRTLMError.inferenceFailure("Live conversation is not active"))
            }
        }

        isGenerating = true
        cancelled = false
        let liveEpoch = currentLiveSessionEpoch()
        let startTime = CFAbsoluteTimeGetCurrent()

        return AsyncThrowingStream { [weak self] continuation in
            Task { [weak self] in
                guard let self else {
                    continuation.finish()
                    return
                }

                var tokenCount = 0
                var firstTokenTime: Double?
                var liveError: Error?
                var memoryAbortError: LiteRTMemoryGuardError?

                do {
                    var imagesData: [Data] = []
                    for ciImage in images {
                        if let data = self.ciImageToJPEG(ciImage) {
                            imagesData.append(data)
                        }
                    }
                    let audiosData = audios.map(\.wavData)

                    PCLog.debug("[LiteRT] 📩 Live turn: prompt=\"\(prompt.prefix(300))\" images=\(imagesData.count) audios=\(audiosData.count)")
                    let stream = engine.conversationSendStreaming(
                        audioData: audiosData,
                        imagesData: imagesData,
                        prompt: prompt
                    )

                    let headroomFloor = self.currentHeadroomFloorMB
                    for try await token in stream {
                        if self.cancelled { continue }
                        tokenCount += 1
                        if firstTokenTime == nil {
                            firstTokenTime = (CFAbsoluteTimeGetCurrent() - startTime) * 1000
                        }
                        continuation.yield(token)

                        if tokenCount % 32 == 0 {
                            let currentHeadroom = MemoryStats.headroomMB
                            if currentHeadroom < headroomFloor {
                                PCLog.debug("[MEM] ⚠️ LiteRT live headroom \(currentHeadroom) MB < floor \(headroomFloor) MB at chunk \(tokenCount), draining stream after cancel")
                                memoryAbortError = .headroomExhausted(availableMB: currentHeadroom, floorMB: headroomFloor)
                                self.cancel()
                                continue
                            }
                        }
                    }
                } catch {
                    liveError = error
                }

                liveError = LiteRTMemoryGuardError.resolveStreamTerminalError(
                    streamError: liveError,
                    memoryAbortError: memoryAbortError
                )
                if memoryAbortError != nil,
                   self.liveModeActive,
                   self.currentLiveSessionEpoch() == liveEpoch,
                   self.engine === engine {
                    // 内存熔断后持久化多模态对话 KV 既处于半成品脏态又占满高水位内存，立即关闭并重建干净会话。
                    engine.closeConversation()
                    let preservedSystemPrompt = self.liveSystemPrompt
                    do {
                        try await engine.openConversation(
                            systemMessage: preservedSystemPrompt,
                            temperature: self.samplingTemperature,
                            maxTokens: Int(self.maxOutputTokens)
                        )
                        // 挂起重建期间若已发生代际切换（并发退出 Live、重新进入 Live 或卸载/替换引擎）：
                        // 1. 若已退出 Live 且仍为同一引擎，关闭残留 conversation 并使可能受单会话约束干扰的 text session 失效；
                        // 2. 若已进入新代际 Live 会话，绝不误关新会话。
                        if self.currentLiveSessionEpoch() != liveEpoch || !self.liveModeActive || !self.isLoaded || self.engine !== engine {
                            if self.isLoaded && self.engine === engine && !self.liveModeActive {
                                engine.closeConversation()
                                if self.kvSessionActive {
                                    engine.closeSession()
                                    self.invalidateKVSession()
                                }
                            }
                            PCLog.debug("[LiteRT] Discarded reopened Live conversation after concurrent Live transition or unload")
                        } else {
                            PCLog.debug("[LiteRT] Reset persistent Live conversation after memory pressure abort")
                        }
                    } catch {
                        if self.currentLiveSessionEpoch() == liveEpoch && self.engine === engine {
                            self.liveModeActive = false
                        }
                        PCLog.debug("[LiteRT] Failed to reopen Live conversation after memory pressure abort: \(error)")
                    }
                }

                // 翻转 isGenerating BEFORE finish() — 跟 text 路径对齐, 避免 red button lag.
                let finalLiveFirstTokenTime = firstTokenTime
                let finalLiveTokenCount = tokenCount
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    self.isGenerating = false
                    if let ttft = finalLiveFirstTokenTime {
                        self.stats.ttftMs = ttft
                    }
                    self.stats.totalChunks = finalLiveTokenCount
                    let elapsed = CFAbsoluteTimeGetCurrent() - startTime
                    if elapsed > 0, finalLiveTokenCount > 0 {
                        self.stats.chunksPerSec = Double(finalLiveTokenCount) / elapsed
                    }
                    PCLog.perf(
                        ttftMs: Int(self.stats.ttftMs),
                        chunks: finalLiveTokenCount,
                        chunksPerSec: self.stats.chunksPerSec,
                        headroomMB: MemoryStats.headroomMB
                    )
                }

                if let liveError {
                    continuation.finish(throwing: liveError)
                } else {
                    continuation.finish()
                }
            }
        }
    }

    // MARK: - InferenceService: Raw Text

    func generateRaw(text: String, images: [CIImage]) -> AsyncThrowingStream<String, Error> {
        if images.isEmpty {
            // Live / warmup 每次传完整 prompt (非增量 delta), 走 one-shot。
            // 只有 Chat 路径 (generate(prompt:)) 走 persistent session。
            return generateOneShot(prompt: text)
        } else {
            // 有图: 走 Conversation API
            return generateMultimodal(
                images: images,
                audios: [],
                prompt: text,
                systemPrompt: ""
            )
        }
    }

    /// One-shot: 创建临时 session, 不复用 KV cache。
    /// Live 模式 + warmup 专用 (传完整 prompt, 非增量 delta)。
    /// LiteRTLM 同时只支持一个 session, 先关闭 persistent session。
    /// - Parameter maxTokens: 覆盖默认 maxOutputTokens. warmup 设 2 避免
    ///   C API 在 inferenceQueue 上跑完全部 token (break 只停消费端).
    func generateOneShot(prompt: String, maxTokens: Int? = nil) -> AsyncThrowingStream<String, Error> {
        if let error = runtimeAbandonedError() {
            return AsyncThrowingStream { $0.finish(throwing: error) }
        }
        guard let engine, isLoaded else {
            return AsyncThrowingStream { $0.finish(throwing: ModelBackendError.modelNotLoaded) }
        }
        if kvSessionActive {
            engine.closeSession()
            kvSessionActive = false
            lastModelOutput = ""
        }
        return engine.generateStreaming(
            prompt: prompt,
            temperature: samplingTemperature,
            maxTokens: maxTokens ?? maxOutputTokens
        )
    }

    // MARK: - Private Helpers

    private var currentHeadroomFloorMB: Int {
        if let id = loadedModelID,
           let descriptor = ModelDescriptor.allModels.first(where: { $0.id == id }) {
            return descriptor.runtimeProfile.headroomFloorMB
        }
        return MLXModelProfiles.gemma4_e2b.headroomFloorMB
    }

    private func runtimeAbandonedError() -> ModelBackendError? {
        guard let runtimePoisonedReason else { return nil }
        return .runtimeAbandoned(runtimePoisonedReason)
    }

    private func resetStateAfterRuntimeAbandon(notifyCatalog: Bool) {
        kvSessionActive = false
        sessionHasContext = false
        liveModeActive = false
        lastModelOutput = ""
        lastKVPrefillTokens = 0
        pendingTextSessionRestore = false
        sessionGroupManagedMultimodal = false
        currentEngineMode = .textOnly
        loadedModelID = nil
        loadedBackend = nil
        loadedVisionBackend = nil
        isLoaded = false
        isLoading = false
        isGenerating = false
        statusMessage = tr(
            "推理运行时无响应，请重启 App 后再试。",
            "Inference runtime stopped responding. Restart the app before retrying.",
            "推論ランタイムが応答しません。Appを再起動してから再試行してください。"
        )
        if notifyCatalog {
            onModelUnloaded?()
        }
    }

    private func ciImageToJPEG(_ ciImage: CIImage, maxDimension: Int = 1024) -> Data? {
        let context = CIContext()
        let extent = ciImage.extent

        // 缩放到 maxDimension
        let scale: CGFloat
        let longestSide = max(extent.width, extent.height)
        if longestSide > CGFloat(maxDimension) {
            scale = CGFloat(maxDimension) / longestSide
        } else {
            scale = 1.0
        }

        let scaledImage = ciImage.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

        return context.jpegRepresentation(
            of: scaledImage,
            colorSpace: colorSpace,
            options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.8]
        )
    }
}

// `LiteRTMemoryGuardError` 已下沉至 `PhoneClawCore` 供跨平台后端与对抗单测统一复用。
// `ModelBackendError` 已迁移到 LLM/Core/InferenceService.swift,
// 作为 backend-neutral 错误类型给 AgentEngine 分类。
// 任何 InferenceService 实现都可以抛它, CLI / MLX 后端同样可用。
