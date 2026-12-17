import Foundation
import AVFoundation
import PhoneClawCore

// MARK: - 配置驱动的共享音频输入输出引擎
//
// 统一承载双工实时语音（LiveModeEngine）与纯输入灵动岛（LiveLandVoiceRuntime）音频管线：
//   - .duplexVoiceChat：单 AVAudioEngine 同时挂载输入 tap 与固定 22050Hz 播放节点，启用硬件回声消除；
//     播放节点在对话生命周期内永不重连，保障 AEC 参考流连续性。
//   - .inputOnlyMeasurement：纯采集模式，禁用 VoiceProcessingIO、不挂载播放节点与混音器 tap，
//     在后台线程配置并激活 AVAudioSession，避免阻塞主线程及无输出参考流时的渲染报错。

class LiveAudioIO: AudioInputStreaming {

    let engine = AVAudioEngine()
    let playerNode = AVAudioPlayerNode()

    private(set) var configuration: LiveAudioIOConfiguration

    /// VAD 通过设置此回调接收 16kHz 单声道 Float32 采样；nil 表示暂停向 VAD 投递。
    var audioInputHandler: (([Float]) -> Void)?

    /// 直接投递 16kHz 单声道 AVAudioPCMBuffer，避免额外数组拷贝。
    var audioInputBufferHandler: ((AVAudioPCMBuffer, AVAudioTime?) -> Void)?

    /// 麦克风可视化侧：复用 VAD 的 16kHz 采样数组。
    var visualisationInputHandler: (([Float]) -> Void)?

    /// 麦克风原始硬件侧：直接投递 tap 原始 Float32 指针。
    var visualisationInputRawHandler: ((UnsafePointer<Float>, Int) -> Void)?

    /// 输出可视化侧：直接投递混音器输出缓冲区原始指针。
    var visualisationOutputHandler: ((UnsafePointer<Float>, Int) -> Void)?

    /// 音频输入空闲边缘触发回调，超过阈值无输入采样时触发一次。
    var onAudioInputIdle: (() -> Void)?
    var onPlaybackStarted: (() -> Void)?
    var onPlaybackStopped: (() -> Void)?
    var audioIdleTimeout: TimeInterval = 3.0

    /// TTS 播放状态（受 continuationLock 保护，消除音频完成回调线程与主线程的数据竞争）
    private var _isPlaying = false
    var isPlaying: Bool {
        continuationLock.withLock { _isPlaying }
    }

    private let continuationLock = NSLock()
    /// 串行化 playerNode.stop / scheduleBuffer / play 调用，防止并发重入时旧代际在锁外 stop() 掐断新语音。
    /// 锁序严格单向：playerOperationLock → continuationLock（完成回调仅获取 continuationLock，绝无死锁）。
    private let playerOperationLock = NSLock()
    private var playbackContinuation: CheckedContinuation<Void, Never>?
    private var playbackGeneration: UInt64 = 0

    /// 保护引擎启停代际，防止已 stop() 取消的巡检或异步中断恢复将引擎诈尸重启造成后台幽灵录音。
    private let lifecycleLock = NSLock()
    private var isStarted = false
    private var lifecycleGeneration: UInt64 = 0

    /// 当前实例对应的后台语音活跃会话唯一标识
    private let voiceSessionID = UUID()

    /// 空闲检测状态（受 idleStateLock 保护，消除音频 tap 线程与巡检任务的数据竞争）
    private let idleStateLock = NSLock()
    private var lastTapTime = CFAbsoluteTimeGetCurrent()
    private var idleTriggered = false
    private var idleCheckTask: Task<Void, Never>?

    /// 16kHz 单声道 Float32 — VAD 与 ASR 标准格式
    private let vadSampleRate: Double = 16000
    /// 默认播放采样率（回声消除双工模式下固定 22050Hz）
    private let defaultPlaybackSampleRate: Double = 22050
    private var converter: AVAudioConverter?

    /// 音频会话中断观察者
    private var interruptionObserver: Any?

    private var activePlaybackSampleRate: Double {
        configuration.playbackSampleRate ?? defaultPlaybackSampleRate
    }

    private var logTag: String {
        configuration.enableOutputPlayback ? "[AudioIO]" : "[LiveLandAudioIO]"
    }

    // MARK: - 初始化

    init(configuration: LiveAudioIOConfiguration = .duplexVoiceChat) {
        self.configuration = configuration
    }

