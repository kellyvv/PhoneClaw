import Foundation
import XCTest
@testable import PhoneClawCore

final class ToolContractAndParserTests: XCTestCase {

    private struct CustomPrintableValue: CustomStringConvertible {
        let label: String
        var description: String { "custom(\(label))" }
    }

    // MARK: - RuntimeToolCall & RuntimeToolScope

    func testTextProtocolEnvelopeProducesDeterministicSortedJSONAndHandlesSpecialValues() {
        let envelope = RuntimeToolCall.textProtocolEnvelope(
            name: "calendar-create-event",
            arguments: [
                "z_flag": true,
                "a_title": "项目\"评审\"\n第1轮",
                "count": 3,
                "ratio": Float(1.5),
                "nested": [
                    "items": [NSNull(), CustomPrintableValue(label: "tag")],
                    "score": 9.25,
                ],
            ]
        )

        XCTAssertTrue(envelope.hasPrefix("<tool_call>{"))
        XCTAssertTrue(envelope.hasSuffix("}</tool_call>"))

        let jsonText = String(envelope.dropFirst("<tool_call>".count).dropLast("</tool_call>".count))
        let parsed = ToolCallTextParser.parseJSONObject(jsonText)
        XCTAssertEqual(parsed?["name"] as? String, "calendar-create-event")

        let args = parsed?["arguments"] as? [String: Any]
        XCTAssertEqual(args?["a_title"] as? String, "项目\"评审\"\n第1轮")
        XCTAssertEqual(args?["count"] as? Int, 3)
        XCTAssertEqual(args?["z_flag"] as? Bool, true)
        let nested = args?["nested"] as? [String: Any]
        let items = nested?["items"] as? [Any]
        XCTAssertEqual(items?.count, 2)
        XCTAssertTrue(items?.first is NSNull)
        XCTAssertEqual(items?.last as? String, "custom(tag)")

        // 验证键按字典序输出（arguments 在 name 前面）
        let argsRange = jsonText.range(of: "\"arguments\"")
        let nameRange = jsonText.range(of: "\"name\"")
        XCTAssertNotNil(argsRange)
        XCTAssertNotNil(nameRange)
        if let argsRange, let nameRange {
            XCTAssertLessThan(argsRange.lowerBound, nameRange.lowerBound)
        }

        // 包含不可序列化浮点（NaN）触发降级路径时，仍必须产出合法可解析 JSON（不得产生双层引号 ""name""）
        let fallbackEnvelope = RuntimeToolCall.textProtocolEnvelope(
            name: "web\"search",
            arguments: ["bad": Double.nan]
        )
        let fallbackJSON = String(fallbackEnvelope.dropFirst("<tool_call>".count).dropLast("</tool_call>".count))
        let parsedFallback = ToolCallTextParser.parseJSONObject(fallbackJSON)
        XCTAssertEqual(parsedFallback?["name"] as? String, "web\"search")
        XCTAssertEqual((parsedFallback?["arguments"] as? [String: Any])?.isEmpty, true)
    }

    func testRuntimeToolScopeTrimsDeduplicatesAndSorts() {
        let scope = RuntimeToolScope(toolNames: ["  web-search ", "calendar-list", "web-search", "", "   ", "contacts-search"])
        XCTAssertFalse(scope.isEmpty)
        XCTAssertEqual(scope.toolNames, ["calendar-list", "contacts-search", "web-search"])
        XCTAssertTrue(RuntimeToolScope(toolNames: [" ", "\n"]).isEmpty)
    }

    // MARK: - ToolContractDescriptor & ToolContractRegistry

    func testToolContractDescriptorValidationRules() {
        let parameterless = ToolContractDescriptor(
            name: "clipboard-read",
            description: "Read clipboard",
            parameters: "{}",
            isParameterless: true
        )
        XCTAssertTrue(parameterless.validates(arguments: [:]))
        XCTAssertFalse(parameterless.validates(arguments: ["extra": "1"]))

        let composite = ToolContractDescriptor(
            name: "contacts-delete",
            description: "Delete contact",
            parameters: "{}",
            requiredParameters: ["reason"],
            requiredAnyOfParameters: ["identifier", "phone", "email"]
        )
        XCTAssertFalse(composite.validates(arguments: ["identifier": "c1"]))
        XCTAssertFalse(composite.validates(arguments: ["reason": "   ", "identifier": "c1"]))
        XCTAssertFalse(composite.validates(arguments: ["reason": "cleanup", "phone": "  "]))
        XCTAssertFalse(composite.validates(arguments: ["reason": "cleanup", "email": []]))
        XCTAssertFalse(composite.validates(arguments: ["reason": "cleanup", "identifier": [:]]))
        // JSON null（NSNull）不得通过必填参数校验
        XCTAssertFalse(composite.validates(arguments: ["reason": NSNull(), "identifier": "c1"]))
        XCTAssertFalse(composite.validates(arguments: ["reason": "cleanup", "identifier": NSNull()]))
        XCTAssertTrue(composite.validates(arguments: ["reason": "cleanup", "phone": "13800138000"]))
        // 数值 0 和布尔 false 属于有意义参数值
        XCTAssertTrue(composite.validates(arguments: ["reason": 0, "identifier": false]))
    }

