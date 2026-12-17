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

    public static func formatResultDialog(
        _ dialog: String,
        success: Bool,
        incompletePrefix: String = "未完成"
    ) -> String {
        let normalized = dialog
            .replacingOccurrences(of: "\n\n", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !success else { return normalized }
        let prefix = incompletePrefix.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedPrefix = prefix.isEmpty ? "未完成" : prefix
        guard !normalized.isEmpty else { return resolvedPrefix }
        if normalized == resolvedPrefix || normalized.hasPrefix("\(resolvedPrefix)\n") {
            return normalized
        }
        return "\(resolvedPrefix)\n\(normalized)"
    }

    /// 切入后台前判定是否需要登记回前台待恢复的 GPU 主后端：
    /// - 主后端明确处于就绪态或切换目标态时，仅依据主后端本身是否为 `"gpu"` 判定，
    ///   防止“CPU 主后端 + 视觉多模态 GPU”被误记为 `"gpu"` 导致回前台擅自强切用户后端；
    /// - 处于 `.loading` / `.generating` 过渡态时，若协调器提供了权威 `activePrimaryBackend`（正在加载或进入生成前的主后端），
    ///   严格以权威主后端为准，既防止 CPU 主后端因视觉 GPU + 未生效的 GPU 偏好被误判，也避免 GPU 加载初期尚未点亮 `usesMetalGPU` 时漏记；
    /// - 其余过渡态（或未提供权威主后端时）仅在用户偏好主后端确为 `"gpu"` 且当前占用 Metal GPU 时登记 `"gpu"`。
    public static func preBackgroundBackendToRestore(
        sessionState: RuntimeSessionState,
        activePrimaryBackend: String? = nil,
        preferredBackend: String,
        usesMetalGPU: Bool
    ) -> String? {
        switch sessionState {
        case .ready(_, let backend):
            return backend == "gpu" ? "gpu" : nil
        case .switching(_, let to):
            return to.backend == "gpu" ? "gpu" : nil
        case .loading, .generating:
            if let activePrimaryBackend {
                return activePrimaryBackend == "gpu" ? "gpu" : nil
            }
            return (preferredBackend == "gpu" && usesMetalGPU) ? "gpu" : nil
        default:
            return (preferredBackend == "gpu" && usesMetalGPU) ? "gpu" : nil
        }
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
