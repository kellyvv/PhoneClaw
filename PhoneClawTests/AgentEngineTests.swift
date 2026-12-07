import Foundation
import PhoneClawCore
import PhoneClawRemoteProtocol
import XCTest
@testable import PhoneClaw

@MainActor
final class AgentEngineTests: XCTestCase {

    private var savedSelectedModel: String?
    private var savedPreferredBackend: String?
    private var savedEnableThinking: Any?
    private var savedSpeculative: Any?
    private var registeredStubHosts: [String] = []
    private var isolatedDefaultSuites: [String] = []

    override func setUp() {
        super.setUp()
        savedSelectedModel = UserDefaults.standard.string(forKey: ModelConfig.selectedModelDefaultsKey)
        savedPreferredBackend = UserDefaults.standard.string(forKey: ModelConfig.preferredBackendDefaultsKey)
        savedEnableThinking = UserDefaults.standard.object(forKey: ModelConfig.enableThinkingDefaultsKey)
        savedSpeculative = UserDefaults.standard.object(forKey: ModelConfig.enableSpeculativeDecodingDefaultsKey)
    }

    override func tearDown() {
        for host in registeredStubHosts {
            StubURLProtocol.unregister(host: host)
        }
        registeredStubHosts.removeAll()

        for suite in isolatedDefaultSuites {
            UserDefaults.standard.removePersistentDomain(forName: suite)
        }
        isolatedDefaultSuites.removeAll()

        if let savedSelectedModel {
            UserDefaults.standard.set(savedSelectedModel, forKey: ModelConfig.selectedModelDefaultsKey)
        } else {
            UserDefaults.standard.removeObject(forKey: ModelConfig.selectedModelDefaultsKey)
        }
        if let savedPreferredBackend {
            UserDefaults.standard.set(savedPreferredBackend, forKey: ModelConfig.preferredBackendDefaultsKey)
        } else {
            UserDefaults.standard.removeObject(forKey: ModelConfig.preferredBackendDefaultsKey)
        }
        if let savedEnableThinking {
            UserDefaults.standard.set(savedEnableThinking, forKey: ModelConfig.enableThinkingDefaultsKey)
        } else {
            UserDefaults.standard.removeObject(forKey: ModelConfig.enableThinkingDefaultsKey)
        }
        if let savedSpeculative {
            UserDefaults.standard.set(savedSpeculative, forKey: ModelConfig.enableSpeculativeDecodingDefaultsKey)
        } else {
            UserDefaults.standard.removeObject(forKey: ModelConfig.enableSpeculativeDecodingDefaultsKey)
        }
        super.tearDown()
    }

    private func makeIsolatedEngine(
        inference: InferenceService? = nil,
        catalog: InMemoryModelCatalog = InMemoryModelCatalog(),
        installer: InMemoryModelInstaller = InMemoryModelInstaller(),
        lan: LANConnectionManager? = nil
    ) -> (engine: AgentEngine, inference: ScriptedInferenceService?, catalog: InMemoryModelCatalog, installer: InMemoryModelInstaller) {
        let scripted = inference as? ScriptedInferenceService ?? (inference == nil ? ScriptedInferenceService() : nil)
        let resolvedInference: InferenceService = inference ?? scripted!
        let suiteName = "ai.phoneclaw.tests.lan.\(UUID().uuidString)"
        isolatedDefaultSuites.append(suiteName)
        let defaults = UserDefaults(suiteName: suiteName)!
        let resolvedLAN = lan ?? LANConnectionManager(
            bindings: BindingStore(defaults: defaults, credentialStore: InMemoryCredentialStore()),
            session: StubURLProtocol.makeSession()
        )
        let engine = AgentEngine(
            inference: resolvedInference,
            catalog: catalog,
            installer: installer,
            lan: resolvedLAN
        )
        engine.setSessionPersistenceEnabled(false)
        return (engine, scripted, catalog, installer)
    }

    // MARK: - 1. 工具调用解析 (ToolCallParser)

    func testToolCallParserNormalizesRegisteredAliasesLoadSkillAndRejectsUnknownOrDisabled() {
        let (engine, _, _, _) = makeIsolatedEngine()

        // 验证注册别名、protocol tool 与 load_skill 按名称归一化
        let text = """
        <tool_call>{"name": "load-skill", "arguments": {"name": "calendar"}}</tool_call>
        <tool_call>{"name": "web_search", "arguments": {"query": "Swift 6"}}</tool_call>
        <tool_call>{"name": "listskills", "arguments": {}}</tool_call>
        <tool_call>{"name": "hallucinated_tool", "arguments": {"x": 1}}</tool_call>
        """
        let calls = engine.parseRuntimeToolCalls(text)
        XCTAssertEqual(calls.map(\.name), ["load_skill", "web-search", "list_skills"])
        XCTAssertEqual(calls[0].arguments["skill"] as? String, "calendar")
        XCTAssertEqual(calls[1].arguments["query"] as? String, "Swift 6")

        // 禁用某技能后，load_skill 对应请求应被安全丢弃
        let originalCalendarEnabled = engine.skillRegistry.isSkillEnabled("calendar")
        defer { engine.skillRegistry.setEnabled("calendar", enabled: originalCalendarEnabled) }
        engine.skillRegistry.setEnabled("calendar", enabled: false)

        let disabledLoad = engine.parseToolCall("<tool_call>{\"name\":\"load_skill\",\"arguments\":{\"skill\":\"calendar\"}}</tool_call>")
        XCTAssertNil(disabledLoad)

        // preferredSkillId 辅助归一化（calendar 内置查询工具为 calendar-query-events）
        XCTAssertEqual(
            engine.canonicalToolName("query-events", arguments: [:], preferredSkillId: "calendar"),
            "calendar-query-events"
        )
    }

    // MARK: - 2. 副作用门控 (ToolSideEffectGate)

