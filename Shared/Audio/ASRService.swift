import Foundation

// MARK: - ASR Service
//
// 基于 sherpa-onnx 的端侧语音识别服务（中英在线流式、日语离线整句识别）。

class ASRService: @unchecked Sendable {
    /// Backwards-compat 别名 — 内部代码继续用 `Backend` 简短名,
    /// 真正的 enum 定义在 `ASRBackend.swift` (独立出来让 CLI harness 可以引用)。
    typealias Backend = ASRBackend

    struct StreamingResult {
        let text: String
        let unitCount: Int

        static let empty = StreamingResult(text: "", unitCount: 0)
    }

    private struct ActiveTarget: Equatable {
        let backend: Backend
        let languageKey: String
    }

    /// 固定 backend (测试 / CLI harness 用); nil = 动态跟随 `Backend.current`。
    private let backendOverride: Backend?
    /// 生效 backend。动态很关键: `Backend.current` 依赖当前语言 (日语 → sherpaOfflineJA),
    /// 用户运行时切语言后, 长生命周期实例 (ContentView.holdToTalkASR / LiveModeEngine.asr) 必须跟着变。
    private var backend: Backend { backendOverride ?? Backend.current }
    private var currentTarget: ActiveTarget {
        let resolvedBackend = backend
        let langKey: String
        switch resolvedBackend {
        case .sherpaOnnx:
            langKey = LanguageService.shared.current.isChinese ? "zh" : "en"
        case .sherpaOfflineJA:
            langKey = "ja"
        }
        return ActiveTarget(backend: resolvedBackend, languageKey: langKey)
    }

    /// Guards all mutable lifecycle/recognizer references against cross-thread races between
    /// MainActor (`unload()`, UI reads) and background `Task.detached` (`initialize()`, `transcribe()`).
    private let stateLock = NSLock()
    /// Serializes full-turn recognition (`transcribe`) and deferred recognizer destruction so concurrent
    /// hold-to-talk taps or unload calls can never race on C++ `SherpaOnnxOnlineStream*` or cause UAF.
    private let decodeQueue = DispatchQueue(label: "com.phoneclaw.asr.decode", qos: .userInitiated)
    /// Serializes streaming partial recognition (`beginStreaming` / `appendStreaming` / `endStreaming` / `cancelStreaming`).
    private let streamingLock = NSLock()

    /// 当前已加载状态对应的 target (backend + 语言模型); 与当前 target 不一致时先 unload 再重载。
    private var loadedTarget: ActiveTarget?
    /// 正在初始化的 target (warmup 在途)。语言在 warmup 中途切换时, 用它判断在途 task 是否已过期。
    private var initializingTarget: ActiveTarget?
    /// 单调代数。每次启动新 init task / unload 时 +1, 让在途 awaiter 据此判断自己是否被取代。
    private var initGeneration: UInt64 = 0
    private var initializationTask: Task<Void, Never>?
    private var fullTurnRecognizer: SherpaOnnxRecognizer?
    private var streamingRecognizer: SherpaOnnxRecognizer?
    /// 日语离线 ASR (ReazonSpeech)。不参与 online streaming (full/streamingRecognizer)。
    private var offlineRecognizer: SherpaOnnxOfflineRecognizer?
    private var _isAvailable = false
    /// 曾经查找过但失败. 避免每次 transcribe 反复尝试 init 浪费时间.
    private var initAttempted = false

    /// Test-only hook for verifying strict serialization & concurrent unload safety on Simulator.
    private var _fullTurnDecodeOverrideForTesting: (([Float], Int) -> String)?
    var fullTurnDecodeOverrideForTesting: (([Float], Int) -> String)? {
        get { stateLock.withLock { _fullTurnDecodeOverrideForTesting } }
        set { stateLock.withLock { _fullTurnDecodeOverrideForTesting = newValue } }
    }

    var isAvailable: Bool {
        stateLock.withLock { _isAvailable }
    }

    init(backend: Backend? = nil) {
        self.backendOverride = backend
    }

