import Foundation
import PhoneClawCore

extension RecentContextArtifactKind {
    var displayLabel: String {
        localizedDisplayLabel(for: PromptLocale.current.language)
    }
}

extension RecentContextArtifact {
    var sourceName: String {
        resolvedSourceName(language: PromptLocale.current.language)
    }
}

extension AgentEngine {

    // MARK: - 通用工具

    func uniqueStringsPreservingOrder(_ values: [String]) -> [String] {
        Array(NSOrderedSet(array: values)) as? [String] ?? values
    }

    /// trigger 词级匹配。
    ///
    /// 历史 bug: 之前用 `String.contains` 子串匹配, 导致 "prevents" 命中
    /// trigger "event" → Bitcoin 等知识问题误进 calendar agent 路径,
    /// 模型勉强 fire 一个 invalid load_skill 然后空回复.
    ///
    /// 修法分支:
    ///   - 纯 ASCII trigger (calendar 的 "event" / contacts 的 "phone" 等):
    ///     用 `\b…\b` Unicode 词边界正则. "prevents" 不会匹配 \bevent\b
    ///     因为 't' 'e' 都是 word char 之间没有 word boundary.
    ///   - 含 CJK trigger ("联系人"/"提醒"等): CJK 无词边界概念,
    ///     `\b` 在 CJK 之间不触发, 直接 substring 匹配.
    ///
    /// 这只动 Router 行为, 不改 SKILL.md trigger 内容, zh / en 都受益.
    func containsAsWord(_ trigger: String, in text: String) -> Bool {
        let isAsciiWord = !trigger.isEmpty && trigger.unicodeScalars.allSatisfy { scalar in
            // ASCII 字母数字 + 词内常见连接符 (-, _) 算 word char
            (scalar.value < 128) && (
                CharacterSet.alphanumerics.contains(scalar) ||
                scalar == "-" || scalar == "_"
            )
        }
        guard isAsciiWord else {
            // CJK / 混合 / 含空格的 trigger: 直接 substring
            return text.contains(trigger)
        }
        let pattern = "\\b\(NSRegularExpression.escapedPattern(for: trigger))\\b"
        guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else {
            return text.contains(trigger)
        }
        let range = NSRange(text.startIndex..., in: text)
        return regex.firstMatch(in: text, options: [], range: range) != nil
    }

    // MARK: - Skill 触发匹配

    /// 仅依赖 SKILL.md 的 triggers / allowedTools 字段, 零硬编关键词。
    ///
    /// 支持 **sticky routing**: 如果当前消息不含任何 trigger, 但最近 history
    /// 里有活跃的 skill 上下文 (skillResult 或系统卡片里带 skillName),
    /// 认为用户在对同一个 skill 的多轮对话中做 follow-up, 继续路由到那个 skill。
    /// 这样 "明天下午14点的" 这种纯补全消息也能命中上一轮的 calendar skill,
    /// 避免落到 light 路径丢失 skill 能力。
    private func textExcludingQuotedPayloads(_ text: String) -> String {
        let chars = Array(text)
        let count = chars.count
        var output = ""
        output.reserveCapacity(count)

        func isASCIILetter(_ ch: Character) -> Bool {
            guard ch.unicodeScalars.count == 1, let scalar = ch.unicodeScalars.first else {
                return false
            }
            return (scalar.value >= 65 && scalar.value <= 90) || (scalar.value >= 97 && scalar.value <= 122)
        }

        func closingDelimiter(for open: Character, at index: Int) -> Character? {
            switch open {
            case "\"":
                return "\""
            case "“":
                return "”"
            case "‘":
                return "’"
            case "「":
                return "」"
            case "『":
                return "』"
            case "'":
                // 跳过英语缩写里的撇号（例如 what's / don't），仅识别独立的单引号起始符。
                let prevIsLetter = index > 0 && isASCIILetter(chars[index - 1])
                let nextIsLetter = (index + 1) < count && isASCIILetter(chars[index + 1])
                if prevIsLetter && nextIsLetter {
                    return nil
                }
                return "'"
            default:
                return nil
            }
        }

        var i = 0
        while i < count {
            let ch = chars[i]
            if let close = closingDelimiter(for: ch, at: i) {
                var j = i + 1
                var depth = 1
                var matchedCloseIndex: Int?
                while j < count {
                    let cur = chars[j]
                    if cur == "\\" && (ch == "\"" || ch == "'") && (j + 1) < count {
                        j += 2
                        continue
                    }
                    if ch != close && cur == ch {
                        depth += 1
                    } else if cur == close {
                        if close == "'" {
                            let prevIsLetter = j > 0 && isASCIILetter(chars[j - 1])
                            let nextIsLetter = (j + 1) < count && isASCIILetter(chars[j + 1])
                            if prevIsLetter && nextIsLetter {
                                j += 1
                                continue
                            }
                        }
                        depth -= 1
                        if depth == 0 {
                            matchedCloseIndex = j
                            break
                        }
                    }
                    j += 1
                }
                if let endIdx = matchedCloseIndex {
                    output.append(" ")
                    i = endIdx + 1
                    continue
                }
            }
            output.append(ch)
            i += 1
        }
        return output
    }

