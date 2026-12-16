import Foundation
import Combine
import CoreImage
import MTMDEngine
import PhoneClawCore
#if canImport(UIKit)
import UIKit
#endif

// MARK: - MiniCPM-V Backend
//
// InferenceService 实现，封装 OpenBMB 的 mtmd-ios C API (llama.cpp 推 LLM,
// CoreML 推 SigLIP2 vision tower 走 ANE)。
//
// 跟 LiteRTBackend 的差异:
//   - 模型由 3 个文件组成: LLM .gguf + mmproj .gguf + 可选 CoreML .mlmodelc
//     bundleResolver 把这 3 个路径打包返回, 而不是 LiteRT 的单文件 path。
//   - MTMDWrapper 是 @MainActor + ObservableObject (OpenBMB demo 风格),
//     这里通过 Task { @MainActor in ... } 桥接。
//   - 没有 KV 持久化 session 的概念 — MTMD 内部维护对话状态, 切换/清理
//     走 reset()。InferenceService 协议里的 KV session 方法走默认 no-op。
//   - 没有 MTP speculative decoding — setEnableSpeculativeDecoding 为 no-op。
//
// 当前状态 (Phase 1.2):
//   ✅ load / unload
//   ✅ generate(prompt:) 纯文本路径 (通过 Combine→AsyncStream 桥接)
//   ⏳ generateMultimodal — Phase 1.2.2
//   ⏳ generateRaw with images — Phase 1.2.2
//   ⏳ generateLive — Phase 1.2.3
//   ⏳ enterLiveMode / exitLiveMode — Phase 1.2.3
//
// 未对接到 AgentEngine — 路由层 (后端选择) 走 Phase 1.3。

// MARK: - Path Bundle

/// MiniCPM-V 模型的 3 个文件路径打包。
public struct MTMDPathBundle: Sendable {
    /// LLM 主权重 .gguf (e.g. MiniCPM-V-4_6-Q4_K_M.gguf)
    public let modelPath: URL
    /// 多模态投影 .gguf (e.g. MiniCPM-V-4_6-mmproj-f16.gguf)
    public let mmprojPath: URL
    /// CoreML/ANE 加速的 vision tower .mlmodelc 目录 (可选)。
    /// nil 时 vision encoder fallback 到 llama.cpp GPU/CPU 路径 (会慢很多,
    /// 视频场景几乎不可用)。
    public let coremlPath: URL?

    public init(modelPath: URL, mmprojPath: URL, coremlPath: URL? = nil) {
        self.modelPath = modelPath
        self.mmprojPath = mmprojPath
        self.coremlPath = coremlPath
    }
}

// MARK: - Backend

@Observable
final class MiniCPMVBackend: InferenceService {

    // MARK: InferenceService State

    private(set) var isLoaded = false
    private(set) var isLoading = false
    private(set) var isGenerating = false
    var statusMessage = tr("等待加载模型...", "Waiting to load model...", "モデルの読み込み待ち...")
    private(set) var stats = InferenceStats()
    var isLiveSessionActive: Bool { isLiveMode }
    /// 反映当前已加载或正在加载的 MTMD 上下文是否实际启用了本地 Metal GPU。
    var usesMetalGPU: Bool { (isLoaded && loadedUsesGPU) || isInFlightLoadUsingMetalGPU() }

    // MARK: Sampling (per InferenceService)
    //
    // MiniCPM-V 默认 temperature 0.7 (OpenBMB demo 设定, 对齐模型
    // generation_config.json), top_k/top_p 在 mtmd-ios.cpp 内部统一禁用,
    // 走纯温度采样。这里保留协议要求的 4 个字段, top_k/top_p 实际不参与
    // 采样, 留着是为了 UI 滑条共用代码路径。

    var samplingTopK = 40
    var samplingTopP: Float = 0.95
    var samplingTemperature: Float = 0.7
    var maxOutputTokens = 1024

    // MARK: Private

    @ObservationIgnored private let bundleResolver: (String) -> MTMDPathBundle?
    @ObservationIgnored let onModelLoaded: ((String) -> Void)?
    @ObservationIgnored let onModelUnloaded: (() -> Void)?

    /// MTMDWrapper 在 @MainActor 上构造, 首次 load 时懒加载。
    @ObservationIgnored private var wrapper: MTMDWrapper?

    @ObservationIgnored private var loadedModelID: String?
    @ObservationIgnored private var loadedUsesGPU: Bool = false
    @ObservationIgnored private var preferGPU: Bool = true
    @ObservationIgnored private let loadLifecycleLock = NSLock()
    @ObservationIgnored private var isLoadInFlight = false
    @ObservationIgnored private var inFlightLoadUsesMetalGPU = false
    @ObservationIgnored private var unloadRequestedDuringLoad = false
    @ObservationIgnored private var activeLoadWaiters: [CheckedContinuation<Void, Never>] = []
    @ObservationIgnored private var streamGeneration: UInt64 = 0
    @ObservationIgnored private var runtimePoisonedReason: String?

    nonisolated private func beginStreamGeneration() -> UInt64 {
        loadLifecycleLock.lock()
        defer { loadLifecycleLock.unlock() }
        streamGeneration &+= 1
        return streamGeneration
    }

    nonisolated private func invalidateStreamGeneration() {
        loadLifecycleLock.lock()
        streamGeneration &+= 1
        loadLifecycleLock.unlock()
    }

    nonisolated private func isStreamGenerationActive(_ generation: UInt64) -> Bool {
        loadLifecycleLock.lock()
        defer { loadLifecycleLock.unlock() }
        return streamGeneration == generation
    }