    func initialize() async {
        let target = currentTarget

        enum InitPlan {
            case alreadyReady
            case awaitExisting(Task<Void, Never>)
            case startNew(Task<Void, Never>, UInt64)
        }

        let plan: InitPlan = stateLock.withLock {
            if _isAvailable, loadedTarget == target {
                return .alreadyReady
            }
            if let existingTask = initializationTask {
                if initializingTarget == target {
                    return .awaitExisting(existingTask)
                }
                // Target changed mid-warmup: cancel old task and clear state under lock.
                let dropped = detachStateLocked()
                releaseRecognizersSafely(dropped)
            } else if let loadedTarget, loadedTarget != target {
                let dropped = detachStateLocked()
                releaseRecognizersSafely(dropped)
            }

            initAttempted = true
            initializingTarget = target
            initGeneration &+= 1
            let gen = initGeneration
            let task = Task.detached(priority: .userInitiated) { [weak self] in
                guard let self else { return }
                switch target.backend {
                case .sherpaOnnx:
                    let r = self.initializeSherpaOnnx(isChinese: target.languageKey == "zh")
                    self.commitSherpaOnnxInitResult(r, expectedGeneration: gen, expectedTarget: target)
                case .sherpaOfflineJA:
                    let rec = self.initializeSherpaOfflineJA()
                    self.commitOfflineJAInitResult(rec, expectedGeneration: gen, expectedTarget: target)
                }
            }
            initializationTask = task
            return .startNew(task, gen)
        }

        switch plan {
        case .alreadyReady:
            return
        case .awaitExisting(let existingTask):
            await existingTask.value
        case .startNew(let task, let gen):
            await task.value
            stateLock.withLock {
                guard gen == initGeneration else { return }
                initializationTask = nil
                initializingTarget = nil
                if _isAvailable, target == currentTarget {
                    loadedTarget = target
                }
            }
        }
    }

    private func commitSherpaOnnxInitResult(
        _ r: (full: SherpaOnnxRecognizer?, streaming: SherpaOnnxRecognizer?, available: Bool),
        expectedGeneration: UInt64,
        expectedTarget: ActiveTarget
    ) {
        let stale: (SherpaOnnxRecognizer?, SherpaOnnxRecognizer?, SherpaOnnxOfflineRecognizer?) = stateLock.withLock {
            guard expectedGeneration == initGeneration, expectedTarget == currentTarget else {
                return (r.full, r.streaming, nil)
            }
            let oldFull = fullTurnRecognizer
            let oldStreaming = streamingRecognizer
            fullTurnRecognizer = r.full
            streamingRecognizer = r.streaming
            _isAvailable = r.available
            return (oldFull, oldStreaming, nil)
        }
        releaseRecognizersSafely(stale)
    }

    private func commitOfflineJAInitResult(
        _ rec: SherpaOnnxOfflineRecognizer?,
        expectedGeneration: UInt64,
        expectedTarget: ActiveTarget
    ) {
        let stale: (SherpaOnnxRecognizer?, SherpaOnnxRecognizer?, SherpaOnnxOfflineRecognizer?) = stateLock.withLock {
            guard expectedGeneration == initGeneration, expectedTarget == currentTarget else {
                return (nil, nil, rec)
            }
            let oldOffline = offlineRecognizer
            offlineRecognizer = rec
            _isAvailable = (rec != nil)
            return (nil, nil, oldOffline)
        }
        releaseRecognizersSafely(stale)
    }

    /// Must be called while holding `stateLock`.
    private func detachStateLocked() -> (SherpaOnnxRecognizer?, SherpaOnnxRecognizer?, SherpaOnnxOfflineRecognizer?) {
        initializationTask?.cancel()
        initializationTask = nil
        initializingTarget = nil
        initGeneration &+= 1
        let dropped = (fullTurnRecognizer, streamingRecognizer, offlineRecognizer)
        fullTurnRecognizer = nil
        streamingRecognizer = nil
        offlineRecognizer = nil
        _isAvailable = false
        initAttempted = false
        loadedTarget = nil
        return dropped
    }