    func testSideEffectGateBlocksBulkDestructiveAmbiguousDeleteAndRequiresConfirmation() {
        let destructiveDef = makeSkillDefinition(
            id: "contacts",
            sideEffects: SkillSideEffectPolicy(
                isDeclared: true,
                level: .read,
                tools: [
                    "contacts-delete": SkillToolSideEffectPolicy(
                        level: .destructive,
                        requiresExplicitIntent: true,
                        confirmation: .always
                    ),
                ]
            )
        )

        // 1) 批量删除拦截（all=true 及批量自然语言意图）
        let bulkByArg = ToolSideEffectGate.prepareInvocation(
            canonicalToolName: "contacts-delete",
            arguments: ["all": true, "identifier": "c1"],
            skillDefinition: destructiveDef,
            displayName: "联系人",
            userQuestion: "删掉联系人"
        )
        XCTAssertNotNil(bulkByArg.gateBlockReply)

        let bulkByQuestion = ToolSideEffectGate.prepareInvocation(
            canonicalToolName: "contacts-delete",
            arguments: ["identifier": "c1"],
            skillDefinition: destructiveDef,
            displayName: "联系人",
            userQuestion: "删除所有联系人"
        )
        XCTAssertNotNil(bulkByQuestion.gateBlockReply)

        // 2) 未定位到单个目标 → 要求澄清
        let ambiguous = ToolSideEffectGate.prepareInvocation(
            canonicalToolName: "contacts-delete",
            arguments: ["query": "张"],
            skillDefinition: destructiveDef,
            displayName: "联系人",
            userQuestion: "删掉联系人张"
        )
        XCTAssertNotNil(ambiguous.gateBlockReply)

        // 3) 已定位单个目标但策略 confirmation=.always → 生成带参数摘要的二次确认提示
        let singleConfirm = ToolSideEffectGate.prepareInvocation(
            canonicalToolName: "contacts-delete",
            arguments: ["name": "张三", "identifier": "id-42"],
            skillDefinition: destructiveDef,
            displayName: "联系人",
            userQuestion: "删除联系人张三"
        )
        XCTAssertNotNil(singleConfirm.gateBlockReply)
        XCTAssertTrue(singleConfirm.gateBlockReply?.contains("name=张三") == true)
        XCTAssertTrue(singleConfirm.gateBlockReply?.contains("identifier=id-42") == true)
    }

    func testSideEffectGateLowConfidenceWriteSlotsAndChineseTemporalRegrounding() {
        let calendarDef = makeSkillDefinition(
            id: "calendar",
            sideEffects: SkillSideEffectPolicy(
                isDeclared: true,
                level: .read,
                tools: [
                    "calendar-create-event": SkillToolSideEffectPolicy(
                        level: .write,
                        requiresExplicitIntent: false,
                        confirmation: .lowConfidence
                    ),
                ]
            )
        )

        // 泛化会议标题被拦下并追问主题
        let genericTitle = ToolSideEffectGate.prepareInvocation(
            canonicalToolName: "calendar-create-event",
            arguments: ["title": "开会", "start": "2026-12-10 14:00"],
            skillDefinition: calendarDef,
            displayName: "日历",
            userQuestion: "明天下午两点开会"
        )
        XCTAssertNotNil(genericTitle.gateBlockReply)

        // 缺少具体时刻（仅日期）被拦下追问几点
        let missingClock = ToolSideEffectGate.prepareInvocation(
            canonicalToolName: "calendar-create-event",
            arguments: ["title": "架构评审", "start": "明天"],
            skillDefinition: calendarDef,
            displayName: "日历",
            userQuestion: "明天安排架构评审"
        )
        XCTAssertNotNil(missingClock.gateBlockReply)

        // 明确主题 + 明确日期时刻 + 中文省略月份日期重锚定
        let validAndRegrounded = ToolSideEffectGate.prepareInvocation(
            canonicalToolName: "calendar-create-event",
            arguments: ["title": "Q4 发布评审", "start": "2026-01-18 15:00"],
            skillDefinition: calendarDef,
            displayName: "日历",
            userQuestion: "帮我18号下午3点创建 Q4 发布评审"
        )
        XCTAssertNil(validAndRegrounded.gateBlockReply)
        XCTAssertEqual(validAndRegrounded.normalizedArguments["start"] as? String, "18号下午3点")
    }

    // MARK: - 3. 输出清洗 (OutputCleaner)

    func testOutputCleanerDetectsStructuredJunkPromptEchoThinkingToggleAndSafetyTruncation() {
        let (engine, _, _, _) = makeIsolatedEngine()

        // 中间结构化输出识别
        XCTAssertTrue(engine.looksLikeStructuredIntermediateOutput("```json\n{\"a\":1}\n```"))
        XCTAssertTrue(engine.looksLikeStructuredIntermediateOutput("\"tool_name\": \"x\", \"text_for_display\": \"y\""))
        XCTAssertTrue(engine.looksLikeStructuredIntermediateOutput("{\"final_answer\": \"ok\"}"))
        XCTAssertFalse(engine.looksLikeStructuredIntermediateOutput("{\"name\": \"web-search\", \"arguments\": {}}"))
        XCTAssertFalse(engine.looksLikeStructuredIntermediateOutput("今天北京晴，最高气温 18°C。"))

        // Prompt 回声识别
        XCTAssertTrue(engine.looksLikePromptEcho("user\n你好"))
        XCTAssertTrue(engine.looksLikePromptEcho("根据已加载的 Skill，如果需要，请直接调用"))
        XCTAssertFalse(engine.looksLikePromptEcho("根据已加载的 Skill，一切正常。"))

        // enableThinking 开关对思考标记的清洗与保留
        let rawWithThink = "<|channel|>thought\n先思考步骤<channel|>最终回答"
        engine.config.enableThinking = false
        let cleanedNoThink = engine.cleanOutput(rawWithThink)
        XCTAssertFalse(cleanedNoThink.contains("[[PHONECLAW_THINK]]"))
        XCTAssertFalse(cleanedNoThink.contains("[[/PHONECLAW_THINK]]"))
        XCTAssertTrue(cleanedNoThink.contains("最终回答"))

        engine.config.enableThinking = true
        let cleanedWithThink = engine.cleanOutput(rawWithThink)
        XCTAssertTrue(cleanedWithThink.contains("[[PHONECLAW_THINK]]先思考步骤[[/PHONECLAW_THINK]]"))
        XCTAssertTrue(cleanedWithThink.contains("最终回答"))

        // 安全截断归一化：裁掉 warning 前未写完的半句，保留完整前句
        engine.config.enableThinking = false
        let truncated = "第一句已经完整结束。这一句写到一半突然断\n> ⚠️ 内存不足，已提前停止输出。"
        let normalized = engine.cleanOutput(truncated)
        XCTAssertEqual(normalized, "第一句已经完整结束。\n\n> ⚠️ 内存不足，已提前停止输出。")
    }

