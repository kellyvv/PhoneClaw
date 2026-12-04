import Foundation

extension PromptCoreRenderer {
    public func buildSkillToolSelectionPrompt(
        originalPrompt: String,
        userQuestion: String,
        skillInstructions: String,
        allowedToolsSummary: String,
        includeTimeAnchor: Bool = false,
        currentImageCount: Int = 0
    ) -> String {
        let isZh = language.isChinese
        let systemBlock = extractSystemBlock(from: originalPrompt, includeTimeAnchor: includeTimeAnchor)
        let extraInstructions: String = isZh
            ? """
            对于当前这一个用户问题，你已经加载了所需的 Skill 指令。
            不要再次调用 `load_skill`。

            已加载的 Skill 指令：
            \(skillInstructions)
            """
            : """
            For this user question, the required Skill instructions have been loaded.
            Do not call `load_skill` again.

            Loaded Skill instructions:
            \(skillInstructions)
            """
        let systemInstructions = injectIntoSystemBlock(systemBlock, extraInstructions: extraInstructions)

        let userBlock: String = isZh
            ? """
            <|turn>user
            用户问题：
            \(userQuestion)\(Self.imagePromptSuffix(count: currentImageCount))

            你现在只负责两件事：
            1. 在下面允许的工具里选择最合适的一个
            2. 为该工具提取 arguments

            允许的工具：
            \(allowedToolsSummary)

            严格遵守以下要求：
            1. 不要调用工具，不要输出 `<tool_call>`。
            2. 只输出一个 JSON object，格式必须是：
               {"name":"工具名","arguments":{"参数名":"参数值"}}
            3. `name` 必须是上面允许的工具之一。
            4. `arguments` 里只保留当前工具需要的参数；没有的可选参数直接省略。
            5. 不要输出 Markdown、代码块、解释、草稿或多余文字。
            6. 时间字段必须转换成 ISO 8601，例如 `2026-04-07T20:00:00`。
            7. 只有用户原话完全没说某个执行必需的信息, 才输出 _needs_clarification 字段+一句具体追问.
               绝大多数情况直接给 name+arguments, 不要轻易追问.
            <turn|>
            <|turn>model

            """
            : """
            <|turn>user
            User question:
            \(userQuestion)\(Self.imagePromptSuffix(count: currentImageCount))

            You are doing only two things:
            1. Pick the most appropriate one from the allowed tools below
            2. Extract arguments for that tool

            Allowed tools:
            \(allowedToolsSummary)

            Strictly follow these rules:
            1. Do not invoke tools; do not emit `<tool_call>`.
            2. Output ONE JSON object, format must be:
               {"name":"<tool_name>","arguments":{"<param>":"<value>"}}
            3. `name` must be one of the allowed tools above.
            4. Keep only the parameters this tool needs in `arguments`; omit missing optional ones.
            5. Do not output Markdown, code blocks, explanations, drafts, or extra text.
            6. Time fields must be converted to ISO 8601, e.g. `2026-04-07T20:00:00`.
            7. Only if the user's literal words omitted something required for execution, output a `_needs_clarification` field with one specific follow-up question.
               In most cases, give name+arguments directly; do not ask lightly.
            <turn|>
            <|turn>model

            """

        return systemInstructions + extractHistoryBlock(from: originalPrompt) + userBlock
    }

    public func buildSkillSelectionPrompt(
        originalPrompt: String,
        userQuestion: String,
        availableSkillsSummary: String,
        recentContextSummary: String = "",
        currentImageCount: Int = 0
    ) -> String {
        let isZh = language.isChinese
        let systemBlock = extractSystemBlock(from: originalPrompt)
        let extraInstructions: String = isZh
            ? """
            对于当前这一个用户问题，你现在只负责判断需要哪些 Skill。
            不要调用 `load_skill`，不要输出 `<tool_call>`，不要直接回答用户问题。

            可用的 Skill 与工具如下：
            \(availableSkillsSummary)
            """
            : """
            For this user question, your only job is to decide which Skills are needed.
            Do not call `load_skill`, do not emit `<tool_call>`, do not answer the user directly.

            Available Skills and tools:
            \(availableSkillsSummary)
            """
        let systemInstructions = injectIntoSystemBlock(systemBlock, extraInstructions: extraInstructions)

        let recentContextBlock: String
        if recentContextSummary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            recentContextBlock = ""
        } else {
            recentContextBlock = isZh
                ? """

                最近已知的工具结果摘要（可作为当前规划的上下文）：
                \(recentContextSummary)
                """
                : """

                Recent known tool-result summary (as context for planning):
                \(recentContextSummary)
                """
        }

