import Foundation

// MARK: - 工具副作用门控模型

struct SideEffectGateBlock {
    let reply: String
}

struct PreparedToolInvocation {
    let canonicalToolName: String
    let normalizedArguments: [String: Any]
    let gateBlockReply: String?
}

// MARK: - 独立工具副作用门控（由 ToolChain 与 Planner 共用）

enum ToolSideEffectGate {

    static func prepareInvocation(
        canonicalToolName: String,
        arguments: [String: Any],
        skillDefinition: SkillDefinition?,
        displayName: String,
        userQuestion: String
    ) -> PreparedToolInvocation {
        let normalizedCallArguments = regroundedTemporalArguments(
            toolName: canonicalToolName,
            arguments: arguments,
            userQuestion: userQuestion
        )
        let block = sideEffectGateBlock(
            skillDefinition: skillDefinition,
            displayName: displayName,
            toolName: canonicalToolName,
            arguments: normalizedCallArguments,
            userQuestion: userQuestion
        )
        return PreparedToolInvocation(
            canonicalToolName: canonicalToolName,
            normalizedArguments: normalizedCallArguments,
            gateBlockReply: block?.reply
        )
    }

    static func regroundedTemporalArguments(
        toolName: String,
        arguments: [String: Any],
        userQuestion: String
    ) -> [String: Any] {
        let temporalKey: String
        switch toolName {
        case "calendar-create-event":
            temporalKey = "start"
        case "reminders-create":
            temporalKey = "due"
        default:
            return arguments
        }

        guard let rawUserTemporal = rawChineseOmittedMonthDayDateTimeExpression(in: userQuestion),
              let modelTemporal = arguments[temporalKey] as? String else {
            return arguments
        }

        let userTemporal = rawUserTemporal.trimmingCharacters(in: .whitespacesAndNewlines)
        let currentTemporal = modelTemporal.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !userTemporal.isEmpty,
              !currentTemporal.isEmpty,
              currentTemporal != userTemporal,
              TemporalSlotResolver.resolve(userTemporal).status == .resolved,
              TemporalSlotResolver.resolve(currentTemporal).status == .resolved else {
            return arguments
        }

        var regrounded = arguments
        regrounded[temporalKey] = userTemporal
        return regrounded
    }

    static func sideEffectGateBlock(
        skillDefinition: SkillDefinition?,
        displayName: String,
        toolName: String,
        arguments: [String: Any],
        userQuestion: String
    ) -> SideEffectGateBlock? {
        guard let definition = skillDefinition else {
            return nil
        }

        let policy = definition.metadata.sideEffects.effectivePolicy(forTool: toolName)
        guard policy.isDeclared else {
            return nil
        }

        if policy.level == .destructive {
            if truthyArgument(arguments["all"]) || looksLikeBulkDestructiveIntent(userQuestion) {
                return SideEffectGateBlock(reply: tr(
                    "这是破坏性操作, 不能批量执行。请提供要删除的单个对象的编号、电话、邮箱或 identifier。",
                    "This is a destructive action and cannot be performed in bulk. Please provide the single item's number, phone, email, or identifier.",
                    "これは破壊的な操作のため一括実行できません。削除する1件の番号、電話番号、メールアドレス、または identifier を指定してください。"
                ))
            }

            if destructiveTargetNeedsDisambiguation(arguments) {
                return SideEffectGateBlock(reply: tr(
                    "这个删除操作还没有精确到单个对象。请提供要删除对象的编号、电话、邮箱或 identifier。",
                    "This delete action is not narrowed to a single item yet. Please provide the item's number, phone, email, or identifier.",
                    "この削除操作はまだ1件に絞り込まれていません。削除対象の番号、電話番号、メールアドレス、または identifier を指定してください。"
                ))
            }
        }

        if policy.confirmation == .always {
            return SideEffectGateBlock(reply: destructiveConfirmationPrompt(
                displayName: displayName,
                toolName: toolName,
                arguments: arguments
            ))
        }

        if policy.confirmation == .lowConfidence,
           let issue = lowConfidenceWriteSlotPrompt(
               toolName: toolName,
               arguments: arguments,
               userQuestion: userQuestion
           ) {
            return SideEffectGateBlock(reply: issue)
        }

        return nil
    }

    private static func lowConfidenceWriteSlotPrompt(
        toolName: String,
        arguments: [String: Any],
        userQuestion: String
    ) -> String? {
        if let titleIssue = lowConfidenceTitlePrompt(
            toolName: toolName,
            arguments: arguments,
            userQuestion: userQuestion
        ) {
            return titleIssue
        }

        let temporalKeys = ["due", "start", "end", "date", "time"]
        for key in temporalKeys {
            guard let raw = arguments[key] as? String else { continue }
            let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty else { continue }

            let resolution = TemporalSlotResolver.resolve(value)
            guard resolution.status == .resolved,
                  let resolved = resolution.value,
                  let provenance = resolution.provenance else {
                continue
            }

            if !resolved.hasExplicitTime {
                return tr(
                    "「\(value)」还缺少具体时间。请告诉我几点执行。",
                    "\"\(value)\" is missing a specific time. Please tell me what time to use.",
                    "「\(value)」には具体的な時刻がありません。何時にするか教えてください。"
                )
            }

            if provenance.confidence < 0.75 {
                return tr(
                    "我对「\(value)」的时间理解还不够确定。请换一种更明确的说法, 例如具体日期和几点。",
                    "I'm not confident enough about the time \"\(value)\". Please say it more explicitly, for example with a date and time.",
                    "「\(value)」の時刻解釈に十分な確信がありません。日付と時刻をより明確に指定してください。"
                )
            }
        }

        return nil
    }