    // MARK: - 4. 记忆裁剪 (ConversationMemoryPolicy)

    func testConversationMemoryPolicyTrimsInDeterministicPriorityAndProtectsPendingClarification() {
        let longDetail = "{\"success\": true, \"result\": \"\(String(repeating: "详情内容", count: 40))\"}"
        let longAssistant = String(repeating: "甲", count: 280)

        let history: [ChatMessage] = [
            ChatMessage(role: .user, content: "帮我查剪贴板"),
            ChatMessage(role: .skillResult, content: longDetail, skillName: "clipboard-read", skillResultKind: .toolExecution),
            ChatMessage(role: .assistant, content: longAssistant),
            ChatMessage(role: .user, content: "下一轮问题"),
            ChatMessage(role: .assistant, content: "请问你要删除哪一条？"),
        ]

        let clarifyingPolicy: (String) -> SkillHistoryPolicy? = { name in
            name == "clipboard-read"
                ? SkillHistoryPolicy(
                    keepActiveSkill: true,
                    dropCompletedToolCalls: true,
                    summarizeOldEvidence: true,
                    preservePendingClarification: true
                )
                : nil
        }

        // Step 1: 先将旧 toolExecution 压缩为摘要
        let step1 = ConversationMemoryPolicy.nextTrimmedPriorHistory(
            from: history,
            historyPolicyForSkillOrTool: clarifyingPolicy
        )
        XCTAssertEqual(step1?.count, 5)
        XCTAssertLessThan(step1?[1].content.count ?? Int.max, longDetail.count)

        // Step 2: 再次裁剪时移除已完成的旧 toolExecution
        let step2 = ConversationMemoryPolicy.nextTrimmedPriorHistory(
            from: step1!,
            historyPolicyForSkillOrTool: clarifyingPolicy
        )
        XCTAssertEqual(step2?.count, 4)
        XCTAssertFalse(step2!.contains(where: { $0.role == .skillResult }))

        // Step 3: 截断超长旧 assistant 消息至 <= 240（239 + "…"），确保后续裁剪可继续推进不死循环
        let step3 = ConversationMemoryPolicy.nextTrimmedPriorHistory(
            from: step2!,
            historyPolicyForSkillOrTool: clarifyingPolicy
        )
        XCTAssertEqual(step3?.count, 4)
        XCTAssertEqual(step3?[1].content.count, 240)
        XCTAssertTrue(step3?[1].content.hasSuffix("…") == true)

        // Step 4: 移除该旧 assistant 消息
        let step4 = ConversationMemoryPolicy.nextTrimmedPriorHistory(
            from: step3!,
            historyPolicyForSkillOrTool: clarifyingPolicy
        )
        XCTAssertEqual(step4?.count, 3)

        // Step 5: 移除最老的非受保护 user turn，留下受保护的 pending clarification 轮次
        let step5 = ConversationMemoryPolicy.nextTrimmedPriorHistory(
            from: step4!,
            historyPolicyForSkillOrTool: clarifyingPolicy
        )
        XCTAssertEqual(step5?.count, 2)
        XCTAssertEqual(step5?[0].content, "下一轮问题")
        XCTAssertEqual(step5?[1].content, "请问你要删除哪一条？")

        // Step 6: 仅剩受保护的澄清轮次（最后一个 user + 正在发问的 assistant），不能继续裁剪
        let step6 = ConversationMemoryPolicy.nextTrimmedPriorHistory(
            from: step5!,
            historyPolicyForSkillOrTool: { _ in
                SkillHistoryPolicy(
                    keepActiveSkill: true,
                    dropCompletedToolCalls: true,
                    summarizeOldEvidence: true,
                    preservePendingClarification: true
                )
            }
        )
        XCTAssertNil(step6)

        // Legacy vs Hotfix history stats
        let statsHistory = [
            ChatMessage(role: .user, content: "u1"),
            ChatMessage(role: .assistant, content: "a1"),
            ChatMessage(role: .user, content: "u2"),
        ]
        XCTAssertEqual(
            ConversationMemoryPolicy.hotfixHistoryStats(fromPlanningHistory: statsHistory, historyDepth: 4),
            ConversationMemoryPolicy.LegacyHistoryStats(messageCount: 2, characterCount: 4)
        )
        XCTAssertEqual(
            ConversationMemoryPolicy.legacyHistoryStats(from: statsHistory, historyDepth: 4),
            ConversationMemoryPolicy.LegacyHistoryStats(messageCount: 2, characterCount: 4)
        )
    }

    // MARK: - 5. 规划校验与多步工具链执行 (Planner + ToolChain)

