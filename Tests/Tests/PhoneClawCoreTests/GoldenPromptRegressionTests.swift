import Foundation
import XCTest
@testable import PhoneClawCore

final class GoldenPromptRegressionTests: XCTestCase {

    private struct GoldenFixtureFile: Decodable {
        let cases: [GoldenCase]
    }

    private struct GoldenCase: Decodable {
        let id: String
        let category: String
        let shape: String
        let sessionGroup: String
        let sessionResetReason: String
        let prompt: String
        let systemPrompt: String?

        enum CodingKeys: String, CodingKey {
            case id
            case category
            case shape
            case sessionGroup = "session_group"
            case sessionResetReason = "session_reset_reason"
            case prompt
            case systemPrompt = "system_prompt"
        }
    }

    private static let fixedTimeAnchor = "2026-04-21 星期二 13:00"

    private var repoRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // PhoneClawCoreTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // Tests package root
            .deletingLastPathComponent() // Repo root
    }

    private func makeRenderer() -> PromptCoreRenderer {
        PromptCoreRenderer(
            locale: .zhHans,
            timeAnchorProvider: { Self.fixedTimeAnchor }
        )
    }

    private func loadGoldenFixture() throws -> GoldenFixtureFile {
        let url = try XCTUnwrap(
            Bundle.module.url(forResource: "golden_prompts", withExtension: "json")
                ?? Bundle.module.url(forResource: "golden_prompts", withExtension: "json", subdirectory: "fixtures")
        )
        let data = try Data(contentsOf: url)
        return try JSONDecoder().decode(GoldenFixtureFile.self, from: data)
    }

    private func loadPreloadedSkill(
        id: String,
        displayName: String,
        typeOverride: SkillType? = nil
    ) throws -> PromptPreloadedSkill {
        let skillURL = repoRoot
            .appendingPathComponent("Skills")
            .appendingPathComponent("Library")
            .appendingPathComponent(id)
            .appendingPathComponent("SKILL.md")
        let markdown = try String(contentsOf: skillURL, encoding: .utf8)
        let parsed = try XCTUnwrap(SkillMarkdownParser.parse(id: id, content: markdown))
        return PromptPreloadedSkill(
            id: id,
            displayName: displayName,
            type: typeOverride ?? parsed.metadata.type,
            activationMode: parsed.metadata.activationMode,
            body: parsed.body,
            allowedTools: parsed.metadata.allowedTools,
            compactSchema: parsed.body
        )
    }

    private func makeFourTurnHistory() -> [PromptMessageRecord] {
        (1...4).flatMap { index in
            [
                PromptMessageRecord(role: .user, content: "第\(index)轮用户问题"),
                PromptMessageRecord(role: .assistant, content: "第\(index)轮助手回复")
            ]
        }
    }

    func testGoldenPromptsMatchByteForByteAcrossAll20Cases() throws {
        let fixture = try loadGoldenFixture()
        XCTAssertEqual(fixture.cases.count, 20, "golden_prompts.json 必须包含完整 20 个黄金回归用例")

        let renderer = makeRenderer()
        let agentSystemPrompt = PromptLocale.zhHans.defaultSystemPromptAgent
        let calendarSkill = try loadPreloadedSkill(id: "calendar", displayName: "Calendar")
        let remindersSkill = try loadPreloadedSkill(id: "reminders", displayName: "Reminders")
        let healthSkill = try loadPreloadedSkill(id: "health", displayName: "Health")
        let translateSnapshotBody = """
        # 专业翻译

        直接输出译文, 不加前缀、不解释过程、不列备选。

        ## 识别源文本

        1. 用户消息里有引号或冒号后的内容 → 取该段
        2. 用户用了"这段 / 刚才那段 / 上面 / 前面"等指代词 → 取对话历史中最近一条 assistant 消息的正文 (跳过 ⚠️ 警告行和"好的"之类单句确认)
        3. 以上都没有 → 才允许追问 "请提供需要翻译的文本"

        ## 识别目标语言

        - 用户明示 (如 "译成英文") → 按用户要求
        - 用户问 "是什么意思" → 默认译成中文
        - 源文本是中文且未指定 → 默认译成英文

        ## 翻译准则

        **信达雅**: 忠实原意 + 符合目标语言语法习惯 + 匹配原文语域 (正式/口语/文学/技术)。

        具体:
        - 成语用等效表达, 不字面直译 ("画蛇添足" → "gild the lily")
        - 中译英要补全省略的主语, 英译中按中文习惯省略
        - 日韩 → 中/英 调整 SOV→SVO 语序
        - 标点用目标语言体系 (中文全角, 英文半角)
        - 专有名词 (人名/地名/品牌) 保留或用公认译法

        ## 输出

        只输出译文文本本身。源文本歧义且需要上下文澄清时, 先给最可能译文, 下一段简短补一句"另一种可能是 ..."。
        """
        let translateSkillAsFixtureInput = PromptPreloadedSkill(
            id: "translate",
            displayName: "Translate",
            type: .device,
            activationMode: .prompt,
            body: translateSnapshotBody,
            allowedTools: [],
            compactSchema: translateSnapshotBody
        )
        let fourTurnHistory = makeFourTurnHistory()

        for testCase in fixture.cases {
            let actualPrompt: String
            switch testCase.id {
            case "light_full_basic":
                actualPrompt = renderer.buildLightweightTextPrompt(
                    userMessage: "你好",
                    systemPrompt: agentSystemPrompt
                )

            case "light_delta_followup":
                actualPrompt = PromptCoreRenderer.buildDeltaTurnPrompt(
                    userMessage: "继续说下去"
                )

            case "agent_calendar_create":
                actualPrompt = renderer.build(
                    userMessage: "帮我创建一个明天下午两点的产品评审会议",
                    tools: [],
                    systemPrompt: agentSystemPrompt,
                    preloadedSkills: [calendarSkill]
                )

            case "agent_reminders_create":
                actualPrompt = renderer.build(
                    userMessage: "提醒我今晚八点发文件",
                    tools: [],
                    systemPrompt: agentSystemPrompt,
                    preloadedSkills: [remindersSkill]
                )

            case "agent_contacts_lookup":
                actualPrompt = renderer.buildLightweightTextPrompt(
                    userMessage: "帮我查一下王总的电话",
                    systemPrompt: agentSystemPrompt
                )

            case "agent_health_steps":
                actualPrompt = renderer.build(
                    userMessage: "今天走了多少步",
                    tools: [],
                    systemPrompt: agentSystemPrompt,
                    preloadedSkills: [healthSkill]
                )

            case "tool_followup_calendar":
                actualPrompt = renderer.buildToolAnswerPrompt(
                    originalPrompt: "",
                    toolName: "calendar-create-event",
                    toolResultSummary: "已成功创建“产品评审会议”，开始时间为 2026-04-22T14:00:00+08:00。",
                    userQuestion: "帮我创建一个明天下午两点的产品评审会议"
                )

            case "thinking_light_analysis":
                actualPrompt = renderer.buildLightweightTextPrompt(
                    userMessage: "分析一下本地 AI Agent 为什么容易出现状态漂移",
                    systemPrompt: agentSystemPrompt,
                    enableThinking: true
                )

            case "multimodal_first":
                actualPrompt = "看看这张图"

            case "text_after_multimodal":
                actualPrompt = renderer.buildLightweightTextPrompt(
                    userMessage: "继续用一句话总结刚才那张图",
                    history: [
                        PromptMessageRecord(role: .user, content: "看看这张图"),
                        PromptMessageRecord(role: .assistant, content: "这是一张示意图。")
                    ],
                    systemPrompt: agentSystemPrompt,
                    historyDepth: 4
                )

            case "multimodal_second":
                actualPrompt = "再看看另一张图"

            case "live_basic":
                let liveSystem = PromptCoreRenderer.buildLiveVoiceSystemPrompt(config: .zhCNData)
                XCTAssertEqual(liveSystem, testCase.systemPrompt, "live_basic system_prompt 不一致")
                actualPrompt = PromptCoreRenderer.buildLiveVoiceUserPrompt(
                    userTranscript: "你是谁",
                    config: .zhCNData,
                    hasVision: false
                )

            case "retry_light_full":
                actualPrompt = renderer.buildLightweightTextPrompt(
                    userMessage: "请重新回答上一题",
                    systemPrompt: agentSystemPrompt
                )

            case "long_session_light":
                actualPrompt = renderer.buildLightweightTextPrompt(
                    userMessage: "基于上面的对话，帮我再压缩成一句话",
                    history: fourTurnHistory,
                    systemPrompt: agentSystemPrompt,
                    historyDepth: 8
                )

            case "long_session_agent":
                actualPrompt = renderer.build(
                    userMessage: "把刚才那个会议改到明天下午三点",
                    tools: [],
                    history: fourTurnHistory,
                    systemPrompt: agentSystemPrompt,
                    historyDepth: 8,
                    preloadedSkills: [calendarSkill]
                )

            case "trim_candidate_one":
                actualPrompt = renderer.buildLightweightTextPrompt(
                    userMessage: String(repeating: "苹果", count: 199),
                    systemPrompt: agentSystemPrompt
                )

            case "trim_candidate_two":
                actualPrompt = renderer.buildLightweightTextPrompt(
                    userMessage: String(repeating: "苹果", count: 350),
                    systemPrompt: agentSystemPrompt
                )

            case "hard_reject_candidate":
                actualPrompt = renderer.buildLightweightTextPrompt(
                    userMessage: String(repeating: "苹果", count: 949),
                    systemPrompt: agentSystemPrompt
                )

            case "agent_translate_content":
                actualPrompt = renderer.build(
                    userMessage: "把这段话翻译成英文：今天下午开会",
                    tools: [],
                    systemPrompt: agentSystemPrompt,
                    preloadedSkills: [calendarSkill, translateSkillAsFixtureInput]
                )

            case "planner_candidate_light_full":
                actualPrompt = renderer.build(
                    userMessage: "帮我查王总电话，然后提醒我晚上发给产品组",
                    tools: [],
                    systemPrompt: agentSystemPrompt,
                    preloadedSkills: [remindersSkill]
                )

            default:
                XCTFail("未映射的黄金回归用例 ID: \(testCase.id)")
                continue
            }

            XCTAssertEqual(
                actualPrompt,
                testCase.prompt,
                "黄金提示词回归用例 \(testCase.id) 渲染产物与 golden_prompts.json 不一致"
            )
        }
    }

    func testTimeAnchorProviderInjectsDeterministicTimestamp() {
        let renderer = makeRenderer()
        let block = renderer.currentTimeAnchorBlock()
        XCTAssertTrue(block.contains(Self.fixedTimeAnchor))
        XCTAssertTrue(PromptLocale.containsTimeAnchor(block))
    }
}