    private func definitionMatches(_ definition: SkillDefinition, in normalizedText: String) -> Bool {
        let skillId = definition.id
        let lowercasedNames = [
            skillId.lowercased(),
            definition.metadata.displayName.lowercased(),
            definition.metadata.name.lowercased()
        ]
        if lowercasedNames.contains(where: { containsAsWord($0, in: normalizedText) }) {
            return true
        }
        return definition.metadata.triggers.contains { trigger in
            let normalizedTrigger = trigger.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
            return !normalizedTrigger.isEmpty && containsAsWord(normalizedTrigger, in: normalizedText)
        } || definition.metadata.allowedTools.contains { toolName in
            containsAsWord(toolName.lowercased(), in: normalizedText)
        }
    }

    func matchedSkillIds(for userQuestion: String, allowSticky: Bool = true) -> [String] {
        let normalizedQuestion = userQuestion.lowercased()
        guard !normalizedQuestion.isEmpty else { return [] }

        let definitions = skillRegistry.enabledDefinitions()
        let outsideQuotes = textExcludingQuotedPayloads(normalizedQuestion)
        let outsideMatches = definitions.compactMap { definition in
            definitionMatches(definition, in: outsideQuotes) ? definition.id : nil
        }

        // 若引号外已明确命中至少一个技能（例如 `Translate "开会" to English`、`把‘删除张总’翻译成英文`、
        // `把“明天开会”复制到剪贴板`、`提醒我明天上午9点“给张总打电话”`），则引号内属于被变换或写入的字面负载，
        // 不应误触发其他技能并劫持进多技能 Planner；仅当引号外无任何技能命中（如整句被粘贴在引号内）时才回退全文匹配。
        var matched: [String]
        if !outsideMatches.isEmpty {
            matched = outsideMatches
        } else {
            matched = definitions.compactMap { definition in
                definitionMatches(definition, in: normalizedQuestion) ? definition.id : nil
            }
        }

        // Sticky routing: 当前消息没命中任何 trigger, 但最近 history 里有
        // 活跃 skill 上下文 -> 继续使用该 skill。
        //
        // 框架对 E2B / E4B 完全一视同仁, 不做任何模型分支。如果小模型在某
        // 些多轮场景下表现不稳, 那是模型能力问题, 框架不偷偷修。默认前提
        // 是用户只装了一个模型, 装的是哪个就用哪个。
        if allowSticky, matched.isEmpty, let stickySkillId = recentActiveSkillId() {
            matched.append(stickySkillId)
        }

        return uniqueStringsPreservingOrder(matched)
    }