    private static func lowConfidenceTitlePrompt(
        toolName: String,
        arguments: [String: Any],
        userQuestion: String
    ) -> String? {
        guard toolName == "calendar-create-event" else {
            return nil
        }

        let title = (arguments["title"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard title.isEmpty || looksLikeGenericCalendarTitle(title, userQuestion: userQuestion) else {
            return nil
        }

        return tr(
            "这个日程还缺少主题。请告诉我会议是关于什么的。",
            "This calendar event is missing a subject. Please tell me what the meeting is about.",
            "この予定には件名が不足しています。何についての会議か教えてください。"
        )
    }

    private static func looksLikeGenericCalendarTitle(_ title: String, userQuestion: String) -> Bool {
        let normalizedTitle = normalizedGenericTitleProbe(title)
        guard !normalizedTitle.isEmpty else { return true }

        let genericTokens = [
            "安排", "创建", "新建", "添加", "预约", "预定", "定", "约", "开",
            "一下", "一个", "个", "场", "次", "这", "那", "的", "个会",
            "会", "会议", "开会", "约会", "日程", "行程", "事项", "活动",
            "schedule", "book", "create", "add", "new", "set", "up", "calendar",
            "event", "meeting", "appointment"
        ]
        let residue = genericTokens
            .sorted { $0.count > $1.count }
            .reduce(normalizedTitle) { partial, token in
                partial.replacingOccurrences(of: token, with: "")
            }
        let concreteResidue = normalizedGenericTitleProbe(residue)
        if concreteResidue.isEmpty {
            return true
        }

        let normalizedQuestion = normalizedGenericTitleProbe(userQuestion)
        if normalizedQuestion == normalizedTitle {
            return true
        }

        return false
    }

    private static func normalizedGenericTitleProbe(_ value: String) -> String {
        value
            .lowercased()
            .replacingOccurrences(of: " ", with: "")
            .replacingOccurrences(of: "\n", with: "")
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters))
    }

    private static func destructiveConfirmationPrompt(
        displayName: String,
        toolName: String,
        arguments: [String: Any]
    ) -> String {
        let summary = sideEffectArgumentSummary(arguments)
        _ = displayName
        _ = toolName
        return tr(
            "请确认是否执行这个删除操作：\(summary)。确认后请明确回复要删除的对象。",
            "Please confirm this delete action: \(summary). To proceed, reply with explicit confirmation and the item to delete.",
            "この削除操作を確認してください：\(summary)。続行する場合は、削除対象を明示して確認してください。"
        )
    }

    private static func sideEffectArgumentSummary(_ arguments: [String: Any]) -> String {
        let preferredKeys = ["title", "name", "phone", "email", "identifier", "query", "due", "start", "text"]
        let parts = preferredKeys.compactMap { key -> String? in
            guard let value = arguments[key] else { return nil }
            let text = "\(value)".trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return nil }
            return "\(key)=\(text)"
        }
        if !parts.isEmpty {
            return parts.joined(separator: ", ")
        }
        return tr("当前请求", "the current request", "現在のリクエスト")
    }

    private static func looksLikeBulkDestructiveIntent(_ userQuestion: String) -> Bool {
        let normalized = userQuestion
            .lowercased()
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return false }

        let cjkAndJapaneseBulkMarkers = [
            // 简体与繁体中文批量破坏意图词
            "全部", "所有", "全都", "全删", "全刪",
            "都删", "都刪", "都删除", "都刪除", "都移除",
            "两个都", "兩個都", "一起删", "一起刪", "一起删除", "一起刪除",
            "批量", "清空",
            // 日语批量破坏意图词
            "すべて", "全て", "全員", "全件", "一括", "両方", "まとめて"
        ]
        if cjkAndJapaneseBulkMarkers.contains(where: { normalized.contains($0) }) {
            return true
        }

        // 英文严格词边界匹配，杜绝误伤 "Delete Sally"、"delete call reminder"、"bother"
        let englishBulkPattern = #"\b(all|both|every|everyone|everything)\b"#
        guard let regex = try? NSRegularExpression(
            pattern: englishBulkPattern,
            options: [.caseInsensitive]
        ) else {
            return false
        }
        let range = NSRange(normalized.startIndex..., in: normalized)
        return regex.firstMatch(in: normalized, options: [], range: range) != nil
    }

    private static func destructiveTargetNeedsDisambiguation(_ arguments: [String: Any]) -> Bool {
        let uniqueKeys = ["identifier", "id", "phone", "email", "url", "path"]
        if uniqueKeys.contains(where: { key in
            guard let raw = arguments[key] else { return false }
            return !"\(raw)".trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }) {
            return false
        }

        let ambiguousKeys = ["name", "query", "title", "text"]
        return ambiguousKeys.contains { key in
            guard let raw = arguments[key] else { return false }
            return !"\(raw)".trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    private static func truthyArgument(_ value: Any?) -> Bool {
        if let bool = value as? Bool {
            return bool
        }
        if let string = value as? String {
            switch string.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "1", "true", "yes", "on", "all":
                return true
            default:
                return false
            }
        }
        if let number = value as? NSNumber {
            return number.boolValue
        }
        return false
    }
}

extension AgentEngine {
    func prepareValidatedToolInvocation(
        skillId: String,
        displayName: String,
        toolName: String,
        arguments: [String: Any],
        userQuestion: String
    ) -> PreparedToolInvocation {
        let canonicalCallName = canonicalToolName(
            toolName,
            arguments: arguments,
            preferredSkillId: skillId
        )
        return ToolSideEffectGate.prepareInvocation(
            canonicalToolName: canonicalCallName,
            arguments: arguments,
            skillDefinition: skillRegistry.getDefinition(skillId),
            displayName: displayName,
            userQuestion: userQuestion
        )
    }
}
