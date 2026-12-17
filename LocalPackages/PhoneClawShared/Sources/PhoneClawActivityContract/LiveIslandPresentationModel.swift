import Foundation

// MARK: - 灵动岛实时活动纯跨平台状态投影模型

public enum LiveIslandStage: String, Sendable, Equatable {
    case starting
    case voice
    case thinking
    case searching
    case executing
    case responding
    case result
    case ended
    case idle
}

public enum LiveIslandVisualPhase: String, Sendable, Equatable {
    case voice
    case skill
    case result
    case idle
}

public enum LiveIslandAccent: String, Sendable, Equatable {
    case amber
    case red
    case dim
}

public struct LiveIslandStateSnapshot: Sendable, Equatable {
    public let phase: String
    public let headline: String
    public let detail: String
    public let entryPoint: String?
    public let skillID: String?
    public let skillName: String?
    public let toolName: String?
    public let success: Bool?

    public init(
        phase: String,
        headline: String = "",
        detail: String = "",
        entryPoint: String? = nil,
        skillID: String? = nil,
        skillName: String? = nil,
        toolName: String? = nil,
        success: Bool? = nil
    ) {
        self.phase = phase
        self.headline = headline
        self.detail = detail
        self.entryPoint = entryPoint
        self.skillID = skillID
        self.skillName = skillName
        self.toolName = toolName
        self.success = success
    }

    #if os(iOS) && canImport(ActivityKit)
    public init(contentState: LiveLandActivityAttributes.ContentState) {
        self.init(
            phase: contentState.phase,
            headline: contentState.headline,
            detail: contentState.detail,
            entryPoint: contentState.entryPoint,
            skillID: contentState.skillID,
            skillName: contentState.skillName,
            toolName: contentState.toolName,
            success: contentState.success
        )
    }
    #endif
}

public struct LiveIslandPresentationModel: Sendable, Equatable {
    public let state: LiveIslandStateSnapshot
    public let languageCode: String

    public init(state: LiveIslandStateSnapshot, languageCode: String? = nil) {
        self.state = state
        self.languageCode = languageCode ?? "zh"
    }

    #if os(iOS) && canImport(ActivityKit)
    public init(
        contentState: LiveLandActivityAttributes.ContentState,
        languageCode: String? = Locale.preferredLanguages.first
    ) {
        self.state = LiveIslandStateSnapshot(contentState: contentState)
        self.languageCode = languageCode ?? "en"
    }
    #endif

    private func localized(_ zh: String, _ en: String, _ ja: String) -> String {
        let lower = languageCode.lowercased()
        if lower.hasPrefix("zh") { return zh }
        if lower.hasPrefix("ja") { return ja }
        return en
    }

    public var phase: String { state.phase }
    public var detail: String { state.detail }

    public var stage: LiveIslandStage {
        if phase == "result" { return .result }
        switch phase {
        case "starting": return .starting
        case "listening", "recording": return .voice
        case "skill": return .executing
        case "understanding", "processing": return .thinking
        case "searching": return .searching
        case "executing": return .executing
        case "summarizing", "speaking": return .responding
        case "ended": return .ended
        default: return .idle
        }
    }