    func testToolContractRegistryAliasNormalizationAndLookup() {
        let contract = PhoneGroundToolContract(
            evidenceTypes: [.web],
            answerContract: .groundedSources,
            freshness: .recent,
            supportsRecovery: true
        )
        let registry = ToolContractRegistry(descriptors: [
            ToolContractDescriptor(
                name: "web-search",
                description: "Search web",
                parameters: "{\"query\":\"string\"}",
                phoneGroundContract: contract,
                requiredParameters: ["query"],
                aliases: ["web_search", "SearchWeb"]
            ),
            ToolContractDescriptor(
                name: "calendar-list",
                description: "List events",
                parameters: "{}"
            ),
        ])

        XCTAssertEqual(registry.allToolNames, ["calendar-list", "web-search"])
        XCTAssertEqual(registry.canonicalName(for: "  WEB_SEARCH "), "web-search")
        XCTAssertEqual(registry.canonicalName(for: "searchweb"), "web-search")
        XCTAssertNil(registry.canonicalName(for: "   "))
        XCTAssertNil(registry.canonicalName(for: "nonexistent"))
        XCTAssertEqual(registry.find(name: "web_search")?.name, "web-search")
        XCTAssertEqual(registry.phoneGroundContract(for: "SearchWeb"), contract)
        XCTAssertTrue(registry.validatesArguments(["query": "Swift 6"], for: "web_search"))
        XCTAssertFalse(registry.validatesArguments(["query": "  "], for: "web-search"))
        XCTAssertFalse(registry.validatesArguments(["query": "x"], for: "unknown"))

        registry.unregister(name: "web_search")
        XCTAssertNil(registry.find(name: "web-search"))
        XCTAssertNil(registry.canonicalName(for: "SearchWeb"))
        XCTAssertEqual(registry.allToolNames, ["calendar-list"])
    }

    // MARK: - ToolCallTextParser

    func testCanonicalToolNameCoversProtocolAliasesAndSkillScopedFallbacks() {
        let lookup: (String) -> String? = { raw in
            raw == "web-search" ? "web-search" : nil
        }

        XCTAssertEqual(ToolCallTextParser.canonicalToolName("LOAD_SKILL", canonicalLookup: lookup), "load_skill")
        XCTAssertEqual(ToolCallTextParser.canonicalToolName("list-skills", canonicalLookup: lookup), "list_skills")
        XCTAssertEqual(ToolCallTextParser.canonicalToolName("list_skill", canonicalLookup: lookup), "list_skills")
        XCTAssertEqual(ToolCallTextParser.canonicalToolName("listskills", canonicalLookup: lookup), "list_skills")
        XCTAssertEqual(ToolCallTextParser.canonicalToolName("web_search", canonicalLookup: lookup), "web-search")

        // preferredSkillId 唯一后缀与去前缀匹配
        let skillTools: (String) -> [String] = { skillID in
            switch skillID {
            case "calendar":
                return ["calendar-list", "calendar-create-event"]
            case "clipboard":
                return ["clipboard-write"]
            case "ambiguous":
                return ["a-fetch", "b-fetch"]
            default:
                return []
            }
        }
        XCTAssertEqual(
            ToolCallTextParser.canonicalToolName("create-event", preferredSkillId: "calendar", canonicalLookup: { _ in nil }, skillAllowedToolsProvider: skillTools),
            "calendar-create-event"
        )
        XCTAssertEqual(
            ToolCallTextParser.canonicalToolName("list", preferredSkillId: "calendar", canonicalLookup: { _ in nil }, skillAllowedToolsProvider: skillTools),
            "calendar-list"
        )
        // 仅单工具时的包含兜底
        XCTAssertEqual(
            ToolCallTextParser.canonicalToolName("write-text", preferredSkillId: "clipboard", canonicalLookup: { _ in nil }, skillAllowedToolsProvider: skillTools),
            "clipboard-write"
        )
        // 多个后缀冲突时不得盲目猜测
        XCTAssertEqual(
            ToolCallTextParser.canonicalToolName("fetch", preferredSkillId: "ambiguous", canonicalLookup: { _ in nil }, skillAllowedToolsProvider: skillTools),
            "fetch"
        )
    }