    func testPlannerSelectionAndPlanValidationEnforceDAGAndContentSkillRules() {
        let (engine, _, _, _) = makeIsolatedEngine()

        // SkillSelection 校验：去重、上限 3、过滤非法技能
        let rawSel = """
        {"goal": "multi", "required_skills": ["calendar", "calendar", "reminders", "translate", "contacts", "unknown"]}
        """
        let parsedSel = engine.parseSkillSelection(rawSel)
        let validatedSel = parsedSel.flatMap {
            engine.validateSkillSelection($0, candidateSkillIds: ["calendar", "reminders", "translate", "contacts"])
        }
        XCTAssertEqual(validatedSel?.requiredSkills, ["calendar", "reminders", "translate"])

        // 合法两步计划（设备技能 + 内容技能 translate）
        let validPlanJSON = """
        {
          "goal": "查日程并翻译",
          "steps": [
            {"id": "s1", "skill": "calendar", "tool": "query-events", "intent": "查询今天日程", "depends_on": []},
            {"id": "s2", "skill": "translate", "tool": "ignored-for-content", "intent": "翻译成英文", "depends_on": ["s1"]}
          ]
        }
        """
        let validPlan = engine.parseExecutionPlan(validPlanJSON).flatMap {
            engine.validateExecutionPlan($0, candidateSkillIds: ["calendar", "translate"])
        }
        XCTAssertEqual(validPlan?.steps.count, 2)
        XCTAssertEqual(validPlan?.steps[0].tool, "calendar-query-events")
        XCTAssertEqual(validPlan?.steps[1].skill, "translate")

        // 非法依赖（前置步骤尚未出现）应被拒绝
        let badDepPlanJSON = """
        {
          "goal": "循环依赖",
          "steps": [
            {"id": "s1", "skill": "calendar", "tool": "calendar-query-events", "intent": "查日程", "depends_on": ["s2"]},
            {"id": "s2", "skill": "translate", "tool": "", "intent": "翻译", "depends_on": []}
          ]
        }
        """
        let badDep = engine.parseExecutionPlan(badDepPlanJSON).flatMap {
            engine.validateExecutionPlan($0, candidateSkillIds: ["calendar", "translate"])
        }
        XCTAssertNil(badDep)

        // 澄清型计划（0 步骤 + 非空 needs_clarification）放行
        let clarPlanJSON = """
        {"goal": "clarify", "steps": [], "needs_clarification": "请说明具体日期"}
        """
        let clarPlan = engine.parseExecutionPlan(clarPlanJSON).flatMap {
            engine.validateExecutionPlan($0, candidateSkillIds: ["calendar"])
        }
        XCTAssertEqual(clarPlan?.steps.isEmpty, true)
        XCTAssertEqual(clarPlan?.needsClarification, "请说明具体日期")
    }

    func testMultiStepToolChainDeduplicatesRepeatedToolExecutionAndCompletesTurn() async throws {
        let installer = InMemoryModelInstaller()
        installer.setInstalled(modelID: ModelDescriptor.gemma4E2B.id)
        let (engine, scripted, _, _) = makeIsolatedEngine(installer: installer)
        guard let scripted else { return XCTFail("Expected ScriptedInferenceService") }

        try await engine.coordinator.load(modelID: ModelDescriptor.gemma4E2B.id, backend: "cpu")

        // 注册一个确定性无副作用测试工具及其所属测试技能，记录执行次数
        let toolName = "test-echo-\(UUID().uuidString.prefix(8).lowercased())"
        let skillID = "skill-\(toolName)"
        let counterLock = NSLock()
        var executionCount = 0
        ToolRegistry.shared.register(
            RegisteredTool(
                name: toolName,
                description: "Test echo tool",
                parameters: "{\"value\":\"string\"}",
                requiredParameters: ["value"],
                execute: { args in
                    counterLock.withLock { executionCount += 1 }
                    let value = args["value"] as? String ?? ""
                    return "{\"success\": true, \"result\": \"echo:\(value)\"}"
                }
            )
        )
        defer { ToolRegistry.shared.unregister(name: toolName) }
        engine.skillRegistry.register(
            makeSkillDefinition(
                id: skillID,
                sideEffects: .undeclared,
                allowedTools: [toolName]
            )
        )

        // 脚本文本：
        // Round 1 (初始输出) 调用 list_skills
        // Round 2 模型再调用 test-echo
        // Round 3 模型重复调用 test-echo（应被同轮去重拦截，不再次执行真实工具！）
        // Round 4 模型给出最终回答
        scripted.enqueueResponse("<tool_call>{\"name\":\"\(toolName)\",\"arguments\":{\"value\":\"hello\"}}</tool_call>")
        scripted.enqueueResponse("<tool_call>{\"name\":\"\(toolName)\",\"arguments\":{\"value\":\"hello\"}}</tool_call>")
        scripted.enqueueResponse("多步工具执行完成，回显结果是 hello。")

        let userMessage = ChatMessage(role: .user, content: "帮我测试多步工具链")
        engine.messages = [userMessage]
        engine.isProcessing = true
        let txn = try XCTUnwrap(engine.coordinator.beginGenerationIfPossible())
        let turnContext = GenerationTurnContext(
            turnID: UUID(),
            sessionID: engine.sessionStore.currentSessionID,
            transactionID: txn.id,
            userMessageID: userMessage.id,
            createdAt: Date()
        )
        engine.activeTurnContext = turnContext

        await engine.executeToolChain(
            prompt: "<|turn>user\n帮我测试多步工具链<turn|>\n<|turn>model\n",
            fullText: "<tool_call>{\"name\":\"list_skills\",\"arguments\":{\"query\":\"calendar\"}}</tool_call>",
            userQuestion: "帮我测试多步工具链",
            images: [],
            sessionID: engine.sessionStore.currentSessionID,
            turnContext: turnContext
        )

        XCTAssertEqual(counterLock.withLock { executionCount }, 1, "Repeated tool call within same turn must be deduplicated without re-executing")
        XCTAssertFalse(engine.isProcessing)
        XCTAssertTrue(engine.coordinator.sessionState.canGenerate)
        XCTAssertEqual(engine.messages.last(where: { $0.role == .assistant })?.content, "多步工具执行完成，回显结果是 hello。")
    }

