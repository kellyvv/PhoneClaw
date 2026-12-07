//
//  MTMDWrapper.swift
//  MiniCPM-V-demo
//
//  Created by AI Assistant on 2024/12/19.
//

import Foundation
import Combine
internal import CMTMDBridge


/// MTMD 多模态推理包装器
@MainActor
public class MTMDWrapper: ObservableObject {
    
    // MARK: - Published Properties
    
    /// 当前输出 Token
    @Published public private(set) var currentToken: MTMDToken = .empty
    
    /// 完整的输出内容
    @Published public private(set) var fullOutput: String = ""
    
    /// 生成状态
    @Published public private(set) var generationState: MTMDGenerationState = .idle
    
    /// 初始化状态
    @Published public private(set) var initializationState: MTMDInitializationState = .notInitialized
    
    /// 是否有内容可以生成
    @Published public private(set) var hasContent: Bool = false
    
    // MARK: - Private Properties

    /// 封装底层 C 上下文指针与跨线程取消信号。
    /// `pointer` 仅允许在专用串行调度队列 `contextQueue` 内读写和调用 `cmtmd_*` 接口，
    /// 从根源消除 `cmtmd_loop` / `cmtmd_prefill_*` 与 `cmtmd_free` 的并发释放后使用风险。
    private final class ContextStateBox: @unchecked Sendable {
        var pointer: OpaquePointer?
        /// 当前指针所属初始化代际编号，用于跨代际回滚与重置时精确比对，根除堆地址复用引发的 ABA 误释放。
        var pointerGeneration: UInt64 = 0

        private let cancelLock = NSLock()
        private var _isGenerationCancelled = false

        var isGenerationCancelled: Bool {
            cancelLock.lock()
            defer { cancelLock.unlock() }
            return _isGenerationCancelled
        }

        func setGenerationCancelled(_ cancelled: Bool) {
            cancelLock.lock()
            _isGenerationCancelled = cancelled
            cancelLock.unlock()
        }
    }

    private enum LoopStepOutcome: Sendable {
        case produced(tokenBytes: Data, isEnd: Bool)
        case aborted
        case missingContext
    }

    /// 串行化全部底层 C 上下文调用的专用队列
    private let contextQueue = DispatchQueue(label: "ai.phoneclaw.mtmd.context", qos: .userInitiated)

    /// 底层 C 上下文与取消状态盒
    private let contextBox = ContextStateBox()

    /// 生成参数
    private var params: MTMDParams?

    /// 生成任务及递增轮次编号
    private var generationTask: Task<Void, Never>?
    private var generationTaskID: UInt64 = 0
    /// 上下文初始化与重置代际编号，防止异步初始化完成回主线程时覆盖并发 `reset()` 的状态。
    private var contextGeneration: UInt64 = 0

    /// 跨 token piece 缓冲尾部 partial UTF-8 字节, 避免一个汉字被切到多个
    /// token piece 时 `String(cString:)` 把 invalid 序列替换成 U+FFFD (��)。
    ///
    /// 背景: llama.cpp 的 token piece 按 BPE token 边界切, 跟 UTF-8 codepoint
    /// 边界完全不对齐。一个中文字 (3 字节 UTF-8) 经常被切成 2 个 token piece,
    /// 每个 piece 单独不是合法 UTF-8 序列。Swift `String(cString:)` 默认把
    /// invalid bytes 替换成 `\u{FFFD}`, 表现为乱码 `��`。
    ///
    /// 修复策略: 把 piece 当字节流拼到这个 buffer, 每次取出最长合法 UTF-8
    /// 前缀作为本轮 tokenString, partial 尾部留给下一个 token piece。
    /// 流末尾 (is_end=true) 时即使有 leftover 也强制 lossy decode 吐出, 避免
    /// EOS 之前的字节永远憋着。
    private var pendingUTF8Bytes: Data = Data()

    // MARK: - Initialization
    
    public init() {
        print("MTMDWrapper: 初始化")
    }
    