    func testParseJSONObjectSupportsRawFencedAndEmbeddedProse() {
        XCTAssertNil(ToolCallTextParser.parseJSONObject("   "))
        XCTAssertNil(ToolCallTextParser.parseJSONObject("[1, 2, 3]"))
        XCTAssertNil(ToolCallTextParser.parseJSONObject("plain text"))

        let fenced = """
        ```json
        {"name": "calendar-list", "limit": 5}
        ```
        """
        XCTAssertEqual(ToolCallTextParser.parseJSONObject(fenced)?["name"] as? String, "calendar-list")

        let embedded = "好的，参数如下：{\"query\": \"天气\", \"days\": 3} 请执行"
        let parsed = ToolCallTextParser.parseJSONObject(embedded)
        XCTAssertEqual(parsed?["query"] as? String, "天气")
        XCTAssertEqual(parsed?["days"] as? Int, 3)
    }

    func testRawAndRuntimeToolCallParsingEnforcesRegistryWhitelistAndFormatPrecedence() {
        let multiXML = """
        思考一下
        <tool_call>{"name": "load-skill", "arguments": {"name": "日历"}}</tool_call>
        <tool_call>{"name": "web_search", "arguments": {"query": "iOS 26", "meta": {"lang": "zh"}}}</tool_call>
        <tool_call>{"name": "invented-tool", "arguments": {}}</tool_call>
        <tool_call>{"arguments": {"missing_name": true}}</tool_call>
        ```json
        {"name": "list_skills", "arguments": {}}
        ```
        """

        // 命中 <tool_call> 后不继续扫描 ```json，且缺少 name 的对象被忽略
        let rawCalls = ToolCallTextParser.rawParseToolCalls(multiXML)
        XCTAssertEqual(rawCalls.map(\.name), ["load-skill", "web_search", "invented-tool"])

        let registry = ToolContractRegistry(descriptors: [
            ToolContractDescriptor(
                name: "web-search",
                description: "Web search",
                parameters: "{}",
                aliases: ["web_search"]
            ),
        ])

        let runtimeCalls = ToolCallTextParser.parseRuntimeToolCalls(
            multiXML,
            registry: registry,
            loadSkillNormalizer: { args in
                ["skill": (args["name"] as? String) == "日历" ? "calendar" : "unknown"]
            }
        )

        XCTAssertEqual(runtimeCalls.map(\.name), ["load_skill", "web-search"])
        XCTAssertEqual(runtimeCalls[0].arguments["skill"] as? String, "calendar")
        XCTAssertEqual(runtimeCalls[1].arguments["query"] as? String, "iOS 26")
        XCTAssertEqual((runtimeCalls[1].arguments["meta"] as? [String: Any])?["lang"] as? String, "zh")

        // 当不存在 <tool_call> 时回退 ```json 与 <function_call>
        let fencedCall = "```json\n{\"name\": \"web_search\", \"arguments\": {\"query\": \"Swift\"}}\n```"
        XCTAssertEqual(ToolCallTextParser.parseRuntimeToolCalls(fencedCall, registry: registry).map(\.name), ["web-search"])

        let fnCall = "<function_call>{\"name\": \"list_skills\"}</function_call>"
        let fnParsed = ToolCallTextParser.parseRuntimeToolCalls(fnCall, registry: registry)
        XCTAssertEqual(fnParsed.map(\.name), ["list_skills"])
        XCTAssertTrue(fnParsed[0].arguments.isEmpty)

        // 当显式提供 loadSkillNormalizer 且返回 nil 时，应丢弃该 load_skill 调用而非放行原始参数
        let rejectedLoad = ToolCallTextParser.parseRuntimeToolCalls(
            "<tool_call>{\"name\": \"load_skill\", \"arguments\": {\"skill\": \"disabled\"}}</tool_call>",
            registry: registry,
            loadSkillNormalizer: { _ in nil }
        )
        XCTAssertTrue(rejectedLoad.isEmpty)
    }
}
