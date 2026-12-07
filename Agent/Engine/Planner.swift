import CoreImage
import Foundation

// MARK: - Planner 内部数据类型（仅 Planner 使用，文件级私有）

struct ExecutionPlanStep {
    let id: String
    let skill: String
    let tool: String
    let intent: String
    let dependsOn: [String]
}

struct ExecutionPlan {
    let goal: String
    let steps: [ExecutionPlanStep]
    let needsClarification: String?
}

struct SkillSelection {
    let goal: String
    let requiredSkills: [String]
    let needsClarification: String?
}

struct ExecutedPlanStep {
    let step: ExecutionPlanStep
    let toolResult: String
    let toolResultSummary: String
}

extension AgentEngine {

    // MARK: - Skill 描述构造

    func buildAvailableSkillsSummary(
        skillIds: [String],
        compact: Bool = false
    ) -> String {
        let selectedIds = uniqueStringsPreservingOrder(skillIds)
        let enabledDefs = skillRegistry.enabledDefinitions()
        let chosenDefinitions: [SkillDefinition]
        if selectedIds.isEmpty {
            chosenDefinitions = enabledDefs
        } else {
            let selectedSet = Set(selectedIds)
            chosenDefinitions = enabledDefs.filter { selectedSet.contains($0.id) }
        }

        return chosenDefinitions.map { def in
            if compact {
                let tools = registeredTools(for: def.id).map(\.name).joined(separator: "、")
                return "- \(def.id): \(tools)"
            } else {
                let tools = registeredTools(for: def.id).map {
                    "\($0.name): \($0.description)"
                }.joined(separator: tr("；", "; ", "；"))
                let toolsLabel = tr("可用工具", "Available tools", "利用可能なツール")
                return """
                - \(def.id)(\(def.metadata.displayName)): \(def.metadata.description)
                  \(toolsLabel): \(tools)
                """
            }
        }.joined(separator: "\n")
    }

    func recentPlannerContextSummary(limit: Int = 2) -> String {
        let toolNames = Set(
            skillRegistry.enabledDefinitions()
                .flatMap { registeredTools(for: $0.id).map(\.name) }
        )
        guard !toolNames.isEmpty else { return "" }

        var blocks: [String] = []
        for message in messages.reversed() {
            guard message.role == .skillResult,
                  message.skillResultKind == .toolExecution,
                  let skillName = message.skillName,
                  toolNames.contains(skillName) else {
                continue
            }

            let trimmed = message.content.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }

            let summary: String
            if trimmed.count > 220 {
                summary = String(trimmed.prefix(220)) + "..."
            } else {
                summary = trimmed
            }

            blocks.append("- \(skillName): \(summary)")
            if blocks.count >= limit {
                break
            }
        }