    /// Defers dropping C++ recognizer references until any active decode/streaming work finishes.
    private func releaseRecognizersSafely(
        _ recognizers: (full: SherpaOnnxRecognizer?, streaming: SherpaOnnxRecognizer?, offline: SherpaOnnxOfflineRecognizer?)
    ) {
        if recognizers.full != nil || recognizers.offline != nil {
            let fullRef = recognizers.full
            let offlineRef = recognizers.offline
            decodeQueue.async {
                _ = fullRef
                _ = offlineRef
            }
        }
        if let streamingRef = recognizers.streaming {
            DispatchQueue.global(qos: .utility).async { [streamingLock] in
                streamingLock.withLock {
                    _ = streamingRef
                }
            }
        }
    }

    /// 只构建并返回 recognizer (不写 self) — 提交由调用方在 generation guard 后统一做。
    private func initializeSherpaOnnx(isChinese: Bool) -> (full: SherpaOnnxRecognizer?, streaming: SherpaOnnxRecognizer?, available: Bool) {

        #if targetEnvironment(simulator)
        print("[ASR] Simulator build: sherpa-onnx disabled")
        return (nil, nil, false)
        #endif

        // 按目标语言选择 ASR 资产 — 中文用 zh-only sherpa, 英文用 en-only sherpa。
        let asset = isChinese ? LiveModelDefinition.asr : LiveModelDefinition.asrEN

        // 双路径查找: Bundle 优先 (向后兼容打包方式), 其次 Documents (手机端下载)
        let modelDir: String
        if let bundled = Bundle.main.path(forResource: asset.directoryName, ofType: nil) {
            modelDir = bundled
        } else if let downloaded = LiveModelDefinition.resolve(for: asset) {
            modelDir = downloaded.path
            print("[ASR] Using downloaded model at: \(downloaded.path)")
        } else {
            let docPath = LiveModelDefinition.downloadedDirectory(for: asset).path
            print("[ASR] ❌ Model not found in bundle or downloads (expected: \(docPath))")
            return (nil, nil, false)
        }

        let encoder: String
        let decoder: String
        let joiner: String
        if isChinese {
            encoder = modelDir + "/encoder.int8.onnx"
            decoder = modelDir + "/decoder.onnx"
            joiner = modelDir + "/joiner.int8.onnx"
        } else {
            encoder = modelDir + "/encoder-epoch-99-avg-1.int8.onnx"
            decoder = modelDir + "/decoder-epoch-99-avg-1.onnx"
            joiner = modelDir + "/joiner-epoch-99-avg-1.int8.onnx"
        }
        let tokens = modelDir + "/tokens.txt"

        let (full, streaming): (SherpaOnnxRecognizer?, SherpaOnnxRecognizer?) = withSherpaCStringArena {
            var config = sherpaOnnxOnlineRecognizerConfig(
                featConfig: sherpaOnnxFeatureConfig(sampleRate: 16000, featureDim: 80),
                modelConfig: sherpaOnnxOnlineModelConfig(
                    tokens: tokens,
                    transducer: sherpaOnnxOnlineTransducerModelConfig(
                        encoder: encoder,
                        decoder: decoder,
                        joiner: joiner
                    ),
                    numThreads: 2,
                    debug: 0
                ),
                enableEndpoint: true,
                rule1MinTrailingSilence: 2.4,
                rule2MinTrailingSilence: 1.2,
                rule3MinUtteranceLength: 20
            )
            return (SherpaOnnxRecognizer(config: &config), SherpaOnnxRecognizer(config: &config))
        }
        let available = full != nil && streaming != nil
        let langTag = isChinese ? "zh" : "en"
        let trainingNote = isChinese ? "2025-06-30" : "LibriSpeech+GigaSpeech 2023-06-21"
        print("[ASR] \(available ? "✅ Ready (\(langTag), int8, \(trainingNote))" : "❌ Init failed")")
        return (full, streaming, available)
    }

