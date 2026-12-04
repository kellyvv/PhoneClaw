import Foundation

// MARK: - 上下文产物追问与对话行为路由模型

public enum DialogueAct: String, Sendable, Codable, CaseIterable {
    case newTask = "new_task"
    case continueTask = "continue_task"
    case correctParameters = "correct_parameters"
    case refreshResult = "refresh_result"
    case verifyLastResult = "verify_last_result"
    case explainLastResult = "explain_last_result"
    case clarifyLastResult = "clarify_last_result"
    case elaborateLastResult = "elaborate_last_result"
    case transformLastResult = "transform_last_result"
    case cancelOrReject = "cancel_or_reject"
    case chitchat = "chitchat"

    public var allowsToolExecution: Bool {
        switch self {
        case .newTask, .continueTask, .correctParameters, .refreshResult:
            return true
        case .verifyLastResult, .explainLastResult, .clarifyLastResult, .elaborateLastResult, .transformLastResult, .cancelOrReject, .chitchat:
            return false
        }
    }
}

public struct DialogueActDecision: Sendable, Equatable, Codable {
    public let act: DialogueAct
    public let shouldExecuteTool: Bool
    public let targetPreviousResult: Bool
    public let confidence: Double?

    public init(
        act: DialogueAct,
        shouldExecuteTool: Bool,
        targetPreviousResult: Bool,
        confidence: Double?
    ) {
        self.act = act
        self.shouldExecuteTool = shouldExecuteTool
        self.targetPreviousResult = targetPreviousResult
        self.confidence = confidence
    }

    public var blocksToolExecution: Bool {
        if !act.allowsToolExecution { return true }
        return !shouldExecuteTool && targetPreviousResult
    }

    public static func parse(fromJSONString rawValue: String) -> DialogueActDecision? {
        guard let object = parseJSONObject(from: rawValue) else {
            return nil
        }

        let rawAct = ((object["act"] as? String) ?? (object["dialogue_act"] as? String) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "-", with: "_")
        guard let act = DialogueAct(rawValue: rawAct) else {
            return nil
        }

        let target = ((object["target"] as? String) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "-", with: "_")
        let targetPrevious = target == "previous_result"
            || target == "previous"
            || target == "last_result"
            || target == "last"
        let shouldExecute = (object["should_execute_tool"] as? Bool) ?? act.allowsToolExecution
        let confidence: Double?
        if let value = object["confidence"] as? Double {
            confidence = value
        } else if let value = object["confidence"] as? NSNumber {
            confidence = value.doubleValue
        } else {
            confidence = nil
        }

        return DialogueActDecision(
            act: act,
            shouldExecuteTool: shouldExecute,
            targetPreviousResult: targetPrevious,
            confidence: confidence
        )
    }

    private static func parseJSONObject(from text: String) -> [String: Any]? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let candidates: [String] = {
            if trimmed.hasPrefix("```json") || trimmed.hasPrefix("```") {
                let stripped = trimmed
                    .replacingOccurrences(of: "```json", with: "")
                    .replacingOccurrences(of: "```", with: "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                return [stripped]
            }

            if let start = trimmed.firstIndex(of: "{"),
               let end = trimmed.lastIndex(of: "}"),
               start <= end {
                return [trimmed, String(trimmed[start...end])]
            }

            return [trimmed]
        }()

        for candidate in candidates {
            guard let data = candidate.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                continue
            }
            return object
        }

        return nil
    }
}

public enum RecentContextArtifactKind: String, Sendable, Codable, CaseIterable {
    case assistantAnswer = "assistant_answer"
    case toolResult = "tool_result"
    case imageAnswer = "image_answer"
    case generatedContent = "generated_content"

    public func localizedDisplayLabel(for language: PromptLanguage) -> String {
        switch self {
        case .assistantAnswer:
            return language.pick("上一轮回答", "previous answer", "前回の回答")
        case .toolResult:
            return language.pick("上一轮工具结果", "previous tool result", "前回のツール結果")
        case .imageAnswer:
            return language.pick("上一轮图片回答", "previous image answer", "前回の画像回答")
        case .generatedContent:
            return language.pick("上一轮生成内容", "previous generated content", "前回の生成内容")
        }
    }
}

public struct RecentContextArtifact: Sendable, Equatable, Codable {
    public let id: UUID
    public let kind: RecentContextArtifactKind
    public let sourceMessageID: UUID
    public let skillId: String?
    public let skillDisplayName: String?
    public let toolName: String?
    public let visibleAnswer: String?
    public let summary: String
    public let detail: String
    public let supportsRefresh: Bool
    public let createdAt: Date

    public init(
        id: UUID,
        kind: RecentContextArtifactKind,
        skillId: String?,
        skillDisplayName: String?,
        toolName: String?,
        visibleAnswer: String?,
        summary: String,
        detail: String,
        supportsRefresh: Bool,
        sourceMessageID: UUID? = nil,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.kind = kind
        self.sourceMessageID = sourceMessageID ?? id
        self.skillId = skillId
        self.skillDisplayName = skillDisplayName
        self.toolName = toolName
        self.visibleAnswer = visibleAnswer
        self.summary = summary
        self.detail = detail
        self.supportsRefresh = supportsRefresh
        self.createdAt = createdAt
    }

    public func resolvedSourceName(language: PromptLanguage = .zhHans) -> String {
        if let skillDisplayName, !skillDisplayName.isEmpty {
            return skillDisplayName
        }
        if let toolName, !toolName.isEmpty {
            return toolName
        }
        return kind.localizedDisplayLabel(for: language)
    }

    public var classifierSummary: String {
        let normalizedSummary = summary.trimmingCharacters(in: .whitespacesAndNewlines)
        if !normalizedSummary.isEmpty {
            return normalizedSummary
        }
        return promptSummary
    }

    public var promptSummary: String {
        let normalizedAnswer = visibleAnswer?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !normalizedAnswer.isEmpty {
            return normalizedAnswer
        }

        let normalizedSummary = summary.trimmingCharacters(in: .whitespacesAndNewlines)
        if !normalizedSummary.isEmpty {
            return normalizedSummary
        }

        return detail.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

public struct FollowUpSuggestionContract: Identifiable, Equatable, Sendable, Codable {
    public let id: String
    public let title: String
    public let prompt: String
    public let contextAct: DialogueAct?
    public let targetItemID: UUID?

    public init(
        id: String,
        title: String,
        prompt: String,
        contextAct: DialogueAct?,
        targetItemID: UUID?
    ) {
        self.id = id
        self.title = title
        self.prompt = prompt
        self.contextAct = contextAct
        self.targetItemID = targetItemID
    }
}
