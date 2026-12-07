import Foundation
import XCTest
@testable import PhoneClawCore

final class SkillMarkdownParserTests: XCTestCase {

    func testParseFullSkillMarkdownWithBuiltInLightweightYAMLParser() {
        let markdown = """
        ---\r
        name: "Calendar & Events"\r
        name-zh: "日历"\r
        description: "Manage: local events # not a comment" # trailing comment\r
        version: "2.1.0"\r
        icon: calendar\r
        disabled: false\r
        type: device\r
        requires-time-anchor: true\r
        chip_prompt: "  看看今天日程  "\r
        chip_label: " 今日日程 "\r
        activation:\r
          mode: instructions\r
        history:\r
          keep_active_skill: false\r
          drop-completed-tool-calls: "no"\r
          summarize_old_evidence: "1"\r
          preserve-pending-clarification: "on"\r
        side_effects:\r
          level: read\r
          tools:\r
            calendar-create-event:\r
              level: write\r
              requires-explicit-intent: yes\r
              confirmation: low-confidence\r
            calendar-delete-event: destructive\r
            calendar-force-sync:\r
              level: write\r
              confirm: true\r
        triggers:\r
          - "日程"\r
          - 'it''s time'\r
          - foo#bar\r
        allowed-tools: [calendar-list, "calendar-create-event", calendar-delete-event]\r
        examples:\r
          - query: "明天上午十点开会"\r
            scenario: "创建日程"\r
          - query: "缺 scenario 应忽略"\r
        ---\r
        # Calendar Instructions\r
        \r
        Use calendar tools carefully.\r
        """

        let parsed = SkillMarkdownParser.parse(id: "calendar", content: markdown)
        XCTAssertNotNil(parsed)
        guard let parsed else { return }

        XCTAssertEqual(parsed.id, "calendar")
        XCTAssertEqual(parsed.metadata.name, "Calendar & Events")
        XCTAssertEqual(parsed.metadata.localizedNameZh, "日历")
        XCTAssertEqual(parsed.metadata.displayName(isChinese: true), "日历")
        XCTAssertEqual(parsed.metadata.displayName(isChinese: false), "Calendar & Events")
        XCTAssertEqual(parsed.metadata.description, "Manage: local events # not a comment")
        XCTAssertEqual(parsed.metadata.version, "2.1.0")
        XCTAssertEqual(parsed.metadata.icon, "calendar")
        XCTAssertFalse(parsed.metadata.disabled)
        XCTAssertEqual(parsed.metadata.type, .device)
        XCTAssertEqual(parsed.metadata.activationMode, .instructions)
        XCTAssertTrue(parsed.metadata.activationMode.injectsPromptMaterial)
        XCTAssertTrue(parsed.metadata.requiresTimeAnchor)
        XCTAssertEqual(parsed.metadata.chipPrompt, "看看今天日程")
        XCTAssertEqual(parsed.metadata.chipLabel, "今日日程")

        XCTAssertEqual(
            parsed.metadata.history,
            SkillHistoryPolicy(
                keepActiveSkill: false,
                dropCompletedToolCalls: false,
                summarizeOldEvidence: true,
                preservePendingClarification: true
            )
        )

        // 副作用策略解析与默认确认推导
        XCTAssertTrue(parsed.metadata.sideEffects.isDeclared)
        XCTAssertEqual(parsed.metadata.sideEffects.level, .read)

        let createPolicy = parsed.metadata.sideEffects.effectivePolicy(forTool: "calendar-create-event")
        XCTAssertEqual(
            createPolicy,
            EffectiveToolSideEffectPolicy(
                isDeclared: true,
                level: .write,
                requiresExplicitIntent: true,
                confirmation: .lowConfidence
            )
        )

        let deletePolicy = parsed.metadata.sideEffects.effectivePolicy(forTool: "calendar-delete-event")
        XCTAssertEqual(deletePolicy.level, .destructive)
        XCTAssertEqual(deletePolicy.confirmation, .always)
        XCTAssertFalse(deletePolicy.requiresExplicitIntent)

        let syncPolicy = parsed.metadata.sideEffects.effectivePolicy(forTool: "calendar-force-sync")
        XCTAssertEqual(syncPolicy.confirmation, .always)

        let listPolicy = parsed.metadata.sideEffects.effectivePolicy(forTool: "calendar-list")
        XCTAssertEqual(listPolicy.level, .read)
        XCTAssertEqual(listPolicy.confirmation, .never)

        XCTAssertEqual(parsed.metadata.triggers, ["日程", "it's time", "foo#bar"])
        XCTAssertEqual(parsed.metadata.allowedTools, ["calendar-list", "calendar-create-event", "calendar-delete-event"])
        XCTAssertEqual(parsed.metadata.examples, [SkillExample(query: "明天上午十点开会", scenario: "创建日程")])
        XCTAssertEqual(parsed.body, "# Calendar Instructions\n\nUse calendar tools carefully.")
    }