    func testPlannedMultiSkillChainExecutesToolStepAndContentStepEndToEnd() async throws {
        let installer = InMemoryModelInstaller()
        installer.setInstalled(modelID: ModelDescriptor.gemma4E2B.id)
        let (engine, scripted, _, _) = makeIsolatedEngine(installer: installer)
        guard let scripted else { return XCTFail("Expected ScriptedInferenceService") }

        try await engine.coordinator.load(modelID: ModelDescriptor.gemma4E2B.id, backend: "cpu")

        let toolName = "plan-fetch-\(UUID().uuidString.prefix(8).lowercased())"
        let skillID = "skill-\(toolName)"
        ToolRegistry.shared.register(
            RegisteredTool(
                name: toolName,
                description: "Fetch note for planner test",
                parameters: "{\"topic\":\"string\"}",
                requiredParameters: ["topic"],
                execute: { args in
                    let topic = args["topic"] as? String ?? ""
                    return "{\"success\": true, \"result\": \"会议主题：\(topic) 发布计划\"}"
                }
            )
        )
        defer { ToolRegistry.shared.unregister(name: toolName) }
        engine.skillRegistry.register(
            makeSkillDefinition(
                id: skillID,
                sideEffects: .undeclared,
                allowedTools: [toolName]
            )
        )

        // 1. Skill Selection 返回 [skillID, translate]
        scripted.enqueueResponse("{\"goal\":\"查内容并翻译\",\"required_skills\":[\"\(skillID)\",\"translate\"],\"needs_clarification\":null}")
        // 2. Execution Plan 返回两步 DAG（工具步骤 + translate 内容步骤）
        scripted.enqueueResponse("""
        {
          "goal": "查内容并翻译",
          "steps": [
            {"id": "s1", "skill": "\(skillID)", "tool": "\(toolName)", "intent": "查询主题内容", "depends_on": []},
            {"id": "s2", "skill": "translate", "tool": "", "intent": "翻译为英文", "depends_on": ["s1"]}
          ]
        }
        """)
        // 3. Step 1 参数提取
        scripted.enqueueResponse("{\"topic\":\"PhoneClaw\"}")
        // 4. Step 2 content skill 直接生成
        scripted.enqueueResponse("Meeting topic: PhoneClaw release plan")
        // 5. 多工具最终总结
        scripted.enqueueResponse("已查询并翻译：Meeting topic: PhoneClaw release plan")

        let userMessage = ChatMessage(role: .user, content: "查一下 PhoneClaw 会议并翻译成英文")
        engine.messages = [userMessage]
        engine.isProcessing = true
        let txn = try XCTUnwrap(engine.coordinator.beginGenerationIfPossible())
        let turnContext = GenerationTurnContext(
            turnID: UUID(),
            sessionID: engine.sessionStore.currentSessionID,
            transactionID: txn.id,
            userMessageID: userMessage.id,
            createdAt: Date()
        )
        engine.activeTurnContext = turnContext

        let handled = await engine.executePlannedSkillChainIfPossible(
            prompt: "<|turn>user\n查一下 PhoneClaw 会议并翻译成英文<turn|>\n<|turn>model\n",
            userQuestion: "查一下 PhoneClaw 会议并翻译成英文",
            images: [],
            turnContext: turnContext
        )

        XCTAssertTrue(handled)
        XCTAssertFalse(engine.isProcessing)
        XCTAssertTrue(engine.coordinator.sessionState.canGenerate)
        XCTAssertEqual(
            engine.messages.last(where: { $0.role == .assistant })?.content,
            "已查询并翻译：Meeting topic: PhoneClaw release plan"
        )
    }

    func testConversationMemoryPolicyAlwaysTerminatesWithoutInfiniteLoopOnLongAssistantMessages() {
        var current: [ChatMessage] = [
            ChatMessage(role: .user, content: "第一轮"),
            ChatMessage(role: .assistant, content: String(repeating: "长回答", count: 120)),
            ChatMessage(role: .user, content: "第二轮"),
            ChatMessage(role: .assistant, content: String(repeating: "又一个长回答", count: 100)),
            ChatMessage(role: .user, content: "第三轮"),
            ChatMessage(role: .assistant, content: "最新回答"),
        ]

        var iterations = 0
        while let next = ConversationMemoryPolicy.nextTrimmedPriorHistory(from: current) {
            iterations += 1
            XCTAssertNotEqual(
                next.map(\.content),
                current.map(\.content),
                "Memory trimming produced identical history snapshot (infinite loop regression)"
            )
            current = next
            XCTAssertLessThan(iterations, 50, "History trimming failed to converge in bounded steps")
        }
        XCTAssertGreaterThan(iterations, 0)
        XCTAssertEqual(current.last?.content, "最新回答")
    }

    // MARK: - 6. 远程模型冷启动自动重连回归测试 (EngineLifecycle)

    func testColdStartReconnectsBoundRemoteModelWithoutOverwritingToInstalledLocalModel() async throws {
        let host = "mac-cold-\(UUID().uuidString.prefix(8).lowercased()).test"
        registeredStubHosts.append(host)

        let macID = "mac-studio-cold"
        let remoteModelName = "ollama/qwen3:8b"
        let remoteModelID = "remote::\(macID)::\(remoteModelName)"
        let token = "secret-cold-token-123"

        let requestPaths = LockedBox<[String]>([])

        StubURLProtocol.register(host: host) { request in
            let path = request.url?.path ?? ""
            requestPaths.withValue { $0.append("\(request.httpMethod ?? "GET") \(path)") }
            let auth = request.value(forHTTPHeaderField: "Authorization")
            let url = request.url!

            if path == "/v1/models" {
                XCTAssertEqual(auth, "Bearer \(token)")
                let json = "{\"object\":\"list\",\"data\":[{\"id\":\"\(remoteModelName)\",\"display_name\":\"Qwen3 8B\"}]}"
                let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
                return (resp, Data(json.utf8))
            }
            if path == "/v1/model/prepare" {
                XCTAssertEqual(auth, "Bearer \(token)")
                let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
                return (resp, Data("{\"status\":\"loaded\"}".utf8))
            }
            let resp = HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!
            return (resp, Data())
        }

        // 模拟持久化状态：用户上次选中了远程模型，同时本机也已安装 Gemma 4 E2B
        UserDefaults.standard.set(remoteModelID, forKey: ModelConfig.selectedModelDefaultsKey)

        let suiteName = "ai.phoneclaw.tests.cold.\(UUID().uuidString)"
        isolatedDefaultSuites.append(suiteName)
        let bindingStore = BindingStore(
            defaults: UserDefaults(suiteName: suiteName)!,
            credentialStore: InMemoryCredentialStore()
        )
        bindingStore.save(
            MacBinding(
                macID: macID,
                name: "Mac Studio",
                secret: token,
                boundAt: Date(),
                endpoint: "http://\(host):11434"
            )
        )

        let stubSession = StubURLProtocol.makeSession()
        let lan = LANConnectionManager(bindings: bindingStore, session: stubSession)
        let remoteService = RemoteInferenceService(baseURL: nil, remoteModelName: "", authToken: nil, urlSession: stubSession)
        remoteService.endpointResolver = { [lan] modelID in await lan.resolveRemoteModel(modelID) }

        let catalog = InMemoryModelCatalog(localModels: [.gemma4E2B])
        let installer = InMemoryModelInstaller()
        installer.setInstalled(modelID: ModelDescriptor.gemma4E2B.id)

        let engine = AgentEngine(
            inference: remoteService,
            catalog: catalog,
            installer: installer,
            lan: lan
        )
        engine.setSessionPersistenceEnabled(false)

        // 触发冷启动 setup() 并等待启动异步重连任务完成
        engine.setup()
        await engine.startupTask?.value

        // 断言：未静默覆写回本地模型，远程目录已刷新，且协调器成功进入 .ready
        XCTAssertEqual(engine.config.selectedModelID, remoteModelID)
        XCTAssertEqual(UserDefaults.standard.string(forKey: ModelConfig.selectedModelDefaultsKey), remoteModelID)
        XCTAssertTrue(engine.availableModels.contains(where: { $0.id == remoteModelID }))
        XCTAssertEqual(engine.catalog.selectedModel.id, remoteModelID)
        XCTAssertEqual(engine.coordinator.sessionState, .ready(modelID: remoteModelID, backend: engine.config.preferredBackend))
        XCTAssertTrue(remoteService.isLoaded)

        let paths = requestPaths.value
        XCTAssertTrue(paths.contains("GET /v1/models"))
        XCTAssertTrue(paths.contains("POST /v1/model/prepare"))
    }

