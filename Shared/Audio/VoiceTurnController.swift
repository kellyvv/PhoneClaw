import Foundation

// MARK: - Sleeper 协议（可注入的时间抽象）

/// 对 `Task.sleep` 的抽象封装，便于测试时确定性注入时间流逝。
/// 生产环境使用 `RealSleeper`，单元测试可注入替身实现。
protocol Sleeper: Sendable {
    func sleep(for duration: TimeInterval) async throws
}

struct RealSleeper: Sleeper {
    func sleep(for duration: TimeInterval) async throws {
        let clamped = max(0, duration)
        try await Task.sleep(nanoseconds: UInt64(clamped * 1_000_000_000))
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

final class VoiceTurnController: @unchecked Sendable {

    enum Phase: Equatable, Sendable {
        case listening
        case recording
        case pendingStop
    }

    // MARK: - 配置项

    /// speechEnd 后的短宽限期，仅用于缓冲 VAD 边界抖动，避免过长延迟。
    var graceWindow: TimeInterval {
        get { stateLock.withLock { _graceWindow } }
        set { stateLock.withLock { _graceWindow = newValue } }
    }

    /// pendingStop 防御性超时兜底，正常情况下不应先于宽限期触发。
    var pendingStopTimeout: TimeInterval {
        get { stateLock.withLock { _pendingStopTimeout } }
        set { stateLock.withLock { _pendingStopTimeout = newValue } }
    }

    // MARK: - 回调

    /// 用户开始讲话时触发（轮次内首次 speechStart）。
    var onTurnStarted: (() -> Void)? {
        get { stateLock.withLock { _onTurnStarted } }
        set { stateLock.withLock { _onTurnStarted = newValue } }
    }

    /// 轮次确认时触发，回调该轮次合并后的全部音频采样。
    var onTurnConfirmed: ((_ samples: [Float]) -> Void)? {
        get { stateLock.withLock { _onTurnConfirmed } }
        set { stateLock.withLock { _onTurnConfirmed = newValue } }
    }

    /// 防御性超时触发时回调。
    var onTurnCancelled: (() -> Void)? {
        get { stateLock.withLock { _onTurnCancelled } }
        set { stateLock.withLock { _onTurnCancelled = newValue } }
    }

    // MARK: - 状态（全部受 stateLock 严格互斥保护）

    var phase: Phase {
        stateLock.withLock { _phase }
    }

    private let stateLock = NSLock()
    private var _phase: Phase = .listening
    private var accumulatedSamples: [Float] = []
    private var pendingEndTask: Task<Void, Never>?
    private var timeoutTask: Task<Void, Never>?
    private var pendingGeneration: UInt64 = 0
    private var _graceWindow: TimeInterval = 0.1
    private var _pendingStopTimeout: TimeInterval = 3.0
    private var _onTurnStarted: (() -> Void)?
    private var _onTurnConfirmed: ((_ samples: [Float]) -> Void)?
    private var _onTurnCancelled: (() -> Void)?
    private let sleeper: Sleeper

    // MARK: - 初始化

    init(sleeper: Sleeper = RealSleeper()) {
        self.sleeper = sleeper
    }

    // MARK: - VAD 事件处理

    func handleSpeechStart() {
        var startedCallback: (() -> Void)?
        var tasksToCancel: [Task<Void, Never>] = []

        stateLock.withLock {
            switch _phase {
            case .listening:
                _phase = .recording
                accumulatedSamples = []
                pendingGeneration &+= 1
                startedCallback = _onTurnStarted

            case .pendingStop:
                // 用户在宽限期内恢复讲话，取消挂起任务并合并至同一轮次
                if let pendingEndTask { tasksToCancel.append(pendingEndTask) }
                if let timeoutTask { tasksToCancel.append(timeoutTask) }
                pendingEndTask = nil
                timeoutTask = nil
                pendingGeneration &+= 1
                _phase = .recording

            case .recording:
                break
            }
        }

        for task in tasksToCancel {
            task.cancel()
        }
        startedCallback?()
    }

    func handleSpeechEnd(samples: [Float]) {
        let setupResult: (
            generation: UInt64,
            graceSeconds: TimeInterval,
            timeoutSeconds: TimeInterval,
            oldTasks: [Task<Void, Never>]
        )? = stateLock.withLock {
            guard _phase == .recording else { return nil }
            accumulatedSamples.append(contentsOf: samples)
            _phase = .pendingStop
            pendingGeneration &+= 1
            var old: [Task<Void, Never>] = []
            if let pendingEndTask { old.append(pendingEndTask) }
            if let timeoutTask { old.append(timeoutTask) }
            pendingEndTask = nil
            timeoutTask = nil
            return (pendingGeneration, _graceWindow, _pendingStopTimeout, old)
        }

        guard let setup = setupResult else { return }
        for task in setup.oldTasks {
            task.cancel()
        }

        let capturedGeneration = setup.generation
        let newGraceTask = Task { [weak self, sleeper] in
            do {
                try await sleeper.sleep(for: setup.graceSeconds)
            } catch {
                return
            }
            guard !Task.isCancelled, let self else { return }
            let confirmed: ([Float], ((_ samples: [Float]) -> Void)?)? = self.stateLock.withLock {
                guard self._phase == .pendingStop,
                      self.pendingGeneration == capturedGeneration else {
                    return nil
                }
                let confirmedSamples = self.accumulatedSamples
                self._phase = .listening
                self.accumulatedSamples = []
                let otherTimeout = self.timeoutTask
                self.pendingEndTask = nil
                self.timeoutTask = nil
                otherTimeout?.cancel()
                return (confirmedSamples, self._onTurnConfirmed)
            }
            if let (confirmedSamples, callback) = confirmed {
                callback?(confirmedSamples)
            }
        }

        // 防御性超时兜底
        let newTimeoutTask = Task { [weak self, sleeper] in
            do {
                try await sleeper.sleep(for: setup.timeoutSeconds)
            } catch {
                return
            }
            guard !Task.isCancelled, let self else { return }
            let cancelledCallback: (() -> Void)? = self.stateLock.withLock {
                guard self._phase == .pendingStop,
                      self.pendingGeneration == capturedGeneration else {
                    return nil
                }
                self._phase = .listening
                self.accumulatedSamples = []
                let otherGrace = self.pendingEndTask
                self.pendingEndTask = nil
                self.timeoutTask = nil
                otherGrace?.cancel()
                return self._onTurnCancelled
            }
            cancelledCallback?()
        }

        stateLock.withLock {
            if _phase == .pendingStop, pendingGeneration == capturedGeneration {
                pendingEndTask = newGraceTask
                timeoutTask = newTimeoutTask
            } else {
                newGraceTask.cancel()
                newTimeoutTask.cancel()
            }
        }
    }

    // MARK: - 外部控制

    /// 强制重置回监听态，供打断和停止流程调用。
    func reset() {
        let tasksToCancel: [Task<Void, Never>] = stateLock.withLock {
            var tasks: [Task<Void, Never>] = []
            if let pendingEndTask { tasks.append(pendingEndTask) }
            if let timeoutTask { tasks.append(timeoutTask) }
            pendingEndTask = nil
            timeoutTask = nil
            pendingGeneration &+= 1
            _phase = .listening
            accumulatedSamples = []
            return tasks
        }
        for task in tasksToCancel {
            task.cancel()
        }
    }
}
