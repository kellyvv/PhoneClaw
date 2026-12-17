import AVFoundation
import Foundation
import Observation
import PhoneClawCore

struct AudioCaptureSnapshot: Sendable {
    let pcm: [Float]
    let sampleRate: Double
    let channelCount: Int
    let duration: TimeInterval
    /// 原始录音文件字节 (WAV/M4A) — 可直接传给引擎，绕过手动 WAV 编码
    let rawFileData: Data?

    init(pcm: [Float], sampleRate: Double, channelCount: Int, duration: TimeInterval, rawFileData: Data? = nil) {
        self.pcm = pcm
        self.sampleRate = sampleRate
        self.channelCount = channelCount
        self.duration = duration
        self.rawFileData = rawFileData
    }
}

@MainActor
@Observable
final class AudioCaptureService: NSObject, @preconcurrency AVAudioRecorderDelegate {
    private static let preferredSampleRate: Double = 16_000

    var permissionStatus: AppPermissionStatus = .notDetermined
    var isCapturing = false
    var duration: TimeInterval = 0
    var peakLevel: Float = 0
    var lastErrorMessage: String?

    // AVAudioRecorder 直接录到文件 —— 与文件导入走完全相同的解码路径
    // 注意：前台按住说话录音绝不注册 BackgroundVoiceActivityRegistry，停录后安全恢复 .ambient。
    @ObservationIgnored private let audioSession = AVAudioSession.sharedInstance()
    @ObservationIgnored private var recorder: AVAudioRecorder?
    @ObservationIgnored private var meterTimer: Timer?
    @ObservationIgnored private var recordingURL: URL?
    @ObservationIgnored private var decodedSnapshot: AudioCaptureSnapshot?
    @ObservationIgnored private var savedCategoryBeforeCapture: AVAudioSession.Category?

    override init() {
        super.init()
        refreshPermissionStatus()
    }

    func refreshPermissionStatus() {
        switch audioSession.recordPermission {
        case .granted:
            permissionStatus = .granted
        case .denied:
            permissionStatus = .denied
        case .undetermined:
            permissionStatus = .notDetermined
        @unknown default:
            permissionStatus = .restricted
        }
    }

    @discardableResult
    func toggleCapture() async -> Bool {
        if isCapturing {
            stopCapture()
            return true
        } else {
            return await startCapture()
        }
    }

