import Foundation
import XCTest
@testable import PhoneClawCore

final class ContextFollowUpContractTests: XCTestCase {

    private func makeRenderer(locale: PromptLocale = .zhHans) -> PromptCoreRenderer {
        PromptCoreRenderer(
            locale: locale,
            timeAnchorProvider: { "2026-04-21 星期二 13:00" }
        )
    }

    func testRecentContextArtifactKindsFieldsAndCodableRoundTrip() throws {
        let messageID = UUID()
        let artifactID = UUID()
        let createdAt = Date(timeIntervalSince1970: 1_780_000_000)

        XCTAssertEqual(RecentContextArtifactKind.assistantAnswer.rawValue, "assistant_answer")
        XCTAssertEqual(RecentContextArtifactKind.toolResult.rawValue, "tool_result")
        XCTAssertEqual(RecentContextArtifactKind.imageAnswer.rawValue, "image_answer")
        XCTAssertEqual(RecentContextArtifactKind.generatedContent.rawValue, "generated_content")

        let artifact = RecentContextArtifact(
            id: artifactID,
            kind: .toolResult,
            skillId: "web-search",
            skillDisplayName: "联网搜索",
            toolName: "web-search",
            visibleAnswer: "今天北京最高温 24°C，来源 https://example.com/weather",
            summary: "北京今日天气摘要",
            detail: "详细气象数据",
            supportsRefresh: true,
            sourceMessageID: messageID,
            createdAt: createdAt
        )

        XCTAssertEqual(artifact.sourceMessageID, messageID)
        XCTAssertTrue(artifact.supportsRefresh)
        XCTAssertEqual(artifact.createdAt, createdAt)
        XCTAssertEqual(artifact.resolvedSourceName(language: .zhHans), "联网搜索")
        XCTAssertEqual(artifact.promptSummary, "今天北京最高温 24°C，来源 https://example.com/weather")
        XCTAssertEqual(artifact.classifierSummary, "北京今日天气摘要")

        // 当 visibleAnswer 与 summary 均为空时退回 detail
        let fallbackArtifact = RecentContextArtifact(
            id: artifactID,
            kind: .imageAnswer,
            skillId: nil,
            skillDisplayName: nil,
            toolName: nil,
            visibleAnswer: nil,
            summary: "   ",
            detail: "图片中是一只橘猫",
            supportsRefresh: false
        )
        XCTAssertEqual(fallbackArtifact.sourceMessageID, artifactID)
        XCTAssertEqual(fallbackArtifact.promptSummary, "图片中是一只橘猫")
        XCTAssertEqual(fallbackArtifact.classifierSummary, "图片中是一只橘猫")
        XCTAssertEqual(fallbackArtifact.resolvedSourceName(language: .zhHans), "上一轮图片回答")

        let data = try JSONEncoder().encode(artifact)
        let decoded = try JSONDecoder().decode(RecentContextArtifact.self, from: data)
        XCTAssertEqual(decoded, artifact)
    }

    func testDialogueActPermissionsAndDecisionJSONParsing() {
        XCTAssertEqual(DialogueAct.elaborateLastResult.rawValue, "elaborate_last_result")
        XCTAssertEqual(DialogueAct.transformLastResult.rawValue, "transform_last_result")
        XCTAssertFalse(DialogueAct.elaborateLastResult.allowsToolExecution)
        XCTAssertFalse(DialogueAct.transformLastResult.allowsToolExecution)
        XCTAssertTrue(DialogueAct.newTask.allowsToolExecution)
        XCTAssertTrue(DialogueAct.refreshResult.allowsToolExecution)

        let fencedJSON = """
        ```json
        {
          "act": "transform-last-result",
          "target": "previous_result",
          "should_execute_tool": false,
          "confidence": 0.94
        }
        ```
        """
        let decision = DialogueActDecision.parse(fromJSONString: fencedJSON)
        XCTAssertEqual(decision?.act, .transformLastResult)
        XCTAssertEqual(decision?.shouldExecuteTool, false)
        XCTAssertEqual(decision?.targetPreviousResult, true)
        XCTAssertEqual(decision?.confidence ?? 0, 0.94, accuracy: 0.001)
        XCTAssertTrue(decision?.blocksToolExecution ?? false)

        let newTaskJSON = #"{"act": "new_task", "target": "new", "should_execute_tool": true, "confidence": 0.88}"#
        let newTask = DialogueActDecision.parse(fromJSONString: newTaskJSON)
        XCTAssertEqual(newTask?.act, .newTask)
        XCTAssertEqual(newTask?.blocksToolExecution, false)

        // 即使分类器标了 new_task，但目标指向 previous_result 且不允许工具时也应当阻断
        let guardedDecision = DialogueActDecision(
            act: .newTask,
            shouldExecuteTool: false,
            targetPreviousResult: true,
            confidence: 0.7
        )
        XCTAssertTrue(guardedDecision.blocksToolExecution)
    }