    func testContentSkillDefaultsSideEffectOrderingAndEmptyBodyHandling() {
        let markdown = """
        ---
        name: Translate
        name-zh: ""
        type: content
        activation: none
        allowed-tools: []
        ---
        """

        let parsed = SkillMarkdownParser.parse(id: "translate", content: markdown)
        XCTAssertNotNil(parsed)
        guard let parsed else { return }

        XCTAssertEqual(parsed.metadata.type, .content)
        XCTAssertEqual(parsed.metadata.activationMode, .none)
        XCTAssertFalse(parsed.metadata.activationMode.injectsPromptMaterial)
        XCTAssertEqual(parsed.metadata.displayName(isChinese: true), "Translate")
        XCTAssertEqual(parsed.metadata.history, SkillHistoryPolicy.defaultPolicy(for: .content))
        XCTAssertFalse(parsed.metadata.history.keepActiveSkill)
        XCTAssertEqual(parsed.metadata.sideEffects, .undeclared)
        XCTAssertFalse(parsed.metadata.sideEffects.effectivePolicy(forTool: "any").isDeclared)
        XCTAssertEqual(parsed.body, "")

        XCTAssertLessThan(SkillSideEffectLevel.none, .read)
        XCTAssertLessThan(SkillSideEffectLevel.read, .write)
        XCTAssertLessThan(SkillSideEffectLevel.write, .destructive)
    }

    func testMissingFrontmatterAndCustomExternalYAMLParserInjection() {
        let noFrontmatter = "  Just markdown body without frontmatter.  "
        XCTAssertNil(SkillMarkdownParser.extractFrontmatterYAML(from: noFrontmatter))
        XCTAssertNil(SkillMarkdownParser.parse(id: "broken", content: noFrontmatter))
        XCTAssertEqual(SkillMarkdownParser.parseBody(noFrontmatter), "Just markdown body without frontmatter.")

        let withFrontmatter = """
        ---
        ignored: by-custom-parser
        ---
        Body text
        """
        let customParsed = SkillMarkdownParser.parse(id: "custom", content: withFrontmatter) { yaml in
            XCTAssertEqual(yaml, "ignored: by-custom-parser")
            return [
                "name": "Injected Skill",
                "type": "network",
                "disabled": true,
                "side-effects": [
                    "level": "write",
                    "tools": [
                        "net-post": ["confirm": false]
                    ]
                ]
            ]
        }

        XCTAssertEqual(customParsed?.metadata.name, "Injected Skill")
        XCTAssertEqual(customParsed?.metadata.type, .network)
        XCTAssertEqual(customParsed?.metadata.disabled, true)
        XCTAssertEqual(customParsed?.metadata.history.keepActiveSkill, true)
        XCTAssertEqual(customParsed?.metadata.sideEffects.effectivePolicy(forTool: "net-post").level, .write)
        XCTAssertEqual(customParsed?.metadata.sideEffects.effectivePolicy(forTool: "net-post").confirmation, .never)
        XCTAssertEqual(customParsed?.body, "Body text")
    }

    func testLightweightYAMLParserHandlesEscapesMalformedIndentAndEmptyMappingsWithoutLooping() {
        let weirdYAML = """
        ---
        name: "Line1\\nLine2 \\"quoted\\" \\\\slash"
        empty_map: {}
        empty_block:
        triggers:
            - "ok"
          stray_overindented_line: ignored
        ---
        Tail
        """

        let parsed = SkillMarkdownParser.parse(id: "weird", content: weirdYAML)
        XCTAssertNotNil(parsed)
        XCTAssertEqual(parsed?.metadata.name, "Line1\nLine2 \"quoted\" \\slash")
        XCTAssertEqual(parsed?.metadata.triggers, ["ok"])
        XCTAssertEqual(parsed?.body, "Tail")
    }
}