    @discardableResult
    func startCapture() async -> Bool {
        refreshPermissionStatus()
        if permissionStatus == .notDetermined {
            let granted = await requestPermission()
            guard granted else {
                lastErrorMessage = tr(
                    "麦克风权限未授予，无法开始录音。",
                    "Microphone permission was not granted; cannot start recording.",
                    "マイクの許可が得られていないため、録音を開始できません。"
                )
                return false
            }
        }

        guard permissionStatus.isGranted else {
            lastErrorMessage = tr(
                "麦克风权限不可用，请到系统设置中开启。",
                "Microphone permission is unavailable. Please enable it in System Settings.",
                "マイクの権限を利用できません。システム設定から有効にしてください。"
            )
            return false
        }

        guard !isCapturing else { return true }
        guard !BackgroundVoiceActivityRegistry.shared.hasActiveVoiceSession else {
            lastErrorMessage = tr(
                "实时语音会话进行中，请先结束实时语音后再录音。",
                "A live voice session is active. Please stop Live/LiveLand before recording.",
                "ライブ音声セッションが実行中です。録音する前に終了してください。"
            )
            return false
        }

        lastErrorMessage = nil
        decodedSnapshot = nil
        NotificationCenter.default.post(name: .phoneClawStopChatAudioPlayback, object: nil)

        // 录音文件路径
        let tempDir = FileManager.default.temporaryDirectory
        let url = tempDir.appendingPathComponent("mic_recording_\(UUID().uuidString).m4a")
        recordingURL = url

        do {
            let previousCategory = audioSession.category
            savedCategoryBeforeCapture = (previousCategory == .playAndRecord) ? .ambient : previousCategory

            try audioSession.setCategory(
                .playAndRecord,
                mode: .default,
                options: [.defaultToSpeaker, .allowBluetooth]
            )
            try audioSession.setActive(true)

            // 录制为 M4A (44.1kHz AAC) — 高质量，与导入文件相同的解码路径
            let settings: [String: Any] = [
                AVFormatIDKey: Int(kAudioFormatMPEG4AAC),
                AVSampleRateKey: 44100,
                AVNumberOfChannelsKey: 1,
                AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue,
            ]

            let rec = try AVAudioRecorder(url: url, settings: settings)
            rec.delegate = self
            rec.isMeteringEnabled = true
            rec.prepareToRecord()

            guard rec.record() else {
                rec.stop()
                restoreAudioSessionAfterCapture(deactivateSession: true)
                if let failedURL = recordingURL {
                    try? FileManager.default.removeItem(at: failedURL)
                    recordingURL = nil
                }
                lastErrorMessage = tr(
                    "AVAudioRecorder.record() 返回 false",
                    "AVAudioRecorder.record() returned false",
                    "AVAudioRecorder.record() が false を返しました"
                )
                return false
            }

            recorder = rec
            isCapturing = true
            duration = 0
            startMeterUpdates()
            return true
        } catch {
            stopCapture(deactivateSession: true)
            lastErrorMessage = tr(
                "启动录音失败：\(error.localizedDescription)",
                "Failed to start recording: \(error.localizedDescription)",
                "録音の開始に失敗しました：\(error.localizedDescription)"
            )
            return false
        }
    }

    @discardableResult
    func stopCapture(deactivateSession: Bool = true) -> AudioCaptureSnapshot? {
        meterTimer?.invalidate()
        meterTimer = nil
        recorder?.stop()
        recorder = nil

        restoreAudioSessionAfterCapture(deactivateSession: deactivateSession)

        isCapturing = false
        peakLevel = 0

        // 用 decodeAudioFile 解码 — 和文件导入完全相同的路径
        if let url = recordingURL {
            do {
                let snapshot = try Self.decodeAudioFile(url: url)
                decodedSnapshot = snapshot
                PCLog.debug("[AudioCapture] Recording decoded: \(snapshot.pcm.count) samples @ \(Int(snapshot.sampleRate))Hz, \(String(format: "%.1f", snapshot.duration))s")
            } catch {
                lastErrorMessage = tr(
                    "读取录音文件失败: \(error.localizedDescription)",
                    "Failed to read recording file: \(error.localizedDescription)",
                    "録音ファイルの読み込みに失敗しました: \(error.localizedDescription)"
                )
                PCLog.error("audio_capture_decode_failed", detail: error.localizedDescription)
            }
            // 清理临时文件
            try? FileManager.default.removeItem(at: url)
            recordingURL = nil
        }

        return decodedSnapshot
    }

    func clearStatus() {
        lastErrorMessage = nil
    }

    func consumeLatestSnapshot() -> AudioCaptureSnapshot? {
        let snapshot = decodedSnapshot
        decodedSnapshot = nil
        clearStatus()
        return snapshot
    }

    func latestSnapshot() -> AudioCaptureSnapshot? {
        decodedSnapshot
    }

    // MARK: - 音频文件解码器

