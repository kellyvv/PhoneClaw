import Foundation
import PhoneClawCore

// MARK: - 工具副作用门控模型

struct PendingDestructiveConfirmation {
    static let defaultTTL: TimeInterval = 300

    let sessionID: UUID
    let skillId: String
    let displayName: String
    let canonicalToolName: String
    let normalizedTargetValues: [String: String]
    let rawArguments: [String: Any]
    let createdAt: Date
    let expiresAt: Date

    func isExpired(now: Date = Date()) -> Bool {
        now > expiresAt
    }

    func matchesTarget(toolName: String, arguments: [String: Any]) -> Bool {
        guard canonicalToolName == toolName else { return false }
        let candidate = ToolSideEffectGate.extractNormalizedTargetValues(from: arguments)
        guard !normalizedTargetValues.isEmpty, !candidate.isEmpty else { return false }
        // No shared target attribute may contradict the pending confirmation.
        for (key, expected) in normalizedTargetValues {
            if let actual = candidate[key], actual != expected {
                return false
            }
        }
        // Strong unique keys (identifier/phone/email): if present in pending, candidate must match them exactly.
        let strongKeys = ["identifier", "phone", "email"]
        var matchedStrongKey = false
        for key in strongKeys {
            if let expected = normalizedTargetValues[key] {
                guard let actual = candidate[key], actual == expected else {
                    return false
                }
                matchedStrongKey = true
            }
        }
        if matchedStrongKey {
            return true
        }
        return candidate == normalizedTargetValues
    }
}

enum DestructiveConfirmationDecision: Equatable {
    case confirmed
    case cancelled
    case unrelatedOrMismatch
}

struct SideEffectGateBlock {
    let reply: String
    let pendingConfirmation: PendingDestructiveConfirmation?

    init(reply: String, pendingConfirmation: PendingDestructiveConfirmation? = nil) {
        self.reply = reply
        self.pendingConfirmation = pendingConfirmation
    }
}

struct PreparedToolInvocation {
    let canonicalToolName: String
    let normalizedArguments: [String: Any]
    let gateBlockReply: String?
    let pendingConfirmationToStore: PendingDestructiveConfirmation?
    let consumedPendingConfirmation: Bool

    init(
        canonicalToolName: String,
        normalizedArguments: [String: Any],
        gateBlockReply: String?,
        pendingConfirmationToStore: PendingDestructiveConfirmation? = nil,
        consumedPendingConfirmation: Bool = false
    ) {
        self.canonicalToolName = canonicalToolName
        self.normalizedArguments = normalizedArguments
        self.gateBlockReply = gateBlockReply
        self.pendingConfirmationToStore = pendingConfirmationToStore
        self.consumedPendingConfirmation = consumedPendingConfirmation
    }
}

// MARK: - 独立工具副作用门控（由 ToolChain 与 Planner 共用）

enum ToolSideEffectGate {

