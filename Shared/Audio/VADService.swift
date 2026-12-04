import Foundation
import AVFoundation
import CoreML
import FluidAudio

// MARK: - 音频输入流协议

protocol AudioInputStreaming: AnyObject {
    var audioInputHandler: (([Float]) -> Void)? { get set }
}

// MARK: - VAD 配置

/// 实时语音活动检测配置，仅暴露流式处理路径实际使用的参数。
struct LiveVADConfig {
    var minSilenceDuration: TimeInterval = 0.2
    var speechPadding: TimeInterval = 0.1
}

// MARK: - VAD 服务
//
// 封装 FluidAudio 的 Silero VAD，实时检测语音活动。
// 通过 AudioInputStreaming.audioInputHandler 接收 16kHz 采样（不自建引擎、不挂载 tap）。
// 所有分片通过 AsyncStream 串行处理，确保状态读写与回调时序确定。

@Observable
class VADService {

    enum State: String, Equatable {
        case idle
        case listening
        case speaking
    }

    private(set) var state: State = .idle
    private(set) var isAvailable = false

    // MARK: - 回调

    var onSpeechStart: (() -> Void)?
    var onSpeechEnd: (([Float]) -> Void)?

    /// 每帧概率回调，保证早于语音起止事件触发，供打断逻辑使用。
    var onProbabilityUpdate: ((Float) -> Void)?

    /// 按时间顺序输出语音分片，在 speechStart 事件之后触发，供流式识别使用。
    var onSpeechChunk: (([Float]) -> Void)?

    // MARK: - 配置

    var liveConfig = LiveVADConfig()

    // MARK: - 依赖与内部状态

    private let logTag: String
    private var vadManager: VadManager?
    private var streamState: VadStreamState?
    private weak var audioIO: (any AudioInputStreaming)?
    private var recordedSamples: [Float] = []
    private var pendingSamples: [Float] = []

    private let sampleRate = VadManager.sampleRate
    private let chunkSize = VadManager.chunkSize

    /// 串行队列保护 pendingSamples，避免音频回调线程竞争
    private let processingQueue = DispatchQueue(label: "com.phoneclaw.vad.processing")

    /// 串行分片管线
    private var chunkContinuation: AsyncStream<[Float]>.Continuation?
    private var chunkProcessingTask: Task<Void, Never>?

    // MARK: - 初始化

    init(logTag: String = "[VAD]") {
        self.logTag = logTag
    }

    // MARK: - 生命周期

    func initialize() async {
        // 幂等防重入守卫：模型就绪时直接跳过重复加载
        if isAvailable, vadManager != nil { return }

        do {
            let manager: VadManager
            if let vadDir = LiveModelDefinition.resolve(for: LiveModelDefinition.vad) {
                let modelPath = vadDir.appendingPathComponent("silero-vad-unified-256ms-v6.0.0.mlmodelc")
                let config = MLModelConfiguration()
                config.computeUnits = .cpuAndNeuralEngine
                let mlModel = try MLModel(contentsOf: modelPath, configuration: config)
                manager = VadManager(vadModel: mlModel)
                print("\(logTag) Using pre-downloaded model at \(vadDir.path)")
            } else {
                print("\(logTag) ⚠️ Pre-downloaded model not found, falling back to FluidAudio auto-download")
                manager = try await VadManager()
            }
            vadManager = manager
            streamState = await manager.makeStreamState()
            isAvailable = await manager.isAvailable
            print("\(logTag) Initialized, available: \(isAvailable)")
        } catch {
            print("\(logTag) ❌ Init failed: \(error)")
            isAvailable = false
        }
    }

    /// 绑定音频输入源并启动语音活动检测。
    func startListening(audioIO: any AudioInputStreaming) async {
        guard isAvailable, let vadManager else {
            print("\(logTag) Not available")
            return
        }

        self.audioIO = audioIO
        streamState = await vadManager.makeStreamState()
        recordedSamples = []
        processingQueue.sync { pendingSamples = [] }
        state = .listening

        let (stream, continuation) = AsyncStream<[Float]>.makeStream()
        chunkContinuation = continuation
        chunkProcessingTask = Task { [weak self] in
            for await chunk in stream {
                guard let self else { break }
                await self.processChunk(chunk)
            }
        }

        audioIO.audioInputHandler = { [weak self] samples in
            guard let self else { return }
            self.handleAudioInput(samples)
        }
        print("\(logTag) Listening...")
    }

    /// 清除输入回调并停止处理，不干扰底层音频引擎运行。
    func stopListening() {
        audioIO?.audioInputHandler = nil
        chunkContinuation?.finish()
        chunkProcessingTask?.cancel()
        chunkContinuation = nil
        chunkProcessingTask = nil
        state = .idle
        print("\(logTag) Stopped")
    }

    // MARK: - 测试注入接缝

    internal func injectForTesting(vadManager: VadManager, initialStreamState: VadStreamState) {
        self.vadManager = vadManager
        self.streamState = initialStreamState
    }

    // MARK: - 音频输入处理

    private func handleAudioInput(_ samples: [Float]) {
        let chunks: [[Float]] = processingQueue.sync {
            pendingSamples.append(contentsOf: samples)
            var result: [[Float]] = []
            while pendingSamples.count >= chunkSize {
                result.append(Array(pendingSamples.prefix(chunkSize)))
                pendingSamples.removeFirst(chunkSize)
            }
            return result
        }

        for chunk in chunks {
            chunkContinuation?.yield(chunk)
        }
    }

    // MARK: - VAD 推理处理

    /// 回调顺序契约：
    /// 每个分片先触发 onProbabilityUpdate，再触发 speechStart / speechEnd，最后如有语音则触发 onSpeechChunk。
    internal func processChunk(_ chunk: [Float]) async {
        guard let vadManager, let currentState = streamState else { return }

        do {
            let segConfig = VadSegmentationConfig(
                minSilenceDuration: liveConfig.minSilenceDuration,
                speechPadding: liveConfig.speechPadding
            )
            let result = try await vadManager.processStreamingChunk(
                chunk, state: currentState, config: segConfig
            )
            handleStreamingResult(result, chunk: chunk)
        } catch {
            print("\(logTag) ❌ Process error: \(error)")
        }
    }

    internal func handleStreamingResult(_ result: VadStreamResult, chunk: [Float]) {
        streamState = result.state

        // ① 概率回调优先触发
        onProbabilityUpdate?(result.probability)

        // ② 状态事件随后触发
        if let event = result.event {
            switch event.kind {
            case .speechStart:
                state = .speaking
                recordedSamples = []
                recordedSamples.append(contentsOf: chunk)
                print("\(logTag) 🎤 Speech start")
                onSpeechStart?()
                onSpeechChunk?(chunk)

            case .speechEnd:
                state = .listening
                let recorded = recordedSamples
                recordedSamples = []
                let duration = Double(recorded.count) / Double(sampleRate)
                print("\(logTag) 🔇 Speech end (\(String(format: "%.1f", duration))s)")
                onSpeechEnd?(recorded)
            }
        } else if state == .speaking {
            recordedSamples.append(contentsOf: chunk)
            onSpeechChunk?(chunk)
        }
    }
}