    deinit {
        contextBox.setGenerationCancelled(true)
        generationTask?.cancel()
        generationTask = nil

        // 统一投递至串行 contextQueue 释放底层上下文，严格排在队列中任何在途 C 调用之后
        let box = contextBox
        contextQueue.async {
            if let ctx = box.pointer {
                cmtmd_free(ctx)
                box.pointer = nil
                box.pointerGeneration = 0
            }
        }

        print("MTMDWrapper: 析构函数清理完成")
    }

    // MARK: - Public Methods

    /// 初始化 MTMD 上下文
    /// - Parameter params: 初始化参数
    public func initialize(with params: MTMDParams) async throws {
        guard initializationState != .initializing else {
            throw MTMDError.alreadyInitializing
        }

        guard initializationState != .initialized else {
            throw MTMDError.alreadyInitialized
        }

        contextGeneration &+= 1
        let initGeneration = contextGeneration
        updateInitializationState(.initializing)
        if let activeTask = generationTask {
            let activeTaskID = generationTaskID
            contextBox.setGenerationCancelled(true)
            activeTask.cancel()
            await activeTask.value
            if generationTaskID == activeTaskID {
                generationTask = nil
            }
        }
        guard contextGeneration == initGeneration else {
            throw CancellationError()
        }
        let box = contextBox

        // 在串行 contextQueue 上初始化 C 上下文，写入指针的同时登记所属代际；
        // 裸指针绝不跨出 contextQueue 边界，仅回传创建成功布尔值，彻底消除跨并发域非 Sendable 捕获与 ABA 风险。
        let didCreateContext: Bool = await withCheckedContinuation { continuation in
            contextQueue.async {
                if let oldCtx = box.pointer {
                    cmtmd_free(oldCtx)
                    box.pointer = nil
                    box.pointerGeneration = 0
                }

                let ctx = params.modelPath.withCString { modelPathC in
                    params.mmprojPath.withCString { mmprojPathC in
                        params.coremlPath.withCString { coremlPathC in
                            cmtmd_init(
                                modelPathC,
                                mmprojPathC,
                                coremlPathC,
                                Int32(params.nPredict),
                                Int32(params.nCtx),
                                Int32(params.nThreads),
                                params.temperature,
                                params.useGPU,
                                params.mmprojUseGPU,
                                params.warmup,
                                Int32(params.imageMaxSliceNums)
                            )
                        }
                    }
                }
                if let ctx {
                    box.pointer = ctx
                    box.pointerGeneration = initGeneration
                    box.setGenerationCancelled(false)
                }
                continuation.resume(returning: ctx != nil)
            }
        }

        // 若初始化挂起期间被并发 reset() 或新一轮 initialize() 打断：
        // 1. 仅当底层指针所属代际仍精确匹配本轮 initGeneration 时才释放，从根源免疫堆地址复用 ABA；
        // 2. 严禁覆写新代际的 initializationState（reset 已同步置为 .notInitialized，新 init 已拥有自身状态）。
        guard contextGeneration == initGeneration else {
            if didCreateContext {
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    contextQueue.async {
                        if let ctx = box.pointer, box.pointerGeneration == initGeneration {
                            cmtmd_free(ctx)
                            box.pointer = nil
                            box.pointerGeneration = 0
                        }
                        continuation.resume()
                    }
                }
            }
            throw CancellationError()
        }

        guard didCreateContext else {
            initializationState = .notInitialized
            throw MTMDError.initializationFailed("无法创建 MTMD 上下文")
        }