        let userBlock: String = isZh
            ? """
            <|turn>user
            用户问题：
            \(userQuestion)\(Self.imagePromptSuffix(count: currentImageCount))\(recentContextBlock)

            请输出一个 JSON object，格式必须是：
            {
              "required_skills": ["skill_id_1", "skill_id_2"],
              "needs_clarification": null
            }

            严格遵守以下要求:
            1. 只输出 JSON object,不要输出 Markdown、代码块、解释或多余文字。
            2. `required_skills` 里的每一项必须严格等于上面"可用的 Skill 与工具"段落中列出的 skill id 字符串本身,不能填该 skill 下属的工具名,不能自己拼接,不能翻译。
            3. 如果任务需要先获取一个结果、再交给另一个 Skill 继续处理,涉及到的所有 Skill 都要列出来,不要只写最终那一个。
            4. 如果"最近已知的工具结果摘要"已经提供了部分信息,也要据此补全后续需要的 Skill,不要漏掉。
            5. 如果用户需求不需要任何 Skill,返回空数组 `[]`。
            6. 如果完全无法判断, 返回 required_skills 为空数组, 同时把 needs_clarification 字段
               填成一句具体追问 (用一句中文陈述需要追问什么, 不要复读本规则的字面文本).
            <turn|>
            <|turn>model

            """
            : """
            <|turn>user
            User question:
            \(userQuestion)\(Self.imagePromptSuffix(count: currentImageCount))\(recentContextBlock)

            Output ONE JSON object, format must be:
            {
              "required_skills": ["skill_id_1", "skill_id_2"],
              "needs_clarification": null
            }

            Strictly follow these rules:
            1. Output only the JSON object — no Markdown, no code blocks, no explanations, no extra text.
            2. Each item in `required_skills` must be exactly one of the skill id strings listed under "Available Skills and tools" above — not a tool name, not concatenated, not translated.
            3. If the task requires first getting a result and then passing it to another Skill, list ALL involved Skills, not just the final one.
            4. If the "Recent known tool-result summary" already provides partial info, plan the remaining Skills accordingly; do not skip them.
            5. If the user's needs require no Skill at all, return `[]`.
            6. If completely unable to decide, return an empty `required_skills` and set `needs_clarification` to one specific English clarification question (one plain English sentence, do not quote these rules).
            <turn|>
            <|turn>model

            """