    func testColdStartPreservesBoundRemoteSelectionWhenMacIsTemporarilyOffline() async {
        let host = "mac-offline-\(UUID().uuidString.prefix(8).lowercased()).test"
        registeredStubHosts.append(host)

        let macID = "mac-offline"
        let remoteModelID = "remote::\(macID)::ollama/qwen3:8b"

        StubURLProtocol.register(host: host) { _ in
            throw URLError(.cannotConnectToHost)
        }

        UserDefaults.standard.set(remoteModelID, forKey: ModelConfig.selectedModelDefaultsKey)

        let suiteName = "ai.phoneclaw.tests.offline.\(UUID().uuidString)"
        isolatedDefaultSuites.append(suiteName)
        let bindingStore = BindingStore(
            defaults: UserDefaults(suiteName: suiteName)!,
            credentialStore: InMemoryCredentialStore()
        )
        bindingStore.save(
            MacBinding(
                macID: macID,
                name: "Offline Mac",
                secret: "tok-offline",
                boundAt: Date(),
                endpoint: "http://\(host):11434"
            )
        )

        let stubSession = StubURLProtocol.makeSession()
        let lan = LANConnectionManager(bindings: bindingStore, session: stubSession)
        let installer = InMemoryModelInstaller()
        installer.setInstalled(modelID: ModelDescriptor.gemma4E2B.id)
        let (engine, scripted, _, _) = makeIsolatedEngine(installer: installer, lan: lan)

        engine.setup()
        await engine.startupTask?.value

        // 即使本地模型已安装，Mac 暂时离线时也绝不得静默覆写用户的远程模型偏好，且不得偷加载本地模型
        XCTAssertEqual(engine.config.selectedModelID, remoteModelID)
        XCTAssertEqual(UserDefaults.standard.string(forKey: ModelConfig.selectedModelDefaultsKey), remoteModelID)
        XCTAssertEqual(scripted?.loadedModelIDs ?? [], [])
    }

    func testColdStartFallsBackToInstalledLocalModelWhenRemoteMacWasUnbound() async {
        let unboundRemoteID = "remote::mac-removed::ollama/qwen3:8b"
        UserDefaults.standard.set(unboundRemoteID, forKey: ModelConfig.selectedModelDefaultsKey)

        let installer = InMemoryModelInstaller()
        installer.setInstalled(modelID: ModelDescriptor.gemma4E2B.id)
        let (engine, scripted, _, _) = makeIsolatedEngine(installer: installer)

        engine.setup()
        await engine.startupTask?.value

        // 已解除配对的 Mac 绑定不存在，冷启动应合理回退到已安装的本地模型并加载
        XCTAssertEqual(engine.config.selectedModelID, ModelDescriptor.gemma4E2B.id)
        XCTAssertEqual(UserDefaults.standard.string(forKey: ModelConfig.selectedModelDefaultsKey), ModelDescriptor.gemma4E2B.id)
        XCTAssertEqual(scripted?.loadedModelIDs, [ModelDescriptor.gemma4E2B.id])
        XCTAssertEqual(engine.coordinator.sessionState, .ready(modelID: ModelDescriptor.gemma4E2B.id, backend: engine.config.preferredBackend))
    }

    func testColdStartMultiMacPartialOfflinePreservesSelectedOfflineMacWithoutSwitchingToOtherMac() async {
        let hostA = "mac-a-off-\(UUID().uuidString.prefix(8).lowercased()).test"
        let hostB = "mac-b-on-\(UUID().uuidString.prefix(8).lowercased()).test"
        registeredStubHosts.append(contentsOf: [hostA, hostB])

        let selectedRemoteID = "remote::mac-a::ollama/qwen3:8b"
        let macBModelID = "remote::mac-b::ollama/llama3:latest"

        StubURLProtocol.register(host: hostA) { _ in
            throw URLError(.cannotConnectToHost)
        }
        StubURLProtocol.register(host: hostB) { request in
            let url = request.url!
            if url.path == "/v1/models" {
                let json = "{\"object\":\"list\",\"data\":[{\"id\":\"ollama/llama3:latest\",\"display_name\":\"Llama 3\"}]}"
                let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
                return (resp, Data(json.utf8))
            }
            let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
            return (resp, Data("{\"status\":\"loaded\"}".utf8))
        }

        UserDefaults.standard.set(selectedRemoteID, forKey: ModelConfig.selectedModelDefaultsKey)

        let suiteName = "ai.phoneclaw.tests.multimac.\(UUID().uuidString)"
        isolatedDefaultSuites.append(suiteName)
        let bindingStore = BindingStore(
            defaults: UserDefaults(suiteName: suiteName)!,
            credentialStore: InMemoryCredentialStore()
        )
        bindingStore.save(MacBinding(macID: "mac-a", name: "Mac A", secret: "tok-a", boundAt: Date(), endpoint: "http://\(hostA):11434"))
        bindingStore.save(MacBinding(macID: "mac-b", name: "Mac B", secret: "tok-b", boundAt: Date(), endpoint: "http://\(hostB):11434"))

        let lan = LANConnectionManager(bindings: bindingStore, session: StubURLProtocol.makeSession())
        let (engine, scripted, _, _) = makeIsolatedEngine(lan: lan)

        engine.setup()
        await engine.startupTask?.value

        // Mac B 的模型应正常进入可用目录，但绝不能静默覆写仍处于绑定态的离线 Mac A 偏好
        XCTAssertTrue(engine.availableModels.contains(where: { $0.id == macBModelID }))
        XCTAssertEqual(engine.config.selectedModelID, selectedRemoteID)
        XCTAssertEqual(UserDefaults.standard.string(forKey: ModelConfig.selectedModelDefaultsKey), selectedRemoteID)
        XCTAssertEqual(scripted?.loadedModelIDs ?? [], [])
    }