    /// 在"上一轮 user turn"范围内查找活跃的 skill 上下文。
    ///
    /// 语义边界: 从最后一条 user message 倒着扫到上一条 user message 之间,
    /// 这一段消息是"上一轮 user turn 触发的所有 agent 行为"。在这个范围内
    /// 找任何 .skillResult 或 .system(skillName) 消息, 第一个匹配即返回。
    ///
    /// 跨越上一条 user message 后停止 — 再往前的 skill 上下文已经是更早
    /// 的对话, 不再相关。
    ///
    /// 为什么不用固定窗口 (suffix(4))?
    ///   一个完整 agent loop 会 append 6-10 条消息 (load_skill, identified,
    ///   loaded, skillResult, executing, done, follow-up assistant 等),
    ///   固定窗口 4 经常错过 skill 上下文, 导致多轮对话失去 sticky 能力。
    ///   语义边界与 message 数量解耦, 任何长度的 agent loop 都能正确接住。
    ///
    /// P1-1 源头修复: AgentEngine 只对 history.keep_active_skill=true 的 skill 打 eager tag,
    /// content skill 默认不参与 sticky, 避免一问一答纯变换后的闲聊被污染回 translate。
    ///
    /// 这是纯框架层判定 — 不感知任何具体 skill 名, 不硬编任何业务字符串。
    func recentActiveSkillId() -> String? {
        var sawCurrentUser = false
        for msg in messages.reversed() {
            if msg.role == .user {
                if sawCurrentUser {
                    // 跨越了上一条 user message, 停止扫描
                    return nil
                }
                sawCurrentUser = true
                continue
            }
            // .assistant, .skillResult, .system 只要 skillName 非空就算锚点。
            // .assistant 的 tag 由 AgentEngine 在 eager 打 (device skill 才打)。
            // .skillResult 是 ToolChain 在 tool 成功后 append, 自带 tool 名, 可反查 skill。
            guard (msg.role == .skillResult || msg.role == .system || msg.role == .assistant),
                  let name = msg.skillName, !name.isEmpty else {
                continue
            }

            // name 可能是 skill id (如 "calendar") 或 tool name (如 "calendar-create-event")。
            let asSkillId = skillRegistry.canonicalSkillId(for: name)
            if let def = skillRegistry.getDefinition(asSkillId),
               skillRegistry.isSkillEnabled(asSkillId),
               def.metadata.history.keepActiveSkill {
                return asSkillId
            }
            if let skillId = skillRegistry.findSkillId(forTool: name),
               let def = skillRegistry.getDefinition(skillId),
               skillRegistry.isSkillEnabled(skillId),
               def.metadata.history.keepActiveSkill {
                return skillId
            }
        }
        return nil
    }

