import Foundation

// MARK: - 搜索提供方超时熔断器

public actor SearchProviderCircuitBreaker {
    private struct State {
        var timeoutCount: Int = 0
        var disabledUntil: Date?
    }

    private var states: [String: State] = [:]
    private let timeoutThreshold: Int
    private let cooldown: TimeInterval

    public init(timeoutThreshold: Int = 2, cooldown: TimeInterval = 5 * 60) {
        self.timeoutThreshold = max(1, timeoutThreshold)
        self.cooldown = max(1, cooldown)
    }

    public func skipReason(for provider: String, now: Date = Date()) -> String? {
        guard var state = states[provider],
              let disabledUntil = state.disabledUntil else {
            return nil
        }
        if disabledUntil > now {
            let seconds = max(1, Int(disabledUntil.timeIntervalSince(now).rounded(.up)))
            return "skipped: provider cooling down after repeated timeouts (\(seconds)s remaining)"
        }
        state.disabledUntil = nil
        state.timeoutCount = 0
        states[provider] = state
        return nil
    }

    public func recordSuccess(provider: String) {
        states[provider] = nil
    }

    public func reset() {
        states.removeAll()
    }

    public func recordFailure(provider: String, error: Error, now: Date = Date()) -> String? {
        guard Self.isTimeout(error) else { return nil }
        var state = states[provider] ?? State()
        state.timeoutCount += 1
        if state.timeoutCount >= timeoutThreshold {
            let disabledUntil = now.addingTimeInterval(cooldown)
            state.disabledUntil = disabledUntil
            states[provider] = state
            return "provider-circuit: disabled \(provider) for \(Int(cooldown))s after \(state.timeoutCount) timeout(s)"
        }
        states[provider] = state
        return nil
    }

    private static func isTimeout(_ error: Error) -> Bool {
        if let urlError = error as? URLError {
            return urlError.code == .timedOut
        }
        let nsError = error as NSError
        return nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorTimedOut
    }
}
