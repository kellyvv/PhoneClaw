import Foundation

// MARK: - LiveLand 技能提示状态机与音频会话配置契约

public enum LiveLandActivityPhase: String, Sendable, Equatable {
    case accepted
    case searching
    case executing
    case processing
    case summarizing
}

public enum LiveLandIslandStatus: String, Sendable, Equatable {
    case understanding = "已收到，正在理解"
    case querying = "正在查询"
    case executing = "正在执行"
    case processing = "正在处理"
    case summarizing = "正在整理"
    case result = "结果展示"

    public var activityPhase: String {
        switch self {
        case .understanding: return "understanding"
        case .querying: return "searching"
        case .executing, .processing: return "executing"
        case .summarizing: return "summarizing"
        case .result: return "result"
        }
    }
}

public struct LiveLandSkillPrompt: Equatable, Sendable {
    public let status: LiveLandIslandStatus
    public let detail: String
    public let skillID: String?
    public let skillName: String?
    public let toolName: String?

    public var phase: String { status.activityPhase }

    public init(
        status: LiveLandIslandStatus,
        detail: String,
        skillID: String? = nil,
        skillName: String? = nil,
        toolName: String? = nil
    ) {
        self.status = status
        self.detail = detail
        self.skillID = skillID
        self.skillName = skillName
        self.toolName = toolName
    }
}

public enum LiveLandSkillPromptPolicy {
    public static let minimumDwellSeconds: TimeInterval = 0.8
    public static let acceptedPromptDelaySeconds: TimeInterval = 0.5
    public static let shortPromptDwellSeconds: TimeInterval = 2.5
    public static let resultDwellSeconds: TimeInterval = 12.0

    public static func islandStatus(for phase: LiveLandActivityPhase) -> LiveLandIslandStatus {
        switch phase {
        case .accepted: return .understanding
        case .searching: return .querying
        case .processing: return .processing
        case .summarizing: return .summarizing
        case .executing: return .executing
        }
    }

    public static func makeSkillPrompt(
        phase: LiveLandActivityPhase,
        detail: String,
        skillID: String? = nil,
        skillName: String? = nil,
        toolName: String? = nil
    ) -> LiveLandSkillPrompt {
        let status = islandStatus(for: phase)
        let trimmed = detail.trimmingCharacters(in: .whitespacesAndNewlines)
        return LiveLandSkillPrompt(
            status: status,
            detail: trimmed.isEmpty ? status.rawValue : trimmed,
            skillID: skillID,
            skillName: skillName,
            toolName: toolName
        )
    }

    public static func remainingDwellSeconds(
        visibleStartedAt: Date?,
        now: Date
    ) -> TimeInterval {
        guard let visibleStartedAt else { return 0 }
        return max(0, minimumDwellSeconds - now.timeIntervalSince(visibleStartedAt))
    }

    public static func formatResultDialog(_ dialog: String, success: Bool) -> String {
        let normalized = dialog
            .replacingOccurrences(of: "\n\n", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !success else { return normalized }
        guard !normalized.isEmpty else { return "未完成" }
        if normalized == "未完成" || normalized.hasPrefix("未完成\n") {
            return normalized
        }
        return "未完成\n\(normalized)"
    }
}

// MARK: - LiveAudioIOConfiguration 不可变配置模型

public struct LiveAudioIOConfiguration: Equatable, Sendable {
    public enum SessionMode: String, Equatable, Sendable {
        case voiceChat
        case measurement
    }

    public let sessionMode: SessionMode
    public let allowHapticsDuringRecording: Bool
    public let enableVoiceProcessing: Bool
    public let enableOutputPlayback: Bool
    public let playbackSampleRate: Double?
    public let activateSessionOffMainThread: Bool

    public init(
        sessionMode: SessionMode,
        allowHapticsDuringRecording: Bool,
        enableVoiceProcessing: Bool,
        enableOutputPlayback: Bool,
        playbackSampleRate: Double?,
        activateSessionOffMainThread: Bool
    ) {
        self.sessionMode = sessionMode
        self.allowHapticsDuringRecording = allowHapticsDuringRecording
        self.enableVoiceProcessing = enableVoiceProcessing
        self.enableOutputPlayback = enableOutputPlayback
        self.playbackSampleRate = playbackSampleRate
        self.activateSessionOffMainThread = activateSessionOffMainThread
    }

    public static let duplexVoiceChat = LiveAudioIOConfiguration(
        sessionMode: .voiceChat,
        allowHapticsDuringRecording: false,
        enableVoiceProcessing: true,
        enableOutputPlayback: true,
        playbackSampleRate: 22050,
        activateSessionOffMainThread: false
    )

    public static let inputOnlyMeasurement = LiveAudioIOConfiguration(
        sessionMode: .measurement,
        allowHapticsDuringRecording: true,
        enableVoiceProcessing: false,
        enableOutputPlayback: false,
        playbackSampleRate: nil,
        activateSessionOffMainThread: true
    )
}

// MARK: - Live 轮次输出事件契约模型

public enum LiveOutputMarker: String, Sendable, Equatable {
    case complete
    case interrupted
    case thinking
}

public enum LiveOutputEventModel: Sendable, Equatable {
    case marker(LiveOutputMarker)
    case speechToken(String)
    case skillCall(name: String, argumentsJSON: String)
    case skillResult(String)
    case done
}