    deinit {
        idleCheckTask?.cancel()
        if let observer = interruptionObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        BackgroundVoiceActivityRegistry.shared.releaseSession(id: voiceSessionID)
    }

    // MARK: - 生命周期

    /// 同步启动入口（默认使用 `.duplexVoiceChat` 配置，兼容 LiveModeEngine 与调试测试）。
    func start() throws {
        let capturedGen: UInt64 = lifecycleLock.withLock {
            lifecycleGeneration &+= 1
            isStarted = true
            return lifecycleGeneration
        }
        do {
            NotificationCenter.default.post(name: .phoneClawStopChatAudioPlayback, object: nil)
            try Self.configureAndActivateAudioSession(for: configuration)
            try startEngine(expectedLifecycleGeneration: capturedGen)
            BackgroundVoiceActivityRegistry.shared.acquireSession(
                id: voiceSessionID,
                grantsBackgroundGPUExemption: configuration.sessionMode == .voiceChat
            )
            NotificationCenter.default.post(name: .phoneClawStopChatAudioPlayback, object: nil)
        } catch {
            cleanupAfterFailedStart()
            throw error
        }
    }

    /// 灵动岛专用异步启动入口：强制使用 `.inputOnlyMeasurement` 并在后台线程配置和激活音频会话。
    /// 注意：纯采集模式仅保护音频会话不被误停，不授予无条件后台 Metal GPU 豁免（后台 GPU 严格受 `LiveLandBackgroundContinuation` 续期控制）。
    func startForLiveLand() async throws {
        configuration = .inputOnlyMeasurement
        let capturedGen: UInt64 = lifecycleLock.withLock {
            lifecycleGeneration &+= 1
            isStarted = true
            return lifecycleGeneration
        }
        do {
            NotificationCenter.default.post(name: .phoneClawStopChatAudioPlayback, object: nil)
            try await Self.configureAndActivateAudioSessionOffMainThread(for: configuration)
            let stillActive = lifecycleLock.withLock {
                isStarted && lifecycleGeneration == capturedGen
            }
            guard stillActive else {
                cleanupAfterFailedStart()
                throw CancellationError()
            }
            try startEngine(expectedLifecycleGeneration: capturedGen)
            BackgroundVoiceActivityRegistry.shared.acquireSession(
                id: voiceSessionID,
                grantsBackgroundGPUExemption: false
            )
            NotificationCenter.default.post(name: .phoneClawStopChatAudioPlayback, object: nil)
        } catch {
            cleanupAfterFailedStart()
            throw error
        }
    }