    nonisolated private func runtimeAbandonedError() -> ModelBackendError? {
        loadLifecycleLock.lock()
        defer { loadLifecycleLock.unlock() }
        guard let reason = runtimePoisonedReason else { return nil }
        return .runtimeAbandoned(reason)
    }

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
            || isLiveMode
            || BackgroundVoiceActivityRegistry.shared.hasActiveBackgroundGPUVoiceSession
        #else
        return true
        #endif
    }

    /// KV reuse 状态: 当前 wrapper KV cache 里已 prefill 过的 (role, content) 序列。
    /// 下次 generate 比对 newSegments 与此列表的最长前缀, 只 prefill 增量部分,
    /// 避免每轮重跑 system prompt + 全部历史。
    ///
    /// 何时更新:
    ///   - generate 成功完成 (isEnd): 追加 (assistant, 实际生成内容)。下一轮
    ///     PromptBuilder 会把同一条 assistant message 放进 newSegments, 前缀
    ///     匹配上 → 只 prefill 新 user message。
    ///   - generate 失败 / 中途取消: 不动, 但下一轮如果发现 newSegments 不能
    ///     完全延续 prefilledSegments, 会触发 cleanKVCache + 全量重 prefill。
    ///
    /// 何时清空 (cleanKVCache + 列表归零):
    ///   - 调用 load 切换到不同模型
    ///   - 调用 unload
    ///   - newSegments 跟 prefilledSegments 出现 divergence (system 变了 /
    ///     skill 加载了 / 历史被截断了 — 任何前缀不再 match 的情况)
    @ObservationIgnored private var prefilledSegments: [PromptSegment] = []

    /// Live mode 标志位。enterLiveMode 设 true, exitLiveMode 设 false。
    /// 影响 generateLive 的 KV 语义 — Live 模式下不 reset KV cache,
    /// 跨多轮累积视频帧 + 用户语音转写, 利用 MiniCPM-V 4.6 SSM 线性 KV 增长的优势。
    /// 也用于 generate(prompt:) 的防御检查 — 如果调用方忘了 exitLive,
    /// 我们 best-effort 提示并强制 reset。
    @ObservationIgnored private var isLiveMode: Bool = false
    /// 记录当前 Live 会话的系统提示，供内存熔断清空 KV 后在串行门控内无损重注。
    @ObservationIgnored private var liveSystemPrompt: String?

    // MARK: - Live Transaction Gate
    //
    // 把每一笔 generateLive 当作完整事务串行化:
    //   prefill (frames + text) → start cmtmd_loop → 等到 token.isEnd / cancel / drain 完成。
    // 一笔事务还没完全结束之前,下一笔 generateLive 必须排队等。
    //
    // 历史教训: 没有 gate 时, LiveModeEngine 的多个入口 (greeting / 用户轮次 /
    // 旧版的 notifyCameraStateChanged) 会并发调 generateLive — Task @MainActor 之间
    // 的 await 会让 MainActor 释放, 多笔事务交错执行, MTMDWrapper 把 cmtmd_prefill_*
    // / cmtmd_loop 全部 dispatch 到 global queue, 同一个 C ctx 被多线程踩花,
    // iPhone 16 Pro / iOS 26.5 直接 EXC_BAD_ACCESS 闪退。
    //
    // 设计:
    //   - liveTxLock: read-modify-write `liveTxTail` 的临界区, 保证 RMW 原子。
    //     不依赖 caller 是 MainActor。
    //   - liveTxTail: 当前 in-flight 事务的 Task 句柄。新事务进来时:
    //     (1) 在锁内 capture 前一笔, 把自己装上;
    //     (2) Task body 里 cancel 前一笔 + stopGeneration,
    //         等前一笔 body return 后再跑自己的 transaction。
    //   - cancel-and-restart 语义: 新请求总是优先, 旧请求被打断 (符合 Live mode
    //     "用户随时打断助手" 的交互预期)。
    //   - 范围: 只 gate generateLive。chat 路径的 generate / generateMultimodal
    //     走完全不同的方法, 不受影响。
    @ObservationIgnored private let liveTxLock = NSLock()
    @ObservationIgnored private var liveTxTail: Task<Void, Never>?

    /// 原子读取并替换当前活跃的 Live 事务尾句柄（封装于同步非隔离辅助函数，消除 Swift 6 异步上下文直接加锁警告）。
    nonisolated private func takeAndReplaceLiveTxTail(
        with newTail: Task<Void, Never>? = nil
    ) -> Task<Void, Never>? {
        liveTxLock.lock()
        defer { liveTxLock.unlock() }
        let previous = liveTxTail
        liveTxTail = newTail
        return previous
    }

    /// 在同步临界区内基于上一笔事务构造并挂载新事务句柄，保证捕获与替换的原子性。
    @discardableResult
    nonisolated private func enqueueLiveTxTail(
        _ makeTask: (Task<Void, Never>?) -> Task<Void, Never>
    ) -> Task<Void, Never> {
        liveTxLock.lock()
        defer { liveTxLock.unlock() }
        let previous = liveTxTail
        let next = makeTask(previous)
        liveTxTail = next
        return next
    }

    // MARK: Init

    init(
        bundleResolver: @escaping (String) -> MTMDPathBundle?,
        onModelLoaded: ((String) -> Void)? = nil,
        onModelUnloaded: (() -> Void)? = nil
    ) {
        self.bundleResolver = bundleResolver
        self.onModelLoaded = onModelLoaded
        self.onModelUnloaded = onModelUnloaded
    }

    // MARK: - Lifecycle

    func load(modelID: String) async throws {
        if let abandoned = runtimeAbandonedError() {
            throw abandoned
        }
        if !isLoading, loadedModelID == modelID, isLoaded { return }
        guard !isLoading, tryBeginLoadLifecycle(usesMetalGPU: isLoaded && loadedUsesGPU) else {
            throw CoordinatorError.invalidStateTransition("MiniCPMV model load is already in progress")
        }
        defer {
            let waiters = finishLoadAndTakeWaiters()
            for waiter in waiters {
                waiter.resume()
            }
        }

        guard let bundle = bundleResolver(modelID) else {
            throw ModelBackendError.modelFileMissing(modelID)
        }

        // 文件存在性预检
        guard FileManager.default.fileExists(atPath: bundle.modelPath.path) else {
            throw ModelBackendError.modelFileMissing(bundle.modelPath.lastPathComponent)
        }
        guard FileManager.default.fileExists(atPath: bundle.mmprojPath.path) else {
            throw ModelBackendError.modelFileMissing(bundle.mmprojPath.lastPathComponent)
        }
        // bundle.coremlPath 即使非 nil 也不再使用 (CoreML/ANE 路径已下线,
        // 详见下方 MTMDParams 构造处的 doc)。GGUFBundle 字段保留作为未来
        // 重启 ANE 时的接口位, 不删。

        let targetUseGPU = preferGPU
        if targetUseGPU, !(await MainActor.run { self.isBackgroundMetalGPUAllowedNow() }) {
            throw CoordinatorError.backgroundGPUExecutionDisallowed
        }

        await MainActor.run {
            self.isLoading = true
            self.statusMessage = tr("加载 MiniCPM-V...", "Loading MiniCPM-V...", "MiniCPM-V を読み込み中...")
        }

        // 如果之前有其它模型, 先清掉并同步归零已就绪状态，避免新模型初始化失败后残留旧模型幽灵就绪态导致重入判重放行死包装器
        if let old = wrapper {
            await old.cleanup()
            updateInFlightLoadUsesMetalGPU(false)
            await MainActor.run {
                if self.wrapper === old {
                    self.wrapper = nil
                }
                self.isLiveMode = false
                self.liveSystemPrompt = nil
                self.isLoaded = false
                self.loadedModelID = nil
                self.loadedUsesGPU = false
            }
        }
        // 切模型后 KV cache 状态完全失效, 重置 tracker
        prefilledSegments = []

        // MTMDWrapper 是 @MainActor 类, 构造和方法调用都需要 main 上下文。
        // 这里通过 await MainActor.run 完成跨 actor 桥接。
        let w: MTMDWrapper = await MainActor.run {
            let new = MTMDWrapper()
            self.wrapper = new
            return new
        }

        // 决定 n_ctx — v4.6 视频路径需要 8192, 其它默认 4096。
        // Phase 1.2 文本场景统一 4096, 视频路径在 Phase 1.2.3 引入。
        let nCtx = 4096

        // nThreads = 6: A18/A19 Pro 都是 6 性能核; OpenBMB demo 默认 4 是按
        // iPhone 12 量级老设备保守取的, A18+ 把这两核空着浪费。embedding lookup
        // + sampling + 部分 KV 操作走 CPU, 多 2 个线程能省 5-10% 端到端时间。
        // 低端设备 (iPhone 11 / SE2 4 核) 也接受 6 — Apple OS 内部会按核数 cap。
        // V4.6 ANE 路径已下线 (2026-05, 对齐 OpenBMB main 54a9b024)。
        // PredefinedModels.miniCPMV4_6 已移除 .coreMLVisionEncoder companion,
        // bundle.coremlPath 正常情况下应该是 nil。这里显式传空字符串作 defense-
        // in-depth: 即使 bundle 解析逻辑未来误把残留 mlmodelc 认出来, 也不进
        // vendor。残留文件由 LiteRTModelStore.cleanupObsoleteCoreMLV46 启动期清。
        let params = MTMDParams(
            modelPath: bundle.modelPath.path,
            mmprojPath: bundle.mmprojPath.path,
            coremlPath: "",
            nPredict: maxOutputTokens,
            nCtx: nCtx,
            nThreads: 6,
            temperature: samplingTemperature,
            useGPU: targetUseGPU,
            mmprojUseGPU: targetUseGPU,
            warmup: true,
            imageMaxSliceNums: 9
        )

        do {
            updateInFlightLoadUsesMetalGPU(targetUseGPU)
            try await w.initialize(with: params)
            if isUnloadRequestedDuringLoad() {
                await w.cleanup()
                await MainActor.run {
                    if self.wrapper === w {
                        self.wrapper = nil
                    }
                    self.isLoading = false
                    self.isLoaded = false
                    self.loadedUsesGPU = false
                }
                throw CancellationError()
            }
            if targetUseGPU, !(await MainActor.run { self.isBackgroundMetalGPUAllowedNow() }) {
                await w.cleanup()
                await MainActor.run {
                    if self.wrapper === w {
                        self.wrapper = nil
                    }
                    self.isLoading = false
                    self.isLoaded = false
                    self.loadedUsesGPU = false
                }
                throw CoordinatorError.backgroundGPUExecutionDisallowed
            }
        } catch {
            await MainActor.run {
                if self.wrapper === w {
                    self.wrapper = nil
                }
                self.isLoading = false
                self.isLoaded = false
                self.loadedModelID = nil
                self.loadedUsesGPU = false
                if !(error is CancellationError) && (error as? CoordinatorError) != .backgroundGPUExecutionDisallowed {
                    self.statusMessage = tr("加载失败: \(error.localizedDescription)",
                                            "Load failed: \(error.localizedDescription)",
                                            "読み込みに失敗しました: \(error.localizedDescription)")
                }
            }
            throw error
        }

        await MainActor.run {
            self.loadedModelID = modelID
            self.loadedUsesGPU = targetUseGPU
            self.isLoaded = true
            self.isLoading = false
            self.stats.backend = targetUseGPU ? "llama.cpp-metal" : "llama.cpp-cpu"
            self.statusMessage = tr("MiniCPM-V 已就绪",
                                    "MiniCPM-V ready",
                                    "MiniCPM-V 準備完了")
        }
        onModelLoaded?(modelID)
    }

    func unload() {
        if runtimeAbandonedError() != nil {
            isLiveMode = false
            liveSystemPrompt = nil
            isGenerating = false
            isLoaded = false
            loadedUsesGPU = false
            loadedModelID = nil
            prefilledSegments = []
            return
        }
        // 协议是 sync, 实际清理需要跑 @MainActor 上的 wrapper.cleanup。
        // 同步状态先翻掉, 后台异步执行 wrapper 清理 — 需要完整等待释放时请调 unloadAsync()。
        isLiveMode = false
        liveSystemPrompt = nil
        isGenerating = false
        isLoaded = false
        loadedUsesGPU = false
        loadedModelID = nil
        requestUnloadDuringLoadIfActive()
        statusMessage = tr("已卸载", "Unloaded", "アンロード済み")
        prefilledSegments = []  // KV reuse 跟踪状态归零
        onModelUnloaded?()

        Task { @MainActor [weak self] in
            self?.wrapper?.stopGeneration()
            await self?.wrapper?.cleanup()
            self?.wrapper = nil
        }
    }

    /// 真正异步卸载：排空活跃事务并等待底层 C++ 上下文 (cmtmd_free) 完全释放后再返回，
    /// 根除切换模型时新旧后端双倍权重驻留引发的 Jetsam 强杀竞态。
    func unloadAsync() async {
        if runtimeAbandonedError() != nil {
            await MainActor.run {
                self.isLiveMode = false
                self.liveSystemPrompt = nil
                self.isGenerating = false
                self.isLoaded = false
                self.loadedUsesGPU = false
                self.loadedModelID = nil
                self.prefilledSegments = []
            }
            return
        }
        isLiveMode = false
        liveSystemPrompt = nil
        await waitIfLoadingDuringUnload()
        let previousTail = takeAndReplaceLiveTxTail(with: nil)

        if let previousTail {
            previousTail.cancel()
            await MainActor.run { [weak self] in
                self?.wrapper?.stopGeneration()
            }
            await previousTail.value
        }

        let (hadLoadedModel, existingWrapper) = await MainActor.run { () -> (Bool, MTMDWrapper?) in
            let wasLoaded = self.isLoaded || self.loadedModelID != nil
            let currentWrapper = self.wrapper
            currentWrapper?.stopGeneration()
            self.wrapper = nil
            return (wasLoaded, currentWrapper)
        }

        if let existingWrapper {
            await existingWrapper.cleanup()
        }

        await MainActor.run {
            self.isGenerating = false
            self.isLoaded = false
            self.loadedUsesGPU = false
            self.loadedModelID = nil
            self.statusMessage = tr("已卸载", "Unloaded", "アンロード済み")
            self.prefilledSegments = []
        }

        if hadLoadedModel {
            onModelUnloaded?()
        }
    }

    /// Stuck-generation escape hatch: sends best-effort stop signal without awaiting a hung C++ queue,
    /// poisons this backend so subsequent loads/generations fail fast instead of racing the stuck runtime.
    func abandonActiveRuntime(reason: String) async {
        let alreadyAbandoned = loadLifecycleLock.withLock { () -> Bool in
            let wasAbandoned = runtimePoisonedReason != nil
            if !wasAbandoned {
                runtimePoisonedReason = reason
            }
            streamGeneration &+= 1
            return wasAbandoned
        }

        requestUnloadDuringLoadIfActive()
        let previousTail = takeAndReplaceLiveTxTail(with: nil)
        previousTail?.cancel()

        await MainActor.run {
            self.wrapper?.stopGeneration()
            self.wrapper = nil
            self.isLiveMode = false
            self.liveSystemPrompt = nil
            self.isGenerating = false
            self.isLoaded = false
            self.loadedUsesGPU = false
            self.loadedModelID = nil
            self.prefilledSegments = []
            self.statusMessage = ModelBackendError.runtimeAbandoned(reason).localizedDescription
        }
        if !alreadyAbandoned {
            onModelUnloaded?()
        }
    }

    func cancel() {
        invalidateStreamGeneration()
        requestUnloadDuringLoadIfActive()
        // Do NOT synchronously clear `isGenerating = false` while generation is active —
        // keep `isGenerating == true` until the underlying MTMD stream terminates so
        // `ModelRuntimeCoordinator.cancelCurrentGeneration()` properly waits for drain.
        Task { @MainActor [weak self] in
            self?.wrapper?.stopGeneration()
        }
    }

    // MARK: - Live Mode
    //
    // Live 模式 = LiveModeEngine + Camera + VAD/ASR/TTS pipeline 的下游推理目标。
    // 跟单图 multimodal 路径的根本差异:
    //
    //   - **跨轮 KV 持久化**: 用户在 Live mode 里多轮发问, 每轮 = 一帧 (可选) +
    //     一段 transcript, KV cache 不 reset, 让 SSM 状态自然累积。这是 v4.6
    //     的核心卖点 — SSM 线性 KV 增长, 跑长视频流不爆。
    //   - **每帧 1 slice**: setImageMaxSliceNums(1) — 30 fps 不能每帧切 5+ 张,
    //     overview 一张 ~64 token 是 OpenBMB demo 视频路径的标准配置。
    //   - **addFrame 不是 addImage**: mtmd_ios 内部对 frame / image 走同一份
    //     prefill 逻辑 (实际看 C++ 实现完全一致), 但保留 API 区分留作未来差异化
    //     (例如 v5 可能给 frame 加位置/时间编码)。这里跟官方对齐用 addFrame。
    //   - **JPEG 不是 PNG**: 视频帧不需要无损, JPEG 50% 比 PNG 编码快 5-10×, 文件
    //     小 ~80%, 落盘 IO 也省。chat 单图路径保留 PNG (OCR 场景需要清晰)。
    //
    // 局限 (Phase 1.2.3 MVP):
    //   - nCtx 仍是 4096 (跟 chat 复用同一份 init)。Live 里大约能撑 ~50-60 个
    //     带帧的 turn。再多需要 OpenBMB demo 那样切 nCtx=8192, 后续按需求加。
    //   - 没有"主动遗忘老帧" — KV 满了就直接 fail prefill。OpenBMB demo 也没做。

    func enterLiveMode(systemPrompt: String?) async throws {
        if let abandoned = runtimeAbandonedError() {
            throw abandoned
        }
        guard let w = wrapper else {
            throw ModelBackendError.modelNotLoaded
        }

        _ = await w.cleanKVCacheInBackground()
        prefilledSegments = []

        // 系统提示一次性写进 KV, 后续每轮 generateLive 不再重复
        if let sp = systemPrompt, !sp.isEmpty {
            try await w.addTextInBackground(sp, role: "system")
        }

        await w.setImageMaxSliceNumsInBackground(4)

        liveSystemPrompt = systemPrompt
        isLiveMode = true
        PCLog.debug("[MiniCPMV] enterLiveMode: KV reset + slice=4, system prompt \(systemPrompt?.isEmpty == false ? "injected" : "skipped")")
    }

    func exitLiveMode() async {
        // 先标 isLiveMode=false。这一步是同步的, 任何后续到来的 generateLive 看到
        // !isLiveMode 会走 warn 路径; 真正防止它们碰 ctx 的是下面把自己装上
        // liveTxTail 后, 新事务必须等我们 drain + cleanKVCache 完成。
        isLiveMode = false
        liveSystemPrompt = nil

        // 把 exitLiveMode 当作一个 live tx node 串到 gate 链上:
        //   1. 在锁内 capture-and-replace tail
        //   2. exitTask body 先 cancel + drain 前一笔 (in-flight 推理或 close-text 的 await)
        //   3. drain 完才 setImageMaxSliceNums + cleanKVCache, 保证不跟 cmtmd_loop /
        //      cmtmd_prefill_* 抢同一个 ctx
        // 这条修复了原来的"生成中关 LIVE → cleanKVCache 跟 in-flight ctx 操作 race"
        // 同类崩溃。
        let exitTask = enqueueLiveTxTail { previousTail in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if let previousTail {
                    previousTail.cancel()
                    self.wrapper?.stopGeneration()
                    await previousTail.value
                }
                if let w = self.wrapper {
                    await w.stopGenerationAndWait()
                    await w.setImageMaxSliceNumsInBackground(9)
                    _ = await w.cleanKVCacheInBackground()
                }
                self.prefilledSegments = []
                PCLog.debug("[MiniCPMV] exitLiveMode: KV cleared, slice=9 restored")
            }
        }
        await exitTask.value
    }

    // MARK: - Gemma → Qwen prompt translation
    //
    // InferenceService 协议规定调用方 (AgentEngine / PromptBuilder) 构造的
    // prompt 走 Gemma 4 turn marker 格式:
    //   <|turn>system\n<sys><turn|>\n<|turn>user\n<u1><turn|>\n
    //   <|turn>model\n<a1><turn|>\n<|turn>user\n<u2><turn|>\n<|turn>model\n
    //
    // MiniCPM-V (Qwen3.5 backbone + OpenBMB mtmd-ios) 用 Qwen chat template:
    //   <|im_start|>system\n<sys><|im_end|>
    //   <|im_start|>user\n<u1><|im_end|>
    //   <|im_start|>assistant\n<a1><|im_end|>
    //   ...
    //
    // 把 Gemma 整段塞给 mtmd_ios_prefill_text(role="user") 会:
    //   1. 模型看到嵌套乱码 marker (Qwen 把整块 Gemma 包裹在 user 里),
    //      生成乱跳 / 输出残破 turn marker 不停。
    //   2. mtmd_ios 自动在最前面塞默认 "You are a helpful assistant" system,
    //      把 PhoneClaw 真正的 system prompt 顶下去, agent 行为完全失效。
    //
    // 这里做转换: 解析 Gemma marker 把 prompt 拆成 (role, content) 数组,
    // 按顺序逐段 prefill_text 喂给 mtmd_ios, 让它走原生 Qwen 模板。
    // 角色映射: gemma "system" → qwen "system",
    //          gemma "user"   → qwen "user",
    //          gemma "model"  → qwen "assistant" (这是关键 — Qwen 不认 model 角色)。
    //
    // 末尾的 "<|turn>model\n" 开口 turn (没闭合 <turn|>) 是 "请现在生成助手回复"
    // 的提示, mtmd_ios 在 startGeneration 时会自动添加 <|im_start|>assistant\n,
    // 我们丢弃它。

    /// Gemma 4 turn marker 解析的输出。`role` 已映射到 Qwen 词汇。
    /// Equatable 让 KV reuse 比较 prefilled vs new 时能直接 ==。
    private struct PromptSegment: Equatable {
        let role: String       // "system" | "user" | "assistant" (或 "__cancelled__" / "__error__" 哨兵)
        let content: String
    }

    /// 计算 prefilled 跟 new 的最长公共前缀长度 (按 role + content 完全匹配)。
    /// 用于决定 KV reuse 时只 prefill 哪些尾部 segments。
    private static func commonPrefixLength(
        prefilled: [PromptSegment],
        new: [PromptSegment]
    ) -> Int {
        var i = 0
        let limit = min(prefilled.count, new.count)
        while i < limit && prefilled[i] == new[i] {
            i += 1
        }
        return i
    }

    /// 把 Gemma 4 风格 prompt 解析成 (role, content) 段, 丢弃末尾 open turn。
    /// 找不到任何 Gemma marker 的话, 整段当 user role 兜底。
    private static func translateGemmaToQwen(_ prompt: String) -> [PromptSegment] {
        var segments: [PromptSegment] = []

        // 匹配完整闭合的 turn: <|turn>ROLE\nCONTENT<turn|>
        // \w+ 抓 role, [\s\S]*? 非贪婪抓 content (要跨行)。
        let pattern = #"<\|turn>(\w+)\n([\s\S]*?)<turn\|>"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else {
            return [PromptSegment(role: "user", content: prompt)]
        }

        let nsPrompt = prompt as NSString
        let matches = regex.matches(in: prompt, range: NSRange(location: 0, length: nsPrompt.length))

        for match in matches {
            guard match.numberOfRanges == 3 else { continue }
            let gemmaRole = nsPrompt.substring(with: match.range(at: 1))
            let content = nsPrompt.substring(with: match.range(at: 2))
            let qwenRole: String
            switch gemmaRole {
            case "model":  qwenRole = "assistant"
            case "system": qwenRole = "system"
            case "user":   qwenRole = "user"
            default:       qwenRole = "user"  // 未知角色降级为 user
            }
            // 跳过空内容 (有时 Gemma 模板的 system block 会是占位空段)
            let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            segments.append(PromptSegment(role: qwenRole, content: content))
        }

        // 没匹配到任何 marker → prompt 是裸文本, 当 user 处理
        if segments.isEmpty {
            return [PromptSegment(role: "user", content: prompt)]
        }
        return segments
    }

    // MARK: - Text Generation

    /// 纯文本推理: 通过 Combine 订阅 wrapper.$currentToken 把 publisher 流
    /// 转换为 InferenceService 协议要求的 AsyncThrowingStream<String, Error>。
    ///
    /// prompt 走 Gemma 4 turn marker 格式 (PromptBuilder 的输出), 这里通过
    /// `translateGemmaToQwen` 拆解成 (role, content) 段, 逐段 prefill_text
    /// 喂给 mtmd_ios, 让 Qwen3.5 chat template 在底层正确包装。详见上文。
    func generate(prompt: String) -> AsyncThrowingStream<String, Error> {
        let streamGen = beginStreamGeneration()
        return AsyncThrowingStream { continuation in
            Task { @MainActor [weak self] in
                guard let self else {
                    continuation.finish(throwing: CancellationError())
                    return
                }
                if let abandoned = self.runtimeAbandonedError() {
                    continuation.finish(throwing: abandoned)
                    return
                }
                guard self.isStreamGenerationActive(streamGen) else {
                    continuation.finish(throwing: CancellationError())
                    return
                }
                guard self.isLoaded, let w = self.wrapper else {
                    continuation.finish(throwing: ModelBackendError.modelNotLoaded)
                    return
                }

                // 防御: 调用方在 Live mode 里直接调 text generate (没 exitLive)。
                // Live KV 跟 chat tracker 不兼容, 强制 reset 把 isLiveMode 撇清,
                // 让 chat 路径走干净的 full re-prefill。
                if self.isLiveMode {
                    PCLog.debug("[MiniCPMV] ⚠️ generate(prompt:) called while isLiveMode=true — auto-exitLiveMode + KV reset")
                    self.isLiveMode = false
                    self.liveSystemPrompt = nil
                    await w.setImageMaxSliceNumsInBackground(9)
                    _ = await w.cleanKVCacheInBackground()
                    self.prefilledSegments = []
                    guard self.isStreamGenerationActive(streamGen) else {
                        continuation.finish(throwing: CancellationError())
                        return
                    }
                }

                self.isGenerating = true

                // Combine 订阅: 每次 currentToken 变化 yield content 给 stream,
                // is_end 时 finish。同时累积 emittedTokens 用于 KV reuse 跟踪。
                //
                // 用 final class 包一层 (Swift 6 strict concurrency 不接受
                // 跨并发边界捕获 `var cancellable` / `var emittedTokens`, 见 SE-0420)。
                //
                // 性能埋点字段 (ttftMs / chunkCount): 对齐 LiteRTBackend, sink 里
                // 每来一个非空 chunk +1, 首个非空 chunk 记 TTFT。isEnd 时算
                // chunks_per_sec 写回 self.stats + 走 PCLog.perf。
                final class StreamState: @unchecked Sendable {
                    var c: AnyCancellable?
                    var emittedTokens: String = ""
                    var completedSuccessfully: Bool = false
                    var ttftMs: Double?
                    var chunkCount: Int = 0
                }
                let state = StreamState()

                // Snapshot 新 segments + 决定增量 prefill 范围, 用于成功后更新 tracker。
                let newSegments = Self.translateGemmaToQwen(prompt)

                // 计时起点: prefill 开始的瞬间。TTFT = 这个时刻到首个非空 chunk
                // 的间隔, 包括 prefill 延迟 + 首 token 解码, 跟 LiteRT 对齐。
                let startTime = CFAbsoluteTimeGetCurrent()
                let headroomFloor = self.currentHeadroomFloorMB

                state.c = w.$currentToken
                    .dropFirst()  // 忽略初始 .empty
                    .sink { [weak self] token in
                        if !token.content.isEmpty {
                            if state.ttftMs == nil {
                                state.ttftMs = (CFAbsoluteTimeGetCurrent() - startTime) * 1000
                            }
                            state.chunkCount += 1
                            // emittedTokens 保持 raw 形式 (跟模型真实 token 输出一致),
                            // 下一轮 KV reuse 比对 prefilledSegments 时 re-prefill
                            // 的 assistant text 才能产生跟当前 KV 一致的 token 序列。
                            state.emittedTokens += token.content
                            // yield 走 decoded 形式 — UI 拿真换行才能让 MarkdownUI
                            // 正确渲染 `###` 标题、`---` 分隔线等结构。
                            continuation.yield(Self.decodeEscapes(token.content))

                            if !token.isEnd, state.chunkCount % 32 == 0 {
                                let currentHeadroom = MemoryStats.headroomMB
                                if currentHeadroom < headroomFloor {
                                    PCLog.debug("[MEM] ⚠️ MiniCPMV text headroom \(currentHeadroom) MB < floor \(headroomFloor) MB at chunk \(state.chunkCount), stopping")
                                    state.completedSuccessfully = true
                                    state.c?.cancel()
                                    self?.wrapper?.stopGeneration()
                                    let elapsed = CFAbsoluteTimeGetCurrent() - startTime
                                    let chunksPerSec: Double = (elapsed > 0 && state.chunkCount > 0)
                                        ? Double(state.chunkCount) / elapsed
                                        : 0
                                    let finalTtftMs = state.ttftMs ?? 0
                                    let finalChunkCount = state.chunkCount
                                    let abortError = LiteRTMemoryGuardError.headroomExhausted(
                                        availableMB: currentHeadroom,
                                        floorMB: headroomFloor
                                    )
                                    Task { @MainActor [weak self] in
                                        if let self {
                                            await self.wrapper?.stopGenerationAndWait()
                                            _ = await self.wrapper?.cleanKVCacheInBackground()
                                            self.isGenerating = false
                                            self.stats.ttftMs = finalTtftMs
                                            self.stats.totalChunks = finalChunkCount
                                            self.stats.chunksPerSec = chunksPerSec
                                            PCLog.perf(
                                                ttftMs: Int(finalTtftMs),
                                                chunks: finalChunkCount,
                                                chunksPerSec: chunksPerSec,
                                                headroomMB: currentHeadroom
                                            )
                                            self.prefilledSegments = [
                                                PromptSegment(role: "__cancelled__", content: "")
                                            ]
                                        }
                                        continuation.finish(throwing: abortError)
                                    }
                                    return
                                }
                            }
                        }
                        if token.isEnd {
                            state.completedSuccessfully = true
                            state.c?.cancel()
                            let wasUserCancelled = !(self?.isStreamGenerationActive(streamGen) ?? false)
                            // 算完整 perf 行所需的 elapsed (相对 startTime, 不是相对首 token)
                            let elapsed = CFAbsoluteTimeGetCurrent() - startTime
                            let chunksPerSec: Double = (elapsed > 0 && state.chunkCount > 0)
                                ? Double(state.chunkCount) / elapsed
                                : 0
                            let finalTtftMs = state.ttftMs ?? 0
                            let finalChunkCount = state.chunkCount
                            Task { @MainActor [weak self] in
                                if let self {
                                    self.isGenerating = false
                                    self.stats.ttftMs = finalTtftMs
                                    self.stats.totalChunks = finalChunkCount
                                    self.stats.chunksPerSec = chunksPerSec
                                    PCLog.perf(
                                        ttftMs: Int(finalTtftMs),
                                        chunks: finalChunkCount,
                                        chunksPerSec: chunksPerSec,
                                        headroomMB: MemoryStats.headroomMB
                                    )
                                    if wasUserCancelled {
                                        self.prefilledSegments = [
                                            PromptSegment(role: "__cancelled__", content: "")
                                        ]
                                    } else {
                                        self.prefilledSegments = newSegments + [
                                            PromptSegment(role: "assistant", content: state.emittedTokens)
                                        ]
                                    }
                                }
                                if wasUserCancelled {
                                    continuation.finish(throwing: CancellationError())
                                } else {
                                    continuation.finish()
                                }
                            }
                        }
                    }

                continuation.onTermination = { [weak self] _ in
                    state.c?.cancel()
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        if !state.completedSuccessfully {
                            await self.wrapper?.stopGenerationAndWait()
                            self.isGenerating = false
                            self.prefilledSegments = [
                                PromptSegment(role: "__cancelled__", content: "")
                            ]
                        }
                    }
                }

                // 增量 prefill: 跟 prefilledSegments 比对最长公共前缀,
                // 只对新增 segments 调 addTextInBackground。
                do {
                    let commonPrefixLen = Self.commonPrefixLength(
                        prefilled: self.prefilledSegments,
                        new: newSegments
                    )
                    let needsReset = commonPrefixLen < self.prefilledSegments.count
                    let tailStart = needsReset ? 0 : commonPrefixLen

                    if needsReset {
                        // 前缀分叉 (system 变了 / skill 加载 / 历史截断 / 上轮 cancel).
                        // 清 KV cache (保留模型权重) + 从头 prefill。
                        _ = await w.cleanKVCacheInBackground()
                        self.prefilledSegments = []
                    }
                    guard self.isStreamGenerationActive(streamGen) else {
                        throw CancellationError()
                    }

                    for seg in newSegments[tailStart...] {
                        guard self.isStreamGenerationActive(streamGen) else {
                            throw CancellationError()
                        }
                        try await w.addTextInBackground(seg.content, role: seg.role)
                    }
                    guard self.isStreamGenerationActive(streamGen) else {
                        throw CancellationError()
                    }

                    try await w.startGeneration()
                } catch {
                    state.completedSuccessfully = true
                    state.c?.cancel()
                    self.isGenerating = false
                    // 出错/取消后 KV 状态未知, 强制下次重置
                    self.prefilledSegments = [
                        PromptSegment(role: error is CancellationError ? "__cancelled__" : "__error__", content: "")
                    ]
                    continuation.finish(throwing: error)
                }
            }
        }
    }

    // MARK: - Multimodal Generation
    //
    // 多模态调用链 (AgentEngine → BackendDispatcher → 这里):
    //   - prompt 是裸用户文本 (没有 turn marker, 没有 system 包裹)
    //   - systemPrompt 是裸 system 文本 (pure-vision path 常为空)
    //   - images 是 CIImage 数组 (一次性, 不像 Live 是流)
    //   - audios 暂不支持 — MiniCPM-V 4.6 没有 audio encoder (4.5/o 系列才有),
    //     给了也忽略
    //
    // 内部 prefill 顺序 (跟 OpenBMB demo 对齐):
    //   1. systemPrompt → addTextInBackground(role: "system")  [非空时]
    //   2. images       → addImageInBackground(tmpPath)         [每张图]
    //   3. prompt       → addTextInBackground(role: "user")
    //   4. startGeneration
    //
    // 关键细节:
    //   - CIImage 必须先落到磁盘 PNG, 因为 mtmd_ios_prefill_image 吃 const std::string &,
    //     不吃 buffer。一张图用完立刻 unlink, 不堆磁盘垃圾。
    //   - 每次 multimodal 都 cleanKVCache: vision token 不在 prefilledSegments
    //     tracker 范围里 (它只记 text segment), 让文本 KV reuse 逻辑去 diff
    //     image-混入的 KV 等于让它撞墙 — 不如直接重置。多模态本来就不高频,
    //     吃一次 prefill 成本无所谓。
    //   - 结束后用 __multimodal__ 哨兵 stamp prefilledSegments, 下一轮纯文本
    //     generate 会发现前缀对不上 → 走 full re-prefill, 干净起步。
    //   - perf / [Perf] / stats 跟纯文本路径完全对齐, 共用同款 sink 逻辑。

    func generateMultimodal(
        images: [CIImage],
        audios: [AudioInput],
        prompt: String,
        systemPrompt: String
    ) -> AsyncThrowingStream<String, Error> {
        if let abandoned = runtimeAbandonedError() {
            return AsyncThrowingStream { $0.finish(throwing: abandoned) }
        }
        if !audios.isEmpty {
            PCLog.debug("[MiniCPMV] generateMultimodal: ignoring \(audios.count) audio input(s) — v4.6 has no audio encoder")
        }
        return _runMultimodalStream(systemPrompt: systemPrompt, userPrompt: prompt, images: images)
    }

    func generateRaw(
        text: String,
        images: [CIImage]
    ) -> AsyncThrowingStream<String, Error> {
        // 没图就走文本路径 (会再走一遍 Gemma→Qwen 解析, 兼容 raw turn marker 输入)。
        // 有图走 multimodal: raw 调用方手写的模板我们没法在 vision 框架下复用,
        // 干脆当 (empty system, text=user_prompt, images) 喂给多模态路径。
        if images.isEmpty {
            return generate(prompt: text)
        }
        return _runMultimodalStream(systemPrompt: "", userPrompt: text, images: images)
    }

    // MARK: Multimodal stream (shared by generateMultimodal + generateRaw+images)

    /// 共享的多模态推理流。系统提示可空, 图片可空 (=纯文本但走 multimodal 入口),
    /// 但调用方应该至少给一个有效输入。
    ///
    /// 跟 text-only `generate(prompt:)` 的区别:
    ///   - 永远 cleanKVCache 重置, 不做 KV reuse
    ///   - 在 prefill 阶段先落图到 tmp PNG, 用完立刻 unlink
    ///   - 结束后 prefilledSegments 标 __multimodal__, 下轮纯文本必触发 reset
    // 不加 @MainActor: 协议方法 generateMultimodal / generateRaw 都是 nonisolated,
    // 这里只是构造 AsyncThrowingStream + 把工作扔进 Task { @MainActor ... }, 没有
    // 直接访问 self 状态, 所以本函数本身不需要 main 隔离。
    private func _runMultimodalStream(
        systemPrompt: String,
        userPrompt: String,
        images: [CIImage]
    ) -> AsyncThrowingStream<String, Error> {
        let streamGen = beginStreamGeneration()
        return AsyncThrowingStream { continuation in
            Task { @MainActor [weak self] in
                guard let self else {
                    continuation.finish(throwing: CancellationError())
                    return
                }
                if let abandoned = self.runtimeAbandonedError() {
                    continuation.finish(throwing: abandoned)
                    return
                }
                guard self.isStreamGenerationActive(streamGen) else {
                    continuation.finish(throwing: CancellationError())
                    return
                }
                guard self.isLoaded, let w = self.wrapper else {
                    continuation.finish(throwing: ModelBackendError.modelNotLoaded)
                    return
                }

                self.isGenerating = true

                // 同款 stream state final class (跟 text path 一致)
                final class StreamState: @unchecked Sendable {
                    var c: AnyCancellable?
                    var completedSuccessfully: Bool = false
                    var ttftMs: Double?
                    var chunkCount: Int = 0
                    var tempFiles: [URL] = []
                }
                let state = StreamState()
                let startTime = CFAbsoluteTimeGetCurrent()
                let headroomFloor = self.currentHeadroomFloorMB

                // Combine sink — 跟文本路径一模一样的格式 (perf + [Perf] + stats 写回)
                state.c = w.$currentToken
                    .dropFirst()
                    .sink { [weak self] token in
                        if !token.content.isEmpty {
                            if state.ttftMs == nil {
                                state.ttftMs = (CFAbsoluteTimeGetCurrent() - startTime) * 1000
                            }
                            state.chunkCount += 1
                            // decodeEscapes: 把字面 `\n` 转真换行, 让 MarkdownUI 能渲染
                            // (multimodal 不做 KV reuse, 不用保存 raw 版本)
                            continuation.yield(Self.decodeEscapes(token.content))

                            if !token.isEnd, state.chunkCount % 32 == 0 {
                                let currentHeadroom = MemoryStats.headroomMB
                                if currentHeadroom < headroomFloor {
                                    PCLog.debug("[MEM] ⚠️ MiniCPMV multimodal headroom \(currentHeadroom) MB < floor \(headroomFloor) MB at chunk \(state.chunkCount), stopping")
                                    state.completedSuccessfully = true
                                    state.c?.cancel()
                                    self?.wrapper?.stopGeneration()
                                    let elapsed = CFAbsoluteTimeGetCurrent() - startTime
                                    let chunksPerSec: Double = (elapsed > 0 && state.chunkCount > 0)
                                        ? Double(state.chunkCount) / elapsed
                                        : 0
                                    let finalTtftMs = state.ttftMs ?? 0
                                    let finalChunkCount = state.chunkCount
                                    let tempFilesCopy = state.tempFiles
                                    let abortError = LiteRTMemoryGuardError.headroomExhausted(
                                        availableMB: currentHeadroom,
                                        floorMB: headroomFloor
                                    )
                                    Task { @MainActor [weak self] in
                                        if let self {
                                            await self.wrapper?.stopGenerationAndWait()
                                            _ = await self.wrapper?.cleanKVCacheInBackground()
                                            self.isGenerating = false
                                            self.stats.ttftMs = finalTtftMs
                                            self.stats.totalChunks = finalChunkCount
                                            self.stats.chunksPerSec = chunksPerSec
                                            PCLog.perf(
                                                ttftMs: Int(finalTtftMs),
                                                chunks: finalChunkCount,
                                                chunksPerSec: chunksPerSec,
                                                headroomMB: currentHeadroom
                                            )
                                            self.prefilledSegments = [
                                                PromptSegment(role: "__multimodal__", content: "")
                                            ]
                                        }
                                        Self.cleanupTempFiles(tempFilesCopy)
                                        continuation.finish(throwing: abortError)
                                    }
                                    return
                                }
                            }
                        }
                        if token.isEnd {
                            state.completedSuccessfully = true
                            state.c?.cancel()
                            let wasUserCancelled = !(self?.isStreamGenerationActive(streamGen) ?? false)
                            let elapsed = CFAbsoluteTimeGetCurrent() - startTime
                            let chunksPerSec: Double = (elapsed > 0 && state.chunkCount > 0)
                                ? Double(state.chunkCount) / elapsed
                                : 0
                            let finalTtftMs = state.ttftMs ?? 0
                            let finalChunkCount = state.chunkCount
                            let tempFilesCopy = state.tempFiles
                            Task { @MainActor [weak self] in
                                if let self {
                                    self.isGenerating = false
                                    self.stats.ttftMs = finalTtftMs
                                    self.stats.totalChunks = finalChunkCount
                                    self.stats.chunksPerSec = chunksPerSec
                                    PCLog.perf(
                                        ttftMs: Int(finalTtftMs),
                                        chunks: finalChunkCount,
                                        chunksPerSec: chunksPerSec,
                                        headroomMB: MemoryStats.headroomMB
                                    )
                                    self.prefilledSegments = [
                                        PromptSegment(role: wasUserCancelled ? "__cancelled__" : "__multimodal__", content: "")
                                    ]
                                }
                                Self.cleanupTempFiles(tempFilesCopy)
                                if wasUserCancelled {
                                    continuation.finish(throwing: CancellationError())
                                } else {
                                    continuation.finish()
                                }
                            }
                        }
                    }

                continuation.onTermination = { [weak self] _ in
                    state.c?.cancel()
                    let tempFilesCopy = state.tempFiles
                    Task { @MainActor [weak self] in
                        guard let self else {
                            Self.cleanupTempFiles(tempFilesCopy)
                            return
                        }
                        if !state.completedSuccessfully {
                            await self.wrapper?.stopGenerationAndWait()
                            self.isGenerating = false
                            self.prefilledSegments = [
                                PromptSegment(role: "__cancelled__", content: "")
                            ]
                            Self.cleanupTempFiles(tempFilesCopy)
                        }
                    }
                }

                do {
                    // 多模态: 一律 reset, 不复用 KV
                    _ = await w.cleanKVCacheInBackground()
                    self.prefilledSegments = []
                    guard self.isStreamGenerationActive(streamGen) else {
                        throw CancellationError()
                    }

                    // 1. system (可空)
                    let trimmedSys = systemPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmedSys.isEmpty {
                        try await w.addTextInBackground(systemPrompt, role: "system")
                        guard self.isStreamGenerationActive(streamGen) else {
                            throw CancellationError()
                        }
                    }

                    // 2. 每张图: 落 PNG → prefill → 立刻 unlink (失败也 unlink)。
                    for (idx, img) in images.enumerated() {
                        guard self.isStreamGenerationActive(streamGen) else {
                            throw CancellationError()
                        }
                        let encoded: URL = try await Task.detached(priority: .userInitiated) {
                            try Self.writeCIImageToTempPNG(img, index: idx)
                        }.value
                        state.tempFiles.append(encoded)
                        guard self.isStreamGenerationActive(streamGen) else {
                            Self.cleanupTempFiles([encoded])
                            state.tempFiles.removeAll { $0 == encoded }
                            throw CancellationError()
                        }
                        do {
                            try await w.addImageInBackground(encoded.path)
                        } catch {
                            Self.cleanupTempFiles([encoded])
                            state.tempFiles.removeAll { $0 == encoded }
                            throw error
                        }
                        Self.cleanupTempFiles([encoded])
                        state.tempFiles.removeAll { $0 == encoded }
                    }

                    guard self.isStreamGenerationActive(streamGen) else {
                        throw CancellationError()
                    }
                    // 3. user text
                    try await w.addTextInBackground(
                        userPrompt.isEmpty ? "请描述。" : userPrompt,
                        role: "user"
                    )
                    guard self.isStreamGenerationActive(streamGen) else {
                        throw CancellationError()
                    }

                    // 4. start
                    try await w.startGeneration()
                } catch {
                    state.completedSuccessfully = true
                    state.c?.cancel()
                    self.isGenerating = false
                    self.prefilledSegments = [
                        PromptSegment(role: error is CancellationError ? "__cancelled__" : "__error__", content: "")
                    ]
                    Self.cleanupTempFiles(state.tempFiles)
                    continuation.finish(throwing: error)
                }
            }
        }
    }

    // MARK: Multimodal helpers

    /// CIImage → 临时 PNG 文件 (mtmd_ios_prefill_image 只吃文件路径)。
    /// 文件名带 uuid + index, 避免并发请求互踩。调用方负责 unlink。
    private static func writeCIImageToTempPNG(_ image: CIImage, index: Int) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
        let filename = "mtmd-img-\(UUID().uuidString)-\(index).png"
        let url = dir.appendingPathComponent(filename)

        // 用主屏色彩空间 (sRGB) 就够了 — MiniCPM-V 训练时也是 sRGB 输入。
        let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let ctx = CIContext(options: nil)
        guard let pngData = ctx.pngRepresentation(
            of: image,
            format: .RGBA8,
            colorSpace: cs,
            options: [:]
        ) else {
            throw MiniCPMVBackendError.imageEncodeFailed("CIContext.pngRepresentation returned nil")
        }
        try pngData.write(to: url, options: .atomic)
        return url
    }

    /// Decode 模型输出里的字面转义序列。
    ///
    /// 现象 (实测 MiniCPM-V 4.6 长 markdown 回复):
    ///   模型输出 "便于全面分析两者差异:\n\n---\n### 1. 模型规模与参数\n- ..."
    ///   字符串里 `\n` 是 2 个字面字符 (0x5C 0x6E), 不是真换行 (0x0A)。
    ///   MarkdownUI 看到字面 `\n` 当普通字符渲染, ### 头、--- 横线全部不识别,
    ///   整段挤在一行显示。
    ///
    /// 根因猜测 (不深追): GGUF tokenizer 把 byte-to-unicode 映射后的 newline
    /// token (Ċ) 存成了字面 escape 字符串而不是 0x0A; 或 Qwen3.5 训练数据里
    /// JSON-style escape 占比够大让模型直接学了字面 `\n` 这个 pattern。
    /// 总之 mtmd_ios 的 `common_token_to_piece` 出来就是这个样子。
    ///
    /// 只 MiniCPM-V 路径需要这一步 — Gemma 4 LiteRT 输出真换行没这毛病。
    /// 这里不走 String.replacingOccurrences 链式调用 (3 次扫整串), 改一次性
    /// O(n) 字符遍历, 减一点 streaming 路径的 per-token 开销。
    ///
    /// 已知副作用: 如果用户真的让模型输出 "JSON 里的 \\n 应该写成 \\n", 第二处
    /// 也会被解成真换行。chat UI 上几乎没人这么问, 接受这个误伤换换换行渲染。
    private static func decodeEscapes(_ s: String) -> String {
        // 快速路径: 不含 backslash 直接返回, 大部分 token 走这条
        guard s.contains("\\") else { return s }

        var out = String()
        out.reserveCapacity(s.count)
        var iter = s.makeIterator()
        while let ch = iter.next() {
            guard ch == "\\" else {
                out.append(ch)
                continue
            }
            // 看下一个字符决定怎么处理
            guard let next = iter.next() else {
                out.append("\\")  // 流末尾孤立 backslash, 保留
                break
            }
            switch next {
            case "n":  out.append("\n")
            case "t":  out.append("\t")
            case "r":  out.append("\r")
            case "\\": out.append("\\")
            case "\"": out.append("\"")
            default:
                // 其它 \X 序列不认得, 保留原样 (用户可能真要这个)
                out.append("\\")
                out.append(next)
            }
        }
        return out
    }

    /// 安静地删除一批临时文件, 失败忽略 (清理路径不让它再抛异常)。
    private static func cleanupTempFiles(_ urls: [URL]) {
        let fm = FileManager.default
        for url in urls {
            try? fm.removeItem(at: url)
        }
    }

    func generateLive(
        prompt: String,
        images: [CIImage],
        audios: [AudioInput]
    ) -> AsyncThrowingStream<String, Error> {
        if let abandoned = runtimeAbandonedError() {
            return AsyncThrowingStream { $0.finish(throwing: abandoned) }
        }
        if !audios.isEmpty {
            PCLog.debug("[MiniCPMV] generateLive: ignoring \(audios.count) audio input(s) — v4.6 has no audio encoder")
        }
        return _runLiveStream(userPrompt: prompt, frames: images)
    }

    /// Live 模式推理流。跟 multimodal 路径同款 sink/perf/cleanup, 但 KV 语义不同:
    ///   - **不 cleanKVCache** — 跨轮累积上下文
    ///   - **addFrame 而非 addImage** — 走视频帧 API (语义对齐 OpenBMB demo)
    ///   - **JPEG 50% 落盘** — 视频帧不需要无损
    ///   - **不 stamp prefilledSegments** — Live 与 chat 文本 KV tracker 是两套 state
    ///
    /// **事务串行化 gate**: 每一笔 generateLive 视作完整事务, 包含 prefill (frames+text)
    /// → cmtmd_loop → token.isEnd/cancel/drain。新事务进来时先 cancel 前一笔 + stopGeneration,
    /// 等前一笔 body 退出再开始 prefill。详见 `liveTxTail` 注释。
    private func _runLiveStream(
        userPrompt: String,
        frames: [CIImage]
    ) -> AsyncThrowingStream<String, Error> {
        let streamGen = beginStreamGeneration()
        return AsyncThrowingStream { continuation in
            enqueueLiveTxTail { previousTail in
                Task { @MainActor [weak self] in
                    guard let self else {
                        continuation.finish(throwing: CancellationError())
                        return
                    }
                    if let abandoned = self.runtimeAbandonedError() {
                        continuation.finish(throwing: abandoned)
                        return
                    }
                    if let previousTail {
                        previousTail.cancel()
                        await self.wrapper?.stopGenerationAndWait()
                        await previousTail.value
                    }
                    await self.runLiveTransactionBody(
                        userPrompt: userPrompt,
                        frames: frames,
                        streamGen: streamGen,
                        continuation: continuation
                    )
                }
            }
        }
    }

    @MainActor
    private func runLiveTransactionBody(
        userPrompt: String,
        frames: [CIImage],
        streamGen: UInt64,
        continuation: AsyncThrowingStream<String, Error>.Continuation
    ) async {
        if let abandoned = runtimeAbandonedError() {
            continuation.finish(throwing: abandoned)
            return
        }
        if Task.isCancelled || !isStreamGenerationActive(streamGen) {
            continuation.finish(throwing: CancellationError())
            return
        }
        guard isLoaded, let w = wrapper else {
            continuation.finish(throwing: ModelBackendError.modelNotLoaded)
            return
        }
        if !isLiveMode {
            // 防御: 调用方没 enterLiveMode 就直接调 generateLive。我们不
            // hard-fail (LiveModeEngine 的契约会保证顺序), 但打 warn 提醒。
            PCLog.debug("[MiniCPMV] ⚠️ generateLive called before enterLiveMode — KV may be in unexpected state")
        }

        isGenerating = true

        final class StreamState: @unchecked Sendable {
            var c: AnyCancellable?
            var completedSuccessfully: Bool = false
            var ttftMs: Double?
            var chunkCount: Int = 0
            var tempFiles: [URL] = []
            // 完成信号: 任一退出路径 (isEnd / onTermination / cancel) 都通过这里
            // yield 一次, 让 body 末尾的 for-await 能 break 退出。幂等。
            var doneCont: AsyncStream<Void>.Continuation?
            let doneLock = NSLock()
            var doneSignaled = false
            // close-text 是否已经被 await 过。abortDuringPrefill 走完 close-text 后
            // 置 true, onTermination 见到 true 就跳过 — 避免双重 close-text 让
            // 第二份 prefill_text 排在下一笔事务的 prefill 之后, 撞 ctx。
            var closeTextHandled = false
            var memoryAbortTask: Task<Void, Never>?

            func signalDone() {
                doneLock.lock()
                let already = doneSignaled
                if !already { doneSignaled = true }
                doneLock.unlock()
                guard !already else { return }
                doneCont?.yield()
                doneCont?.finish()
            }
        }
        let state = StreamState()
        let startTime = CFAbsoluteTimeGetCurrent()
        let headroomFloor = self.currentHeadroomFloorMB
        let (doneStream, doneCont) = AsyncStream<Void>.makeStream()
        state.doneCont = doneCont

        state.c = w.$currentToken
            .dropFirst()
            .sink { [weak self] token in
                if !token.content.isEmpty {
                    if state.ttftMs == nil {
                        state.ttftMs = (CFAbsoluteTimeGetCurrent() - startTime) * 1000
                    }
                    state.chunkCount += 1
                    // decodeEscapes: 字面 `\n` → 真换行。Live 也走 markdown UI
                    // (虽然 TTS 朗读时 sanitizer 会再扁平化掉换行)
                    continuation.yield(Self.decodeEscapes(token.content))

                    if !token.isEnd, state.chunkCount % 32 == 0 {
                        let currentHeadroom = MemoryStats.headroomMB
                        if currentHeadroom < headroomFloor {
                            PCLog.debug("[MEM] ⚠️ MiniCPMV live headroom \(currentHeadroom) MB < floor \(headroomFloor) MB at chunk \(state.chunkCount), stopping")
                            state.completedSuccessfully = true
                            state.closeTextHandled = true
                            state.c?.cancel()
                            self?.wrapper?.stopGeneration()
                            let elapsed = CFAbsoluteTimeGetCurrent() - startTime
                            let chunksPerSec: Double = (elapsed > 0 && state.chunkCount > 0)
                                ? Double(state.chunkCount) / elapsed
                                : 0
                            let finalTtftMs = state.ttftMs ?? 0
                            let finalChunkCount = state.chunkCount
                            let tempFilesCopy = state.tempFiles
                            let abortError = LiteRTMemoryGuardError.headroomExhausted(
                                availableMB: currentHeadroom,
                                floorMB: headroomFloor
                            )
                            // 挂载到 state.memoryAbortTask 由 runLiveTransactionBody 统一 await 收尾，
                            // 严禁逃逸出 liveTxTail 串行门控污染下一笔 Live 事务，同时彻底清理脏 KV 释放内存。
                            state.memoryAbortTask = Task { @MainActor [weak self] in
                                guard let self else {
                                    Self.cleanupTempFiles(tempFilesCopy)
                                    continuation.finish(throwing: abortError)
                                    state.signalDone()
                                    return
                                }
                                if let activeWrapper = self.wrapper {
                                    await activeWrapper.stopGenerationAndWait()
                                    _ = await activeWrapper.cleanKVCacheInBackground()
                                    // 仍在活跃 Live 会话且底层包装器未被替换时，重注系统提示保持后续轮次人设与规则完整。
                                    if self.isLiveMode,
                                       self.wrapper === activeWrapper,
                                       let preservedPrompt = self.liveSystemPrompt,
                                       !preservedPrompt.isEmpty {
                                        do {
                                            try await activeWrapper.addTextInBackground(preservedPrompt, role: "system")
                                        } catch {
                                            PCLog.debug("[MiniCPMV] Failed to reinject live system prompt after memory pressure abort: \(error.localizedDescription)")
                                        }
                                    }
                                }
                                self.isGenerating = false
                                self.stats.ttftMs = finalTtftMs
                                self.stats.totalChunks = finalChunkCount
                                self.stats.chunksPerSec = chunksPerSec
                                PCLog.perf(
                                    ttftMs: Int(finalTtftMs),
                                    chunks: finalChunkCount,
                                    chunksPerSec: chunksPerSec,
                                    headroomMB: currentHeadroom
                                )
                                Self.cleanupTempFiles(tempFilesCopy)
                                continuation.finish(throwing: abortError)
                                state.signalDone()
                            }
                            return
                        }
                    }
                }
                if token.isEnd {
                    state.completedSuccessfully = true
                    state.c?.cancel()
                    let wasUserCancelled = !(self?.isStreamGenerationActive(streamGen) ?? false)
                    let elapsed = CFAbsoluteTimeGetCurrent() - startTime
                    let chunksPerSec: Double = (elapsed > 0 && state.chunkCount > 0)
                        ? Double(state.chunkCount) / elapsed
                        : 0
                    let finalTtftMs = state.ttftMs ?? 0
                    let finalChunkCount = state.chunkCount
                    let tempFilesCopy = state.tempFiles
                    Task { @MainActor [weak self] in
                        if let self {
                            self.isGenerating = false
                            self.stats.ttftMs = finalTtftMs
                            self.stats.totalChunks = finalChunkCount
                            self.stats.chunksPerSec = chunksPerSec
                            PCLog.perf(
                                ttftMs: Int(finalTtftMs),
                                chunks: finalChunkCount,
                                chunksPerSec: chunksPerSec,
                                headroomMB: MemoryStats.headroomMB
                            )
                        }
                        Self.cleanupTempFiles(tempFilesCopy)
                        if wasUserCancelled {
                            continuation.finish(throwing: CancellationError())
                        } else {
                            continuation.finish()
                        }
                        state.signalDone()
                    }
                }
            }

        continuation.onTermination = { [weak self] _ in
            state.c?.cancel()
            let tempFilesCopy = state.tempFiles
            Task { @MainActor [weak self] in
                guard let self else {
                    Self.cleanupTempFiles(tempFilesCopy)
                    // self 已 dealloc, 没人能再 signalDone — 兜底一次, 防止上游 await 卡死。
                    state.signalDone()
                    return
                }
                // 自然完成路径: token.isEnd 的 sink handler 自己会调一个 Task @MainActor
                // 更新 isGenerating / stats / cleanup + signalDone。我们这里**不**抢着
                // signalDone — 否则有 race: 如果 onTermination 的 Task 比 sink 的 Task
                // 先跑到 MainActor, doneStream 已 yield, body 已返回, 下一笔事务可能
                // 已经开始; 这时 sink 的 Task 才把 isGenerating=false / stats 覆盖,
                // 污染新事务的状态。
                if state.completedSuccessfully {
                    return
                }
                // 跳过 close-text 的另一条件: abortDuringPrefill 或 error 路径
                // 已经处理过 — 避免双重 close-text 让第二份排在下一笔事务的 prefill 之后撞 ctx。
                let skipCloseText = state.closeTextHandled
                if !skipCloseText {
                    // Live 模式 cancel: 先等待底层生成循环彻底退出，再通过串行队列补写闭合标记保留上下文
                    if let activeWrapper = self.wrapper {
                        await activeWrapper.stopGenerationAndWait()
                        self.isGenerating = false
                        try? await activeWrapper.addTextInBackground(" ", role: "assistant")
                    } else {
                        self.isGenerating = false
                    }
                    state.closeTextHandled = true

                    Self.cleanupTempFiles(tempFilesCopy)
                }
                state.signalDone()
            }
        }

        // 早退辅助: 被 cancel-drain 时, 清掉 sink/临时文件 + 补 close-text。
        // 走到这里说明 startGeneration 还没发生 (或 prefill 刚开始), 但保险起见
        // 仍然补一次空格 assistant turn (idempotent, 多个空 turn 也无害)。
        //
        // 注意 closeTextHandled 必须在 continuation.finish() 之前置 true —
        // finish() 会同步触发 onTermination 的闭包注册的 Task。Task 体内访问
        // closeTextHandled 时已经看到 true, 跳过自己的 close-text。
        func abortDuringPrefill() async {
            state.c?.cancel()
            self.isGenerating = false
            Self.cleanupTempFiles(state.tempFiles)
            try? await w.addTextInBackground(" ", role: "assistant")
            state.closeTextHandled = true
            continuation.finish()
            state.signalDone()
        }

        do {
            // Live: 不 reset KV — 跨轮累积是核心特性

            // 1. 每帧落 JPEG → addFrameInBackground → 立刻 unlink
            //    用 detached task 把 JPEG 编码扔到后台, 不卡 main。
            //    每个 await 前后插 Task.isCancelled 检查, 让 cancel-drain 能尽早 bail。
            for (idx, img) in frames.enumerated() {
                if Task.isCancelled {
                    await abortDuringPrefill()
                    return
                }
                let encoded: URL = try await Task.detached(priority: .userInitiated) {
                    try Self.writeCIImageToTempJPEG(img, index: idx)
                }.value
                state.tempFiles.append(encoded)
                do {
                    try await w.addFrameInBackground(encoded.path)
                } catch {
                    Self.cleanupTempFiles([encoded])
                    state.tempFiles.removeAll { $0 == encoded }
                    throw error
                }
                Self.cleanupTempFiles([encoded])
                state.tempFiles.removeAll { $0 == encoded }
            }
            if Task.isCancelled {
                await abortDuringPrefill()
                return
            }

            // 2. user text — Live 里 prompt 是 PromptBuilder.buildLiveVoiceUserPrompt
            //    的输出 (transcript + 可选 system event marker), 走 user role
            try await w.addTextInBackground(userPrompt, role: "user")
            if Task.isCancelled {
                await abortDuringPrefill()
                return
            }

            // 3. start
            try await w.startGeneration()
        } catch {
            // 关键: 先标 closeTextHandled = true 再 finish(throwing:)。
            // finish(throwing:) 会同步触发 onTermination 注册一个 Task @MainActor,
            // 那个 Task 看到 closeTextHandled=true 才会跳过 close-text。
            // 否则它会异步去 cmtmd_prefill_text — 而 signalDone 已经放行下一笔事务,
            // 两份 prefill_text 撞同一个 ctx, 回到原来的闪退根因。
            //
            // 错误路径本来就没开始正常 assistant decode (大概率挂在 frame prefill 或
            // user-role prefill), KV 里也没残留悬空的 assistant turn, 不需要补
            // close-text。
            state.closeTextHandled = true
            continuation.finish(throwing: error)
            state.c?.cancel()
            self.isGenerating = false
            Self.cleanupTempFiles(state.tempFiles)
            state.signalDone()
            // Live 错误不 stamp __error__ — 它是 chat tracker 的状态, Live 用不到
            return
        }

        // 等事务完成。三条路径汇合: token.isEnd / onTermination / Task.isCancelled。
        // AsyncStream 的迭代器在 Task 被 cancel 时会返回 nil 让 for-await 退出；
        // 若存在在途内存熔断收尾任务，必须在此显式 await 完成，确保不会在新事务取消旧 liveTxTail 时逃逸门控。
        for await _ in doneStream { break }
        if let abortTask = state.memoryAbortTask {
            await abortTask.value
        }

        // 兜底: 如果是 cancel-drain 在 cmtmd_loop 运行中走到这里, sink 不会
        // emit isEnd, onTermination 也不一定触发 (consumer 还在等流, 没主动取消)。
        // 必须:
        //   - 显式 continuation.finish() 让消费端走出 for-try-await, 否则上游卡 15s 超时
        //   - 补 close-text 让 KV 状态干净给下一笔事务
        if Task.isCancelled && !state.completedSuccessfully && !state.closeTextHandled {
            await w.stopGenerationAndWait()
            isGenerating = false
            try? await w.addTextInBackground(" ", role: "assistant")
            state.closeTextHandled = true
            Self.cleanupTempFiles(state.tempFiles)
            continuation.finish()
        }
    }

    /// CIImage → 临时 JPEG (50% 质量)。Live 视频帧专用 —
    /// 比 PNG 编码快 5-10×, 文件小 ~80%, 视觉无损失对 vision model 训练数据分布
    /// 几乎无影响 (训练集里大量是 JPEG)。
    private static func writeCIImageToTempJPEG(_ image: CIImage, index: Int) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
        let filename = "mtmd-frame-\(UUID().uuidString)-\(index).jpg"
        let url = dir.appendingPathComponent(filename)

        let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let ctx = CIContext(options: nil)
        guard let jpegData = ctx.jpegRepresentation(
            of: image,
            colorSpace: cs,
            options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.5]
        ) else {
            throw MiniCPMVBackendError.imageEncodeFailed("CIContext.jpegRepresentation returned nil")
        }
        try jpegData.write(to: url, options: .atomic)
        return url
    }

    private var currentHeadroomFloorMB: Int {
        if let id = loadedModelID,
           let descriptor = ModelDescriptor.allModels.first(where: { $0.id == id }) {
            return descriptor.runtimeProfile.headroomFloorMB
        }
        return MLXModelProfiles.miniCPMV_4_6.headroomFloorMB
    }

    // MARK: - Backend-specific overrides

    func setPreferredBackend(_ backend: String) {
        // MiniCPM-V 通过 MTMDParams.useGPU + mmprojUseGPU 控制 GPU/CPU,
        // 这里记下偏好, 下次 load 时生效。已加载的 engine 不会自动重启。
        preferGPU = (backend.lowercased() == "gpu")
    }

    func setEnableSpeculativeDecoding(_ enabled: Bool) {
        // MiniCPM-V 没有 MTP speculative decoding, 此开关无意义, no-op。
        // 协议里有这个方法是 LiteRT 专有的, 默认实现就是 no-op, 我们这里
        // 显式覆盖一个空 body 让意图清晰。
        _ = enabled
    }

    // KV session 相关 (revertToTextOnly, resetKVSession, prepareForSessionGroupTransition,
    // lastKVPrefillTokens, kvSessionActive, sessionHasContext) 全部走协议默认实现
    // (no-op / 0 / false), MiniCPM-V 没有 LiteRT 那种 persistent KV session 概念。
}

// MARK: - Errors

public enum MiniCPMVBackendError: LocalizedError {
    case notImplemented(String)
    case bundleResolutionFailed(String)
    case imageEncodeFailed(String)

    public var errorDescription: String? {
        switch self {
        case .notImplemented(let what):
            return tr(
                "MiniCPM-V 后端尚未实现: \(what)",
                "MiniCPM-V backend not implemented yet: \(what)",
                "MiniCPM-V バックエンドは未実装です: \(what)"
            )
        case .bundleResolutionFailed(let modelID):
            return tr(
                "找不到 MiniCPM-V 模型 \(modelID) 的文件路径",
                "Cannot resolve MiniCPM-V model \(modelID) file paths",
                "MiniCPM-V モデル \(modelID) のファイルパスが見つかりません"
            )
        case .imageEncodeFailed(let reason):
            return tr(
                "图像编码失败 (CIImage → PNG): \(reason)",
                "Image encode failed (CIImage → PNG): \(reason)",
                "画像のエンコードに失敗しました (CIImage → PNG): \(reason)"
            )
        }
    }
}
