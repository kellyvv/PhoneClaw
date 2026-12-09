import Foundation
import PhoneClawCore

#if canImport(BackgroundTasks)
import BackgroundTasks
#endif

private struct UncheckedTaskBox<Value>: @unchecked Sendable {
    let value: Value
}

final class LiveLandBackgroundContinuation: @unchecked Sendable {
    static let shared = LiveLandBackgroundContinuation()

    static let taskIdentifier = "com.kellyvv.phoneclaw.liveland-continuation"

    private static let registrationLock = NSLock()
    private static var registeredTaskResults: [String: Bool] = [:]

    private let lock = NSLock()
    let gate = BackgroundGPUContinuationGate()
    private let supportsBackgroundGPUOverride: Bool?
    private var registered = false
    private var registrationAccepted = false
    private var activeTitle = "PhoneClaw LiveLand"
    private var activeSubtitle = "Listening"

    init(supportsBackgroundGPUOverride: Bool? = nil) {
        self.supportsBackgroundGPUOverride = supportsBackgroundGPUOverride
    }

    /// 系统到期回收后台续期任务时触发的异步回调：
    /// 严格在等待该异步回调完成推理取消与本地 Metal GPU 运行时卸载后，才向系统调用 `setTaskCompleted(success: false)`。
    var onExpiration: (@Sendable () async -> Void)? {
        get { gate.onExpiration }
        set { gate.onExpiration = newValue }
    }