    func testColdStartWithUnboundSelectedRemoteStillRefreshesOtherBoundMacWhenNoLocalModelInstalled() async {
        let hostB = "mac-b-fallback-\(UUID().uuidString.prefix(8).lowercased()).test"
        registeredStubHosts.append(hostB)

        let unboundModelID = "remote::mac-removed::ollama/qwen3:8b"
        let macBModelID = "remote::mac-b::ollama/gemma3:12b"

        StubURLProtocol.register(host: hostB) { request in
            let url = request.url!
            let json = "{\"object\":\"list\",\"data\":[{\"id\":\"ollama/gemma3:12b\",\"display_name\":\"Gemma 3 12B\"}]}"
            let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
            return (resp, Data(json.utf8))
        }

        UserDefaults.standard.set(unboundModelID, forKey: ModelConfig.selectedModelDefaultsKey)

        let suiteName = "ai.phoneclaw.tests.unbound-other.\(UUID().uuidString)"
        isolatedDefaultSuites.append(suiteName)
        let bindingStore = BindingStore(
            defaults: UserDefaults(suiteName: suiteName)!,
            credentialStore: InMemoryCredentialStore()
        )
        bindingStore.save(MacBinding(macID: "mac-b", name: "Mac B", secret: "tok-b", boundAt: Date(), endpoint: "http://\(hostB):11434"))

        let lan = LANConnectionManager(bindings: bindingStore, session: StubURLProtocol.makeSession())
        // 故意不安装任何本地模型
        let (engine, _, _, _) = makeIsolatedEngine(installer: InMemoryModelInstaller(), lan: lan)

        engine.setup()
        await engine.startupTask?.value

        // 虽然原选中 Mac 已解绑且无本地模型，但另一台已绑定 Mac B 的远程目录仍必须在冷启动时刷新并自动接管
        XCTAssertTrue(engine.availableModels.contains(where: { $0.id == macBModelID }))
        XCTAssertEqual(engine.config.selectedModelID, macBModelID)
        XCTAssertEqual(engine.catalog.selectedModel.id, macBModelID)
    }

    func testColdStartRemoteReconnectRespectsUserManualModelSwitchDuringRefresh() async {
        let host = "mac-race-\(UUID().uuidString.prefix(8).lowercased()).test"
        registeredStubHosts.append(host)

        let remoteModelID = "remote::mac-race::ollama/qwen3:8b"
        let enteredRefresh = DispatchSemaphore(value: 0)
        let allowRefreshFinish = DispatchSemaphore(value: 0)

        StubURLProtocol.register(host: host) { request in
            let url = request.url!
            enteredRefresh.signal()
            _ = allowRefreshFinish.wait(timeout: .now() + 3)
            let json = "{\"object\":\"list\",\"data\":[{\"id\":\"ollama/qwen3:8b\",\"display_name\":\"Qwen3 8B\"}]}"
            let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
            return (resp, Data(json.utf8))
        }

        UserDefaults.standard.set(remoteModelID, forKey: ModelConfig.selectedModelDefaultsKey)

        let suiteName = "ai.phoneclaw.tests.race.\(UUID().uuidString)"
        isolatedDefaultSuites.append(suiteName)
        let bindingStore = BindingStore(
            defaults: UserDefaults(suiteName: suiteName)!,
            credentialStore: InMemoryCredentialStore()
        )
        bindingStore.save(MacBinding(macID: "mac-race", name: "Race Mac", secret: "tok-race", boundAt: Date(), endpoint: "http://\(host):11434"))

        let lan = LANConnectionManager(bindings: bindingStore, session: StubURLProtocol.makeSession())
        let installer = InMemoryModelInstaller()
        installer.setInstalled(modelID: ModelDescriptor.gemma4E2B.id)
        let (engine, scripted, _, _) = makeIsolatedEngine(installer: installer, lan: lan)

        engine.setup()
        // 等待冷启动远程刷新进入网络请求
        let gotRequest = await Task.detached {
            enteredRefresh.wait(timeout: .now() + 2) == .success
        }.value
        XCTAssertTrue(gotRequest)

        // 在刷新在途期间，用户主动切换到本地模型
        engine.config.selectedModelID = ModelDescriptor.gemma4E2B.id
        _ = engine.applyModelSelection()
        allowRefreshFinish.signal()

        await engine.startupTask?.value

        // 远程重连任务完成时必须检测到用户已切换模型，严禁抢占或加载旧远程模型
        XCTAssertEqual(engine.config.selectedModelID, ModelDescriptor.gemma4E2B.id)
        XCTAssertFalse(scripted?.loadedModelIDs.contains(remoteModelID) == true)
    }