    /// 解码任意音频文件为 16kHz 单声道 Float32 PCM（带时长上限与单次供给哨兵，防 OOM/除零/重复循环）。
    nonisolated static func decodeAudioFile(
        url: URL,
        maxDurationSeconds: TimeInterval = 600
    ) throws -> AudioCaptureSnapshot {
        let file = try AVAudioFile(forReading: url)
        let srcFormat = file.processingFormat
        guard srcFormat.sampleRate > 0 else {
            throw NSError(
                domain: "AudioDecode",
                code: -10,
                userInfo: [NSLocalizedDescriptionKey: "Invalid source sample rate"]
            )
        }
        guard file.length > 0 else {
            throw NSError(
                domain: "AudioDecode",
                code: -11,
                userInfo: [NSLocalizedDescriptionKey: "Audio file contains no frames"]
            )
        }
        let estimatedDuration = Double(file.length) / srcFormat.sampleRate
        guard estimatedDuration.isFinite, estimatedDuration <= maxDurationSeconds else {
            throw NSError(
                domain: "AudioDecode",
                code: -12,
                userInfo: [NSLocalizedDescriptionKey: "Audio duration exceeds maximum limit (\(Int(maxDurationSeconds))s)"]
            )
        }
        guard file.length <= Int64(AVAudioFrameCount.max) else {
            throw NSError(
                domain: "AudioDecode",
                code: -13,
                userInfo: [NSLocalizedDescriptionKey: "Audio frame count overflow"]
            )
        }
        let frameCount = AVAudioFrameCount(file.length)

        let targetSR: Double = 16_000
        guard let targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: targetSR,
            channels: 1,
            interleaved: false
        ) else {
            throw NSError(domain: "AudioDecode", code: -1,
                          userInfo: [NSLocalizedDescriptionKey: "Cannot create target format"])
        }

        guard let converter = AVAudioConverter(from: srcFormat, to: targetFormat) else {
            throw NSError(domain: "AudioDecode", code: -3,
                          userInfo: [NSLocalizedDescriptionKey: "Cannot create converter"])
        }