    /// 只构建并返回 ReazonSpeech 日语离线 recognizer (不写 self) — 提交由调用方在 generation guard 后做。
    private func initializeSherpaOfflineJA() -> SherpaOnnxOfflineRecognizer? {
        let asset = LiveModelDefinition.asrJA
        let modelDir: String
        if let bundled = Bundle.main.path(forResource: asset.directoryName, ofType: nil) {
            modelDir = bundled
        } else if let downloaded = LiveModelDefinition.resolve(for: asset) {
            modelDir = downloaded.path
        } else {
            print("[ASR] ❌ ReazonSpeech model not found (expected: \(LiveModelDefinition.downloadedDirectory(for: asset).path))")
            return nil
        }

        let rec: SherpaOnnxOfflineRecognizer? = withSherpaCStringArena {
            let transducer = sherpaOnnxOfflineTransducerModelConfig(
                encoder: modelDir + "/encoder-epoch-99-avg-1.int8.onnx",
                decoder: modelDir + "/decoder-epoch-99-avg-1.onnx",
                joiner: modelDir + "/joiner-epoch-99-avg-1.int8.onnx"
            )
            let modelConfig = sherpaOnnxOfflineModelConfig(
                tokens: modelDir + "/tokens.txt",
                transducer: transducer,
                numThreads: 2,
                debug: 0
            )
            var config = sherpaOnnxOfflineRecognizerConfig(
                featConfig: sherpaOnnxFeatureConfig(sampleRate: 16000, featureDim: 80),
                modelConfig: modelConfig,
                decodingMethod: "greedy_search"
            )
            return SherpaOnnxOfflineRecognizer(config: &config)
        }
        print("[ASR] \(rec != nil ? "✅ Ready (ReazonSpeech ja, offline zipformer int8)" : "❌ ReazonSpeech init failed")")
        return rec
    }

    /// ReazonSpeech 离线识别: VAD 端点后整段 PCM → 日语文字 (非流式 partial)。
    private func transcribeWithSherpaOfflineJA(
        recognizer: SherpaOnnxOfflineRecognizer?,
        samples: [Float],
        sampleRate: Int
    ) -> String {
        guard let recognizer else {
            print("[ASR] ReazonSpeech offline recognizer unavailable; empty transcript")
            return ""
        }
        let audio = sampleRate == 16000
            ? samples
            : resampleLinear(samples: samples, from: sampleRate, to: 16000)
        let start = CFAbsoluteTimeGetCurrent()

        let maxChunk = 28 * 16000   // 28s @ 16kHz, 留余量 (model card ~30s 上限)
        let text: String
        if audio.count <= maxChunk {
            text = recognizer.decode(samples: audio, sampleRate: 16000).text
        } else {
            var parts: [String] = []
            var offset = 0
            while offset < audio.count {
                let end = min(offset + maxChunk, audio.count)
                let piece = recognizer.decode(samples: Array(audio[offset..<end]), sampleRate: 16000)
                    .text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !piece.isEmpty { parts.append(piece) }
                offset = end
            }
            text = parts.joined()
            print("[ASR] ReazonSpeech long turn \(String(format: "%.1f", Double(audio.count) / 16000))s → \(parts.count) chunks")
        }

        let result = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let asrMs = (CFAbsoluteTimeGetCurrent() - start) * 1000
        print("[ASR] ReazonSpeech transcribe done: \(String(format: "%.0f", asrMs))ms, text=\"\(result)\"")
        return result
    }

