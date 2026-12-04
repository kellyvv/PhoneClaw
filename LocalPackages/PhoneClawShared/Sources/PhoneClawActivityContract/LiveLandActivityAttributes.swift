import Foundation

#if os(iOS) && canImport(ActivityKit)
import ActivityKit

public struct LiveLandActivityAttributes: ActivityAttributes, Sendable {
    public struct ContentState: Codable, Hashable, Sendable {
        public var phase: String
        public var headline: String
        public var detail: String
        public var entryPoint: String?
        public var skillID: String?
        public var skillName: String?
        public var toolName: String?
        public var success: Bool?
        public var startedAt: Date?
        public var phaseStartedAt: Date?

        public init(
            phase: String,
            headline: String,
            detail: String,
            entryPoint: String? = nil,
            skillID: String? = nil,
            skillName: String? = nil,
            toolName: String? = nil,
            success: Bool? = nil,
            startedAt: Date? = nil,
            phaseStartedAt: Date? = nil
        ) {
            self.phase = phase
            self.headline = headline
            self.detail = detail
            self.entryPoint = entryPoint
            self.skillID = skillID
            self.skillName = skillName
            self.toolName = toolName
            self.success = success
            self.startedAt = startedAt
            self.phaseStartedAt = phaseStartedAt
        }
    }

    public var sessionID: String

    public init(sessionID: String) {
        self.sessionID = sessionID
    }
}
#endif