    var supportsBackgroundGPU: Bool {
        if let supportsBackgroundGPUOverride {
            return supportsBackgroundGPUOverride
        }
        #if canImport(BackgroundTasks)
        if #available(iOS 26.0, *) {
            return BGTaskScheduler.supportedResources.contains(.gpu)
        }
        #endif
        return false
    }

    /// 当前是否持有已被系统实际唤醒授予（`handle(task:)` 已到达）且包含 `.gpu` 资源的后台续期任务。
    /// 注意：仅 `submit` 请求尚未收到 `handle(task:)` 时严禁提前返真。
    var isGPUContinuationActive: Bool {
        gate.isGPUActive(supportsBackgroundGPU: supportsBackgroundGPU)
    }

    /// 若刚提交了 `.gpu` 续期请求但 `handle(task:)` 尚未异步到达，执行短时有界等待以避免退后台第 0 毫秒误拆 GPU。
    func waitForPendingGPULaunchIfNeeded(timeout: TimeInterval = 0.45) async -> Bool {
        await gate.waitForPendingGPULaunchIfNeeded(
            supportsBackgroundGPU: supportsBackgroundGPU,
            timeout: timeout
        )
    }

    func register() {
        guard supportsBackgroundGPUOverride == nil else { return }
        #if canImport(BackgroundTasks)
        if #available(iOS 26.0, *) {
            lock.lock()
            if registered {
                lock.unlock()
                return
            }
            registered = true
            lock.unlock()

            let ok: Bool = Self.registrationLock.withLock {
                if let existingResult = Self.registeredTaskResults[Self.taskIdentifier] {
                    return existingResult
                }
                let registeredOK = BGTaskScheduler.shared.register(
                    forTaskWithIdentifier: Self.taskIdentifier,
                    using: nil
                ) { [weak self] task in
                    self?.handle(task: task)
                }
                Self.registeredTaskResults[Self.taskIdentifier] = registeredOK
                return registeredOK
            }
            lock.lock()
            registrationAccepted = ok
            lock.unlock()
            print("[LiveLandBackground] register id=\(Self.taskIdentifier) ok=\(ok)")
        }
        #endif
    }

    func begin(title: String = "PhoneClaw LiveLand", subtitle: String = "Listening") {
        guard supportsBackgroundGPUOverride == nil else {
            lock.lock()
            activeTitle = title
            activeSubtitle = subtitle
            lock.unlock()
            return
        }
        #if canImport(BackgroundTasks)
        guard #available(iOS 26.0, *) else {
            print("[LiveLandBackground] continuous task unavailable before iOS 26")
            return
        }

        register()

        lock.lock()
        let canSubmit = registrationAccepted
        activeTitle = title
        activeSubtitle = subtitle
        lock.unlock()

        let snapshot = gate.markSessionBeginning(canSubmit: canSubmit)

        guard canSubmit else {
            print("[LiveLandBackground] submit skipped: no registered launch handler")
            return
        }

        if let existing = snapshot.existingTask as? BGContinuedProcessingTask {
            update(task: existing, phase: "starting", detail: subtitle)
            print("[LiveLandBackground] begin reuse id=\(snapshot.existingIdentifier ?? "unknown")")
            return
        }

        let requestIdentifier = Self.taskIdentifier
        let request = BGContinuedProcessingTaskRequest(
            identifier: requestIdentifier,
            title: title,
            subtitle: subtitle
        )
        request.strategy = .fail

        let requestsGPU = BGTaskScheduler.supportedResources.contains(.gpu)
        if requestsGPU {
            request.requiredResources = .gpu
            print("[LiveLandBackground] requesting background GPU")
        } else {
            print("[LiveLandBackground] background GPU unsupported on this device/build")
        }

        do {
            gate.markRequestSubmitted(identifier: requestIdentifier, requestsGPU: requestsGPU)
            try BGTaskScheduler.shared.submit(request)
            print("[LiveLandBackground] submitted id=\(requestIdentifier)")
        } catch {
            gate.markRequestSubmitFailed(identifier: requestIdentifier)
            print("[LiveLandBackground] submit failed: \(error)")
        }
        #endif
    }

    func update(phase: String, detail: String) {
        #if canImport(BackgroundTasks)
        guard #available(iOS 26.0, *) else { return }
        guard let task = gate.currentActiveTask as? BGContinuedProcessingTask else { return }
        update(task: task, phase: phase, detail: detail)
        #endif
    }

    func end(success: Bool) {
        let task = gate.endSession()
        lock.lock()
        let title = activeTitle
        lock.unlock()

        guard supportsBackgroundGPUOverride == nil else {
            _ = task
            _ = title
            return
        }

        #if canImport(BackgroundTasks)
        guard #available(iOS 26.0, *) else { return }

        BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.taskIdentifier)

        guard let task = task as? BGContinuedProcessingTask else { return }
        task.progress.totalUnitCount = 100
        task.progress.completedUnitCount = success ? 100 : max(task.progress.completedUnitCount, 1)
        task.updateTitle(title, subtitle: success ? "Ended" : "Stopped")
        task.setTaskCompleted(success: success)
        print("[LiveLandBackground] completed success=\(success)")
        #else
        _ = task
        _ = title
        #endif
    }

    #if canImport(BackgroundTasks)
    @available(iOS 26.0, *)
    private func handle(task: BGTask) {
        guard let continuedTask = task as? BGContinuedProcessingTask else {
            task.setTaskCompleted(success: false)
            return
        }

        let launched = gate.markTaskLaunched(
            continuedTask,
            fallbackIdentifier: task.identifier,
            supportsBackgroundGPU: supportsBackgroundGPU
        )
        lock.lock()
        let subtitle = activeSubtitle
        lock.unlock()

        continuedTask.expirationHandler = { [weak self, weak continuedTask] in
            guard let continuedTask else { return }
            self?.expire(task: continuedTask)
        }
        continuedTask.progress.totalUnitCount = 100
        update(task: continuedTask, phase: "starting", detail: subtitle)
        print("[LiveLandBackground] handler id=\(launched.requestIdentifier) active=\(launched.keepRunning) gpu=\(launched.grantedGPU)")

        if !launched.keepRunning {
            complete(task: continuedTask, success: false, reason: "handler_inactive")
        }
    }

    @available(iOS 26.0, *)
    private func expire(task: BGContinuedProcessingTask) {
        lock.lock()
        let title = activeTitle
        lock.unlock()
        let taskBox = UncheckedTaskBox(value: task)

        gate.handleExpiration(for: task, graceTimeout: 2.5) { wasActiveTask in
            let expiredTask = taskBox.value
            guard wasActiveTask else {
                expiredTask.setTaskCompleted(success: false)
                print("[LiveLandBackground] expire ignored stale task")
                return
            }
            expiredTask.progress.totalUnitCount = 100
            expiredTask.progress.completedUnitCount = max(expiredTask.progress.completedUnitCount, 1)
            expiredTask.updateTitle(title, subtitle: "Stopped")
            expiredTask.setTaskCompleted(success: false)
            print("[LiveLandBackground] completed success=false reason=expired_by_system")
        }
    }

    @available(iOS 26.0, *)
    private func complete(task: BGContinuedProcessingTask, success: Bool, reason: String) {
        let isActiveTask = gate.claimCompletionIfActive(task)
        lock.lock()
        let title = activeTitle
        lock.unlock()

        guard isActiveTask else {
            task.setTaskCompleted(success: false)
            print("[LiveLandBackground] complete ignored stale reason=\(reason)")
            return
        }

        task.progress.totalUnitCount = 100
        task.progress.completedUnitCount = success ? 100 : max(task.progress.completedUnitCount, 1)
        task.updateTitle(title, subtitle: success ? "Ended" : "Stopped")
        task.setTaskCompleted(success: success)
        print("[LiveLandBackground] completed success=\(success) reason=\(reason)")
    }

    @available(iOS 26.0, *)
    private func update(task: BGContinuedProcessingTask, phase: String, detail: String) {
        lock.lock()
        let title = activeTitle
        lock.unlock()

        task.progress.totalUnitCount = 100
        task.progress.completedUnitCount = max(
            task.progress.completedUnitCount,
            progressUnit(for: phase)
        )
        task.updateTitle(title, subtitle: clipped(detail))
    }
    #endif

    func progressUnit(for phase: String) -> Int64 {
        switch phase {
        case "starting": return 5
        case "listening": return 15
        case "recording": return 35
        case "understanding": return 55
        case "processing": return 65
        case "searching", "executing": return 72
        case "summarizing": return 84
        case "skill": return 90
        case "result": return 95
        default: return 10
        }
    }

    func clipped(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "Active" }
        guard trimmed.count > 80 else { return trimmed }
        return String(trimmed.prefix(80))
    }
}