    static func prepareInvocation(
        canonicalToolName: String,
        arguments: [String: Any],
        skillDefinition: SkillDefinition?,
        displayName: String,
        userQuestion: String,
        sessionID: UUID = UUID(),
        pendingConfirmation: PendingDestructiveConfirmation? = nil,
        now: Date = Date()
    ) -> PreparedToolInvocation {
        let normalizedCallArguments = regroundedTemporalArguments(
            toolName: canonicalToolName,
            arguments: arguments,
            userQuestion: userQuestion
        )
        let evaluation = evaluateSideEffectGate(
            skillDefinition: skillDefinition,
            displayName: displayName,
            toolName: canonicalToolName,
            arguments: normalizedCallArguments,
            userQuestion: userQuestion,
            sessionID: sessionID,
            pendingConfirmation: pendingConfirmation,
            now: now
        )
        return PreparedToolInvocation(
            canonicalToolName: canonicalToolName,
            normalizedArguments: normalizedCallArguments,
            gateBlockReply: evaluation.block?.reply,
            pendingConfirmationToStore: evaluation.block?.pendingConfirmation,
            consumedPendingConfirmation: evaluation.consumedPendingConfirmation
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
        let userResolution = TemporalSlotResolver.resolve(userTemporal)
        let currentResolution = TemporalSlotResolver.resolve(currentTemporal)
        guard !userTemporal.isEmpty,
              !currentTemporal.isEmpty,
              currentTemporal != userTemporal,
              userResolution.status == .resolved,
              currentResolution.status == .resolved else {
            return arguments
        }
        // 严禁把模型已经结合上下文补全的具体时刻降级覆盖成无时刻的纯日期（例如多轮纠偏“不是二十九号，是三十号”）
        if currentResolution.value?.hasExplicitTime == true,
           userResolution.value?.hasExplicitTime == false {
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
        userQuestion: String,
        sessionID: UUID = UUID(),
        pendingConfirmation: PendingDestructiveConfirmation? = nil,
        now: Date = Date()
    ) -> SideEffectGateBlock? {
        evaluateSideEffectGate(
            skillDefinition: skillDefinition,
            displayName: displayName,
            toolName: toolName,
            arguments: arguments,
            userQuestion: userQuestion,
            sessionID: sessionID,
            pendingConfirmation: pendingConfirmation,
            now: now
        ).block
    }

    private static func evaluateSideEffectGate(
        skillDefinition: SkillDefinition?,
        displayName: String,
        toolName: String,
        arguments: [String: Any],
        userQuestion: String,
        sessionID: UUID,
        pendingConfirmation: PendingDestructiveConfirmation?,
        now: Date
    ) -> (block: SideEffectGateBlock?, consumedPendingConfirmation: Bool) {
        guard let definition = skillDefinition else {
            return (nil, false)
        }

        let policy = definition.metadata.sideEffects.effectivePolicy(forTool: toolName)
        guard policy.isDeclared else {
            return (nil, false)
        }

        if policy.level == .destructive {
            if truthyArgument(arguments["all"]) || looksLikeBulkDestructiveIntent(userQuestion) {
                return (SideEffectGateBlock(reply: tr(
                    "这是破坏性操作, 不能批量执行。请提供要删除的单个对象的编号、电话、邮箱或 identifier。",
                    "This is a destructive action and cannot be performed in bulk. Please provide the single item's number, phone, email, or identifier.",
                    "これは破壊的な操作のため一括実行できません。削除する1件の番号、電話番号、メールアドレス、または identifier を指定してください。"
                )), false)
            }

            if destructiveTargetNeedsDisambiguation(arguments) {
                return (SideEffectGateBlock(reply: tr(
                    "这个删除操作还没有精确到单个对象。请提供要删除对象的编号、电话、邮箱或 identifier。",
                    "This delete action is not narrowed to a single item yet. Please provide the item's number, phone, email, or identifier.",
                    "この削除操作はまだ1件に絞り込まれていません。削除対象の番号、電話番号、メールアドレス、または identifier を指定してください。"
                )), false)
            }
        }

        if policy.confirmation == .always {
            if let pending = pendingConfirmation,
               !pending.isExpired(now: now),
               pending.matchesTarget(toolName: toolName, arguments: arguments),
               classifyConfirmationReply(userQuestion, pending: pending) == .confirmed {
                return (nil, true)
            }

            let pending = PendingDestructiveConfirmation(
                sessionID: sessionID,
                skillId: definition.id,
                displayName: displayName,
                canonicalToolName: toolName,
                normalizedTargetValues: extractNormalizedTargetValues(from: arguments),
                rawArguments: arguments,
                createdAt: now,
                expiresAt: now.addingTimeInterval(PendingDestructiveConfirmation.defaultTTL)
            )
            return (SideEffectGateBlock(
                reply: destructiveConfirmationPrompt(
                    displayName: displayName,
                    toolName: toolName,
                    arguments: arguments
                ),
                pendingConfirmation: pending
            ), false)
        }

        if policy.confirmation == .lowConfidence,
           let issue = lowConfidenceWriteSlotPrompt(
               toolName: toolName,
               arguments: arguments,
               userQuestion: userQuestion
           ) {
            return (SideEffectGateBlock(reply: issue), false)
        }

        return (nil, false)
    }

    static func extractNormalizedTargetValues(from arguments: [String: Any]) -> [String: String] {
        let targetKeys = ["identifier", "phone", "email", "name", "title", "query"]
        var result: [String: String] = [:]
        for key in targetKeys {
            guard let raw = arguments[key] else { continue }
            let trimmed = "\(raw)".trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if key == "phone" {
                let digits = trimmed.unicodeScalars.filter { CharacterSet.decimalDigits.contains($0) }
                let normalizedPhone = String(String.UnicodeScalarView(digits))
                result[key] = normalizedPhone.isEmpty ? trimmed.lowercased() : normalizedPhone
            } else {
                result[key] = trimmed.lowercased()
            }
        }
        return result
    }

    static func classifyConfirmationReply(
        _ reply: String,
        pending: PendingDestructiveConfirmation
    ) -> DestructiveConfirmationDecision {
        let trimmed = reply.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .unrelatedOrMismatch }

        // Never allow bulk destructive escalation on a single-item confirmation turn.
        if looksLikeBulkDestructiveIntent(trimmed) {
            return .unrelatedOrMismatch
        }

        let lower = trimmed.lowercased()

        // Mask exact pending name/title values (len >= 2) when probing cancellation tokens so a contact
        // whose name itself contains words like "取消" or "No" doesn't prevent confirming its own deletion,
        // while explicit cancellation ("取消", "取消删除<name>") still reliably detects cancellation.
        var cancelProbe = lower
        for key in ["name", "title"] {
            if let val = pending.normalizedTargetValues[key], val.count >= 2 {
                cancelProbe = cancelProbe.replacingOccurrences(of: val, with: " ")
            }
        }

        // 1) Explicit cancellation / negation always wins over confirmation words.
        let cjkCancelTokens = [
            "取消", "算了", "不要", "别删", "不删", "不用了", "不用删", "中止", "停止", "放弃", "否",
            "キャンセル", "やめて", "やめ", "削除しない", "いいえ", "取り消"
        ]
        if cjkCancelTokens.contains(where: { cancelProbe.contains($0) }) {
            return .cancelled
        }
        let latinCancelPattern = #"(?i)\b(cancel|abort|stop|no|nope|nah|don't|dont|do not|never\s*mind|nevermind)\b"#
        if cancelProbe.range(of: latinCancelPattern, options: .regularExpression) != nil {
            return .cancelled
        }

        // 2) Must express explicit positive confirmation intent.
        let cjkConfirmTokens = [
            "确认", "确定", "是的", "好，删", "好的，删", "好,删", "好的,删", "好 删", "好的 删",
            "好，确认", "好的，确认", "好,确认", "好的,确认", "同意", "继续删除", "执行删除",
            "確認", "はい", "削除して", "実行して"
        ]
        let latinConfirmPattern = #"(?i)\b(confirm|confirmed|yes|yep|yeah|proceed|go ahead|delete it|confirm delete)\b"#
        let hasConfirmIntent = cjkConfirmTokens.contains(where: { cancelProbe.contains($0) })
            || cancelProbe.range(of: latinConfirmPattern, options: .regularExpression) != nil
        guard hasConfirmIntent else {
            return .unrelatedOrMismatch
        }

        // 3) Check for target contradiction: if the user names a specific target alongside confirmation,
        //    it must match one of the pending confirmation's target values (identifier/phone/email/name/title).
        let pendingValues = Set(pending.normalizedTargetValues.values.filter { !$0.isEmpty })

        // Remove any occurrence of pending target values (name/identifier/email/phone) FIRST so
        // target names containing boilerplate characters (e.g. "小好", "Delete Me") aren't mangled.
        var residue = lower
        for val in pendingValues.sorted(by: { $0.count > $1.count }) {
            residue = residue.replacingOccurrences(of: val, with: " ")
        }

        // Strip known confirmation/politeness/action boilerplate and inspect any remaining substantive target text.
        let boilerplateRegexes = [
            #"(?i)\b(please|pls|yes|yep|yeah|ok|okay|sure|confirm|confirmed|proceed|go\s+ahead|delete|remove|erase|contact|the|this|that|it|item|record|entry|action|id|identifier|phone|mobile|cell|number|email|name)\b"#,
            #"请|帮我|确认|确定|是的|对的|好的|好吧|好|同意|继续|执行|删除|删掉|删了|删|移除|联系人|通讯录|这个|这条|该|吧|啊|呀|了|的|對象|对象|编号|手机号|手机|电话号码|电话|号码|联系方式|邮箱|姓名|確認します|確認しました|確認|はい|削除してください|削除して|実行して|連絡先|この|を|です|ます"#
        ]
        for pattern in boilerplateRegexes {
            residue = residue.replacingOccurrences(of: pattern, with: " ", options: .regularExpression)
        }
        // Also strip formatted phone numbers (e.g. "138-1234-5678") when their digits match pending phone exactly.
        let residueDigits = String(String.UnicodeScalarView(residue.unicodeScalars.filter { CharacterSet.decimalDigits.contains($0) }))
        if !residueDigits.isEmpty, let pendingPhone = pending.normalizedTargetValues["phone"], pendingPhone == residueDigits {
            residue = residue.replacingOccurrences(of: #"[0-9+\-\s()]+"#, with: " ", options: .regularExpression)
        }

        let cleanedResidue = residue
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .joined()
            .trimmingCharacters(in: .whitespacesAndNewlines)

        // If residual target text remains after removing all boilerplate and pending target identifiers,
        // only allow an exact whole-word token match (length >= 2) against pending `name`/`title`
        // (e.g. "Alice" for "Alice Smith"). Never allow arbitrary substring matching against phone/email/identifier.
        if !cleanedResidue.isEmpty {
            let nameWordTokens = Set(
                [pending.normalizedTargetValues["name"], pending.normalizedTargetValues["title"]]
                    .compactMap { $0 }
                    .flatMap { $0.components(separatedBy: CharacterSet.alphanumerics.inverted) }
                    .filter { $0.count >= 2 }
            )
            guard cleanedResidue.count >= 2, nameWordTokens.contains(cleanedResidue) else {
                return .unrelatedOrMismatch
            }
        }

        return .confirmed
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
        DestructiveIntentGuard.looksLikeBulkDestructiveIntent(userQuestion)
    }

    private static func destructiveTargetNeedsDisambiguation(_ arguments: [String: Any]) -> Bool {
        DestructiveIntentGuard.destructiveTargetNeedsDisambiguation(arguments)
    }

    private static func truthyArgument(_ value: Any?) -> Bool {
        DestructiveIntentGuard.truthyArgument(value)
    }
}

extension AgentEngine {
    func activePendingDestructiveConfirmation(
        for sessionID: UUID,
        now: Date = Date()
    ) -> PendingDestructiveConfirmation? {
        guard let pending = pendingDestructiveConfirmation else { return nil }
        guard pending.sessionID == sessionID, !pending.isExpired(now: now) else {
            pendingDestructiveConfirmation = nil
            return nil
        }
        return pending
    }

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
        let currentSessionID = sessionStore.currentSessionID
        let prepared = ToolSideEffectGate.prepareInvocation(
            canonicalToolName: canonicalCallName,
            arguments: arguments,
            skillDefinition: skillRegistry.getDefinition(skillId),
            displayName: displayName,
            userQuestion: userQuestion,
            sessionID: currentSessionID,
            pendingConfirmation: activePendingDestructiveConfirmation(for: currentSessionID)
        )
        if let pendingToStore = prepared.pendingConfirmationToStore {
            pendingDestructiveConfirmation = pendingToStore
        } else if prepared.consumedPendingConfirmation {
            pendingDestructiveConfirmation = nil
        }
        return prepared
    }

    func handlePendingDestructiveConfirmationIfApplicable(
        userText: String,
        turnContext: GenerationTurnContext
    ) async -> Bool {
        guard let pending = activePendingDestructiveConfirmation(for: turnContext.sessionID) else {
            return false
        }

        let decision = ToolSideEffectGate.classifyConfirmationReply(userText, pending: pending)
        switch decision {
        case .unrelatedOrMismatch:
            pendingDestructiveConfirmation = nil
            return false

        case .cancelled:
            pendingDestructiveConfirmation = nil
            messages.append(ChatMessage(role: .assistant, content: tr(
                "已取消删除操作。",
                "Deletion cancelled.",
                "削除操作をキャンセルしました。"
            )))
            finishTurn(context: turnContext)
            return true

        case .confirmed:
            // One-shot consumption before execution so any retry/replay cannot double-delete.
            pendingDestructiveConfirmation = nil

            guard skillRegistry.isSkillEnabled(pending.skillId) else {
                messages.append(ChatMessage(role: .assistant, content: tr(
                    "⚠️ Skill \(pending.displayName) 未启用",
                    "⚠️ Skill \(pending.displayName) is not enabled",
                    "⚠️ Skill \(pending.displayName) は有効になっていません"
                )))
                finishTurn(context: turnContext)
                return true
            }

            let prepared = ToolSideEffectGate.prepareInvocation(
                canonicalToolName: pending.canonicalToolName,
                arguments: pending.rawArguments,
                skillDefinition: skillRegistry.getDefinition(pending.skillId),
                displayName: pending.displayName,
                userQuestion: userText,
                sessionID: turnContext.sessionID,
                pendingConfirmation: pending
            )
            if let gateReply = prepared.gateBlockReply {
                if let rearmed = prepared.pendingConfirmationToStore {
                    pendingDestructiveConfirmation = rearmed
                }
                messages.append(ChatMessage(role: .assistant, content: gateReply))
                finishTurn(context: turnContext)
                return true
            }

            let cardIndex = messages.count
            messages.append(ChatMessage(
                role: .system,
                content: "executing:\(prepared.canonicalToolName)",
                skillName: pending.displayName
            ))
            await publishSkillActivityEvent(
                skillID: pending.skillId,
                skillName: pending.displayName,
                toolName: prepared.canonicalToolName,
                phase: .executing
            )
            guard shouldContinuePreStreamingTurn(turnContext) else {
                if sessionStore.currentSessionID == turnContext.sessionID,
                   messages.indices.contains(cardIndex) {
                    messages[cardIndex].update(role: .system, content: "done", skillName: pending.displayName)
                }
                abortPreStreamingTurn(turnContext, earlyPlaceholderIndex: nil, reason: "destructive_confirmation_cancelled")
                return true
            }

            do {
                guard let executed = try await executeTracedToolCall(
                    toolName: prepared.canonicalToolName,
                    arguments: prepared.normalizedArguments,
                    shouldContinue: { self.isCurrentTurnOwner(turnContext) }
                ) else {
                    if sessionStore.currentSessionID == turnContext.sessionID,
                       messages.indices.contains(cardIndex) {
                        messages[cardIndex].update(role: .system, content: "done", skillName: pending.displayName)
                    }
                    finishTurn(context: turnContext, userCancelled: coordinator.currentTransaction?.state == .cancelling)
                    return true
                }

                if sessionStore.currentSessionID == turnContext.sessionID {
                    if messages.indices.contains(cardIndex) {
                        messages[cardIndex].update(role: .system, content: "done", skillName: pending.displayName)
                    }

                    let replyText = executed.result.summary.trimmingCharacters(in: .whitespacesAndNewlines)
                    let fallbackText = fallbackReplyForEmptyToolFollowUp(
                        toolName: prepared.canonicalToolName,
                        toolResultSummary: replyText,
                        toolResultDetail: executed.detail
                    )
                    messages.append(ChatMessage(
                        role: .assistant,
                        content: replyText.isEmpty ? fallbackText : replyText,
                        skillName: pending.displayName
                    ))
                }
                finishTurn(context: turnContext)
            } catch {
                if sessionStore.currentSessionID == turnContext.sessionID {
                    if messages.indices.contains(cardIndex) {
                        messages[cardIndex].update(role: .system, content: "done", skillName: pending.displayName)
                    }
                    messages.append(ChatMessage(
                        role: .assistant,
                        content: "❌ \(error.localizedDescription)",
                        skillName: pending.displayName
                    ))
                }
                finishTurn(context: turnContext, error: error.localizedDescription)
            }
            return true
        }
    }
}
