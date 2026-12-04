import Foundation

// MARK: - Sleeper 协议（可注入的时间抽象）

/// 对 `Task.sleep` 的抽象封装，便于测试时确定性注入时间流逝。
/// 生产环境使用 `RealSleeper`，单元测试可注入替身实现。
protocol Sleeper: Sendable {
    func sleep(for duration: TimeInterval) async throws
}

struct RealSleeper: Sleeper {
    func sleep(for duration: TimeInterval) async throws {
        try await Task.sleep(nanoseconds: UInt64(duration * 1_000_000_000))
    }
}

// MARK: - 语音轮次控制器
//
// 独立管理用户语音轮次生命周期，解耦 VAD 原始信号与轮次判定状态机。
//
// 状态流转：
//   listening ──[speechStart]──→ recording
//   recording ──[speechEnd]──→ pendingStop
//   pendingStop ──[宽限期内 speechStart]──→ recording（合并音频采样）
//   pendingStop ──[宽限期到期]──→ confirmed → onTurnConfirmed

class VoiceTurnController {

    enum Phase: Equatable {
        case listening
        case recording
        case pendingStop
    }

    // MARK: - 配置项

    /// speechEnd 后的短宽限期，仅用于缓冲 VAD 边界抖动，避免过长延迟。
    var graceWindow: TimeInterval = 0.1

    /// pendingStop 防御性超时兜底，正常情况下不应先于宽限期触发。
    var pendingStopTimeout: TimeInterval = 3.0

    // MARK: - 回调

    /// 用户开始讲话时触发（轮次内首次 speechStart）。
    var onTurnStarted: (() -> Void)?

    /// 轮次确认时触发，回调该轮次合并后的全部音频采样。
    var onTurnConfirmed: ((_ samples: [Float]) -> Void)?

    /// 防御性超时触发时回调。
    var onTurnCancelled: (() -> Void)?

    // MARK: - 状态

    private(set) var phase: Phase = .listening
    private var accumulatedSamples: [Float] = []
    private var graceTask: Task<Void, Never>?
    private var timeoutTask: Task<Void, Never>?
    private let sleeper: Sleeper

    // MARK: - 初始化

    init(sleeper: Sleeper = RealSleeper()) {
        self.sleeper = sleeper
    }

    // MARK: - VAD 事件处理

    func handleSpeechStart() {
        switch phase {
        case .listening:
            phase = .recording
            accumulatedSamples = []
            onTurnStarted?()

        case .pendingStop:
            // 用户在宽限期内恢复讲话，取消挂起任务并合并至同一轮次
            graceTask?.cancel()
            timeoutTask?.cancel()
            phase = .recording

        case .recording:
            break
        }
    }

    func handleSpeechEnd(samples: [Float]) {
        guard phase == .recording else { return }
        accumulatedSamples.append(contentsOf: samples)
        phase = .pendingStop

        graceTask?.cancel()
        graceTask = Task { [weak self, sleeper] in
            do {
                try await sleeper.sleep(for: self?.graceWindow ?? 0.1)
            } catch { return }
            guard let self, self.phase == .pendingStop else { return }
            let samples = self.accumulatedSamples
            self.phase = .listening
            self.accumulatedSamples = []
            self.onTurnConfirmed?(samples)
        }

        // 防御性超时兜底
        timeoutTask?.cancel()
        timeoutTask = Task { [weak self, sleeper] in
            do {
                try await sleeper.sleep(for: self?.pendingStopTimeout ?? 3.0)
            } catch { return }
            guard let self, self.phase == .pendingStop else { return }
            self.phase = .listening
            self.accumulatedSamples = []
            self.onTurnCancelled?()
        }
    }

    // MARK: - 外部控制

    /// 强制重置回监听态，供打断和停止流程调用。
    func reset() {
        graceTask?.cancel()
        timeoutTask?.cancel()
        graceTask = nil
        timeoutTask = nil
        phase = .listening
        accumulatedSamples = []
    }
}