    /// 识别完整 PCM 音频 → 返回文字。所有调用在串行 `decodeQueue` 上执行并持有本地强引用，
    /// 彻底消除并发 `transcribe()` 破坏 `SherpaOnnxOnlineStream*` 与并发 `unload()` 触发 C++ UAF。
    func transcribe(samples: [Float], sampleRate: Int = 16000) async -> String {
        if let testOverride = fullTurnDecodeOverrideForTesting {
            let gen = stateLock.withLock { initGeneration }
            return await withCheckedContinuation { continuation in
                decodeQueue.async { [weak self] in
                    guard let self else {
                        continuation.resume(returning: "")
                        return
                    }
                    let currentGen = self.stateLock.withLock { self.initGeneration }
                    guard currentGen == gen else {
                        continuation.resume(returning: "")
                        return
                    }
                    continuation.resume(returning: testOverride(samples, sampleRate))
                }
            }
        }

        await ensureInitialized()

        let snapshot: (backend: Backend, full: SherpaOnnxRecognizer?, offline: SherpaOnnxOfflineRecognizer?, gen: UInt64) =
            stateLock.withLock {
                (backend, fullTurnRecognizer, offlineRecognizer, initGeneration)
            }

        return await withCheckedContinuation { continuation in
            decodeQueue.async { [weak self] in
                guard let self else {
                    continuation.resume(returning: "")
                    return
                }
                let currentGen = self.stateLock.withLock { self.initGeneration }
                guard currentGen == snapshot.gen else {
                    continuation.resume(returning: "")
                    return
                }
                let text: String
                switch snapshot.backend {
                case .sherpaOnnx:
                    text = self.transcribeWithSherpa(
                        recognizer: snapshot.full,
                        samples: samples,
                        sampleRate: sampleRate
                    )
                case .sherpaOfflineJA:
                    text = self.transcribeWithSherpaOfflineJA(
                        recognizer: snapshot.offline,
                        samples: samples,
                        sampleRate: sampleRate
                    )
                }
                continuation.resume(returning: text)
            }
        }
    }

    private func transcribeWithSherpa(
        recognizer: SherpaOnnxRecognizer?,
        samples: [Float],
        sampleRate: Int = 16000
    ) -> String {
        guard let recognizer else {
            print("[ASR] Sherpa full-turn recognizer unavailable; empty transcript")
            return ""
        }

        let start = CFAbsoluteTimeGetCurrent()
        print("[ASR] Sherpa transcribe start: \(samples.count) samples @ \(sampleRate)Hz (\(String(format: "%.2f", Double(samples.count) / Double(sampleRate)))s)")
        let rawText = recognizer.transcribeUtterance(
            samples: samples,
            sampleRate: sampleRate,
            tailPaddingSeconds: 0.3
        )
        let text = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        let asrMs = (CFAbsoluteTimeGetCurrent() - start) * 1000
        print("[ASR] Sherpa transcribe done: \(String(format: "%.0f", asrMs))ms, text=\"\(text)\"")
        return text
    }

    /// 开始一个新的流式识别 session。
    func beginStreaming() {
        let target = currentTarget
        let recognizer: SherpaOnnxRecognizer? = stateLock.withLock {
            guard target.backend == .sherpaOnnx, loadedTarget == target else { return nil }
            return streamingRecognizer
        }
        guard let recognizer else { return }
        streamingLock.withLock {
            recognizer.reset()
        }
    }

    /// 当 recognizer 还是 nil 但模型已就位 (e.g. 用户在 app 运行期间下载了 LIVE 模型),
    /// 重新初始化一次. 避免用户被迫重启 app 才能用语音输入.
    private func ensureInitialized() async {
        let target = currentTarget
        let needsUnload = stateLock.withLock {
            (loadedTarget != nil && loadedTarget != target)
                || (initializingTarget != nil && initializingTarget != target)
        }
        if needsUnload {
            unload()
        }
        switch target.backend {
        case .sherpaOnnx:
            let needsInit = stateLock.withLock { fullTurnRecognizer == nil }
            if needsInit {
                let asset = LiveModelDefinition.activeASR
                let downloaded = LiveModelDefinition.downloadedDirectory(for: asset)
                let hasBundle = Bundle.main.path(forResource: asset.directoryName, ofType: nil) != nil
                let hasDownloaded = LiveModelDefinition.hasRequiredFiles(asset, at: downloaded)
                guard hasBundle || hasDownloaded else { return }
                await initialize()
            }
        case .sherpaOfflineJA:
            let hasOffline = stateLock.withLock { offlineRecognizer != nil }
            guard !hasOffline else { return }
            await initialize()
        }
    }