        // 流式分块解码与重采样：无论源文件采样率/声道数多高，源缓冲区峰值均控制在 ~2 MB 以内，杜绝长音频整文件连续分配 OOM。
        let chunkFrames: AVAudioFrameCount = min(frameCount, 65_536)
        guard let srcBuffer = AVAudioPCMBuffer(pcmFormat: srcFormat, frameCapacity: chunkFrames) else {
            throw NSError(domain: "AudioDecode", code: -2,
                          userInfo: [NSLocalizedDescriptionKey: "Cannot create source buffer"])
        }
        let ratio = targetSR / srcFormat.sampleRate
        let outChunkCapacity = max(
            AVAudioFrameCount(1024),
            AVAudioFrameCount((Double(chunkFrames) * ratio).rounded(.up)) + 64
        )
        guard let outBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outChunkCapacity) else {
            throw NSError(domain: "AudioDecode", code: -4,
                          userInfo: [NSLocalizedDescriptionKey: "Cannot create output buffer"])
        }

        let maxAllowedOutputSamples = Int((maxDurationSeconds * targetSR).rounded(.up)) + Int(targetSR)
        let estimatedOutputSamples = min(
            maxAllowedOutputSamples,
            max(0, Int((Double(file.length) * ratio).rounded(.up)))
        )
        var samples: [Float] = []
        samples.reserveCapacity(estimatedOutputSamples)

        var reachedEOF = false
        var readError: Error?

        while true {
            let positionBefore = file.framePosition
            outBuffer.frameLength = 0
            var convertError: NSError?
            let status = converter.convert(to: outBuffer, error: &convertError) { _, outStatus in
                if reachedEOF {
                    outStatus.pointee = .endOfStream
                    return nil
                }
                let remainingFrames = file.length - file.framePosition
                guard remainingFrames > 0 else {
                    reachedEOF = true
                    outStatus.pointee = .endOfStream
                    return nil
                }
                let framesToRead = min(chunkFrames, AVAudioFrameCount(min(remainingFrames, Int64(AVAudioFrameCount.max))))
                srcBuffer.frameLength = 0
                do {
                    try file.read(into: srcBuffer, frameCount: framesToRead)
                } catch {
                    readError = error
                    reachedEOF = true
                    outStatus.pointee = .endOfStream
                    return nil
                }
                if srcBuffer.frameLength == 0 {
                    reachedEOF = true
                    outStatus.pointee = .endOfStream
                    return nil
                }
                outStatus.pointee = .haveData
                return srcBuffer
            }

            if let readError { throw readError }
            if let convertError { throw convertError }
            guard status != .error else {
                throw NSError(domain: "AudioDecode", code: -5,
                              userInfo: [NSLocalizedDescriptionKey: "Conversion failed"])
            }

            if outBuffer.frameLength > 0 {
                guard let channelData = outBuffer.floatChannelData else {
                    throw NSError(domain: "AudioDecode", code: -6,
                                  userInfo: [NSLocalizedDescriptionKey: "No channel data"])
                }
                let count = Int(outBuffer.frameLength)
                if samples.count + count > maxAllowedOutputSamples {
                    throw NSError(
                        domain: "AudioDecode",
                        code: -12,
                        userInfo: [NSLocalizedDescriptionKey: "Audio duration exceeds maximum limit (\(Int(maxDurationSeconds))s)"]
                    )
                }
                samples.append(contentsOf: UnsafeBufferPointer(start: channelData[0], count: count))
            }

            if status == .endOfStream
                || status == .inputRanDry
                || (reachedEOF && outBuffer.frameLength == 0)
                || (outBuffer.frameLength == 0 && file.framePosition == positionBefore) {
                break
            }
        }

        guard !samples.isEmpty else {
            throw NSError(domain: "AudioDecode", code: -14,
                          userInfo: [NSLocalizedDescriptionKey: "Read 0 audio frames"])
        }

        return AudioCaptureSnapshot(
            pcm: samples,
            sampleRate: targetSR,
            channelCount: 1,
            duration: Double(samples.count) / targetSR
        )
    }

    // MARK: - Private

    private func restoreAudioSessionAfterCapture(deactivateSession: Bool) {
        let restoreCategory = savedCategoryBeforeCapture ?? .ambient
        savedCategoryBeforeCapture = nil
        guard !BackgroundVoiceActivityRegistry.shared.hasActiveVoiceSession else { return }
        let targetCategory: AVAudioSession.Category = (restoreCategory == .playAndRecord) ? .ambient : restoreCategory
        try? audioSession.setCategory(targetCategory, mode: .default, options: [])
        if deactivateSession {
            try? audioSession.setActive(false, options: [.notifyOthersOnDeactivation])
        }
    }

    private func requestPermission() async -> Bool {
        let granted = await withCheckedContinuation { continuation in
            audioSession.requestRecordPermission { granted in
                continuation.resume(returning: granted)
            }
        }
        refreshPermissionStatus()
        return granted
    }

    private func startMeterUpdates() {
        meterTimer?.invalidate()
        meterTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, let rec = self.recorder, rec.isRecording else { return }
                rec.updateMeters()
                self.duration = rec.currentTime
                // 将 dB 转换为 0-1 范围的 peak level
                let avgPower = rec.averagePower(forChannel: 0)
                let peakPower = rec.peakPower(forChannel: 0)
                // dB 范围通常 -160 到 0, 映射到 0-1
                let normalizedPeak = max(0, min(1, (peakPower + 50) / 50))
                self.peakLevel = normalizedPeak
                _ = avgPower
            }
        }
        RunLoop.main.add(meterTimer!, forMode: .common)
    }

    // MARK: - AVAudioRecorderDelegate

    nonisolated func audioRecorderDidFinishRecording(_ recorder: AVAudioRecorder, successfully flag: Bool) {
        if !flag {
            Task { @MainActor in
                self.lastErrorMessage = tr("录音意外终止", "Recording ended unexpectedly", "録音が予期せず終了しました")
            }
        }
    }

    nonisolated func audioRecorderEncodeErrorDidOccur(_ recorder: AVAudioRecorder, error: Error?) {
        Task { @MainActor in
            let reason = error?.localizedDescription ?? tr("未知", "unknown", "不明")
            self.lastErrorMessage = tr(
                "录音编码错误: \(reason)",
                "Recording encoding error: \(reason)",
                "録音のエンコードエラー: \(reason)"
            )
        }
    }
}