        return systemInstructions + extractHistoryBlock(from: originalPrompt) + userBlock
    }

    public func buildSkillPlanningPrompt(
        originalPrompt: String,
        userQuestion: String,
        availableSkillsSummary: String,
        recentContextSummary: String = "",
        currentImageCount: Int = 0
    ) -> String {
        let isZh = language.isChinese
        let systemBlock = extractSystemBlock(from: originalPrompt)
        let extraInstructions: String = isZh
            ? """
            对于当前这一个用户问题，你现在只负责生成完整的执行计划。
            不要调用 `load_skill`，不要输出 `<tool_call>`，不要直接回答用户问题。

            本阶段只允许使用以下已选中的 Skill 与工具：
            \(availableSkillsSummary)
            """
            : """
            For this user question, your only job is to produce a full execution plan.
            Do not call `load_skill`, do not emit `<tool_call>`, do not answer the user directly.

            Only the following already-selected Skills and tools are allowed in this stage:
            \(availableSkillsSummary)
            """
        let systemInstructions = injectIntoSystemBlock(systemBlock, extraInstructions: extraInstructions)

        let recentContextBlock: String
        if recentContextSummary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            recentContextBlock = ""
        } else {
            recentContextBlock = isZh
                ? """

                最近已知的工具结果摘要（可作为当前规划的上下文）：
                \(recentContextSummary)
                """
                : """

                Recent known tool-result summary (as context for planning):
                \(recentContextSummary)
                """
        }

        let userBlock: String = isZh
            ? """
            <|turn>user
            用户问题：
            \(userQuestion)\(Self.imagePromptSuffix(count: currentImageCount))\(recentContextBlock)

            请输出一个 JSON object，格式必须是：
            {
              "goal": "一句话目标",
              "steps": [
                {
                  "id": "s1",
                  "skill": "skill_id",
                  "tool": "tool-name",
                  "intent": "这一步要做什么",
                  "depends_on": []
                }
              ],
              "needs_clarification": null
            }

            严格遵守以下要求：
            1. 只输出 JSON object，不要输出 Markdown、代码块、解释或多余文字。
            2. `skill` 必须是上面给出的 skill id 之一，`tool` 必须是该 skill 允许的工具之一，使用完整工具名。
            3. step 最多 4 步，按执行顺序排列。每个已选 skill 至少规划一步。
            4. `depends_on` 里只能引用前面步骤的 id。如果后续步骤需要前面步骤的结果，必须填写依赖。
            5. 如果不需要任何技能或工具，返回 `steps: []`。
            6. 如果后续步骤需要的信息可以通过前置步骤获得，或者已经出现在"最近已知的工具结果摘要"里，仍然要先把这些步骤规划出来，不要提前提问。
            7. 只要 `steps` 里还能放入至少一个可执行步骤，`needs_clarification` 就必须是 null。
            8. 只有在完全没有任何可行步骤可以获得关键缺失信息时, 才把 steps 留空数组,
               同时把 needs_clarification 字段填成一句具体追问 (一句中文, 不要复读本规则的字面文本).
            <turn|>
            <|turn>model

            """
            : """
            <|turn>user
            User question:
            \(userQuestion)\(Self.imagePromptSuffix(count: currentImageCount))\(recentContextBlock)

            Output ONE JSON object, format must be:
            {
              "goal": "one-line goal",
              "steps": [
                {
                  "id": "s1",
                  "skill": "skill_id",
                  "tool": "tool-name",
                  "intent": "what this step does",
                  "depends_on": []
                }
              ],
              "needs_clarification": null
            }

            Strictly follow these rules:
            1. Output only the JSON object — no Markdown, no code blocks, no explanations, no extra text.
            2. `skill` must be one of the skill ids above; `tool` must be one of the allowed tools for that skill, using the full tool name.
            3. Up to 4 steps, in execution order. Plan at least one step per selected skill.
            4. `depends_on` may only reference ids of earlier steps. If a step needs results from an earlier one, declare the dependency.
            5. If no skills or tools are needed, return `steps: []`.
            6. If info needed later can come from earlier steps or is already in "Recent known tool-result summary", still plan those earlier steps; do not ask prematurely.
            7. As long as `steps` can contain at least one executable step, `needs_clarification` must be null.
            8. Only when absolutely no executable step can obtain the key missing info, leave `steps` as an empty array and set `needs_clarification` to one specific English clarification question (one plain English sentence, do not quote these rules).
            <turn|>
            <|turn>model

            """

        return systemInstructions + extractHistoryBlock(from: originalPrompt) + userBlock
    }

    public func buildPlannedToolArgumentsPrompt(
        originalPrompt: String,
        userQuestion: String,
        stepIntent: String,
        toolName: String,
        toolParameters: String,
        completedStepSummary: String = "",
        includeTimeAnchor: Bool = false,
        currentImageCount: Int = 0
    ) -> String {
        let isZh = language.isChinese
        let systemBlock = extractSystemBlock(from: originalPrompt, includeTimeAnchor: includeTimeAnchor)
        let extraInstructions: String = isZh
            ? """
            对于当前这一个用户问题，你现在只负责为工具提取参数。
            不要调用 `load_skill`，不要输出 `<tool_call>`，不要直接回答用户问题。
            """
            : """
            For this user question, your only job is to extract arguments for a tool.
            Do not call `load_skill`, do not emit `<tool_call>`, do not answer the user directly.
            """
        let systemInstructions = injectIntoSystemBlock(systemBlock, extraInstructions: extraInstructions)

        let completedBlock: String
        if completedStepSummary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            completedBlock = ""
        } else {
            completedBlock = isZh
                ? "已完成步骤摘要：\n\(completedStepSummary)"
                : "Completed steps summary:\n\(completedStepSummary)"
        }

        let userBlock: String = isZh
            ? """
            <|turn>user
            用户问题：
            \(userQuestion)\(Self.imagePromptSuffix(count: currentImageCount))

            当前步骤目标：
            \(stepIntent)

            \(completedBlock)

            你现在只负责为工具 `\(toolName)` 提取 arguments。
            工具参数说明：
            \(toolParameters)

            严格遵守以下要求：
            1. 不要调用工具，不要输出 `<tool_call>`。
            2. 只输出一个 JSON object，内容就是 arguments 本身。
            3. 不要输出 Markdown、代码块、解释、字段草稿或多余文字。
            4. 可选字段如果没有，就直接省略。
            5. 如果上面的已完成步骤里已经包含当前工具需要的信息，可以直接引用那些结果来补齐参数。
            6. 时间字段必须转换成 ISO 8601，例如 `2026-04-07T20:00:00`。
            7. 只有用户原话完全没说某个必填参数 (tool 描述里标"可选"的不算必填),
               才输出 _needs_clarification 字段+一句具体追问. 绝大多数情况直接给 arguments.
            <turn|>
            <|turn>model

            """
            : """
            <|turn>user
            User question:
            \(userQuestion)\(Self.imagePromptSuffix(count: currentImageCount))

            Current step goal:
            \(stepIntent)

            \(completedBlock)

            Your only job is to extract arguments for tool `\(toolName)`.
            Parameter spec:
            \(toolParameters)

            Strictly follow these rules:
            1. Do not invoke tools; do not emit `<tool_call>`.
            2. Output ONE JSON object, the arguments themselves.
            3. Do not output Markdown, code blocks, explanations, field drafts, or extra text.
            4. Omit optional fields if not present.
            5. If a prior completed step already has info the current tool needs, reference those results to fill parameters.
            6. Time fields must be converted to ISO 8601, e.g. `2026-04-07T20:00:00`.
            7. Only if the user's literal words omitted a required parameter (fields marked "optional" in the tool spec are not required), output a `_needs_clarification` field with one specific follow-up. In most cases, give arguments directly.
            <turn|>
            <|turn>model

            """

        return systemInstructions + extractHistoryBlock(from: originalPrompt) + userBlock
    }

    public func buildContentStepPrompt(
        originalPrompt: String,
        userQuestion: String,
        skillInstructions: String,
        stepIntent: String,
        completedStepSummary: String = "",
        currentImageCount: Int = 0
    ) -> String {
        _ = userQuestion
        _ = currentImageCount
        let isZh = language.isChinese
        let systemBlock = extractSystemBlock(from: originalPrompt)

        let priorResultBlock: String
        if completedStepSummary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            priorResultBlock = ""
        } else {
            priorResultBlock = isZh
                ? """

                上游步骤的输出 (这是本步的输入数据):
                \"\"\"
                \(completedStepSummary)
                \"\"\"

                """
                : """

                Upstream step output (this is the input for this step):
                \"\"\"
                \(completedStepSummary)
                \"\"\"

                """
        }

        let userBlock: String = isZh
            ? """
            <|turn>user
            本步目标 (Skill 任务): \(stepIntent)
            \(priorResultBlock)
            按下面 Skill 指令处理上述输入数据 (这一步没有 tool 可调, 直接输出最终文本结果):

            \(skillInstructions)

            重要:
            - 输入数据是上面三引号里的内容, 不是用户原问.
            - 直接输出最终文本结果, 不复述输入, 不解释过程.
            - 不要 emit `<tool_call>`, 不要 Markdown 代码块.
            <turn|>
            <|turn>model

            """
            : """
            <|turn>user
            Step goal (Skill task): \(stepIntent)
            \(priorResultBlock)
            Handle the input data above per the Skill instructions below (no tool is callable this step — output the final text result directly):

            \(skillInstructions)

            Important:
            - The input data is what's inside the triple-quoted block above, NOT the user's original question.
            - Output the final text result directly; do not repeat the input, do not explain the process.
            - Do not emit `<tool_call>`; do not use Markdown code blocks.
            <turn|>
            <|turn>model

            """

        return systemBlock + extractHistoryBlock(from: originalPrompt) + userBlock
    }

    public func buildMultiToolAnswerPrompt(
        originalPrompt: String,
        toolResults: [(toolName: String, result: String)],
        userQuestion: String,
        currentImageCount: Int = 0
    ) -> String {
        let systemBlock = extractSystemBlock(from: originalPrompt)

        switch language {
        case .zhHans:
            var resultsBlock = ""
            for (toolName, result) in toolResults {
                resultsBlock += "工具 \(toolName) 的执行结果：\(result)\n"
            }

            return systemBlock + extractHistoryBlock(from: originalPrompt) + """
            <|turn>user
            用户原始问题：
            \(userQuestion)\(Self.imagePromptSuffix(count: currentImageCount))

            所有工具已执行完成：
            \(resultsBlock)

            请基于以上所有结果回答用户：
            - 如果以上结果已经能回答用户问题，直接给出最终回答，不要重复调用已经成功的工具。
            - 如果还需要继续调用新的工具来补全答案，可以输出一个或多个 `<tool_call>...</tool_call>`。
            - 不要反问，不要提到工具名、Skill、status、result、arguments 等字段。
            - 不要输出 Markdown 代码块，也不要输出 JSON、键名、模板或中间步骤。
            - 不能输出空白。
            <turn|>
            <|turn>model

            """
        case .ja:
            var resultsBlock = ""
            for (toolName, result) in toolResults {
                resultsBlock += "ツール \(toolName) の実行結果：\(result)\n"
            }

            return systemBlock + extractHistoryBlock(from: originalPrompt) + """
            <|turn>user
            ユーザーの元の質問：
            \(userQuestion)\(Self.imagePromptSuffix(count: currentImageCount))

            すべてのツールの実行が完了しました：
            \(resultsBlock)

            以上のすべての結果に基づいてユーザーに答えてください：
            - 以上の結果でユーザーの質問に答えられるなら、最終回答を直接出し、すでに成功したツールを再度呼び出さないでください。
            - 答えを補うために新しいツールをさらに呼び出す必要がある場合は、1つ以上の `<tool_call>...</tool_call>` を出力してかまいません。
            - 聞き返さず、ツール名・Skill・status・result・arguments などのフィールドに言及しないでください。
            - Markdown のコードブロックも、JSON・キー名・テンプレート・中間ステップも出力しないでください。
            - 空白を出力しないでください。
            <turn|>
            <|turn>model

            """
        case .en:
            var resultsBlock = ""
            for (toolName, result) in toolResults {
                resultsBlock += "Result of tool \(toolName): \(result)\n"
            }

            return systemBlock + extractHistoryBlock(from: originalPrompt) + """
            <|turn>user
            Original user question:
            \(userQuestion)\(Self.imagePromptSuffix(count: currentImageCount))

            All tools have finished executing:
            \(resultsBlock)

            Answer the user based on all results above:
            - If the results already answer the user's question, give the final answer directly; do not re-invoke tools that already succeeded.
            - If you still need to call new tools to complete the answer, emit one or more `<tool_call>...</tool_call>`.
            - Do not ask clarifying questions, do not mention tool names, Skill, status, result, arguments, or any other internal field.
            - Do not output Markdown code blocks, JSON, key names, templates, or intermediate steps.
            - Do not output empty content.
            <turn|>
            <|turn>model

            """
        }
    }

}