    /// 喂入一段 chunk，返回当前 partial transcript。
    func appendStreaming(samples: [Float], sampleRate: Int = 16000) -> StreamingResult {
        let target = currentTarget
        let recognizer: SherpaOnnxRecognizer? = stateLock.withLock {
            guard target.backend == .sherpaOnnx, loadedTarget == target else { return nil }
            return streamingRecognizer
        }
        guard let recognizer else { return .empty }

        return streamingLock.withLock {
            recognizer.acceptWaveform(samples: samples, sampleRate: sampleRate)
            while recognizer.isReady() {
                recognizer.decode()
            }
            return makeStreamingResult(from: recognizer.getResult())
        }
    }

    /// 结束当前流式 session，并返回最终 transcript。
    func endStreaming(sampleRate: Int = 16000) -> StreamingResult {
        let target = currentTarget
        let recognizer: SherpaOnnxRecognizer? = stateLock.withLock {
            guard target.backend == .sherpaOnnx, loadedTarget == target else { return nil }
            return streamingRecognizer
        }
        guard let recognizer else { return .empty }

        return streamingLock.withLock {
            let tailPadding = [Float](repeating: 0, count: Int(0.24 * Float(sampleRate)))
            recognizer.acceptWaveform(samples: tailPadding, sampleRate: sampleRate)
            recognizer.inputFinished()

            while recognizer.isReady() {
                recognizer.decode()
            }

            let result = makeStreamingResult(from: recognizer.getResult())
            recognizer.reset()
            return result
        }
    }

    /// 放弃当前流式 session。
    func cancelStreaming() {
        let recognizer: SherpaOnnxRecognizer? = stateLock.withLock {
            guard backend == .sherpaOnnx else { return nil }
            return streamingRecognizer
        }
        guard let recognizer else { return }
        streamingLock.withLock {
            recognizer.reset()
        }
    }

    /// 释放 recognizer, 节省约 ~160MB 内存。线程安全：先原子摘除引用并递增值世代，
    /// 再将 C++ 对象释放推迟到活跃解码/流式调用结束后，杜绝主线程与后台解码 UAF。
    func unload() {
        let (hadState, dropped): (Bool, (SherpaOnnxRecognizer?, SherpaOnnxRecognizer?, SherpaOnnxOfflineRecognizer?)) =
            stateLock.withLock {
                let had = fullTurnRecognizer != nil
                    || streamingRecognizer != nil || offlineRecognizer != nil || initializationTask != nil
                let detached = detachStateLocked()
                return (had, detached)
            }
        releaseRecognizersSafely(dropped)
        if hadState { print("[ASR] Unloaded") }
    }

    private func makeStreamingResult(from result: SherpaOnnxOnlineRecongitionResult) -> StreamingResult {
        let text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let unitCount = max(result.tokens.count, fallbackUnitCount(from: text))
        return StreamingResult(text: text, unitCount: unitCount)
    }

    private func fallbackUnitCount(from text: String) -> Int {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return 0 }

        let whitespaceUnits = trimmed.split(whereSeparator: \.isWhitespace)
        if whitespaceUnits.count > 1 {
            return whitespaceUnits.count
        }

        let punctuation = CharacterSet(charactersIn: "，。！？；：、,.!?;:")
        return trimmed.unicodeScalars.reduce(into: 0) { count, scalar in
            if !CharacterSet.whitespacesAndNewlines.contains(scalar) && !punctuation.contains(scalar) {
                count += 1
            }
        }
    }

    private func resampleLinear(samples: [Float], from sourceRate: Int, to targetRate: Int) -> [Float] {
        guard !samples.isEmpty, sourceRate > 0, targetRate > 0, sourceRate != targetRate else {
            return samples
        }

        let ratio = Double(sourceRate) / Double(targetRate)
        let outputCount = max(1, Int(Double(samples.count) / ratio))
        return (0..<outputCount).map { index in
            let sourcePosition = Double(index) * ratio
            let lower = Int(sourcePosition)
            let upper = min(lower + 1, samples.count - 1)
            let fraction = Float(sourcePosition - Double(lower))
            return samples[lower] * (1 - fraction) + samples[upper] * fraction
        }
    }
}