        return blocks.reversed().joined(separator: "\n")
    }

    // MARK: - 计划解析

    func parseExecutionPlan(_ text: String) -> ExecutionPlan? {
        guard let object = parseJSONObject(text) else { return nil }
        let goal = object["goal"] as? String ?? ""
        let needsClarification = object["needs_clarification"] as? String
        let rawSteps = object["steps"] as? [[String: Any]] ?? []

        let steps = rawSteps.compactMap { rawStep -> ExecutionPlanStep? in
            guard let id = rawStep["id"] as? String,
                  let skill = rawStep["skill"] as? String,
                  let tool = rawStep["tool"] as? String,
                  let intent = rawStep["intent"] as? String else {
                return nil
            }
            let dependsOn = rawStep["depends_on"] as? [String] ?? []
            return ExecutionPlanStep(
                id: id,
                skill: skill,
                tool: tool,
                intent: intent,
                dependsOn: dependsOn
            )
        }

        return ExecutionPlan(goal: goal, steps: steps, needsClarification: needsClarification)
    }

    func parseSkillSelection(_ text: String) -> SkillSelection? {
        guard let object = parseJSONObject(text) else { return nil }
        let goal = object["goal"] as? String ?? ""
        let requiredSkills = object["required_skills"] as? [String] ?? []
        let needsClarification = object["needs_clarification"] as? String
        return SkillSelection(
            goal: goal,
            requiredSkills: requiredSkills,
            needsClarification: needsClarification
        )
    }

    func validateSkillSelection(
        _ selection: SkillSelection,
        candidateSkillIds: [String]
    ) -> SkillSelection? {
        let clarification = selection.needsClarification?
            .trimmingCharacters(in: .whitespacesAndNewlines)

        // T2g (2026-04-17): 之前的逻辑是 clarification 非空就直接返 (skills=[]).
        // 现在保留两边: 让 caller 决定 clarification 该不该当真. SLM 经常把 args
        // 缺失写进 needs_clarification —— 如果同时给了 skills, 多半是误报.
        let normalizedSkills = uniqueStringsPreservingOrder(
            selection.requiredSkills.compactMap { canonicalSkillSelectionEntry($0) }
        )

        let enabledSkillSet = Set(skillRegistry.enabledDefinitions().map(\.id))
        let candidateSet = candidateSkillIds.isEmpty ? enabledSkillSet : Set(candidateSkillIds)
        let validSkills = normalizedSkills.filter {
            enabledSkillSet.contains($0) && (candidateSet.contains($0) || candidateSkillIds.isEmpty)
        }

        // 若两个都为空 → 当无效 (LLM 没真返回任何信号)
        if validSkills.isEmpty && (clarification ?? "").isEmpty {
            return nil
        }

        // skills 数量上限 3, 超过截断而非整体失败
        let cappedSkills = Array(validSkills.prefix(3))

        return SkillSelection(
            goal: selection.goal,
            requiredSkills: cappedSkills,
            needsClarification: clarification
        )
    }

    func validateExecutionPlan(
        _ plan: ExecutionPlan,
        candidateSkillIds: [String]
    ) -> ExecutionPlan? {
        let clarification = plan.needsClarification?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if let clarification, !clarification.isEmpty, plan.steps.isEmpty {
            return ExecutionPlan(goal: plan.goal, steps: [], needsClarification: clarification)
        }

        guard !plan.steps.isEmpty, plan.steps.count <= 4 else {
            return nil
        }

        let enabledSkillSet = Set(skillRegistry.enabledDefinitions().map(\.id))
        let candidateSet = candidateSkillIds.isEmpty ? enabledSkillSet : Set(candidateSkillIds)
        var seenStepIds: Set<String> = []
        var previousStepIds: Set<String> = []

        let uniqueSkillCount = Set(plan.steps.map(\.skill)).count
        guard uniqueSkillCount <= 3 else { return nil }

        for step in plan.steps {
            let stepID = step.id.trimmingCharacters(in: .whitespacesAndNewlines)
            let skillID = skillRegistry.canonicalSkillId(for: step.skill)
            let toolName = canonicalToolName(
                step.tool,
                arguments: [:],
                preferredSkillId: step.skill
            )

            guard !stepID.isEmpty,
                  !step.intent.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !seenStepIds.contains(stepID),
                  enabledSkillSet.contains(skillID),
                  candidateSet.contains(skillID) || candidateSkillIds.isEmpty else {
                return nil
            }

            // C1 (2026-04-17): content-type SKILL (例如 translate) `allowed-tools: []`,
            // 没有 tool 可调 — 模型按 SKILL.md 指令直接生成结果. Planner step 的
            // `tool` 字段 ignore. device-type SKILL 仍须有合法 tool.
            let allowedToolNames = Set(registeredTools(for: skillID).map(\.name))
            let isContentSkill = allowedToolNames.isEmpty
            if !isContentSkill {
                guard allowedToolNames.contains(toolName) else { return nil }
            }

            guard step.dependsOn.allSatisfy({ previousStepIds.contains($0) }) else {
                return nil
            }

            seenStepIds.insert(stepID)
            previousStepIds.insert(stepID)
        }

        let normalizedSteps = plan.steps.map { step in
            ExecutionPlanStep(
                id: step.id,
                skill: skillRegistry.canonicalSkillId(for: step.skill),
                tool: canonicalToolName(
                    step.tool,
                    arguments: [:],
                    preferredSkillId: step.skill
                ),
                intent: step.intent,
                dependsOn: step.dependsOn
            )
        }

        return ExecutionPlan(goal: plan.goal, steps: normalizedSteps, needsClarification: nil)
    }

    func completedPlanSummary(_ completedSteps: [ExecutedPlanStep]) -> String {
        completedSteps.map { completedStep in
            let summary = completedStep.toolResultSummary.trimmingCharacters(in: .whitespacesAndNewlines)
            let compactSummary: String
            if summary.count > 160 {
                compactSummary = String(summary.prefix(160)) + "..."
            } else {
                compactSummary = summary
            }

            let goalLabel = tr("目标", "Goal", "目標")
            let resultLabel = tr("可直接给用户的结果", "Result ready for user", "ユーザーにそのまま提示できる結果")
            let block = """
            [\(completedStep.step.id)] \(completedStep.step.tool)
            \(goalLabel):\(completedStep.step.intent)
            \(resultLabel):\(compactSummary)
            """

            return block
        }.joined(separator: "\n\n")
    }

    // MARK: - 多 Skill 编排主入口

    @discardableResult
    func executePlannedSkillChainIfPossible(
        prompt: String,
        userQuestion: String,
        images: [CIImage],
        turnContext: GenerationTurnContext? = nil
    ) async -> Bool {
        let matchedSkills = matchedSkillIds(for: userQuestion)
        log("[Agent] \(plannerRevision) matchedSkills=\(matchedSkills.joined(separator: ","))")
        let recentContextSummary = recentPlannerContextSummary()
        let planningSessionID = sessionStore.currentSessionID
        var loadedDisplayNames: [String: String] = [:]

        func continueIfCurrentPlanningSession() -> Bool {
            guard !Task.isCancelled else {
                log("[Agent] planner abandoned after task cancellation")
                if sessionStore.currentSessionID == planningSessionID {
                    markSkillsDone(Array(loadedDisplayNames.values))
                    settleAbortedHeadlessTurnIfNeeded(for: turnContext)
                }
                abandonTurnIfOwner(turnContext, reason: "planner_task_cancelled")
                return false
            }
            guard sessionStore.currentSessionID == planningSessionID else {
                log("[Agent] planner abandoned after session change")
                abandonTurnIfOwner(turnContext, reason: "planner_session_changed")
                return false
            }
            guard isActiveTurnContinuationValid(turnContext, expectedSessionID: planningSessionID) else {
                log("[Agent] planner abandoned after turn transaction ended or superseded")
                markSkillsDone(Array(loadedDisplayNames.values))
                settleAbortedHeadlessTurnIfNeeded(for: turnContext)
                abandonTurnIfOwner(turnContext, reason: "planner_turn_inactive")
                return false
            }
            return true
        }

        func finishTurnIfCurrentPlanningSession() {
            guard continueIfCurrentPlanningSession() else { return }
            finishTurn(context: turnContext)
        }

        @discardableResult
        func updatePlannerMessageContentIfCurrent(at index: Int, content: String) -> Bool {
            guard continueIfCurrentPlanningSession() else { return false }
            guard messages.indices.contains(index) else {
                log("[Agent] planner message index \(index) no longer exists")
                return false
            }
            messages[index].update(content: content)
            return true
        }

        @discardableResult
        func updatePlannerMessageStateIfCurrent(
            at index: Int,
            role: ChatMessage.Role,
            content: String,
            skillName: String? = nil
        ) -> Bool {
            guard continueIfCurrentPlanningSession() else { return false }
            guard messages.indices.contains(index) else {
                log("[Agent] planner message index \(index) no longer exists")
                return false
            }
            messages[index].update(role: role, content: content, skillName: skillName)
            return true
        }

        // T2c (2026-04-17): 移除"matched>=2 跳过 Selection"的本地短路.
        // Router 可能命中 2 个 SKILL 但漏第 3 个 (#02 fail), 必须让 Selection LLM
        // 拿全 enabled skill set 决策. matched 仅作 candidates 优先 hint.
        // 代价: 多一次短 LLM call (~1s on E4B). 收益: 矫正 Router 漏匹配.
        // Selection LLM 总跑, 用全 enabled skill set 作为可选范围.
        let selectionCandidateSkillIds = skillRegistry.enabledDefinitions().map(\.id)
        let selectionSkillsSummary = buildAvailableSkillsSummary(skillIds: selectionCandidateSkillIds)
        let selectedSkillIds: [String]
        guard !selectionSkillsSummary.isEmpty else {
            messages.append(ChatMessage(role: .assistant, content: tr(
                "⚠️ 当前没有可用于编排的 Skill。",
                "⚠️ No Skills are currently available for orchestration.",
                "⚠️ 現在オーケストレーションに利用できる Skill がありません。"
            )))
            finishTurnIfCurrentPlanningSession()
            return true
        }

        let selectionPrompt = PromptBuilder.buildSkillSelectionPrompt(
            originalPrompt: prompt,
            userQuestion: userQuestion,
            availableSkillsSummary: selectionSkillsSummary,
            recentContextSummary: recentContextSummary,
            currentImageCount: images.count
        )
        log("[Agent] skill selection prompt chars=\(selectionPrompt.count), candidateSkills=\(selectionCandidateSkillIds.count)")

        // T2d (2026-04-17): Selection LLM 失效场景下用 Router matched 作为兜底.
        //
        // E2B 在 Selection prompt (6 SKILL × 中文) 下经常翻车 — 截断 JSON, 复读 prompt 里的
        // 字面 clarification 示例 ("请说明具体需要什么帮助"), 输出 0 token 等. 这些是
        // SLM 推理边界, 不是模型 bug. 解法: 失败时若 matched>=2 静默回 matched, 让 planning
        // 仍能跑下去, 避免给用户错误消息. 这不是硬编规则, 是 graceful degradation.
        //
        // 失败模式分类:
        //   A. streamLLM 返回 nil → 用 matched
        //   B. parse/validate 失败 → 用 matched
        //   C. validated 给的 clarification == prompt 字面示例 → 用 matched
        //   D. validated.required.count < 2 (真单 skill) → 返回 false (落回单 skill agent)
        //   E. validated.required.count >= 2 → 用 LLM 选的
        // 历史 zh selection prompt 曾有字面示例 "请说明具体需要什么帮助",
        // E2B 偶尔直接复读它作为 clarification (= 没真理解用户需求). 当前 zh prompt
        // 已经不含这句, 但 KV cache 里可能还残留旧模板; 继续保留这个哨兵检测。
        // 当前 en prompt 没有字面示例, 所以只需要 zh 一个值 — 英文 mode 下
        // 这个检查始终 false, 不会误伤 (英文 clarification 都会被正常当作真 clar).
        let placeholderClarification = "请说明具体需要什么帮助"

        let rawSelection = await streamLLM(prompt: selectionPrompt, images: images, turnContext: turnContext)
        guard continueIfCurrentPlanningSession() else { return true }
        let cleanedSelection = rawSelection.map { cleanOutput($0) } ?? ""

        let parsedSelection = parseSkillSelection(cleanedSelection)
        let validatedSelection = parsedSelection.flatMap {
            validateSkillSelection($0, candidateSkillIds: selectionCandidateSkillIds)
        }

        // C: clarification 是 prompt 字面示例, 视为 LLM 没真理解
        let clarificationLooksFake: Bool = {
            guard let clar = validatedSelection?.needsClarification?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !clar.isEmpty else { return false }
            return clar == placeholderClarification
        }()

        // 真 clarification (非 prompt 字面) → 让用户看到.
        // 但只有当 required_skills 为空时才认为是真 clarification —— 如果 LLM 同时
        // 给了 skills 又给了 clarification, clarification 多半是它把"args 缺失"
        // 误当成"selection 缺信息"了 (Selection 阶段不该问 args). 直接忽略 clar,
        // 用 skills 进入 plan.
        let hasSkills = (validatedSelection?.requiredSkills.isEmpty == false)
        if let clar = validatedSelection?.needsClarification,
           !clar.isEmpty,
           !clarificationLooksFake,
           !hasSkills {
            messages.append(ChatMessage(role: .assistant, content: clar))
            finishTurnIfCurrentPlanningSession()
            return true
        }

        // D: 真单 skill → 落回 agent 单 skill 路径
        if let req = validatedSelection?.requiredSkills, req.count == 1 {
            log("[Agent] selection returned single skill, fall back to agent path")
            return false
        }

        // E: 多 skill → 用 Selection 结果
        if let req = validatedSelection?.requiredSkills, req.count >= 2 {
            selectedSkillIds = req
            log("[Agent] skill selection accepted skills=\(selectedSkillIds.joined(separator: ","))")
        } else if matchedSkills.count >= 2 {
            // A/B/C: Selection 失效, Router 匹配到 >=2 → 兜底
            selectedSkillIds = matchedSkills
            log("[Agent] selection failed/empty, falling back to Router matched skills=\(selectedSkillIds.joined(separator: ","))")
        } else {
            // Selection 失效 + Router 也只有 0/1 → 落回 agent 单 skill 路径 (matched=1)
            // 或写错误消息 (matched=0, 不可能进 planner 因为 gate>=1)
            log("[Agent] selection failed and Router matched<2, fall back to agent path")
            return false
        }

        var loadedInstructions: [String: String] = [:]
        var skillCardIndices: [String: Int] = [:]
        var completedSteps: [ExecutedPlanStep] = []
        var toolResultsForAnswer: [(toolName: String, result: String)] = []
        var remainingSkillIds = selectedSkillIds
        var planningPass = 0

        func finishPlanning(with message: String? = nil) {
            guard continueIfCurrentPlanningSession() else { return }
            if let message, !message.isEmpty {
                messages.append(ChatMessage(role: .assistant, content: message))
            }
            markSkillsDone(Array(loadedDisplayNames.values))
            finishTurnIfCurrentPlanningSession()
        }

        while !remainingSkillIds.isEmpty, planningPass < 3 {
            planningPass += 1

            let combinedContextSummary = [recentContextSummary, completedPlanSummary(completedSteps)]
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .joined(separator: "\n\n")

            let availableSkillsSummary = buildAvailableSkillsSummary(
                skillIds: remainingSkillIds,
                compact: true
            )
            guard !availableSkillsSummary.isEmpty else { break }

            let planningPrompt = PromptBuilder.buildSkillPlanningPrompt(
                originalPrompt: prompt,
                userQuestion: userQuestion,
                availableSkillsSummary: availableSkillsSummary,
                recentContextSummary: combinedContextSummary,
                currentImageCount: images.count
            )
            log("[Agent] planner prompt chars=\(planningPrompt.count), candidateSkills=\(remainingSkillIds.count), pass=\(planningPass)")

            guard let rawPlan = await streamLLM(prompt: planningPrompt, images: images, turnContext: turnContext) else {
                guard continueIfCurrentPlanningSession() else { return true }
                let message = completedSteps.isEmpty
                    ? tr(
                        "⚠️ 无法生成执行计划，请重试。",
                        "⚠️ Could not generate an execution plan. Please retry.",
                        "⚠️ 実行プランを生成できませんでした。再試行してください。"
                    )
                    : tr(
                        "⚠️ 无法继续规划剩余步骤，请重试。",
                        "⚠️ Could not continue planning the remaining steps. Please retry.",
                        "⚠️ 残りのステップの計画を続行できませんでした。再試行してください。"
                    )
                finishPlanning(with: message)
                return true
            }
            guard continueIfCurrentPlanningSession() else { return true }

            let cleanedPlan = cleanOutput(rawPlan)
            guard let parsedPlan = parseExecutionPlan(cleanedPlan),
                  let validatedPlan = validateExecutionPlan(parsedPlan, candidateSkillIds: remainingSkillIds) else {
                let message = completedSteps.isEmpty
                    ? tr(
                        "⚠️ 当前无法生成有效计划，请把需求说得更具体一些。",
                        "⚠️ Could not produce a valid plan. Please be more specific about what you need.",
                        "⚠️ 有効なプランを生成できませんでした。もう少し具体的に教えてください。"
                    )
                    : tr(
                        "⚠️ 当前无法继续规划剩余步骤，请把需求说得更具体一些。",
                        "⚠️ Could not continue planning the remaining steps. Please be more specific.",
                        "⚠️ 残りのステップを計画できませんでした。もう少し具体的に教えてください。"
                    )
                finishPlanning(with: message)
                return true
            }

            if let clarification = validatedPlan.needsClarification,
               !clarification.isEmpty {
                finishPlanning(with: clarification)
                return true
            }

            guard !validatedPlan.steps.isEmpty else {
                let message = completedSteps.isEmpty
                    ? tr(
                        "⚠️ 当前没有可执行步骤，请补充更具体的信息。",
                        "⚠️ No executable steps right now. Please provide more specific details.",
                        "⚠️ 実行可能なステップがありません。もう少し詳しい情報を教えてください。"
                    )
                    : tr(
                        "⚠️ 当前无法继续规划剩余步骤，请补充更具体的信息。",
                        "⚠️ Cannot continue planning the remaining steps. Please provide more specific details.",
                        "⚠️ 残りのステップを続行できません。もう少し詳しい情報を教えてください。"
                    )
                finishPlanning(with: message)
                return true
            }

            log("[Agent] planner accepted plan with \(validatedPlan.steps.count) steps")

            let executedSkillIdsThisPass = uniqueStringsPreservingOrder(validatedPlan.steps.map(\.skill))

            for step in validatedPlan.steps {
                if loadedInstructions[step.skill] == nil {
                    let displayName = findDisplayName(for: step.skill)
                    loadedDisplayNames[step.skill] = displayName
                    messages.append(ChatMessage(role: .system, content: "identified", skillName: displayName))
                    let cardIndex = messages.count - 1
                    skillCardIndices[step.skill] = cardIndex

                    guard let instructions = handleLoadSkill(skillName: step.skill) else {
                        guard updatePlannerMessageStateIfCurrent(
                            at: cardIndex,
                            role: .system,
                            content: "done",
                            skillName: displayName
                        ) else { return true }
                        finishPlanning(with: tr(
                            "⚠️ 无法加载 Skill \(displayName)，已停止执行。",
                            "⚠️ Could not load Skill \(displayName). Execution stopped.",
                            "⚠️ Skill \(displayName) を読み込めなかったため、実行を停止しました。"
                        ))
                        return true
                    }

                    try? await Task.sleep(for: .milliseconds(300))
                    guard updatePlannerMessageStateIfCurrent(
                        at: cardIndex,
                        role: .system,
                        content: "loaded",
                        skillName: displayName
                    ) else { return true }
                    messages.append(ChatMessage(role: .skillResult, content: instructions, skillName: step.skill, skillResultKind: .skillInstructions))
                    loadedInstructions[step.skill] = instructions
                }

                let displayName = loadedDisplayNames[step.skill] ?? findDisplayName(for: step.skill)
                guard let cardIndex = skillCardIndices[step.skill] else {
                    finishPlanning(with: tr(
                        "⚠️ 当前规划步骤无效，已停止执行。",
                        "⚠️ Current plan step is invalid. Execution stopped.",
                        "⚠️ 現在の計画ステップが無効なため、実行を停止しました。"
                    ))
                    return true
                }

                // C1 (2026-04-17): content-type SKILL 没有 tool — 模型按 SKILL.md 指令直接
                // 生成文本结果. 这一步绕开 tool 提取/调用, 走 buildContentStepPrompt 直接 LLM.
                let skillDef = skillRegistry.getDefinition(step.skill)
                let isContentStep = skillDef?.metadata.allowedTools.isEmpty == true
                if isContentStep {
                    let completedSummary = completedPlanSummary(completedSteps)
                    let contentPrompt = PromptBuilder.buildContentStepPrompt(
                        originalPrompt: prompt,
                        userQuestion: userQuestion,
                        skillInstructions: loadedInstructions[step.skill] ?? "",
                        stepIntent: step.intent,
                        completedStepSummary: completedSummary,
                        currentImageCount: images.count
                    )

                    guard updatePlannerMessageStateIfCurrent(
                        at: cardIndex,
                        role: .system,
                        content: "executing:\(step.skill)",
                        skillName: displayName
                    ) else { return true }
                    await publishSkillActivityEvent(
                        skillID: step.skill,
                        skillName: displayName,
                        toolName: nil,
                        phase: .executing
                    )
                    guard continueIfCurrentPlanningSession() else { return true }

                    guard let rawOutput = await streamLLM(prompt: contentPrompt, images: images, turnContext: turnContext) else {
                        guard continueIfCurrentPlanningSession() else {
                            if messages.indices.contains(cardIndex) {
                                messages[cardIndex].update(role: .system, content: "done", skillName: displayName)
                            }
                            return true
                        }
                        guard updatePlannerMessageStateIfCurrent(
                            at: cardIndex,
                            role: .system,
                            content: "done",
                            skillName: displayName
                        ) else { return true }
                        finishPlanning(with: tr(
                            "⚠️ \(displayName) 步骤无回复，请重试。",
                            "⚠️ \(displayName) step produced no reply. Please retry.",
                            "⚠️ \(displayName) ステップから応答がありませんでした。再試行してください。"
                        ))
                        return true
                    }
                    guard continueIfCurrentPlanningSession() else { return true }

                    let cleanedOutput = cleanOutput(rawOutput)
                    let summary = cleanedOutput.isEmpty ? tr("(无输出)", "(no output)", "(出力なし)") : cleanedOutput

                    guard updatePlannerMessageStateIfCurrent(
                        at: cardIndex,
                        role: .system,
                        content: "done",
                        skillName: displayName
                    ) else { return true }
                    messages.append(ChatMessage(role: .skillResult, content: summary, skillName: step.skill, skillResultKind: .generatedContent))

                    completedSteps.append(
                        ExecutedPlanStep(
                            step: step,
                            toolResult: summary,
                            toolResultSummary: summary
                        )
                    )
                    toolResultsForAnswer.append((toolName: step.skill, result: summary))
                    continue
                }

                guard let tool = toolRegistry.find(name: step.tool) else {
                    finishPlanning(with: tr(
                        "⚠️ 当前规划步骤无效，已停止执行。",
                        "⚠️ Current plan step is invalid. Execution stopped.",
                        "⚠️ 現在の計画ステップが無効なため、実行を停止しました。"
                    ))
                    return true
                }

                let arguments: [String: Any]
                if tool.isParameterless {
                    arguments = [:]
                } else {
                    let completedSummary = completedPlanSummary(completedSteps)
                    let argumentsPrompt = PromptBuilder.buildPlannedToolArgumentsPrompt(
                        originalPrompt: prompt,
                        userQuestion: userQuestion,
                        stepIntent: step.intent,
                        toolName: step.tool,
                        toolParameters: tool.parameters,
                        completedStepSummary: completedSummary,
                        includeTimeAnchor: requiresTimeAnchor(forSkillId: step.skill),
                        currentImageCount: images.count
                    )

                    guard let rawArguments = await streamLLM(prompt: argumentsPrompt, images: images, turnContext: turnContext) else {
                        guard continueIfCurrentPlanningSession() else { return true }
                        finishPlanning(with: tr(
                            "⚠️ 无法提取步骤参数，请重试。",
                            "⚠️ Could not extract step parameters. Please retry.",
                            "⚠️ ステップのパラメータを抽出できませんでした。再試行してください。"
                        ))
                        return true
                    }
                    guard continueIfCurrentPlanningSession() else { return true }

                    let cleanedArguments = cleanOutput(rawArguments)
                    guard let payload = parseJSONObject(cleanedArguments) else {
                        finishPlanning(with: tr(
                            "⚠️ 无法提取步骤参数，请把需求说得更具体一些。",
                            "⚠️ Could not extract step parameters. Please be more specific.",
                            "⚠️ ステップのパラメータを抽出できませんでした。もう少し具体的に教えてください。"
                        ))
                        return true
                    }

                    if let clarification = payload["_needs_clarification"] as? String,
                       !clarification.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        finishPlanning(with: clarification)
                        return true
                    }

                    guard toolRegistry.validatesArguments(payload, for: step.tool) else {
                        finishPlanning(with: tr(
                            "⚠️ 当前步骤缺少必要参数，请把需求说得更具体一些。",
                            "⚠️ Current step is missing required parameters. Please be more specific.",
                            "⚠️ 現在のステップに必要なパラメータが不足しています。もう少し具体的に教えてください。"
                        ))
                        return true
                    }

                    arguments = payload
                }

                let preparedInvocation = prepareValidatedToolInvocation(
                    skillId: step.skill,
                    displayName: displayName,
                    toolName: step.tool,
                    arguments: arguments,
                    userQuestion: userQuestion
                )
                let canonicalStepToolName = preparedInvocation.canonicalToolName
                let executionArguments = preparedInvocation.normalizedArguments
                if let gateReply = preparedInvocation.gateBlockReply {
                    guard updatePlannerMessageStateIfCurrent(
                        at: cardIndex,
                        role: .system,
                        content: "done",
                        skillName: displayName
                    ) else { return true }
                    finishPlanning(with: gateReply)
                    return true
                }

                guard updatePlannerMessageStateIfCurrent(
                    at: cardIndex,
                    role: .system,
                    content: "executing:\(canonicalStepToolName)",
                    skillName: displayName
                ) else { return true }
                await publishSkillActivityEvent(
                    skillID: step.skill,
                    skillName: displayName,
                    toolName: canonicalStepToolName,
                    phase: .executing
                )
                guard continueIfCurrentPlanningSession() else { return true }

                do {
                    guard let executed = try await executeTracedToolCall(
                        toolName: canonicalStepToolName,
                        arguments: executionArguments,
                        shouldContinue: { continueIfCurrentPlanningSession() }
                    ) else {
                        if sessionStore.currentSessionID == planningSessionID {
                            markSkillsDone(Array(loadedDisplayNames.values))
                        }
                        return true
                    }
                    let canonicalResult = executed.result

                    guard updatePlannerMessageStateIfCurrent(
                        at: cardIndex,
                        role: .system,
                        content: "done",
                        skillName: displayName
                    ) else { return true }
                    let toolResultDetail = finalizeExecutedToolResultDetail(
                        executed.detail,
                        toolName: canonicalStepToolName,
                        arguments: executionArguments
                    )
                    messages.append(ChatMessage(role: .skillResult, content: toolResultDetail, skillName: canonicalStepToolName, skillResultKind: .toolExecution))

                    if !canonicalResult.success {
                        finishPlanning(with: canonicalResult.summary)
                        return true
                    }

                    let canonicalExecutedStep = ExecutionPlanStep(
                        id: step.id,
                        skill: step.skill,
                        tool: canonicalStepToolName,
                        intent: step.intent,
                        dependsOn: step.dependsOn
                    )
                    completedSteps.append(
                        ExecutedPlanStep(
                            step: canonicalExecutedStep,
                            toolResult: toolResultDetail,
                            toolResultSummary: canonicalResult.summary
                        )
                    )
                    toolResultsForAnswer.append((toolName: canonicalStepToolName, result: canonicalResult.summary))
                } catch {
                    guard updatePlannerMessageStateIfCurrent(
                        at: cardIndex,
                        role: .system,
                        content: "done",
                        skillName: displayName
                    ) else { return true }
                    finishPlanning(with: tr(
                        "这项操作没有完成：\(error.localizedDescription)",
                        "This action could not be completed: \(error.localizedDescription)",
                        "この操作は完了できませんでした：\(error.localizedDescription)"
                    ))
                    return true
                }
            }

            remainingSkillIds.removeAll { executedSkillIdsThisPass.contains($0) }
        }

        if !remainingSkillIds.isEmpty {
            finishPlanning(with: tr(
                "⚠️ 还缺少部分步骤未完成，请把需求说得更具体一些。",
                "⚠️ Some steps still cannot be completed. Please be more specific.",
                "⚠️ 一部のステップをまだ完了できません。もう少し具体的に教えてください。"
            ))
            return true
        }

        let followUpPrompt = PromptBuilder.buildMultiToolAnswerPrompt(
            originalPrompt: prompt,
            toolResults: toolResultsForAnswer,
            userQuestion: userQuestion,
            currentImageCount: images.count
        )

        messages.append(ChatMessage(role: .assistant, content: "▍"))
        let followUpIndex = messages.count - 1

        if let lastStep = completedSteps.last {
            await publishSkillActivityEvent(
                skillID: lastStep.step.skill,
                skillName: loadedDisplayNames[lastStep.step.skill],
                toolName: lastStep.step.tool,
                phase: .summarizing
            )
            guard continueIfCurrentPlanningSession() else { return true }
        }

        guard let nextText = await streamLLM(prompt: followUpPrompt, msgIndex: followUpIndex, images: images, turnContext: turnContext) else {
            guard continueIfCurrentPlanningSession() else { return true }
            markSkillsDone(Array(loadedDisplayNames.values))
            finishTurnIfCurrentPlanningSession()
            return true
        }
        guard continueIfCurrentPlanningSession() else { return true }

        if !parseAllToolCalls(nextText).isEmpty {
            log("[Agent] planner follow-up detected extra tool call")
            guard updatePlannerMessageContentIfCurrent(at: followUpIndex, content: "") else { return true }
            markSkillsDone(Array(loadedDisplayNames.values))
            await executeToolChain(
                prompt: followUpPrompt,
                fullText: nextText,
                userQuestion: userQuestion,
                images: images,
                sessionID: planningSessionID,
                turnContext: turnContext
            )
            return true
        }

        let cleaned = cleanOutput(nextText)
        let finalReply: String
        if cleaned.isEmpty
            || looksLikeStructuredIntermediateOutput(cleaned)
            || looksLikePromptEcho(cleaned) {
            finalReply = toolResultsForAnswer.map(\.result).joined(separator: "\n")
        } else {
            finalReply = cleaned
        }

        guard updatePlannerMessageContentIfCurrent(
            at: followUpIndex,
            content: normalizeWebSourcesFromRecentTurn(finalReply)
        ) else { return true }
        markSkillsDone(Array(loadedDisplayNames.values))
        finishTurnIfCurrentPlanningSession()
        return true
    }
}