        self.params = params
        self.initializationState = .initialized
        print("MTMDWrapper: 初始化成功")
    }

    /// addImageInBackground / addFrameInBackground 默认超时（秒）。
    ///
    /// MiniCPM-V 4.6 + 9 切片 + 首次 ANE 编译，最坏路径在老设备上也通常 < 60s。
    /// 给 180s 是为了"宁可慢但保住功能"，超过这个时间几乎一定是 ANE driver
    /// 卡住或者磁盘 IO 卡住，应当上报失败让 UI 兜底。
    nonisolated public static let defaultPrefillTimeoutSeconds: TimeInterval = 180

    /// 在后台线程中添加图片（非 @MainActor 版本）
    /// - Parameters:
    ///   - imagePath: 图片路径
    ///   - timeoutSeconds: 等待 mtmd_ios_prefill_image 的最长时间。超时即抛
    ///     `MTMDError.timeout`，让上层（cell 进度条 / "预处理耗时" 文本）能
    ///     走兜底分支，而不是永远卡在没有耗时的状态。
    ///     注意：由于 C++ 同步 API 没法被中断，超时后底层调用仍会在后台跑完，
    ///     但 Swift 这边已经放手，UI 不再被它绑住。
    public func addImageInBackground(_ imagePath: String,
                                     timeoutSeconds: TimeInterval = MTMDWrapper.defaultPrefillTimeoutSeconds) async throws {
        guard initializationState == .initialized else {
            throw MTMDError.contextNotInitialized
        }

        let box = contextBox
        try await runWithWatchdog(
            timeoutSeconds: timeoutSeconds,
            timeoutMessage: "addImageInBackground timed out after \(Int(timeoutSeconds))s (image=\(imagePath))"
        ) { [contextQueue] resumeOnce in
            contextQueue.async {
                guard let ctx = box.pointer else {
                    resumeOnce(.failure(MTMDError.contextNotInitialized))
                    return
                }
                let result = imagePath.withCString { cmtmd_prefill_image(ctx, $0) }

                if result != 0 {
                    let errorMessage = cmtmd_get_last_error(ctx)
                    let error = errorMessage != nil ? String(cString: errorMessage!) : "Unknown error"
                    print("MTMDWrapper: addImageInBackground failed, imagePath=\(imagePath), error=\(error)")
                    resumeOnce(.failure(MTMDError.imageLoadFailed(error)))
                } else {
                    Task { @MainActor in
                        self.hasContent = true
                        resumeOnce(.success(()))
                    }
                }
            }
        }
    }

    public func addFrameInBackground(_ imagePath: String,
                                     timeoutSeconds: TimeInterval = MTMDWrapper.defaultPrefillTimeoutSeconds) async throws {
        guard initializationState == .initialized else {
            throw MTMDError.contextNotInitialized
        }

        let box = contextBox
        try await runWithWatchdog(
            timeoutSeconds: timeoutSeconds,
            timeoutMessage: "addFrameInBackground timed out after \(Int(timeoutSeconds))s (frame=\(imagePath))"
        ) { [contextQueue] resumeOnce in
            contextQueue.async {
                guard let ctx = box.pointer else {
                    resumeOnce(.failure(MTMDError.contextNotInitialized))
                    return
                }
                let result = imagePath.withCString { cmtmd_prefill_frame(ctx, $0) }

                if result != 0 {
                    let errorMessage = cmtmd_get_last_error(ctx)
                    let error = errorMessage != nil ? String(cString: errorMessage!) : "Unknown error"
                    print("MTMDWrapper: addFrameInBackground failed, imagePath=\(imagePath), error=\(error)")
                    resumeOnce(.failure(MTMDError.imageLoadFailed(error)))
                } else {
                    Task { @MainActor in
                        self.hasContent = true
                        resumeOnce(.success(()))
                    }
                }
            }
        }
    }

    /// 在后台串行队列中添加文本
    /// - Parameters:
    ///   - text: 文本内容
    ///   - role: 角色（user/assistant）
    public func addTextInBackground(_ text: String, role: String = "user") async throws {
        guard initializationState == .initialized else {
            throw MTMDError.contextNotInitialized
        }

        let box = contextBox
        return try await withCheckedThrowingContinuation { continuation in
            contextQueue.async {
                guard let ctx = box.pointer else {
                    continuation.resume(throwing: MTMDError.contextNotInitialized)
                    return
                }
                let result = text.withCString { textC in
                    role.withCString { roleC in
                        cmtmd_prefill_text(ctx, textC, roleC)
                    }
                }

                if result != 0 {
                    let errorMessage = cmtmd_get_last_error(ctx)
                    let error = errorMessage != nil ? String(cString: errorMessage!) : "Unknown error"
                    continuation.resume(throwing: MTMDError.textAddFailed(error))
                } else {
                    Task { @MainActor in
                        self.hasContent = true
                        continuation.resume()
                    }
                }
            }
        }
    }

    /// 开始生成
    public func startGeneration() async throws {
        guard initializationState == .initialized else {
            throw MTMDError.contextNotInitialized
        }

        guard hasContent else {
            throw MTMDError.noContentToGenerate
        }

        // 允许在空闲或已完成状态下重新开始生成
        guard generationState == .idle || generationState == .completed else {
            throw MTMDError.generationInProgress
        }

        // 若上一轮被取消的任务仍在收尾，先等待其完全退出再启动新任务
        if let previousTask = generationTask {
            contextBox.setGenerationCancelled(true)
            previousTask.cancel()
            await previousTask.value
            generationTask = nil
        }

        guard initializationState == .initialized else {
            throw MTMDError.contextNotInitialized
        }

        contextBox.setGenerationCancelled(false)
        updateGenerationState(.generating)

        generationTaskID &+= 1
        let taskID = generationTaskID
        generationTask = Task { [weak self] in
            await self?.performGeneration(taskID: taskID)
        }
    }

    /// 停止生成。幂等 — 多次调用只在首次"由 active → completed"时打日志。
    /// 注意：此处仅发出取消信号而不提前清空 `generationTask` 引用，
    /// 以便后续 `stopGenerationAndWait()` 或 `reset()` 能可靠 `await` 在途生成任务收敛。
    public func stopGeneration() {
        contextBox.setGenerationCancelled(true)
        generationTask?.cancel()
        if generationState != .completed {
            updateGenerationState(.completed)
            print("MTMDWrapper: 生成已停止")
        }
    }

    /// 请求停止生成并异步等待底层生成循环彻底退出，保障后续预填充或释放上下文串行安全。
    public func stopGenerationAndWait() async {
        stopGeneration()
        if let activeTask = generationTask {
            await activeTask.value
        }
    }

    /// 清空 KV cache 但保留模型上下文 — 投递至 FIFO 串行 `contextQueue` 执行，严禁在主线程 `sync` 阻塞触发看门狗。
    @discardableResult
    public func cleanKVCache() -> Bool {
        guard initializationState == .initialized else { return false }
        fullOutput = ""
        hasContent = false
        let box = contextBox
        contextQueue.async {
            guard let ctx = box.pointer else { return }
            _ = cmtmd_clean_kv_cache(ctx)
        }
        return true
    }

    /// 异步清空 KV cache 并等待底层串行队列执行完毕（不阻塞主线程）。
    @discardableResult
    public func cleanKVCacheInBackground() async -> Bool {
        guard initializationState == .initialized else { return false }
        fullOutput = ""
        hasContent = false
        let box = contextBox
        return await withCheckedContinuation { continuation in
            contextQueue.async {
                guard let ctx = box.pointer else {
                    continuation.resume(returning: false)
                    return
                }
                continuation.resume(returning: cmtmd_clean_kv_cache(ctx))
            }
        }
    }

    /// 运行时调整单张图最大切片数（非阻塞投递至 FIFO 串行队列，后续图像预填充严格保序生效）。
    public func setImageMaxSliceNums(_ n: Int) {
        guard initializationState == .initialized else {
            print("MTMDWrapper: setImageMaxSliceNums 调用时上下文未就绪，nop")
            return
        }
        let box = contextBox
        contextQueue.async {
            guard let ctx = box.pointer else { return }
            cmtmd_set_image_max_slice_nums(ctx, Int32(n))
        }
        print("MTMDWrapper: image_max_slice_nums 已排入队列切换为 \(n)")
    }

    /// 异步调整单张图最大切片数并等待底层串行队列设置完成（不阻塞主线程）。
    public func setImageMaxSliceNumsInBackground(_ n: Int) async {
        guard initializationState == .initialized else {
            print("MTMDWrapper: setImageMaxSliceNumsInBackground 调用时上下文未就绪，nop")
            return
        }
        let box = contextBox
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            contextQueue.async {
                if let ctx = box.pointer {
                    cmtmd_set_image_max_slice_nums(ctx, Int32(n))
                }
                continuation.resume()
            }
        }
        print("MTMDWrapper: image_max_slice_nums 已切换为 \(n)")
    }

    /// 重置上下文：先递增代际阻断在途初始化，请求停止并等待生成循环完整退出，再在串行 `contextQueue` 上释放旧代际 `ctx`。
    public func reset() async {
        contextGeneration &+= 1
        let resetGeneration = contextGeneration
        initializationState = .notInitialized
        stopGeneration()
        if let activeTask = generationTask {
            let activeTaskID = generationTaskID
            await activeTask.value
            if generationTaskID == activeTaskID {
                generationTask = nil
            }
        }

        let box = contextBox
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            contextQueue.async {
                if let ctx = box.pointer, box.pointerGeneration < resetGeneration {
                    cmtmd_free(ctx)
                    box.pointer = nil
                    box.pointerGeneration = 0
                }
                continuation.resume()
            }
        }

        // 若挂起等待期间已有新一轮 initialize() 递增了代际，严禁覆盖新代际状态与参数。
        guard contextGeneration == resetGeneration else { return }

        // 重置状态
        initializationState = .notInitialized
        generationState = .idle
        currentToken = .empty
        fullOutput = ""
        pendingUTF8Bytes = Data()
        hasContent = false
        params = nil

        print("MTMDWrapper: 上下文已重置")
    }

    /// 清理资源
    public func cleanup() async {
        await reset()
    }

    // MARK: - Private Methods

    /// 执行生成
    private func performGeneration(taskID: UInt64) async {
        defer {
            if self.generationTaskID == taskID {
                self.generationTask = nil
            }
        }

        guard initializationState == .initialized else {
            updateGenerationState(.failed(.contextNotInitialized))
            return
        }

        fullOutput = ""
        pendingUTF8Bytes = Data()  // 新一轮生成开始, 清掉上一轮可能残留的 partial 字节
        let box = contextBox

        // 生成循环
        while !Task.isCancelled, !box.isGenerationCancelled {
            let outcome = await withCheckedContinuation { (continuation: CheckedContinuation<LoopStepOutcome, Never>) in
                contextQueue.async {
                    if box.isGenerationCancelled {
                        continuation.resume(returning: .aborted)
                        return
                    }
                    guard let ctx = box.pointer else {
                        continuation.resume(returning: .missingContext)
                        return
                    }

                    let cToken = cmtmd_loop(ctx)
                    var pieceData = Data()
                    if let rawPtr = cToken.token {
                        defer { cmtmd_string_free(rawPtr) }
                        let len = Int(strlen(rawPtr))
                        if len > 0 {
                            pieceData = Data(bytes: rawPtr, count: len)
                        }
                    }

                    if box.isGenerationCancelled {
                        continuation.resume(returning: .aborted)
                        return
                    }
                    continuation.resume(returning: .produced(tokenBytes: pieceData, isEnd: cToken.is_end))
                }
            }

            switch outcome {
            case .missingContext:
                if !Task.isCancelled, !box.isGenerationCancelled {
                    updateGenerationState(.failed(.contextNotInitialized))
                }
                return

            case .aborted:
                return

            case .produced(let tokenBytes, let isEnd):
                if Task.isCancelled || box.isGenerationCancelled {
                    return
                }
                if !tokenBytes.isEmpty {
                    pendingUTF8Bytes.append(tokenBytes)
                }

                var tokenString: String
                if isEnd {
                    tokenString = String(data: pendingUTF8Bytes, encoding: .utf8)
                        ?? String(decoding: pendingUTF8Bytes, as: UTF8.self)
                    pendingUTF8Bytes = Data()
                } else {
                    let (decoded, leftover) = Self.extractLongestValidUTF8Prefix(pendingUTF8Bytes)
                    pendingUTF8Bytes = leftover
                    tokenString = decoded
                }

                currentToken = MTMDToken(content: tokenString, isEnd: isEnd)
                if fullOutput.isEmpty && tokenString == "\n" {
                    tokenString = ""
                }
                fullOutput += tokenString

                if isEnd {
                    updateGenerationState(.completed)
                    return
                }
            }

            // 避免过度占用 CPU
            try? await Task.sleep(nanoseconds: 10_000_000) // 10ms
        }
    }

    /// 从 buffer 里取出最长合法 UTF-8 前缀, 把剩余 partial 字节留给下一个 token piece。
    ///
    /// UTF-8 字符最长 4 字节, 所以最多回退 3 字节就一定能找到合法前缀
    /// (或者发现剩下整段都是垃圾)。时间复杂度 O(min(4, n))。
    private static func extractLongestValidUTF8Prefix(_ data: Data) -> (decoded: String, leftover: Data) {
        if data.isEmpty { return ("", Data()) }
        let maxLeftover = min(3, data.count)
        for tail in 0...maxLeftover {
            let validLen = data.count - tail
            let head = data.prefix(validLen)
            if let str = String(data: head, encoding: .utf8) {
                return (str, Data(data.suffix(tail)))
            }
        }
        // 全部字节都不是合法 UTF-8 起始序列, 极少见。当脏数据丢弃, 不污染下一轮。
        return ("", Data())
    }
    
    /// 给同步阻塞型 C 调用包一层 watchdog 超时。
    ///
    /// 这里的 contract：
    /// - `body` 一定要在某个后台线程上启动 C 调用，并把它的成功 / 失败用
    ///   `resumeOnce` 上报。`resumeOnce` 自带 idempotency，多次调用只生效首次。
    /// - watchdog 在 `timeoutSeconds` 后会再调 `resumeOnce(.failure(.timeout))`，
    ///   如果 body 的 success / failure 已经先到，watchdog 是 no-op。
    /// - 反过来如果 watchdog 先到，body 后到的 resumeOnce 是 no-op，但 C 调用
    ///   仍会在后台跑完。这是有意为之 —— 我们没法中断同步 C API，但至少不
    ///   让 UI 永远等。下一次进入会先 `mtmd_ios_clean_kv_cache` / reset，
    ///   被孤儿化的那次推理对状态没有持续污染。
    private func runWithWatchdog(
        timeoutSeconds: TimeInterval,
        timeoutMessage: String,
        body: @escaping (@escaping (Result<Void, Error>) -> Void) -> Void
    ) async throws {
        // 把 idempotent 的 resume 状态寄存到一个引用类型上（class wrapper），
        // 避免在 @escaping 闭包之间共享 var 导致的 Sendable 警告。
        final class ResumeState {
            let lock = NSLock()
            var didResume = false
        }
        let state = ResumeState()

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let resumeOnce: (Result<Void, Error>) -> Void = { result in
                state.lock.lock()
                if state.didResume {
                    state.lock.unlock()
                    return
                }
                state.didResume = true
                state.lock.unlock()

                switch result {
                case .success:
                    continuation.resume()
                case .failure(let error):
                    continuation.resume(throwing: error)
                }
            }

            body(resumeOnce)

            // watchdog：用 utility QoS 的全局队列，避免抢占 userInitiated。
            // 时机点过了就触发 timeout，但如果 worker 已经先 resume，
            // resumeOnce 会自动 no-op。
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeoutSeconds) {
                resumeOnce(.failure(MTMDError.timeout(timeoutMessage)))
            }
        }
    }

    /// 更新初始化状态
    private func updateInitializationState(_ state: MTMDInitializationState) {
        initializationState = state
    }
    
    /// 更新生成状态
    private func updateGenerationState(_ state: MTMDGenerationState) {
        generationState = state
    }
}