    func testLiveLandColdStartRemoteReconnectAndOfflineUnavailableHandling() async throws {
        let host = "mac-liveland-\(UUID().uuidString.prefix(8).lowercased()).test"
        registeredStubHosts.append(host)

        let remoteModelID = "remote::mac-ll::ollama/qwen3:8b"
        let isOnline = LockedBox(false)

        StubURLProtocol.register(host: host) { request in
            guard isOnline.value else {
                throw URLError(.cannotConnectToHost)
            }
            let url = request.url!
            let json = "{\"object\":\"list\",\"data\":[{\"id\":\"ollama/qwen3:8b\",\"display_name\":\"Qwen3 8B\"}]}"
            let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
            return (resp, Data(json.utf8))
        }

        UserDefaults.standard.set(remoteModelID, forKey: ModelConfig.selectedModelDefaultsKey)

        let suiteName = "ai.phoneclaw.tests.liveland.\(UUID().uuidString)"
        isolatedDefaultSuites.append(suiteName)
        let bindingStore = BindingStore(
            defaults: UserDefaults(suiteName: suiteName)!,
            credentialStore: InMemoryCredentialStore()
        )
        bindingStore.save(MacBinding(macID: "mac-ll", name: "LiveLand Mac", secret: "tok-ll", boundAt: Date(), endpoint: "http://\(host):11434"))

        let lan = LANConnectionManager(bindings: bindingStore, session: StubURLProtocol.makeSession())
        let (engine, scripted, _, _) = makeIsolatedEngine(lan: lan)
        guard let scripted else { return XCTFail("Expected ScriptedInferenceService") }

        // 1) Mac 离线时直接返回明确提示，不误触发 coordinator.load
        let offlineMessages = await engine.processLiveLandCommand("你好")
        XCTAssertEqual(offlineMessages.count, 1)
        XCTAssertEqual(offlineMessages[0].role, .system)
        XCTAssertTrue(offlineMessages[0].content.contains("远程 Mac 模型不可用"))
        XCTAssertEqual(scripted.loadedModelIDs, [])

        // 2) Mac 恢复在线后，LiveLand 冷启动自动刷新远程目录、加载远程模型并完成回复
        isOnline.value = true
        scripted.generateHandler = { [weak scripted] _ in
            let isProbe = (scripted?.maxOutputTokens ?? 2048) <= 32
            let reply = isProbe ? "none" : "远程 LiveLand 已就绪。"
            return AsyncThrowingStream { continuation in
                continuation.yield(reply)
                continuation.finish()
            }
        }
        let onlineMessages = await engine.processLiveLandCommand("你好")
        XCTAssertEqual(scripted.loadedModelIDs, [remoteModelID])
        XCTAssertEqual(engine.coordinator.sessionState, .ready(modelID: remoteModelID, backend: engine.config.preferredBackend))
        XCTAssertTrue(onlineMessages.contains(where: { $0.role == .assistant && $0.content.contains("远程 LiveLand 已就绪") }))
    }

    func testBackendDispatcherSyncsLiteRTCatalogLoadedModelOnRemoteColdStart() async throws {
        let host = "mac-dispatcher-\(UUID().uuidString.prefix(8).lowercased()).test"
        registeredStubHosts.append(host)

        let remoteModelName = "ollama/qwen3:8b"
        let remoteModelID = "remote::mac-disp::\(remoteModelName)"

        StubURLProtocol.register(host: host) { request in
            let url = request.url!
            if url.path == "/v1/models" {
                let json = "{\"object\":\"list\",\"data\":[{\"id\":\"\(remoteModelName)\",\"display_name\":\"Qwen3 8B\"}]}"
                let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
                return (resp, Data(json.utf8))
            }
            if url.path == "/v1/model/prepare" {
                let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
                return (resp, Data("{\"status\":\"loaded\"}".utf8))
            }
            let resp = HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!
            return (resp, Data())
        }

        UserDefaults.standard.set(remoteModelID, forKey: ModelConfig.selectedModelDefaultsKey)

        let suiteName = "ai.phoneclaw.tests.disp.\(UUID().uuidString)"
        isolatedDefaultSuites.append(suiteName)
        let bindingStore = BindingStore(
            defaults: UserDefaults(suiteName: suiteName)!,
            credentialStore: InMemoryCredentialStore()
        )
        bindingStore.save(MacBinding(macID: "mac-disp", name: "Disp Mac", secret: "tok-disp", boundAt: Date(), endpoint: "http://\(host):11434"))

        let stubSession = StubURLProtocol.makeSession()
        let lan = LANConnectionManager(bindings: bindingStore, session: stubSession)
        let catalog = LiteRTCatalog()
        let installer = InMemoryModelInstaller()
        let remote = RemoteInferenceService(baseURL: nil, remoteModelName: "", authToken: nil, urlSession: stubSession)
        remote.endpointResolver = { [lan] modelID in await lan.resolveRemoteModel(modelID) }
        let dispatcher = BackendDispatcher(
            liteRT: LiteRTBackend(modelPathResolver: { _ in nil }),
            miniCPMV: MiniCPMVBackend(bundleResolver: { _ in nil }),
            remote: remote,
            foundationModels: nil,
            catalog: catalog,
            modelLookup: { id in catalog.availableModels.first(where: { $0.id == id }) }
        )

        let engine = AgentEngine(
            inference: dispatcher,
            catalog: catalog,
            installer: installer,
            lan: lan
        )
        engine.setSessionPersistenceEnabled(false)

        engine.setup()
        await engine.startupTask?.value

        XCTAssertEqual(catalog.loadedModel?.id, remoteModelID)
        XCTAssertEqual(catalog.selectedModel.id, remoteModelID)
        XCTAssertEqual(engine.coordinator.sessionState, .ready(modelID: remoteModelID, backend: engine.config.preferredBackend))

        _ = await engine.coordinator.unload()
        XCTAssertNil(catalog.loadedModel)
    }

    // MARK: - Private Factory

    private func makeSkillDefinition(
        id: String,
        sideEffects: SkillSideEffectPolicy,
        allowedTools: [String]? = nil
    ) -> SkillDefinition {
        let parsed = ParsedSkillMetadata(
            id: id,
            name: id,
            localizedNameZh: id,
            description: "test",
            version: "1.0.0",
            icon: "wrench",
            disabled: false,
            type: .device,
            activationMode: .prompt,
            history: .defaultPolicy(for: .device),
            sideEffects: sideEffects,
            requiresTimeAnchor: false,
            triggers: [],
            allowedTools: allowedTools ?? Array(sideEffects.tools.keys),
            examples: [],
            chipPrompt: nil,
            chipLabel: nil
        )
        return SkillDefinition(
            id: id,
            filePath: URL(fileURLWithPath: "/tmp/\(id)/SKILL.md"),
            metadata: SkillMetadata(from: parsed),
            body: "instructions",
            isEnabled: true
        )
    }
}