    func testDialogueActPromptExposesContextOperationsAndRules() {
        let renderer = makeRenderer(locale: .zhHans)
        let prompt = renderer.buildDialogueActPrompt(
            userQuestion: "帮我把刚才的结果整理成表格",
            previousContextKind: RecentContextArtifactKind.toolResult.rawValue,
            previousSourceName: "联网搜索",
            previousToolName: "web-search",
            previousResultSummary: "今天发布的几款模型对比"
        )

        XCTAssertTrue(prompt.contains("- elaborate_last_result:"))
        XCTAssertTrue(prompt.contains("- transform_last_result:"))
        XCTAssertTrue(prompt.contains("should_execute_tool 必须是 false"))
        XCTAssertTrue(prompt.contains("提供了新的待处理正文"))
        XCTAssertTrue(prompt.contains("act 必须是 new_task"))
        XCTAssertTrue(prompt.contains("帮我把刚才的结果整理成表格"))
        XCTAssertTrue(prompt.contains("web-search"))
    }

    func testPreviousContextReplyPromptForbidsToolsPreservesVisibleAnswerAndHonorsThinking() {
        let renderer = makeRenderer(locale: .zhHans)
        let visibleAnswer = "第一条结论；来源：https://example.org/report"

        let standardPrompt = renderer.buildPreviousContextArtifactReplyPrompt(
            userQuestion: "帮我结构化整理要点",
            dialogueAct: DialogueAct.transformLastResult.rawValue,
            contextKind: RecentContextArtifactKind.toolResult.rawValue,
            previousSourceName: "联网搜索",
            previousToolName: "web-search",
            previousVisibleAnswer: visibleAnswer,
            previousResultSummary: "摘要内容",
            previousResultDetail: "明细内容",
            enableThinking: false
        )

        XCTAssertFalse(standardPrompt.contains("<|think|>"))
        XCTAssertFalse(standardPrompt.contains(PromptLocale.zhHans.thinkingLanguageInstruction))
        XCTAssertTrue(standardPrompt.contains("不要调用工具"))
        XCTAssertTrue(standardPrompt.contains("不要输出 `<tool_call>`"))
        XCTAssertTrue(standardPrompt.contains("上一轮展示给用户的回答:"))
        XCTAssertTrue(standardPrompt.contains(visibleAnswer))
        XCTAssertTrue(standardPrompt.contains("整理时保留相关来源"))
        XCTAssertTrue(standardPrompt.contains("只要下面提供了上一轮内容"))

        let thinkingPrompt = renderer.buildPreviousContextArtifactReplyPrompt(
            userQuestion: "进一步展开解释原因",
            dialogueAct: DialogueAct.elaborateLastResult.rawValue,
            contextKind: RecentContextArtifactKind.assistantAnswer.rawValue,
            previousSourceName: "上轮回答",
            previousToolName: nil,
            previousVisibleAnswer: visibleAnswer,
            previousResultSummary: "摘要内容",
            previousResultDetail: "明细内容",
            enableThinking: true
        )

        XCTAssertTrue(thinkingPrompt.hasPrefix("<|turn>system\n<|think|>\(PromptLocale.zhHans.defaultSystemPromptShort)"))
        XCTAssertTrue(thinkingPrompt.contains(PromptLocale.zhHans.thinkingLanguageInstruction))

        // 验证历史消息中的思考标记会被正确剥离
        let rawAssistantReply = "[[PHONECLAW_THINK]]内部思考步骤[[/PHONECLAW_THINK]]  最终回答正文  "
        XCTAssertEqual(PromptCoreRenderer.sanitizedAssistantHistoryContent(rawAssistantReply), "最终回答正文")
    }

    func testFollowUpSuggestionsCarryTargetItemIDAndContextAct() throws {
        let targetID = UUID()
        let suggestion = FollowUpSuggestionContract(
            id: "ctx-transform-\(targetID.uuidString)",
            title: "帮我结构化",
            prompt: "请把上面内容整理成结构化要点",
            contextAct: .transformLastResult,
            targetItemID: targetID
        )

        let data = try JSONEncoder().encode(suggestion)
        let decoded = try JSONDecoder().decode(FollowUpSuggestionContract.self, from: data)
        XCTAssertEqual(decoded.contextAct, .transformLastResult)
        XCTAssertEqual(decoded.targetItemID, targetID)
        XCTAssertEqual(decoded.title, "帮我结构化")
        XCTAssertTrue(decoded.targetItemID == targetID)
        XCTAssertFalse(decoded.targetItemID == UUID())
    }
}
