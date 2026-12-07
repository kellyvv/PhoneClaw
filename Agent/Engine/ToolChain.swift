import CoreImage
import Foundation
import PhoneClawCore

extension AgentEngine {

    // MARK: - Tool 注册查询

    func registeredTools(for skillId: String, allowedToolNames: [String]? = nil) -> [RegisteredTool] {
        func scoped(_ tools: [RegisteredTool]) -> [RegisteredTool] {
            guard let allowedToolNames else { return tools }
            let allowed = Set(allowedToolNames)
            return tools.filter { allowed.contains($0.name) }
        }

        if let def = skillRegistry.getDefinition(skillId) {
            let tools = toolRegistry.toolsFor(names: def.metadata.allowedTools)
            if !tools.isEmpty { return scoped(tools) }
        }

        return []
    }

    // MARK: - synthetic / payload helpers

    func syntheticToolCallText(
        name: String,
        arguments: [String: Any]
    ) -> String {
        let jsonData = try? JSONSerialization.data(withJSONObject: [
            "name": name,
            "arguments": arguments
        ])
        let jsonString = jsonData.flatMap { String(data: $0, encoding: .utf8) }
            ?? "{\"name\":\"\(name)\",\"arguments\":{}}"
        return """
        <tool_call>
        \(jsonString)
        </tool_call>
        """
    }

    func executeTracedToolCall(
        toolName: String,
        arguments: [String: Any],
        shouldContinue: () -> Bool
    ) async throws -> (result: CanonicalToolResult, detail: String)? {
        await toolCallTraceSink?(RuntimeToolCall(
            name: toolName,
            arguments: arguments,
            source: .textProtocol
        ))
        guard shouldContinue() else { return nil }

        let canonicalResult: CanonicalToolResult
        let toolResultDetail: String
        if HotfixFeatureFlags.useHotfixPromptPipeline && HotfixFeatureFlags.enableCanonicalToolResult {
            canonicalResult = try await handleToolExecutionCanonical(toolName: toolName, args: arguments)
            toolResultDetail = canonicalResult.detail
        } else {
            let toolResult = try await handleToolExecution(toolName: toolName, args: arguments)
            canonicalResult = canonicalToolResult(toolName: toolName, toolResult: toolResult)
            toolResultDetail = toolResult
        }
        guard shouldContinue() else { return nil }
        return (canonicalResult, toolResultDetail)
    }

    func fallbackReplyForEmptyToolFollowUp(
        toolName: String,
        toolResultSummary: String,
        toolResultDetail: String
    ) -> String {
        let trimmed = toolResultDetail.trimmingCharacters(in: .whitespacesAndNewlines)
        let summary = toolResultSummary.trimmingCharacters(in: .whitespacesAndNewlines)
        if usesGroundedSourcesContract(toolName) {
            return groundedFallbackReplyForEmptyToolFollowUp(
                toolName: toolName,
                toolResultSummary: summary,
                toolResultDetail: trimmed
            )
        }
        if !summary.isEmpty, summary != trimmed {
            return summary
        }

        if trimmed.isEmpty {
            return tr(
                "已完成，但没有返回可展示的内容。",
                "Done, but there was no displayable result.",
                "完了しましたが、表示できる内容はありませんでした。"
            )
        }

        if LanguageService.shared.current.isChinese {
            return """
            已完成，不过我没能整理出自然回复。
            结果如下：
            \(trimmed)
            """
        } else if LanguageService.shared.current.isJapanese {
            return """
            完了しましたが、自然な返答にまとめられませんでした。
            結果は以下のとおりです:
            \(trimmed)
            """
        } else {
            return """
            Done, but I could not compose a natural reply.
            Result:
            \(trimmed)
            """
        }
    }

    func shouldUseCompactToolFollowUp(
        _ prompt: String,
        toolName: String? = nil
    ) -> Bool {
        if let toolName, Self.prefersCompactToolFollowUp(toolName: toolName) {
            log("[Agent] tool follow-up compact prompt: tool=\(toolName)")
            return true
        }

        let estimatedPromptTokens = PromptTokenEstimator.estimate(prompt)
        let reservedOutputTokens = min(
            inference.maxOutputTokens,
            selectedModelCapabilities.defaultReservedOutputTokens
        )
        let budget = selectedModelCapabilities.safeContextBudgetTokens
        let shouldCompact = estimatedPromptTokens + reservedOutputTokens > budget
        if shouldCompact {
            log("[Agent] tool follow-up compact prompt: estimated=\(estimatedPromptTokens) reserved=\(reservedOutputTokens) budget=\(budget)")
        }
        return shouldCompact
    }

    static func prefersCompactToolFollowUp(toolName: String) -> Bool {
        switch toolName {
        case "web-search", "web-fetch":
            return true
        default:
            return false
        }
    }

    func fallbackReplyForEmptySkillFollowUp(skillName: String) -> String {
        tr(
            "我已经准备好这项能力了，但还缺少下一步。请把需求说得更具体一些。",
            "I'm ready to use this capability, but I need a more specific request.",
            "この機能を使う準備はできていますが、次のステップが分かりません。ご要望をもう少し具体的に教えてください。"
        )
    }

    func markSkillsDone(_ displayNames: [String]) {
        guard !displayNames.isEmpty else { return }
        let nameSet = Set(displayNames)
        for index in messages.indices {
            guard messages[index].role == .system,
                  let skillName = messages[index].skillName,
                  nameSet.contains(skillName),
                  messages[index].content == "identified"
                    || messages[index].content == "loaded"
                    || messages[index].content.hasPrefix("executing:") else {
                continue
            }
            messages[index].update(role: .system, content: "done", skillName: skillName)
        }
    }