    private static func configureAndActivateAudioSession(for config: LiveAudioIOConfiguration) throws {
        let session = AVAudioSession.sharedInstance()
        let mode: AVAudioSession.Mode
        switch config.sessionMode {
        case .voiceChat:
            mode = .voiceChat
        case .measurement:
            mode = .measurement
        }

        try session.setCategory(
            .playAndRecord,
            mode: mode,
            options: [.defaultToSpeaker, .allowBluetoothHFP]
        )
        if config.allowHapticsDuringRecording, #available(iOS 13.0, *) {
            try session.setAllowHapticsAndSystemSoundsDuringRecording(true)
        }
        try session.setActive(true)
    }

    private static func configureAndActivateAudioSessionOffMainThread(
        for config: LiveAudioIOConfiguration
    ) async throws {
        try await Task.detached(priority: .userInitiated) {
            try configureAndActivateAudioSession(for: config)
        }.value
    }

    private func isLifecycleActive(generation: UInt64) -> Bool {
        lifecycleLock.withLock {
            isStarted && lifecycleGeneration == generation
        }
    }

    private func startEngine(expectedLifecycleGeneration: UInt64) throws {
        let session = AVAudioSession.sharedInstance()
        if let existingObserver = interruptionObserver {
            NotificationCenter.default.removeObserver(existingObserver)
            interruptionObserver = nil
        }

        // 监听音频中断（控制中心、来电、Siri 等）
        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: session,
            queue: nil
        ) { [weak self] notification in
            self?.handleInterruption(notification)
        }

        // ── 输出路径（仅双工模式挂载一次，播放期间绝不重连以守卫 AEC 参考流） ──
        if configuration.enableOutputPlayback {
            let playbackFormat = AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: activePlaybackSampleRate,
                channels: 1,
                interleaved: false
            )!
            if playerNode.engine == nil {
                engine.attach(playerNode)
                engine.connect(playerNode, to: engine.mainMixerNode, format: playbackFormat)
            }
        }

        // ── 输入路径 ──
        let inputNode = engine.inputNode

        if configuration.enableVoiceProcessing {
            // 显式开启硬件回声消除、自动增益与降噪
            try inputNode.setVoiceProcessingEnabled(true)
            inputNode.isVoiceProcessingBypassed = false
            inputNode.isVoiceProcessingAGCEnabled = true
        } else if inputNode.isVoiceProcessingEnabled {
            try? inputNode.setVoiceProcessingEnabled(false)
        }

        let hwFormat = inputNode.outputFormat(forBus: 0)
        if configuration.enableVoiceProcessing {
            print("\(logTag) VP enabled=\(inputNode.isVoiceProcessingEnabled) bypassed=\(inputNode.isVoiceProcessingBypassed) AGC=\(inputNode.isVoiceProcessingAGCEnabled)")
        } else {
            print("\(logTag) Input-only session mode=\(session.mode.rawValue), voiceProcessing=\(inputNode.isVoiceProcessingEnabled)")
        }
        print("\(logTag) Input format: \(hwFormat.sampleRate)Hz, \(hwFormat.channelCount)ch")

        let targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: vadSampleRate,
            channels: 1,
            interleaved: false
        )!
        converter = AVAudioConverter(from: hwFormat, to: targetFormat)

        // 512 帧切片在保持 VAD 语义不变的同时提升光球可视化响应度
        inputNode.installTap(onBus: 0, bufferSize: 512, format: hwFormat) { [weak self] buffer, time in
            guard let self else { return }

            self.idleStateLock.withLock {
                self.lastTapTime = CFAbsoluteTimeGetCurrent()
                self.idleTriggered = false
            }

            if let rawHandler = self.visualisationInputRawHandler,
               let channelData = buffer.floatChannelData {
                rawHandler(channelData[0], Int(buffer.frameLength))
            }

            guard self.audioInputHandler != nil
                    || self.audioInputBufferHandler != nil
                    || self.visualisationInputHandler != nil
            else { return }
            guard let converter = self.converter else { return }

            let frameCount = AVAudioFrameCount(
                Double(buffer.frameLength) * self.vadSampleRate / buffer.format.sampleRate
            )
            guard let converted = AVAudioPCMBuffer(
                pcmFormat: targetFormat, frameCapacity: frameCount
            ) else { return }

            var error: NSError?
            converter.convert(to: converted, error: &error) { _, outStatus in
                outStatus.pointee = .haveData
                return buffer
            }

            self.audioInputBufferHandler?(converted, time)

            if let channelData = converted.floatChannelData {
                let count = Int(converted.frameLength)
                let samples = Array(UnsafeBufferPointer(start: channelData[0], count: count))
                self.audioInputHandler?(samples)
                self.visualisationInputHandler?(samples)
            }
        }

        // 启动空闲巡检与引擎静默自愈任务
        idleStateLock.withLock {
            lastTapTime = CFAbsoluteTimeGetCurrent()
            idleTriggered = false
        }
        idleCheckTask?.cancel()
        idleCheckTask = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(nanoseconds: 1_000_000_000)
                } catch {
                    // 收到取消异常立即退出，严禁吞掉取消后误判 !engine.isRunning 诈尸拉起引擎！
                    break
                }
                guard !Task.isCancelled,
                      let self,
                      self.isLifecycleActive(generation: expectedLifecycleGeneration) else {
                    break
                }

                if !self.engine.isRunning {
                    do {
                        if self.configuration.activateSessionOffMainThread {
                            try await Self.configureAndActivateAudioSessionOffMainThread(for: self.configuration)
                        } else {
                            try AVAudioSession.sharedInstance().setActive(true)
                        }
                        guard !Task.isCancelled,
                              self.isLifecycleActive(generation: expectedLifecycleGeneration) else {
                            break
                        }
                        try self.engine.start()
                        self.idleStateLock.withLock {
                            self.lastTapTime = CFAbsoluteTimeGetCurrent()
                            self.idleTriggered = false
                        }
                        print("\(self.logTag) ✅ Engine auto-restarted")
                        continue
                    } catch {
                        print("\(self.logTag) ❌ Engine restart failed: \(error)")
                    }
                }

                let (shouldTriggerIdle, elapsed): (Bool, CFAbsoluteTime) = self.idleStateLock.withLock {
                    let delta = CFAbsoluteTimeGetCurrent() - self.lastTapTime
                    if delta > self.audioIdleTimeout, !self.idleTriggered {
                        self.idleTriggered = true
                        return (true, delta)
                    }
                    return (false, delta)
                }
                if shouldTriggerIdle {
                    print("\(self.logTag) ⚠️ Audio input idle (\(String(format: "%.1f", elapsed))s)")
                    self.onAudioInputIdle?()
                }
            }
        }

        engine.prepare()
        try engine.start()

        // ── 输出可视化 tap（仅双工模式挂载至 mainMixerNode） ──
        if configuration.enableOutputPlayback {
            let mixerFormat = engine.mainMixerNode.outputFormat(forBus: 0)
            engine.mainMixerNode.installTap(onBus: 0, bufferSize: 256, format: mixerFormat) {
                [weak self] buffer, _ in
                guard let handler = self?.visualisationOutputHandler,
                      let channelData = buffer.floatChannelData else { return }
                handler(channelData[0], Int(buffer.frameLength))
            }
            print("\(logTag) Engine started (tap installed, duplex ready)")
        } else {
            print("\(logTag) Engine started (input tap installed)")
        }
    }

    func stop() {
        lifecycleLock.withLock {
            isStarted = false
            lifecycleGeneration &+= 1
        }
        if let observer = interruptionObserver {
            NotificationCenter.default.removeObserver(observer)
            interruptionObserver = nil
        }
        audioInputHandler = nil
        audioInputBufferHandler = nil
        visualisationInputHandler = nil
        visualisationInputRawHandler = nil
        visualisationOutputHandler = nil
        onPlaybackStarted = nil
        onPlaybackStopped = nil
        idleCheckTask?.cancel()
        idleCheckTask = nil

        let contToResume: CheckedContinuation<Void, Never>? = playerOperationLock.withLock {
            let cont = takePlaybackContinuationForStop()
            if configuration.enableOutputPlayback {
                playerNode.stop()
                engine.mainMixerNode.removeTap(onBus: 0)
            }
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
            if playerNode.engine != nil {
                engine.detach(playerNode)
            }
            return cont
        }

        BackgroundVoiceActivityRegistry.shared.releaseSession(id: voiceSessionID)
        Self.restoreAmbientAudioSessionIfNoActiveVoice()

        contToResume?.resume()
        print("\(logTag) Engine stopped")
        #if DEBUG
        print("\(logTag) stop() caller stack:")
        for symbol in Thread.callStackSymbols.prefix(8) {
            print("  \(symbol)")
        }
        #endif
    }

    private func cleanupAfterFailedStart() {
        lifecycleLock.withLock {
            isStarted = false
            lifecycleGeneration &+= 1
        }
        if let observer = interruptionObserver {
            NotificationCenter.default.removeObserver(observer)
            interruptionObserver = nil
        }
        idleCheckTask?.cancel()
        idleCheckTask = nil
        let contToResume: CheckedContinuation<Void, Never>? = playerOperationLock.withLock {
            let cont = takePlaybackContinuationForStop()
            if configuration.enableOutputPlayback {
                playerNode.stop()
                engine.mainMixerNode.removeTap(onBus: 0)
            }
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
            if playerNode.engine != nil {
                engine.detach(playerNode)
            }
            return cont
        }
        BackgroundVoiceActivityRegistry.shared.releaseSession(id: voiceSessionID)
        Self.restoreAmbientAudioSessionIfNoActiveVoice()
        contToResume?.resume()
    }

    private static func restoreAmbientAudioSessionIfNoActiveVoice() {
        guard !BackgroundVoiceActivityRegistry.shared.hasActiveVoiceSession else { return }
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.ambient, mode: .default, options: [])
        try? session.setActive(false, options: [.notifyOthersOnDeactivation])
    }

    // MARK: - 音频会话中断处理

    private func handleInterruption(_ notification: Notification) {
        guard let userInfo = notification.userInfo,
              let typeRaw = userInfo[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: typeRaw) else { return }

        switch type {
        case .began:
            print("\(logTag) ⚠️ Audio session interrupted")
            // 系统中断开始时引擎暂停，立即停止当前播放并唤醒挂起的 playbackContinuation 防止永久泄漏挂死。
            stopPlayback()
        case .ended:
            let (isCurrentlyStarted, capturedGen): (Bool, UInt64) = lifecycleLock.withLock {
                (isStarted, lifecycleGeneration)
            }
            guard isCurrentlyStarted else { return }
            let shouldResume = (userInfo[AVAudioSessionInterruptionOptionKey] as? UInt)
                .map { AVAudioSession.InterruptionOptions(rawValue: $0).contains(.shouldResume) }
                ?? true
            if shouldResume {
                if configuration.activateSessionOffMainThread {
                    let config = configuration
                    Task { [weak self] in
                        guard let self, self.isLifecycleActive(generation: capturedGen) else { return }
                        do {
                            try await Self.configureAndActivateAudioSessionOffMainThread(for: config)
                            guard self.isLifecycleActive(generation: capturedGen) else { return }
                            try self.engine.start()
                            print("\(self.logTag) ✅ Engine resumed after interruption")
                        } catch {
                            print("\(self.logTag) ❌ Failed to resume after interruption: \(error)")
                        }
                    }
                } else {
                    do {
                        try AVAudioSession.sharedInstance().setActive(true)
                        try engine.start()
                        print("\(logTag) ✅ Engine resumed after interruption")
                    } catch {
                        print("\(logTag) ❌ Failed to resume after interruption: \(error)")
                    }
                }
            }
        @unknown default:
            break
        }
    }

    // MARK: - 语音输出（TTS）

    func playWAV(_ wavData: Data) async {
        guard configuration.enableOutputPlayback else { return }
        guard let buffer = wavDataToPCMBuffer(wavData) else {
            print("\(logTag) ❌ Failed to parse WAV data")
            return
        }

        await playBuffer(buffer)
    }

    func playBuffer(_ buffer: AVAudioPCMBuffer) async {
        guard configuration.enableOutputPlayback else { return }
        guard lifecycleLock.withLock({ isStarted }) else { return }

        // 在 playerOperationLock 保护下原子递增代际并执行 playerNode.stop()，
        // 严防重入交错时旧代际在锁外滞后调用 stop() 掐断新代际正在播放的语音。
        let (capturedGeneration, staleContinuation, nodeReady): (UInt64, CheckedContinuation<Void, Never>?, Bool) = playerOperationLock.withLock {
            guard playerNode.engine != nil else {
                return (0, nil, false)
            }
            let (gen, old) = continuationLock.withLock { () -> (UInt64, CheckedContinuation<Void, Never>?) in
                playbackGeneration &+= 1
                _isPlaying = true
                let previous = playbackContinuation
                playbackContinuation = nil
                return (playbackGeneration, previous)
            }
            // 严禁在播放阶段重连 playerNode，保持 start() 时建立的 22050Hz 固定连接以保护 AEC。
            playerNode.stop()
            return (gen, old, true)
        }
        staleContinuation?.resume()
        guard nodeReady else {
            print("\(logTag) ⚠️ Playback requested before duplex output node was attached")
            return
        }

        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let didStartPlayback: Bool = playerOperationLock.withLock {
                guard self.lifecycleLock.withLock({ self.isStarted }),
                      self.playerNode.engine != nil else {
                    self.continuationLock.withLock {
                        if self.playbackGeneration == capturedGeneration {
                            self._isPlaying = false
                        }
                    }
                    return false
                }
                let shouldSchedule: Bool = self.continuationLock.withLock {
                    guard self.playbackGeneration == capturedGeneration, self._isPlaying else {
                        return false
                    }
                    self.playbackContinuation = continuation
                    return true
                }
                guard shouldSchedule else {
                    return false
                }

                self.playerNode.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
                    guard let self else { return }
                    let contToResume: CheckedContinuation<Void, Never>? = self.continuationLock.withLock {
                        guard self.playbackGeneration == capturedGeneration else {
                            return nil
                        }
                        self._isPlaying = false
                        let current = self.playbackContinuation
                        self.playbackContinuation = nil
                        return current
                    }
                    guard let contToResume else { return }
                    print("\(self.logTag) ✅ Playback done")
                    self.onPlaybackStopped?()
                    contToResume.resume()
                }
                self.playerNode.play()
                return true
            }

            if didStartPlayback {
                onPlaybackStarted?()
            } else {
                continuation.resume()
            }
        }
    }

    func stopPlayback() {
        guard configuration.enableOutputPlayback else {
            invalidatePlaybackAndResumeContinuation()
            return
        }
        let contToResume: CheckedContinuation<Void, Never>? = playerOperationLock.withLock {
            let cont = takePlaybackContinuationForStop()
            if playerNode.engine != nil {
                playerNode.stop()
            }
            return cont
        }
        onPlaybackStopped?()
        contToResume?.resume()
    }

    // MARK: - Continuation 唤醒

    private func takePlaybackContinuationForStop() -> CheckedContinuation<Void, Never>? {
        continuationLock.withLock {
            playbackGeneration &+= 1
            _isPlaying = false
            let current = playbackContinuation
            playbackContinuation = nil
            return current
        }
    }

    private func invalidatePlaybackAndResumeContinuation() {
        let contToResume = takePlaybackContinuationForStop()
        contToResume?.resume()
    }

    // MARK: - WAV 转 PCM 缓冲区

    private func wavDataToPCMBuffer(_ data: Data) -> AVAudioPCMBuffer? {
        guard data.count > 44 else { return nil }

        let (sampleRate, bitsPerSample): (UInt32, UInt16) = data.withUnsafeBytes { ptr in
            let sr = UInt32(littleEndian: ptr.loadUnaligned(fromByteOffset: 24, as: UInt32.self))
            let bps = UInt16(littleEndian: ptr.loadUnaligned(fromByteOffset: 34, as: UInt16.self))
            return (sr, bps)
        }
        guard sampleRate > 0 else { return nil }

        let effectiveBitsPerSample: UInt16 = (bitsPerSample == 0) ? 16 : bitsPerSample
        let bytesPerSample = Int(effectiveBitsPerSample / 8)
        guard effectiveBitsPerSample == 16 || effectiveBitsPerSample == 32 || effectiveBitsPerSample == 8,
              bytesPerSample > 0 else {
            return nil
        }

        let pcmByteCount = data.count - 44
        let sampleCount = pcmByteCount / bytesPerSample

        guard sampleCount > 0,
              let format = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                          sampleRate: Double(sampleRate),
                                          channels: 1, interleaved: false),
              let buffer = AVAudioPCMBuffer(pcmFormat: format,
                                             frameCapacity: AVAudioFrameCount(sampleCount)),
              let floatChannelData = buffer.floatChannelData
        else { return nil }

        buffer.frameLength = AVAudioFrameCount(sampleCount)

        let floatData = floatChannelData[0]
        data.withUnsafeBytes { ptr in
            let baseOffset = 44
            switch effectiveBitsPerSample {
            case 16:
                for i in 0..<sampleCount {
                    let raw = Int16(
                        littleEndian: ptr.loadUnaligned(
                            fromByteOffset: baseOffset + i * 2,
                            as: Int16.self
                        )
                    )
                    floatData[i] = Float(raw) / 32767.0
                }
            case 32:
                for i in 0..<sampleCount {
                    let raw = Int32(
                        littleEndian: ptr.loadUnaligned(
                            fromByteOffset: baseOffset + i * 4,
                            as: Int32.self
                        )
                    )
                    floatData[i] = Float(raw) / Float(Int32.max)
                }
            case 8:
                for i in 0..<sampleCount {
                    let raw = ptr.load(fromByteOffset: baseOffset + i, as: UInt8.self)
                    floatData[i] = (Float(raw) - 128.0) / 128.0
                }
            default:
                break
            }
        }

        return resampleToPlaybackRate(buffer)
    }

    /// 将音频缓冲重采样至固定的双工播放采样率（22050Hz）。
    private func resampleToPlaybackRate(_ input: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        let targetRate = activePlaybackSampleRate
        if abs(input.format.sampleRate - targetRate) < 1 {
            return input
        }
        guard let outFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                            sampleRate: targetRate,
                                            channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: input.format, to: outFormat) else {
            print("\(logTag) ⚠️ Resample setup failed (\(Int(input.format.sampleRate))→\(Int(targetRate))Hz)")
            return nil
        }

        let ratio = targetRate / input.format.sampleRate
        let outCapacity = AVAudioFrameCount(Double(input.frameLength) * ratio) + 16
        guard let output = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: outCapacity) else {
            return nil
        }

        var fed = false
        var convError: NSError?
        let status = converter.convert(to: output, error: &convError) { _, outStatus in
            if fed {
                outStatus.pointee = .endOfStream
                return nil
            }
            fed = true
            outStatus.pointee = .haveData
            return input
        }

        guard status != .error, output.frameLength > 0 else {
            print("\(logTag) ⚠️ Resample \(Int(input.format.sampleRate))→\(Int(targetRate))Hz failed: \(convError?.localizedDescription ?? "status \(status.rawValue)")")
            return nil
        }
        return output
    }
}
