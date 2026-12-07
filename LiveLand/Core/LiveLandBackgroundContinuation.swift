import Foundation

#if canImport(BackgroundTasks)
import BackgroundTasks
#endif

final class LiveLandBackgroundContinuation: @unchecked Sendable {
    static let shared = LiveLandBackgroundContinuation()

    static let taskIdentifier = "com.kellyvv.phoneclaw.liveland-continuation"

    private let lock = NSLock()
    private var registered = false
    private var registrationAccepted = false
    private var sessionActive = false
    private var activeTask: AnyObject?
    private var activeTaskGrantsGPU = false
    private var pendingRequestGrantsGPU = false
    private var activeRequestIdentifier: String?
    private var activeTitle = "PhoneClaw LiveLand"
    private var activeSubtitle = "Listening"
    private var _onExpiration: (@Sendable () -> Void)?

    private init() {}

    /// 系统到期回收后台续期任务时触发的回调（在向系统调用 `setTaskCompleted` 之前先同步触发取消）。
    var onExpiration: (@Sendable () -> Void)? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _onExpiration
        }
        set {
            lock.lock()
            _onExpiration = newValue
            lock.unlock()
        }
    }

    var supportsBackgroundGPU: Bool {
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
        guard supportsBackgroundGPU else { return false }
        lock.lock()
        defer { lock.unlock() }
        return sessionActive && activeTask != nil && activeTaskGrantsGPU
    }

    func register() {
        #if canImport(BackgroundTasks)
        if #available(iOS 26.0, *) {
            lock.lock()
            if registered {
                lock.unlock()
                return
            }
            registered = true
            lock.unlock()

            let ok = BGTaskScheduler.shared.register(
                forTaskWithIdentifier: Self.taskIdentifier,
                using: nil
            ) { [weak self] task in
                self?.handle(task: task)
            }
            lock.lock()
            registrationAccepted = ok
            lock.unlock()
            print("[LiveLandBackground] register id=\(Self.taskIdentifier) ok=\(ok)")
        }
        #endif
    }

    func begin(title: String = "PhoneClaw LiveLand", subtitle: String = "Listening") {
        #if canImport(BackgroundTasks)
        guard #available(iOS 26.0, *) else {
            print("[LiveLandBackground] continuous task unavailable before iOS 26")
            return
        }

        register()

        lock.lock()
        let canSubmit = registrationAccepted
        sessionActive = true
        activeTitle = title
        activeSubtitle = subtitle
        let existing = activeTask
        let existingIdentifier = activeRequestIdentifier
        lock.unlock()

        guard canSubmit else {
            lock.lock()
            if activeTask == nil, activeRequestIdentifier == nil {
                sessionActive = false
            }
            lock.unlock()
            print("[LiveLandBackground] submit skipped: no registered launch handler")
            return
        }

        if let existing = existing as? BGContinuedProcessingTask {
            update(task: existing, phase: "starting", detail: subtitle)
            print("[LiveLandBackground] begin reuse id=\(existingIdentifier ?? "unknown")")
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
            lock.lock()
            activeRequestIdentifier = requestIdentifier
            pendingRequestGrantsGPU = requestsGPU
            lock.unlock()
            try BGTaskScheduler.shared.submit(request)
            print("[LiveLandBackground] submitted id=\(requestIdentifier)")
        } catch {
            lock.lock()
            if activeRequestIdentifier == requestIdentifier {
                activeRequestIdentifier = nil
                pendingRequestGrantsGPU = false
            }
            if activeTask == nil, activeRequestIdentifier == nil {
                sessionActive = false
            }
            lock.unlock()
            print("[LiveLandBackground] submit failed: \(error)")
        }
        #endif
    }

    func update(phase: String, detail: String) {
        #if canImport(BackgroundTasks)
        guard #available(iOS 26.0, *) else { return }
        lock.lock()
        let task = activeTask
        lock.unlock()
        guard let task = task as? BGContinuedProcessingTask else { return }
        update(task: task, phase: phase, detail: detail)
        #endif
    }

    func end(success: Bool) {
        lock.lock()
        sessionActive = false
        let task = activeTask
        activeTask = nil
        activeTaskGrantsGPU = false
        pendingRequestGrantsGPU = false
        activeRequestIdentifier = nil
        let title = activeTitle
        lock.unlock()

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

        lock.lock()
        activeTask = continuedTask
        activeTaskGrantsGPU = pendingRequestGrantsGPU && supportsBackgroundGPU
        let keepRunning = sessionActive
        let requestIdentifier = activeRequestIdentifier ?? task.identifier
        let subtitle = activeSubtitle
        lock.unlock()

        continuedTask.expirationHandler = { [weak self, weak continuedTask] in
            guard let continuedTask else { return }
            self?.expire(task: continuedTask)
        }
        continuedTask.progress.totalUnitCount = 100
        update(task: continuedTask, phase: "starting", detail: subtitle)
        print("[LiveLandBackground] handler id=\(requestIdentifier) active=\(keepRunning)")

        if !keepRunning {
            complete(task: continuedTask, success: false, reason: "handler_inactive")
        }
    }

    @available(iOS 26.0, *)
    private func expire(task: BGContinuedProcessingTask) {
        lock.lock()
        let isActiveTask = activeTask === task
        let title = activeTitle
        let callback = isActiveTask ? _onExpiration : nil
        if isActiveTask {
            sessionActive = false
            activeTask = nil
            activeTaskGrantsGPU = false
            pendingRequestGrantsGPU = false
            activeRequestIdentifier = nil
        }
        lock.unlock()

        guard isActiveTask else {
            // 陈旧任务的迟到过期回调：仅完结该旧任务自身，严禁误关新会话或错杀当前活跃推理。
            task.setTaskCompleted(success: false)
            print("[LiveLandBackground] expire ignored stale task")
            return
        }

        // 严格顺序：必须先同步触发宿主取消底层 Metal GPU 命令流，最后再向系统交回 setTaskCompleted 信号！
        callback?()

        task.progress.totalUnitCount = 100
        task.progress.completedUnitCount = max(task.progress.completedUnitCount, 1)
        task.updateTitle(title, subtitle: "Stopped")
        task.setTaskCompleted(success: false)
        print("[LiveLandBackground] completed success=false reason=expired_by_system")
    }

    @available(iOS 26.0, *)
    private func complete(task: BGContinuedProcessingTask, success: Bool, reason: String) {
        lock.lock()
        let isActiveTask = activeTask === task
        let title = activeTitle
        if isActiveTask {
            sessionActive = false
            activeTask = nil
            activeTaskGrantsGPU = false
            pendingRequestGrantsGPU = false
            activeRequestIdentifier = nil
        }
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

    private func progressUnit(for phase: String) -> Int64 {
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

    private func clipped(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "Active" }
        guard trimmed.count > 80 else { return trimmed }
        return String(trimmed.prefix(80))
    }
}