    private func sanitizedContextAssistantContent(_ content: String) -> String {
        let cleaned = cleanOutput(content)
            .replacingOccurrences(of: "▍", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty,
              !looksLikeStructuredIntermediateOutput(cleaned),
              !looksLikePromptEcho(cleaned) else {
            return ""
        }
        return cleaned
    }

    private func contextSourceMetadata(for skillOrToolName: String?) -> (
        skillId: String?,
        skillDisplayName: String?,
        toolName: String?,
        supportsRefresh: Bool
    ) {
        guard let rawName = skillOrToolName?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawName.isEmpty else {
            return (nil, nil, nil, false)
        }

        let canonicalSkillId = skillRegistry.canonicalSkillId(for: rawName)
        if let definition = skillRegistry.getDefinition(canonicalSkillId),
           skillRegistry.isSkillEnabled(canonicalSkillId) {
            return (canonicalSkillId, definition.metadata.displayName, nil, true)
        }

        if let skillId = skillRegistry.findSkillId(forTool: rawName),
           let definition = skillRegistry.getDefinition(skillId),
           skillRegistry.isSkillEnabled(skillId) {
            return (skillId, definition.metadata.displayName, rawName, true)
        }

        return (nil, rawName, rawName, false)
    }

    func latestPriorContextArtifact() -> RecentContextArtifact? {
        var skippedCurrentUser = false
        var visibleAnswer: (
            id: UUID,
            timestamp: Date,
            content: String,
            skillId: String?,
            skillDisplayName: String?,
            toolName: String?,
            supportsRefresh: Bool
        )?
        var toolArtifact: RecentContextArtifact?
        var generatedArtifact: RecentContextArtifact?

        for message in messages.reversed() {
            if message.role == .user {
                if !skippedCurrentUser {
                    skippedCurrentUser = true
                    continue
                }
                break
            }
            guard skippedCurrentUser else { continue }

            switch message.role {
            case .assistant:
                if visibleAnswer == nil {
                    let cleaned = sanitizedContextAssistantContent(message.content)
                    if !cleaned.isEmpty {
                        let source = contextSourceMetadata(for: message.skillName)
                        visibleAnswer = (
                            message.id,
                            message.timestamp,
                            cleaned,
                            source.skillId,
                            source.skillDisplayName,
                            source.toolName,
                            source.supportsRefresh
                        )
                    }
                }

            case .skillResult:
                guard let kind = message.skillResultKind,
                      kind != .skillInstructions else {
                    continue
                }
                let normalizedDetail = message.content.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !normalizedDetail.isEmpty else { continue }

                switch kind {
                case .toolExecution:
                    guard toolArtifact == nil,
                          let toolName = message.skillName,
                          !toolName.isEmpty else {
                        continue
                    }
                    let skillId = skillRegistry.findSkillId(forTool: toolName)
                        ?? skillRegistry.canonicalSkillId(for: toolName)
                    let resolvedSkillId = skillRegistry.getDefinition(skillId) == nil ? nil : skillId
                    let displayName = resolvedSkillId
                        .flatMap { skillRegistry.getDefinition($0)?.metadata.displayName }
                        ?? findDisplayName(for: toolName)
                    let canonical = canonicalToolResult(toolName: toolName, toolResult: message.content)
                    let normalizedSummary = canonical.summary.trimmingCharacters(in: .whitespacesAndNewlines)
                    let summary = normalizedSummary.isEmpty ? normalizedDetail : normalizedSummary

                    toolArtifact = RecentContextArtifact(
                        id: message.id,
                        kind: .toolResult,
                        skillId: resolvedSkillId,
                        skillDisplayName: displayName,
                        toolName: toolName,
                        visibleAnswer: visibleAnswer?.content,
                        summary: summary,
                        detail: normalizedDetail,
                        supportsRefresh: resolvedSkillId != nil,
                        createdAt: message.timestamp
                    )

                case .generatedContent:
                    guard generatedArtifact == nil else { continue }
                    let skillName = message.skillName
                    let resolvedSkillId = skillName.flatMap { skillRegistry.canonicalSkillId(for: $0) }
                    let displayName = resolvedSkillId
                        .flatMap { skillRegistry.getDefinition($0)?.metadata.displayName }
                    generatedArtifact = RecentContextArtifact(
                        id: message.id,
                        kind: .generatedContent,
                        skillId: resolvedSkillId,
                        skillDisplayName: displayName,
                        toolName: nil,
                        visibleAnswer: visibleAnswer?.content,
                        summary: normalizedDetail,
                        detail: normalizedDetail,
                        supportsRefresh: false,
                        createdAt: message.timestamp
                    )

                case .skillInstructions:
                    continue
                }

            case .system, .user:
                continue
            }
        }

        if let artifact = toolArtifact {
            return RecentContextArtifact(
                id: artifact.id,
                kind: artifact.kind,
                skillId: artifact.skillId,
                skillDisplayName: artifact.skillDisplayName,
                toolName: artifact.toolName,
                visibleAnswer: visibleAnswer?.content ?? artifact.visibleAnswer,
                summary: artifact.summary,
                detail: artifact.detail,
                supportsRefresh: artifact.supportsRefresh,
                sourceMessageID: artifact.sourceMessageID,
                createdAt: artifact.createdAt
            )
        }

        if let artifact = generatedArtifact {
            return RecentContextArtifact(
                id: artifact.id,
                kind: artifact.kind,
                skillId: artifact.skillId,
                skillDisplayName: artifact.skillDisplayName,
                toolName: artifact.toolName,
                visibleAnswer: visibleAnswer?.content ?? artifact.visibleAnswer,
                summary: artifact.summary,
                detail: artifact.detail,
                supportsRefresh: artifact.supportsRefresh,
                sourceMessageID: artifact.sourceMessageID,
                createdAt: artifact.createdAt
            )
        }

        if let visibleAnswer {
            return RecentContextArtifact(
                id: visibleAnswer.id,
                kind: .assistantAnswer,
                skillId: visibleAnswer.skillId,
                skillDisplayName: visibleAnswer.skillDisplayName,
                toolName: visibleAnswer.toolName,
                visibleAnswer: visibleAnswer.content,
                summary: visibleAnswer.content,
                detail: visibleAnswer.content,
                supportsRefresh: visibleAnswer.supportsRefresh,
                createdAt: visibleAnswer.timestamp
            )
        }

        return nil
    }

    func latestRefreshablePriorToolArtifact(maxMessages: Int = 32) -> RecentContextArtifact? {
        var skippedCurrentUser = false
        var inspected = 0

        for message in messages.reversed() {
            if message.role == .user, !skippedCurrentUser {
                skippedCurrentUser = true
                continue
            }
            guard skippedCurrentUser else { continue }

            inspected += 1
            if inspected > maxMessages {
                break
            }

            guard message.role == .skillResult,
                  message.skillResultKind == .toolExecution,
                  let toolName = message.skillName,
                  !toolName.isEmpty else {
                continue
            }

            let normalizedDetail = message.content.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !normalizedDetail.isEmpty else { continue }

            let skillId = skillRegistry.findSkillId(forTool: toolName)
                ?? skillRegistry.canonicalSkillId(for: toolName)
            guard let definition = skillRegistry.getDefinition(skillId) else {
                continue
            }

            let canonical = canonicalToolResult(toolName: toolName, toolResult: message.content)
            let normalizedSummary = canonical.summary.trimmingCharacters(in: .whitespacesAndNewlines)
            let summary = normalizedSummary.isEmpty ? normalizedDetail : normalizedSummary

            return RecentContextArtifact(
                id: message.id,
                kind: .toolResult,
                skillId: skillId,
                skillDisplayName: definition.metadata.displayName,
                toolName: toolName,
                visibleAnswer: nil,
                summary: summary,
                detail: normalizedDetail,
                supportsRefresh: true,
                createdAt: message.timestamp
            )
        }

        return nil
    }

    func classifyContextOperation(
        userQuestion: String,
        artifact: RecentContextArtifact,
        forcedAct: DialogueAct?
    ) async -> DialogueActDecision? {
        if let forcedAct {
            return DialogueActDecision(
                act: forcedAct,
                shouldExecuteTool: forcedAct.allowsToolExecution && artifact.supportsRefresh,
                targetPreviousResult: true,
                confidence: 1.0
            )
        }

        let prompt = PromptBuilder.buildDialogueActPrompt(
            userQuestion: userQuestion,
            previousContextKind: artifact.kind.rawValue,
            previousSourceName: artifact.sourceName,
            previousToolName: artifact.toolName,
            previousResultSummary: artifact.classifierSummary
        )

        let rawDecision = await runIsolatedInferenceProbe(
            prompt: prompt,
            maxOutputTokens: 96,
            label: "DialogueAct"
        )

        guard let rawDecision,
              let decision = parseDialogueActDecision(rawDecision) else {
            log("[DialogueAct] selected=unknown")
            return nil
        }

        log("[DialogueAct] act=\(decision.act.rawValue) execute=\(decision.shouldExecuteTool) previous=\(decision.targetPreviousResult)")
        return decision
    }

    private func parseDialogueActDecision(_ rawValue: String) -> DialogueActDecision? {
        let cleaned = cleanOutput(rawValue)
        return DialogueActDecision.parse(fromJSONString: rawValue)
            ?? DialogueActDecision.parse(fromJSONString: cleaned)
    }

    func answerFromPriorContextArtifact(
        userQuestion: String,
        artifact: RecentContextArtifact,
        decision: DialogueActDecision,
        turnContext: GenerationTurnContext? = nil
    ) async {
        let prompt = PromptBuilder.buildPreviousContextArtifactReplyPrompt(
            userQuestion: userQuestion,
            dialogueAct: decision.act.rawValue,
            contextKind: artifact.kind.rawValue,
            previousSourceName: artifact.sourceName,
            previousToolName: artifact.toolName,
            previousVisibleAnswer: artifact.visibleAnswer,
            previousResultSummary: artifact.promptSummary,
            previousResultDetail: artifact.detail,
            enableThinking: effectiveEnableThinking
        )
        let plan = makePromptPlan(
            prompt: prompt,
            shape: effectiveEnableThinking ? .thinking : .lightFull,
            history: messages,
            historyDepth: 0
        )
        await prepareSessionGroupTransitionIfNeeded(for: plan)

        messages.append(ChatMessage(
            role: .assistant,
            content: "▍",
            skillName: artifact.skillId ?? artifact.toolName
        ))
        let msgIndex = messages.count - 1

        let contextSessionID = sessionStore.currentSessionID
        guard let rawReply = await streamLLM(prompt: prompt, msgIndex: msgIndex, images: [], turnContext: turnContext) else {
            guard sessionStore.currentSessionID == contextSessionID else {
                abandonTurnIfOwner(turnContext, reason: "prior_context_session_changed")
                return
            }
            guard isActiveTurnContinuationValid(turnContext, expectedSessionID: contextSessionID) else {
                abandonTurnIfOwner(turnContext, reason: "prior_context_turn_inactive")
                return
            }
            if messages.indices.contains(msgIndex) {
                messages[msgIndex].update(content: fallbackReplyForPriorContextArtifact(artifact))
            }
            recordCompletedObservation(plan: plan)
            finishTurn(context: turnContext)
            return
        }
        guard isActiveTurnContinuationValid(turnContext, expectedSessionID: contextSessionID) else {
            abandonTurnIfOwner(turnContext, reason: "prior_context_turn_inactive")
            return
        }

        let cleaned = PromptBuilder.sanitizedAssistantHistoryContent(cleanOutput(rawReply))
        let finalReply: String
        if parseToolCall(rawReply) != nil
            || cleaned.isEmpty
            || looksLikeStructuredIntermediateOutput(cleaned)
            || looksLikePromptEcho(cleaned) {
            finalReply = fallbackReplyForPriorContextArtifact(artifact)
        } else {
            finalReply = cleaned
        }
        if messages.indices.contains(msgIndex) {
            messages[msgIndex].update(content: finalReply)
        }
        recordCompletedObservation(plan: plan)
        finishTurn(context: turnContext)
    }

    private func fallbackReplyForPriorContextArtifact(_ artifact: RecentContextArtifact) -> String {
        let summary = artifact.promptSummary.trimmingCharacters(in: .whitespacesAndNewlines)
        return tr(
            "我没有重新读取数据。基于\(artifact.kind.displayLabel)：\(summary)",
            "I did not run anything again. Based on the \(artifact.kind.displayLabel): \(summary)",
            "データを取得し直していません。\(artifact.kind.displayLabel)に基づくと：\(summary)"
        )
    }

    func canonicalSkillSelectionEntry(_ rawValue: String) -> String? {
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let directSkillId = skillRegistry.canonicalSkillId(for: trimmed)
        if skillRegistry.isSkillEnabled(directSkillId) {
            return directSkillId
        }

        let normalizedToolName = canonicalToolName(
            trimmed
                .replacingOccurrences(of: "_", with: "-")
                .lowercased(),
            arguments: [:]
        )

        for def in skillRegistry.enabledDefinitions() {
            let toolNames = Set(registeredTools(for: def.id).map(\.name))
            if toolNames.contains(normalizedToolName) {
                return def.id
            }
        }

        return nil
    }

    // MARK: - Guarded Skill 路由

    /// trigger 没命中时的确定性补漏层。
    ///
    /// iOS 27 Foundation Models 真机 probe 证明: 结构化输出能保证形状,
    /// 但语义策略仍会把解释类问题误路由到 skill, 或把相对时间判断成缺参。
    /// 因此真实 Router 先走低成本规则, 只返回需要加载的 Skill ID;
    /// 缺参追问继续交给对应 SKILL.md 指令和工具链处理。
    func guardedSkillRouteDecision(for userQuestion: String) -> GuardedSkillRouteDecision? {
        guard HotfixFeatureFlags.enableGuardedSkillRouter else { return nil }

        guard let decision = GuardedSkillRouter.route(
            for: userQuestion,
            enabledSkillIDs: enabledRouteSkillIDs(),
            canonicalSkillID: { skillRegistry.canonicalSkillId(for: $0) }
        ) else {
            return nil
        }

        let selected = decision.skillID ?? "none"
        log("[SkillRouter] source=guarded action=\(decision.action.rawValue) selected=\(selected) reason=\(decision.reason)")
        return decision
    }

    func ios27FoundationSkillRouteDecision(for userQuestion: String) async -> GuardedSkillRouteDecision? {
        guard shouldAttemptIOS27FoundationSkillRoute(for: userQuestion) else {
            return nil
        }
        let candidates = ios27FoundationSkillCandidates()
        guard !candidates.isEmpty else {
            return nil
        }

        guard let result = await IOS27FoundationSkillRouter.route(
            for: userQuestion,
            candidates: candidates
        ) else {
            return nil
        }

        logIOS27FoundationRouteDiagnostics(result)
        guard let decision = result.decision else {
            return nil
        }

        let selected = decision.skillID ?? "none"
        log("[SkillRouter] source=foundation action=\(decision.action.rawValue) selected=\(selected) reason=\(decision.reason)")
        return decision
    }

    private func shouldAttemptIOS27FoundationSkillRoute(for userQuestion: String) -> Bool {
        GuardedSkillRouter.shouldAttemptFoundationSkillRoute(
            for: userQuestion,
            hasEnabledCandidates: !enabledRouteSkillIDs().isEmpty,
            isSystemModelAvailable: IOS27FoundationSkillRouter.isSystemModelAvailable
        )
    }

    private func ios27FoundationSkillCandidates() -> [IOS27FoundationSkillCandidate] {
        return skillRegistry.enabledDefinitions().map { definition in
            let tools = registeredTools(for: definition.id).map { tool in
                IOS27FoundationSkillToolCandidate(
                    name: tool.name,
                    description: tool.description,
                    parameters: tool.parameters,
                    isParameterless: tool.isParameterless
                )
            }

            return IOS27FoundationSkillCandidate(
                id: definition.id,
                displayName: definition.metadata.displayName,
                description: definition.metadata.description,
                type: definition.metadata.type.rawValue,
                triggers: definition.metadata.triggers,
                exampleQueries: definition.metadata.examples.map(\.query),
                tools: tools
            )
        }
    }

    private func logIOS27FoundationRouteDiagnostics(_ result: IOS27FoundationSkillRouteResult) {
        let diagnostics = result.diagnostics
        let action = result.decision?.action.rawValue ?? "none"
        let selected = result.decision?.skillID ?? "none"
        log(
            "[SkillRouter] source=foundation_probe action=\(action) selected=\(selected) " +
            "reason=\(diagnosticToken(diagnostics.reason)) " +
            "availability=\(diagnosticToken(diagnostics.availability)) " +
            "prewarm_ms=\(diagnosticValue(diagnostics.prewarmMilliseconds)) " +
            "route_ms=\(diagnosticValue(diagnostics.routeMilliseconds)) " +
            "input_tokens=\(diagnosticValue(diagnostics.inputTokens)) " +
            "cached_input_tokens=\(diagnosticValue(diagnostics.cachedInputTokens)) " +
            "output_tokens=\(diagnosticValue(diagnostics.outputTokens)) " +
            "reasoning_tokens=\(diagnosticValue(diagnostics.reasoningTokens)) " +
            "total_tokens=\(diagnosticValue(diagnostics.totalTokens)) " +
            "confidence=\(diagnosticConfidence(diagnostics.confidence)) " +
            "raw_action=\(diagnosticToken(diagnostics.rawAction)) " +
            "raw_skill=\(diagnosticToken(diagnostics.rawSkillID)) " +
            "raw_tool=\(diagnosticToken(diagnostics.rawToolName)) " +
            "error=\(diagnosticToken(diagnostics.errorDescription))"
        )
    }

    private func diagnosticValue<T>(_ value: T?) -> String {
        value.map { "\($0)" } ?? "na"
    }

    private func diagnosticConfidence(_ value: Double?) -> String {
        guard let value else { return "na" }
        return String((value * 1000).rounded() / 1000)
    }

    private func diagnosticToken(_ value: String?) -> String {
        guard let value, !value.isEmpty else { return "na" }
        let collapsed = value
            .replacingOccurrences(of: "\n", with: "_")
            .replacingOccurrences(of: "\r", with: "_")
            .replacingOccurrences(of: " ", with: "_")
        return String(collapsed.prefix(120))
    }

    private func enabledRouteSkillIDs() -> Set<String> {
        Set(skillRegistry.enabledDefinitions().map(\.id))
    }

    // MARK: - 模型意图路由

    /// 当 trigger/sticky/guarded route 都没有命中时, 用一个极小的模型分类器
    /// 从 registry 里的 enabled skills 里选择候选。
    ///
    /// 候选集完全来自 SKILL.md metadata, 不在代码里维护业务词表。这样自然语言里
    /// 没有出现"通讯录/联系人/联网"等内部能力词时, 仍可由模型根据能力描述把
    /// "查张总电话"这类 entity + intent 请求路由到正确 skill。
    func modelIntentRoutedSkillIds(for userQuestion: String) async -> [String] {
        let candidates = skillIntentRoutingCandidates()
        guard !candidates.ids.isEmpty, !candidates.summary.isEmpty else { return [] }

        let prompt = PromptBuilder.buildSkillIntentRoutingPrompt(
            userQuestion: userQuestion,
            availableSkillsSummary: candidates.summary
        )

        let rawDecision = await runIsolatedInferenceProbe(
            prompt: prompt,
            maxOutputTokens: 12,
            label: "IntentRouter"
        )

        guard let rawDecision,
              let selected = parseNetworkIntentRoute(rawDecision, candidateIds: candidates.ids) else {
            log("[SkillRouter] source=model action=none selected=none reason=no_candidate candidates=\(candidates.ids.count)")
            return []
        }

        log("[SkillRouter] source=model action=useSkill selected=\(selected) reason=intent_router candidates=\(candidates.ids.count)")
        return [selected]
    }

    private func skillIntentRoutingCandidates() -> (summary: String, ids: Set<String>) {
        let definitions = skillRegistry.enabledDefinitions()
        let lines = definitions.map { definition in
            let normalizedDescription = definition.metadata.description
                .replacingOccurrences(of: "\n", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let type = definition.metadata.type.rawValue
            let triggers = definition.metadata.triggers
                .prefix(8)
                .joined(separator: ", ")
            let examples = definition.metadata.examples
                .map(\.query)
                .prefix(3)
                .joined(separator: " | ")
            let tools = registeredTools(for: definition.id)
                .map(\.name)
                .prefix(6)
                .joined(separator: ", ")
            let signals = [
                normalizedDescription.isEmpty ? nil : "desc=\(normalizedDescription)",
                triggers.isEmpty ? nil : "triggers=\(triggers)",
                examples.isEmpty ? nil : "examples=\(examples)",
                tools.isEmpty ? nil : "tools=\(tools)"
            ]
                .compactMap { $0 }
                .joined(separator: "; ")
            return "- \(definition.id) [\(type)]: \(signals)"
        }
        return (lines.joined(separator: "\n"), Set(definitions.map(\.id)))
    }

    private func parseNetworkIntentRoute(_ rawValue: String, candidateIds: Set<String>) -> String? {
        let normalized = rawValue
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "`", with: "")
            .lowercased()
        guard !normalized.isEmpty else { return nil }

        let stripped = normalized.trimmingCharacters(
            in: CharacterSet.whitespacesAndNewlines
                .union(CharacterSet(charactersIn: "\"'.,:;[]{}()"))
        )
        if stripped == "none" || stripped == "null" || stripped == "no-skill" || stripped == "no_skill" {
            return nil
        }

        for id in candidateIds.sorted(by: { $0.count > $1.count }) {
            let candidate = id.lowercased()
            if stripped == candidate || containsAsWord(candidate, in: normalized) {
                return id
            }
        }
        return nil
    }
}