    func markCurrentTurnPendingSkillsDone() {
        let startIndex = messages.lastIndex(where: { $0.role == .user }) ?? 0
        guard startIndex < messages.endIndex else { return }
        for index in startIndex..<messages.endIndex {
            guard messages[index].role == .system,
                  let skillName = messages[index].skillName,
                  messages[index].content == "identified"
                    || messages[index].content == "loaded"
                    || messages[index].content.hasPrefix("executing:") else {
                continue
            }
            messages[index].update(role: .system, content: "done", skillName: skillName)
        }
    }

    // MARK: - Tool 调用主循环

    func executeToolChain(
        prompt: String,
        fullText: String,
        userQuestion: String,
        images: [CIImage],
        round: Int = 1,
        maxRounds: Int = 10,
        sessionID: UUID? = nil,
        turnContext: GenerationTurnContext? = nil
    ) async {
        let toolChainSessionID = sessionID ?? sessionStore.currentSessionID

        func isCurrentToolChainSession() -> Bool {
            sessionStore.currentSessionID == toolChainSessionID
        }

        func continueIfCurrentToolChainSession(
            targetMessageIndex: Int? = nil,
            draftFallback: String? = nil
        ) -> Bool {
            guard !Task.isCancelled else {
                log("[Agent] tool chain abandoned after task cancellation")
                if isCurrentToolChainSession() {
                    markCurrentTurnPendingSkillsDone()
                    settleAbortedHeadlessTurnIfNeeded(
                        for: turnContext,
                        targetMessageIndex: targetMessageIndex,
                        draftFallback: draftFallback
                    )
                }
                abandonTurnIfOwner(turnContext, reason: "tool_chain_task_cancelled")
                return false
            }
            guard isCurrentToolChainSession() else {
                log("[Agent] tool chain abandoned after session change")
                abandonTurnIfOwner(turnContext, reason: "tool_chain_session_changed")
                return false
            }
            guard isActiveTurnContinuationValid(turnContext, expectedSessionID: toolChainSessionID) else {
                log("[Agent] tool chain abandoned after turn transaction ended or superseded")
                markCurrentTurnPendingSkillsDone()
                settleAbortedHeadlessTurnIfNeeded(
                    for: turnContext,
                    targetMessageIndex: targetMessageIndex,
                    draftFallback: draftFallback
                )
                abandonTurnIfOwner(turnContext, reason: "tool_chain_turn_inactive")
                return false
            }
            return true
        }

        func finishTurnIfCurrentToolChainSession() {
            guard continueIfCurrentToolChainSession() else { return }
            markCurrentTurnPendingSkillsDone()
            finishTurn(context: turnContext)
        }

        @discardableResult
        func updateMessageContentIfCurrent(at index: Int, content: String) -> Bool {
            guard continueIfCurrentToolChainSession() else { return false }
            guard messages.indices.contains(index) else {
                log("[Agent] tool chain message index \(index) no longer exists")
                return false
            }
            messages[index].update(content: content)
            return true
        }

        @discardableResult
        func updateMessageStateIfCurrent(
            at index: Int,
            role: ChatMessage.Role,
            content: String,
            skillName: String? = nil
        ) -> Bool {
            guard continueIfCurrentToolChainSession() else { return false }
            guard messages.indices.contains(index) else {
                log("[Agent] tool chain message index \(index) no longer exists")
                return false
            }
            messages[index].update(role: role, content: content, skillName: skillName)
            return true
        }

        // P1-D (2026-04-17): 内存紧 + 进入 tool_call 链 → 限轮数 + skip duplicates.
        // 真机 E4B 真机 multi-SKILL: 模型可能跟自己第二次调同 tool (不进步) — 单
        // 短路会把后续合法的 reminders/contacts 步骤一起砍掉. 设计:
        //   1. 同名 tool 在最近 6 条 skillResult 已成功跑过 ≥1 次 → SKIP 本次
        //      执行 (不再调真 tool, 不消耗副作用 quota), 但塞一个 fake "已完成"
        //      tool_result 给模型, 让它继续推进下一个 tool 或给最终答案.
        //   2. maxRounds 内存紧时上限 6 (从原 3 抬上去) — 多 SKILL 串联场景:
        //      load_skill + tool + load_skill + tool + tool + 最终答案 大概 5-6 round.
        let effectiveMax = (MemoryStats.headroomMB < 1500) ? min(maxRounds, 6) : maxRounds
        guard round <= effectiveMax else {
            log("[Agent] 达到最大工具链轮数 \(effectiveMax) (memory-aware)")
            finishTurnIfCurrentToolChainSession()
            return
        }

        // 重复检测 — 同名 tool 在【当前 user turn】内已跑过 ≥1 次 → 跳过本次执行,
        // 让模型继续推进. 只算"距离最后一条 user message 之间"的 skillResult,
        // 跨 turn 不算 (e.g. turn 1 fired reminders, turn 2 又 fire 是合法补参, 不是循环).
        let lastUserIdx = messages.lastIndex(where: { $0.role == .user }) ?? -1
        let currentTurnSlice = lastUserIdx >= 0 ? Array(messages.suffix(from: lastUserIdx)) : Array(messages)
        // 只数「真实工具执行」(toolExecution) 的结果 —— load_skill 注入的说明书 (skillInstructions)
        // 和 content skill 生成文本 (generatedContent) 不算"工具已跑过"。否则 skill-id == tool-name
        // (如 web-search) 时, "已加载说明书" 会被误判成 "工具已执行"、跳过真正的搜索 → 模型瞎编占位符。
        let recentResults = currentTurnSlice.filter {
            $0.role == .skillResult && $0.skillResultKind == .toolExecution
        }
        if let parsedCall = parseToolCall(fullText) {
            let candidateName = canonicalToolName(parsedCall.name, arguments: parsedCall.arguments)
            let sameNameCount = recentResults.filter {
                ($0.skillName ?? "") == candidateName
            }.count
            // load_skill 不应用此规则 — 模型可能合法地多次 load 不同 SKILL
            // (canonical 会把所有 load_skill 归一成同名, 易误判).
            if sameNameCount >= 1, candidateName != "load_skill" {
                log("[Agent] 检测到 tool \(candidateName) 已在前面跑过, skip 本次重复, 让模型继续")
                let lastResult = recentResults.last(where: { ($0.skillName ?? "") == candidateName })?.content ?? tr("已完成", "Done", "完了")
                let pseudoSummary = tr(
                    "[\(candidateName) 已经在前面成功执行, 不需要再调用. 请继续完成用户其他请求, 或给最终中文回复]\n上一次结果: \(lastResult)",
                    "[\(candidateName) has already executed successfully; do not invoke again. Continue with the user's other requests, or give the final answer in English.]\nLast result: \(lastResult)",
                    "[\(candidateName) はすでに正常に実行済みです。再度呼び出す必要はありません。ユーザーの他のリクエストを続けて処理するか、最終的な回答を日本語で返してください。]\n前回の結果: \(lastResult)"
                )
                let followUpPrompt = PromptBuilder.appendToolResult(
                    toR1Prompt: prompt,
                    r1Output: fullText,
                    toolName: candidateName,
                    toolResultSummary: pseudoSummary
                )

                messages.append(ChatMessage(role: .assistant, content: "▍"))
                let followUpIndex = messages.count - 1

                guard let nextText = await streamLLM(prompt: followUpPrompt, msgIndex: followUpIndex, images: images, turnContext: turnContext) else {
                    finishTurnIfCurrentToolChainSession()
                    return
                }
                guard continueIfCurrentToolChainSession() else { return }

                if parseToolCall(nextText) != nil {
                    guard updateMessageContentIfCurrent(at: followUpIndex, content: "") else { return }
                    await executeToolChain(
                        prompt: followUpPrompt,
                        fullText: nextText,
                        userQuestion: userQuestion,
                        images: images,
                        round: round + 1,
                        maxRounds: maxRounds,
                        sessionID: toolChainSessionID,
                        turnContext: turnContext
                    )
                } else {
                    guard updateMessageContentIfCurrent(
                        at: followUpIndex,
                        content: normalizeWebSourcesFromRecentTurn(cleanOutput(nextText))
                    ) else { return }
                    finishTurnIfCurrentToolChainSession()
                }
                return
            }
        }

        guard let parsedCall = parseToolCall(fullText) else {
            let cleaned = cleanOutput(fullText)
            if let lastAssistant = messages.lastIndex(where: { $0.role == .assistant }) {
                guard updateMessageContentIfCurrent(
                    at: lastAssistant,
                    content: cleaned.isEmpty ? PromptLocale.current.emptyReplyPlaceholder : cleaned
                ) else { return }
            }
            finishTurnIfCurrentToolChainSession()
            return
        }

        let call = (
            name: canonicalToolName(parsedCall.name, arguments: parsedCall.arguments),
            arguments: parsedCall.arguments
        )

        log("[Agent] Round \(round): tool_call name=\(call.name)")

        // ── list_skills ──
        if call.name == "list_skills" {
            let query = (call.arguments["query"] as? String ?? "").lowercased()
            let results = skillRegistry.enabledDefinitions().filter { def in
                guard !query.isEmpty else { return true }
                return def.id.lowercased().contains(query)
                    || def.metadata.displayName.lowercased().contains(query)
                    || def.metadata.name.lowercased().contains(query)
                    || def.metadata.description.lowercased().contains(query)
            }
            let listing = results.map { "\($0.id): \($0.metadata.description)" }.joined(separator: "\n")
            let resultText = results.isEmpty
                ? tr("没有找到匹配「\(query)」的能力。",
                     "No abilities found matching \"\(query)\".",
                     "「\(query)」に一致する機能は見つかりませんでした。")
                : tr("可用能力（\(results.count) 个）：\n\(listing)",
                     "Available abilities (\(results.count)):\n\(listing)",
                     "利用できる機能（\(results.count) 件）:\n\(listing)")
            log("[Agent] list_skills query=\"\(query)\" results=\(results.count)")

            let toolResultSummary = toolResultSummaryForModel(toolName: "list_skills", toolResult: resultText)
            messages.append(ChatMessage(role: .skillResult, content: resultText, skillName: "list_skills", skillResultKind: .toolExecution))

            // F3: R2 = R1 + R1 output + tool_result (continuation form).
            let followUpPrompt = PromptBuilder.appendToolResult(
                toR1Prompt: prompt,
                r1Output: fullText,
                toolName: "list_skills",
                toolResultSummary: toolResultSummary
            )

            messages.append(ChatMessage(role: .assistant, content: "▍"))
            let followUpIndex = messages.count - 1

            guard let nextText = await streamLLM(prompt: followUpPrompt, msgIndex: followUpIndex, images: images, turnContext: turnContext) else {
                finishTurnIfCurrentToolChainSession()
                return
            }
            guard continueIfCurrentToolChainSession() else { return }

            if parseToolCall(nextText) != nil {
                log("[Agent] list_skills 后检测到 tool 调用 (round \(round + 1))")
                guard updateMessageContentIfCurrent(at: followUpIndex, content: "") else { return }
                await executeToolChain(
                    prompt: followUpPrompt, fullText: nextText,
                    userQuestion: userQuestion, images: images, round: round + 1, maxRounds: maxRounds,
                    sessionID: toolChainSessionID,
                    turnContext: turnContext
                )
            } else {
                let cleaned = cleanOutput(nextText)
                guard updateMessageContentIfCurrent(
                    at: followUpIndex,
                    content: cleaned.isEmpty ? PromptLocale.current.emptyReplyPlaceholder : cleaned
                ) else { return }
                finishTurnIfCurrentToolChainSession()
            }
            return
        }

        // ── load_skill ──
        if call.name == "load_skill" {
            let allCalls = parseAllToolCalls(fullText)
            let loadSkillCalls = allCalls.filter {
                canonicalToolName($0.name, arguments: $0.arguments) == "load_skill"
            }

            var allInstructions = ""
            var loadedDisplayNames: [String] = []
            var loadedSkillIds: [String] = []
            for lsCall in loadSkillCalls {
                let requestedSkillName = (lsCall.arguments["skill"] as? String)
                             ?? (lsCall.arguments["name"] as? String)
                             ?? ""
                let skillName = skillRegistry.canonicalSkillId(for: requestedSkillName)
                log("[Agent] load_skill: \(requestedSkillName)")

                let displayName = findDisplayName(for: skillName)
                loadedDisplayNames.append(displayName)
                messages.append(ChatMessage(role: .system, content: "identified", skillName: displayName))
                let cardIdx = messages.count - 1

                guard let instructions = handleLoadSkill(skillName: skillName) else {
                    guard updateMessageStateIfCurrent(
                        at: cardIdx,
                        role: .system,
                        content: "done",
                        skillName: displayName
                    ) else { return }
                    continue
                }

                try? await Task.sleep(for: .milliseconds(300))
                guard updateMessageStateIfCurrent(
                    at: cardIdx,
                    role: .system,
                    content: "loaded",
                    skillName: displayName
                ) else { return }
                messages.append(ChatMessage(role: .skillResult, content: instructions, skillName: skillName, skillResultKind: .skillInstructions))
                allInstructions += instructions + "\n\n"
                loadedSkillIds.append(skillName)
            }

            guard !allInstructions.isEmpty else {
                markSkillsDone(loadedDisplayNames)
                finishTurnIfCurrentToolChainSession()
                return
            }

            if let autoCall = autoToolCallForLoadedSkills(skillIds: loadedSkillIds) {
                let syntheticToolCall = syntheticToolCallText(
                    name: autoCall.name,
                    arguments: autoCall.arguments
                )
                await executeToolChain(
                    prompt: prompt,
                    fullText: syntheticToolCall,
                    userQuestion: userQuestion,
                    images: images,
                    round: round + 1,
                    maxRounds: maxRounds,
                    sessionID: toolChainSessionID,
                    turnContext: turnContext
                )
                if isCurrentToolChainSession() {
                    markSkillsDone(loadedDisplayNames)
                }
                return
            }

            let singleToolExtraction = await extractToolCallForLoadedSkills(
                originalPrompt: prompt,
                userQuestion: userQuestion,
                skillInstructions: allInstructions,
                skillIds: loadedSkillIds,
                images: images,
                turnContext: turnContext
            )
            guard continueIfCurrentToolChainSession() else { return }
            switch singleToolExtraction {
            case .toolCall(let name, let arguments):
                log("[Agent] load_skill 参数提取后执行工具: \(name)")
                let syntheticToolCall = syntheticToolCallText(name: name, arguments: arguments)
                await executeToolChain(
                    prompt: prompt,
                    fullText: syntheticToolCall,
                    userQuestion: userQuestion,
                    images: images,
                    round: round + 1,
                    maxRounds: maxRounds,
                    sessionID: toolChainSessionID,
                    turnContext: turnContext
                )
                if isCurrentToolChainSession() {
                    markSkillsDone(loadedDisplayNames)
                }
                return

            case .needsClarification(let clarification):
                messages.append(ChatMessage(role: .assistant, content: clarification))
                markSkillsDone(loadedDisplayNames)
                finishTurnIfCurrentToolChainSession()
                return

            case .failed:
                break
            }

            // 计算所有 loaded skill 的 allowed-tools 并集 (去重)
            // — 这是 Scaffold T2 disclosure 的输入: 告诉模型哪些工具实际可调
            let availableTools: [String] = {
                var seen = Set<String>()
                var ordered: [String] = []
                for skillId in loadedSkillIds {
                    guard let def = skillRegistry.getDefinition(skillId) else { continue }
                    for toolName in def.metadata.allowedTools where !seen.contains(toolName) {
                        seen.insert(toolName)
                        ordered.append(toolName)
                    }
                }
                return ordered
            }()

            let followUpPrompt = PromptBuilder.buildLoadedSkillPrompt(
                originalPrompt: prompt,
                userQuestion: userQuestion,
                skillInstructions: allInstructions,
                availableTools: availableTools,
                includeTimeAnchor: requiresTimeAnchor(forSkillIds: loadedSkillIds),
                currentImageCount: images.count
            )

            messages.append(ChatMessage(role: .assistant, content: "▍"))
            let followUpIndex = messages.count - 1

            guard let nextText = await streamLLM(prompt: followUpPrompt, msgIndex: followUpIndex, images: images, turnContext: turnContext) else {
                if isCurrentToolChainSession() {
                    markSkillsDone(loadedDisplayNames)
                }
                finishTurnIfCurrentToolChainSession()
                return
            }
            guard continueIfCurrentToolChainSession() else { return }

            if parseToolCall(nextText) != nil {
                log("[Agent] load_skill 后检测到 tool 调用 (round \(round + 1))")
                guard updateMessageContentIfCurrent(at: followUpIndex, content: "") else { return }
                await executeToolChain(
                    prompt: followUpPrompt, fullText: nextText,
                    userQuestion: userQuestion, images: images, round: round + 1, maxRounds: maxRounds,
                    sessionID: toolChainSessionID,
                    turnContext: turnContext
                )
                if isCurrentToolChainSession() {
                    markSkillsDone(loadedDisplayNames)
                }
            } else {
                let cleaned = cleanOutput(nextText)
                if cleaned.isEmpty
                    || looksLikeStructuredIntermediateOutput(cleaned)
                    || looksLikePromptEcho(cleaned) {
                    let retryPrompt = PromptBuilder.buildLoadedSkillPrompt(
                        originalPrompt: prompt,
                        userQuestion: userQuestion,
                        skillInstructions: allInstructions,
                        availableTools: availableTools,
                        includeTimeAnchor: requiresTimeAnchor(forSkillIds: loadedSkillIds),
                        currentImageCount: images.count,
                        forceResponse: true
                    )

                    guard let retryText = await streamLLM(prompt: retryPrompt, msgIndex: followUpIndex, images: images, turnContext: turnContext) else {
                        if isCurrentToolChainSession() {
                            markSkillsDone(loadedDisplayNames)
                        }
                        finishTurnIfCurrentToolChainSession()
                        return
                    }
                    guard continueIfCurrentToolChainSession() else { return }

                    if parseToolCall(retryText) != nil {
                        log("[Agent] load_skill 重试后检测到 tool 调用 (round \(round + 1))")
                        guard updateMessageContentIfCurrent(at: followUpIndex, content: "") else { return }
                        await executeToolChain(
                            prompt: retryPrompt,
                            fullText: retryText,
                            userQuestion: userQuestion,
                            images: images,
                            round: round + 1,
                            maxRounds: maxRounds,
                            sessionID: toolChainSessionID,
                            turnContext: turnContext
                        )
                        if isCurrentToolChainSession() {
                            markSkillsDone(loadedDisplayNames)
                        }
                    } else {
                        let retryCleaned = cleanOutput(retryText)
                        let loadedSkillName = loadedDisplayNames.joined(separator: ", ").isEmpty
                            ? tr("已加载的能力", "loaded ability", "読み込み済みの機能")
                            : loadedDisplayNames.joined(separator: ", ")
                        let finalReply = retryCleaned.isEmpty
                            || looksLikeStructuredIntermediateOutput(retryCleaned)
                            || looksLikePromptEcho(retryCleaned)
                            ? fallbackReplyForEmptySkillFollowUp(skillName: loadedSkillName)
                            : retryCleaned
                        guard updateMessageContentIfCurrent(
                            at: followUpIndex,
                            content: normalizeWebSourcesFromRecentTurn(finalReply)
                        ) else { return }
                        markSkillsDone(loadedDisplayNames)
                        finishTurnIfCurrentToolChainSession()
                    }
                } else {
                    guard updateMessageContentIfCurrent(
                        at: followUpIndex,
                        content: normalizeWebSourcesFromRecentTurn(cleaned)
                    ) else { return }
                    markSkillsDone(loadedDisplayNames)
                    finishTurnIfCurrentToolChainSession()
                }
            }
            return
        }

        // ── 具体 Tool 调用 ──

        let ownerSkillId = findSkillId(for: call.name)
        let displayName = findDisplayName(for: call.name)

        let cardIndex: Int
        if let idx = messages.lastIndex(where: {
            $0.role == .system && ($0.skillName == displayName || $0.skillName == call.name)
            && ($0.content == "identified" || $0.content == "loaded")
        }) {
            cardIndex = idx
        } else {
            messages.append(ChatMessage(role: .system, content: "identified", skillName: displayName))
            cardIndex = messages.count - 1
        }

        guard let ownerSkillId else {
            guard updateMessageStateIfCurrent(
                at: cardIndex,
                role: .system,
                content: "done",
                skillName: displayName
            ) else { return }
            messages.append(ChatMessage(role: .assistant, content: tr(
                "⚠️ 未知工具: \(call.name)",
                "⚠️ Unknown tool: \(call.name)",
                "⚠️ 不明なツール: \(call.name)"
            )))
            finishTurnIfCurrentToolChainSession()
            return
        }

        guard skillRegistry.isSkillEnabled(ownerSkillId) else {
            guard updateMessageStateIfCurrent(
                at: cardIndex,
                role: .system,
                content: "done",
                skillName: displayName
            ) else { return }
            messages.append(ChatMessage(role: .assistant, content: tr(
                "⚠️ Skill \(displayName) 未启用",
                "⚠️ Skill \(displayName) is not enabled",
                "⚠️ Skill \(displayName) は有効になっていません"
            )))
            finishTurnIfCurrentToolChainSession()
            return
        }

        let preparedInvocation = prepareValidatedToolInvocation(
            skillId: ownerSkillId,
            displayName: displayName,
            toolName: call.name,
            arguments: call.arguments,
            userQuestion: userQuestion
        )
        let canonicalCallName = preparedInvocation.canonicalToolName
        let normalizedCallArguments = preparedInvocation.normalizedArguments

        if let gateReply = preparedInvocation.gateBlockReply {
            guard updateMessageStateIfCurrent(
                at: cardIndex,
                role: .system,
                content: "done",
                skillName: displayName
            ) else { return }
            messages.append(ChatMessage(role: .assistant, content: gateReply))
            finishTurnIfCurrentToolChainSession()
            return
        }

        guard updateMessageStateIfCurrent(
            at: cardIndex,
            role: .system,
            content: "executing:\(canonicalCallName)",
            skillName: displayName
        ) else { return }
        await publishSkillActivityEvent(
            skillID: ownerSkillId,
            skillName: displayName,
            toolName: canonicalCallName,
            phase: .executing
        )
        guard continueIfCurrentToolChainSession() else { return }

        do {
            var executionArguments = normalizedCallArguments
            if canonicalCallName == "web-search",
               (executionArguments["question"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false {
                executionArguments["question"] = userQuestion
            }
            if canonicalCallName == "web-search",
               executionArguments["planned_queries"] == nil {
                let initialQuery = (executionArguments["query"] as? String) ?? userQuestion
                let plannedQueries = await modelPlannedWebQueries(
                    userQuestion: userQuestion,
                    initialQuery: initialQuery,
                    images: images,
                    turnContext: turnContext
                )
                guard continueIfCurrentToolChainSession() else { return }
                if !plannedQueries.isEmpty {
                    executionArguments["planned_queries"] = plannedQueries
                }
            }

            guard let executed = try await executeTracedToolCall(
                toolName: canonicalCallName,
                arguments: executionArguments,
                shouldContinue: { continueIfCurrentToolChainSession() }
            ) else {
                if isCurrentToolChainSession() {
                    markCurrentTurnPendingSkillsDone()
                }
                return
            }
            var canonicalResult = executed.result
            var toolResultDetail = executed.detail

            if canonicalCallName == "web-fetch",
               webFetchResultNeedsSourceFallback(toolResultDetail, userQuestion: userQuestion),
               let fallbackResult = await fallbackWebFetchFromRecentSearch(excluding: executionArguments["url"] as? String, userQuestion: userQuestion) {
                guard continueIfCurrentToolChainSession() else { return }
                canonicalResult = fallbackResult
                toolResultDetail = fallbackResult.detail
            }
            guard continueIfCurrentToolChainSession() else { return }

            guard updateMessageStateIfCurrent(
                at: cardIndex,
                role: .system,
                content: "done",
                skillName: displayName
            ) else { return }
            toolResultDetail = finalizeExecutedToolResultDetail(
                toolResultDetail,
                toolName: canonicalCallName,
                arguments: executionArguments
            )
            messages.append(ChatMessage(role: .skillResult, content: toolResultDetail, skillName: canonicalCallName, skillResultKind: .toolExecution))
            log("[Agent] Tool \(canonicalCallName) round \(round) done")

            if !canonicalResult.success {
                messages.append(ChatMessage(role: .assistant, content: canonicalResult.summary))
                finishTurnIfCurrentToolChainSession()
                return
            }

            var followUpToolName = canonicalCallName
            if canonicalCallName == "web-search", webSearchResultNeedsFetch(toolResultDetail) {
                if let fetchedResult = await automaticWebFetchFromSearchResult(toolResultDetail, userQuestion: userQuestion) {
                    guard continueIfCurrentToolChainSession() else { return }
                    canonicalResult = fetchedResult
                    toolResultDetail = fetchedResult.detail
                    followUpToolName = "web-fetch"
                    toolResultDetail = normalizePhoneGroundPayloadIfNeeded(toolName: followUpToolName, detail: toolResultDetail)
                    messages.append(ChatMessage(role: .skillResult, content: toolResultDetail, skillName: followUpToolName, skillResultKind: .toolExecution))
                } else if let replannedSearchResult = await retryWebSearchWithReplannedQueriesIfNeeded(
                    searchDetail: toolResultDetail,
                    userQuestion: userQuestion,
                    images: images,
                    turnContext: turnContext
                ) {
                    guard continueIfCurrentToolChainSession() else { return }
                    canonicalResult = replannedSearchResult
                    toolResultDetail = replannedSearchResult.detail
                    followUpToolName = "web-search"
                    toolResultDetail = normalizePhoneGroundPayloadIfNeeded(toolName: followUpToolName, detail: toolResultDetail)
                    messages.append(ChatMessage(role: .skillResult, content: toolResultDetail, skillName: followUpToolName, skillResultKind: .toolExecution))

                    if webSearchResultNeedsFetch(toolResultDetail),
                       let fetchedResult = await automaticWebFetchFromSearchResult(toolResultDetail, userQuestion: userQuestion) {
                        guard continueIfCurrentToolChainSession() else { return }
                        canonicalResult = fetchedResult
                        toolResultDetail = fetchedResult.detail
                        followUpToolName = "web-fetch"
                        toolResultDetail = normalizePhoneGroundPayloadIfNeeded(toolName: followUpToolName, detail: toolResultDetail)
                        messages.append(ChatMessage(role: .skillResult, content: toolResultDetail, skillName: followUpToolName, skillResultKind: .toolExecution))
                    }
                }
            }
            guard continueIfCurrentToolChainSession() else { return }

            if toolRegistry.shouldSkipFollowUp(for: followUpToolName) {
                await publishSkillActivityEvent(
                    skillID: ownerSkillId,
                    skillName: displayName,
                    toolName: followUpToolName,
                    phase: .summarizing
                )
                guard continueIfCurrentToolChainSession() else { return }
                messages.append(ChatMessage(role: .assistant, content: canonicalResult.summary))
                finishTurnIfCurrentToolChainSession()
                return
            }

            // Model-driven evidence curation (the SourceCurator step of a mature
            // search agent): turn the raw multi-source evidence into a clean,
            // query-focused fact digest before synthesis, so the model summarizes
            // from extracted facts (verbatim values preserved) rather than raw page
            // noise. Falls back to the raw summary when curation yields nothing.
            // Headless — no extra visible re-stream.
            var synthesisSummary = canonicalResult.summary
            let curatedDigest = usesGroundedSourcesContract(followUpToolName)
                ? await curateWebEvidence(
                    userQuestion: userQuestion,
                    toolResultDetail: toolResultDetail,
                    images: images,
                    turnContext: turnContext
                )
                : nil
            guard continueIfCurrentToolChainSession() else { return }
            if let digest = curatedDigest {
                synthesisSummary = digest
            }

            // F3: R2 prompt = R1 prompt + R1 output + tool_result message.
            // 物理上是 R1 conversation 的延伸 → KV cache 自然命中 R1 全部 token.
            let followUpPrompt = PromptBuilder.appendToolResult(
                toR1Prompt: prompt,
                r1Output: fullText,
                toolName: followUpToolName,
                toolResultSummary: synthesisSummary
            )

            let selectedFollowUpPrompt = (effectiveEnableThinking || shouldUseCompactToolFollowUp(followUpPrompt, toolName: followUpToolName))
                ? PromptBuilder.buildCompactToolAnswerPrompt(
                    userQuestion: userQuestion,
                    toolName: followUpToolName,
                    toolResultSummary: synthesisSummary,
                    currentImageCount: images.count,
                    // 工具结果后的 R2/R3 是“基于已得证据输出最终答案/继续必要工具”的阶段。
                    // Gemma 4 在这里重新开启 thinking 时容易输出未闭合 thought 通道, UI 会只显示思考卡片而没有最终答案。
                    // 用户选择的 Think 仍作用于 R1 工具决策; 结果汇总阶段保持普通答案, 确保结果可见。
                    enableThinking: false
                )
                : followUpPrompt

            messages.append(ChatMessage(role: .assistant, content: "▍"))
            let followUpIndex = messages.count - 1

            // Grounded-web answers are post-processed after generation (citation
            // normalization + contract validation, and sometimes a full repair
            // regeneration), and that result overwrites this message via
            // finalizeWebAnswer below. Streaming the draft first and then
            // overwriting it produces a visible "refresh + re-output". So for the
            // grounded-sources contract, generate headlessly: the card keeps the
            // typing placeholder until the finalized answer is written exactly
            // once. Non-grounded tool follow-ups keep streaming for live feedback.
            await publishSkillActivityEvent(
                skillID: ownerSkillId,
                skillName: displayName,
                toolName: followUpToolName,
                phase: .summarizing
            )
            guard continueIfCurrentToolChainSession(targetMessageIndex: followUpIndex) else { return }
            let groundedWebFollowUp = usesGroundedSourcesContract(followUpToolName)
            let nextTextResult = groundedWebFollowUp
                ? await streamLLM(
                    prompt: selectedFollowUpPrompt,
                    images: images,
                    turnContext: turnContext,
                    capturesUserVisibleDraft: true
                )
                : await streamLLM(prompt: selectedFollowUpPrompt, msgIndex: followUpIndex, images: images, turnContext: turnContext)
            guard let nextText = nextTextResult else {
                // 严禁跨会话覆写新会话中相同下标的消息。
                guard isCurrentToolChainSession() else {
                    abandonTurnIfOwner(turnContext, reason: "tool_chain_session_changed")
                    return
                }
                if turnContext != nil,
                   (Task.isCancelled || !isActiveTurnContinuationValid(turnContext, expectedSessionID: toolChainSessionID)) {
                    _ = continueIfCurrentToolChainSession(targetMessageIndex: followUpIndex)
                    return
                }
                let activeTxn = coordinator.currentTransaction
                if activeTxn?.state == .cancelling || activeTxn?.terminationReason == .userCancelled {
                    markCurrentTurnPendingSkillsDone()
                    // 仅遗留 turnContext == nil 且为无界面流时在此结算占位符；带界面流已在 streamLLM(..., msgIndex:) 内部结算。
                    if groundedWebFollowUp, messages.indices.contains(followUpIndex) {
                        let safeDraft = sanitizeUserVisibleAbortDraft(abortSettlementGate.lastHeadlessStreamedText)
                        if !safeDraft.isEmpty {
                            messages[followUpIndex].update(
                                role: .assistant,
                                content: safeDraft,
                                skillName: messages[followUpIndex].skillName
                            )
                        }
                        settleCancelledMessage(at: followUpIndex)
                        markUIStreamAbortSettled(for: turnContext)
                    }
                    return
                }
                if activeTxn?.terminationReason == .memoryPressure {
                    markCurrentTurnPendingSkillsDone()
                    // 严禁对带界面流二次调用 settleMemoryAbortedMessage（否则会把已写入的 .system 错误气泡篡改为 .assistant）。
                    if groundedWebFollowUp,
                       abortSettlementGate.hasPendingHeadlessAbort,
                       messages.indices.contains(followUpIndex) {
                        let floorMB = catalog.availableModels
                            .first(where: { $0.id == config.selectedModelID })?
                            .runtimeProfile.headroomFloorMB ?? MLXModelProfiles.gemma4_e2b.headroomFloorMB
                        let fallbackDesc = abortSettlementGate.lastHeadlessAbortDescription
                            ?? LiteRTMemoryGuardError.headroomExhausted(
                                availableMB: MemoryStats.headroomMB,
                                floorMB: floorMB
                            ).localizedDescription
                        let safeDraft = sanitizeUserVisibleAbortDraft(abortSettlementGate.lastHeadlessStreamedText)
                        _ = settleMemoryAbortedMessage(
                            at: followUpIndex,
                            streamedBuffer: safeDraft,
                            fallbackErrorDescription: fallbackDesc
                        )
                        markUIStreamAbortSettled(for: turnContext)
                    }
                    return
                }
                let existingPartial = messages.indices.contains(followUpIndex)
                    ? messages[followUpIndex].content
                        .replacingOccurrences(of: "▍", with: "")
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    : ""
                if existingPartial.isEmpty, messages.indices.contains(followUpIndex), messages[followUpIndex].role == .assistant {
                    guard updateMessageStateIfCurrent(
                        at: followUpIndex,
                        role: .assistant,
                        content: fallbackReplyForEmptyToolFollowUp(
                            toolName: followUpToolName,
                            toolResultSummary: canonicalResult.summary,
                            toolResultDetail: toolResultDetail
                        )
                    ) else { return }
                }
                finishTurnIfCurrentToolChainSession()
                return
            }
            guard continueIfCurrentToolChainSession(targetMessageIndex: followUpIndex) else { return }

            if !parseAllToolCalls(nextText).isEmpty {
                log("[Agent] 检测到第 \(round + 1) 轮工具调用")
                guard updateMessageContentIfCurrent(at: followUpIndex, content: "") else { return }
                await executeToolChain(
                    prompt: selectedFollowUpPrompt, fullText: nextText,
                    userQuestion: userQuestion, images: images, round: round + 1, maxRounds: maxRounds,
                    sessionID: toolChainSessionID,
                    turnContext: turnContext
                )
            } else {
                let cleaned = cleanOutput(nextText)
                if cleaned.isEmpty
                    || looksLikeStructuredIntermediateOutput(cleaned)
                    || looksLikePromptEcho(cleaned) {
                    guard updateMessageContentIfCurrent(
                        at: followUpIndex,
                        content: fallbackReplyForEmptyToolFollowUp(
                            toolName: followUpToolName,
                            toolResultSummary: canonicalResult.summary,
                            toolResultDetail: toolResultDetail
                        )
                    ) else { return }
                } else {
                    let fallbackNormalizedDraft = appendSourceCitationIfNeeded(
                        to: cleaned,
                        toolName: followUpToolName,
                        toolResultDetail: toolResultDetail
                    )
                    let finalAnswer: String
                    let finalToolName: String
                    let finalToolResultSummary: String
                    let finalToolResultDetail: String
                    if let retry = await retryWebAnswerWithFallbackSourceIfNeeded(
                        answer: cleaned,
                        followUpToolName: followUpToolName,
                        toolResultDetail: toolResultDetail,
                        userQuestion: userQuestion,
                        images: images,
                        turnContext: turnContext
                    ) {
                        guard continueIfCurrentToolChainSession(
                            targetMessageIndex: followUpIndex,
                            draftFallback: fallbackNormalizedDraft
                        ) else { return }
                        finalAnswer = retry.answer
                        finalToolName = retry.toolName
                        finalToolResultSummary = retry.toolResultSummary
                        finalToolResultDetail = retry.toolResultDetail
                    } else {
                        guard continueIfCurrentToolChainSession(
                            targetMessageIndex: followUpIndex,
                            draftFallback: fallbackNormalizedDraft
                        ) else { return }
                        finalAnswer = cleaned
                        finalToolName = followUpToolName
                        finalToolResultSummary = canonicalResult.summary
                        finalToolResultDetail = toolResultDetail
                    }
                    let finalizedAnswer = await finalizeWebAnswer(
                        finalAnswer,
                        toolName: finalToolName,
                        toolResultSummary: finalToolResultSummary,
                        toolResultDetail: finalToolResultDetail,
                        userQuestion: userQuestion,
                        images: images,
                        turnContext: turnContext
                    )
                    guard continueIfCurrentToolChainSession(
                        targetMessageIndex: followUpIndex,
                        draftFallback: finalizedAnswer
                    ) else { return }
                    guard updateMessageContentIfCurrent(at: followUpIndex, content: finalizedAnswer) else { return }
                }
                finishTurnIfCurrentToolChainSession()
            }
        } catch {
            guard updateMessageStateIfCurrent(
                at: cardIndex,
                role: .system,
                content: "done",
                skillName: displayName
            ) else { return }
            messages.append(ChatMessage(role: .system, content: tr(
                "这项操作没有完成：\(error.localizedDescription)",
                "This action could not be completed: \(error.localizedDescription)",
                "この操作は完了できませんでした: \(error.localizedDescription)"
            )))
            finishTurnIfCurrentToolChainSession()
        }
    }
}