    public var explicitDetail: String {
        detail.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public var primaryLine: String {
        explicitDetail.isEmpty ? moodText : explicitDetail
    }

    public var hasStartupConfirmation: Bool {
        stage == .starting && !explicitDetail.isEmpty
    }

    public var hasUnderstandingAck: Bool {
        phase == "understanding" && !explicitDetail.isEmpty
    }

    public var hasSkillIdentity: Bool {
        let skillID = state.skillID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let toolName = state.toolName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return !skillID.isEmpty || !toolName.isEmpty
    }

    public var isSkillExecutionPhase: Bool {
        if phase == "skill" { return true }
        guard hasSkillIdentity else { return false }
        return phase == "searching" || phase == "executing" || phase == "summarizing"
    }

    public var visualPhase: LiveIslandVisualPhase {
        if stage == .result {
            return .result
        }
        if isSkillExecutionPhase {
            return .skill
        }
        switch stage {
        case .starting, .voice, .thinking, .searching, .executing, .responding:
            return .voice
        case .ended, .idle:
            return .idle
        case .result:
            return .result
        }
    }

    private static let skillStatusTexts: Set<String> = [
        "正在查询",
        "正在执行",
        "正在处理",
        "正在整理",
        "正在整理结果",
        "Searching",
        "Running",
        "Processing",
        "Summarizing",
        "検索中",
        "実行中",
        "処理中",
        "整理中"
    ]

    public var moodText: String {
        if stage == .result {
            return state.success == false
                ? localized("未完成", "Incomplete", "未完了")
                : localized("结果", "Result", "結果")
        }
        if isSkillExecutionPhase {
            return skillStatusText
        }
        switch stage {
        case .starting, .voice, .thinking, .searching, .executing, .responding:
            return localized("聆听", "Listening", "待機中")
        case .ended: return localized("结束", "Ended", "終了")
        case .idle: return localized("待命", "Standby", "待機")
        case .result: return localized("完成", "Done", "完了")
        }
    }

    public var skillStatusText: String {
        let trimmed = detail.trimmingCharacters(in: .whitespacesAndNewlines)
        if Self.skillStatusTexts.contains(trimmed) {
            return trimmed
        }
        if isSkillExecutionPhase, !trimmed.isEmpty {
            return trimmed
        }
        switch phase {
        case "searching":
            return localized("正在查询", "Searching", "検索中")
        case "executing":
            return localized("正在执行", "Running", "実行中")
        case "summarizing":
            return localized("正在整理", "Summarizing", "整理中")
        default:
            return localized("正在处理", "Processing", "処理中")
        }
    }

    public var accent: LiveIslandAccent {
        if stage == .result {
            return state.success == false ? .red : .amber
        }
        switch stage {
        case .voice, .thinking, .searching, .executing, .responding, .starting: return .amber
        case .ended, .idle: return .dim
        case .result: return .amber
        }
    }

    public var resultAccessibilityText: String {
        guard state.success == false else { return resultPlainText }
        return localized(
            "未完成，\(resultPlainText)",
            "Incomplete, \(resultPlainText)",
            "未完了、\(resultPlainText)"
        )
    }

    public var resultHeadline: String {
        resultContentLines.first ?? resultFallbackLine
    }

    public var resultPlainText: String {
        let text = resultContentLines
            .map(Self.strippingListMarker)
            .joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? resultFallbackLine : text
    }

    public var resultSummary: String {
        Array(resultContentLines.dropFirst())
            .map(Self.strippingListMarker)
            .joined(separator: "\n")
    }

    public var expandedGlyphDiameter: Double {
        switch visualPhase {
        case .voice: return 28
        case .result: return 24
        case .skill: return 32
        case .idle: return 20
        }
    }

    public var compactGlyphDiameter: Double {
        visualPhase == .voice ? 22 : 24
    }

    public var showsCompactTrailingStatus: Bool {
        visualPhase == .skill || hasStartupConfirmation || hasUnderstandingAck
    }

    private var resultContentLines: [String] {
        detail
            .split(separator: "\n", omittingEmptySubsequences: true)
            .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .filter { !Self.isResultSectionHeading($0) }
            .filter { !Self.isSourceMetadataLine($0) }
    }

    private var resultFallbackLine: String {
        let fallback = localized("结果已准备好", "Result ready", "結果の準備ができました")
        let candidates: [String?] = [
            state.headline,
            state.skillName,
            state.toolName,
            fallback
        ]
        return candidates
            .map { $0?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "" }
            .first { !$0.isEmpty && !Self.isResultSectionHeading($0) && !Self.isSourceMetadataLine($0) }
            ?? fallback
    }

    public static func isResultSectionHeading(_ line: String) -> Bool {
        let normalized = line.lowercased()
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "#*_ "))
        return normalized == "总结" ||
            normalized == "summary" ||
            normalized == "结果" ||
            normalized == "result" ||
            normalized == "要約" ||
            normalized == "結果"
    }

    public static func isSourceMetadataLine(_ line: String) -> Bool {
        let lowercasedLine = line.lowercased()
        if lowercasedLine.hasPrefix("source:") ||
            lowercasedLine.hasPrefix("sources:") ||
            line.hasPrefix("来源：") ||
            line.hasPrefix("来源:") ||
            line.hasPrefix("出典：") ||
            line.hasPrefix("出典:") ||
            line.hasPrefix("引用网址") ||
            line.hasPrefix("引用 URL") {
            return true
        }

        let stripped = strippingListMarker(from: line)
        let strippedLower = stripped.lowercased()
        let hasMarkdownURL = strippedLower.range(
            of: #"^\[[^\]\n]{1,160}\]\(https?://[^)]+\)"#,
            options: .regularExpression
        ) != nil
        let startsWithURL = strippedLower.hasPrefix("http://") ||
            strippedLower.hasPrefix("https://") ||
            strippedLower.hasPrefix("www.")
        return hasMarkdownURL || startsWithURL
    }

    public static func strippingListMarker(from line: String) -> String {
        var output = line.trimmingCharacters(in: .whitespacesAndNewlines)
        output = output.replacingOccurrences(
            of: #"^\d+[.)、]\s*"#,
            with: "",
            options: .regularExpression
        )
        for marker in ["- ", "* ", "• ", "· ", "✦ "] where output.hasPrefix(marker) {
            output = String(output.dropFirst(marker.count))
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return output
    }
}
