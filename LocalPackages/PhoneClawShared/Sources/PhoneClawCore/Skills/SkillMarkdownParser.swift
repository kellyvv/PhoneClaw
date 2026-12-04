import Foundation

// MARK: - Skill 领域纯跨平台值类型与 Markdown 解析器

public struct SkillExample: Equatable, Sendable {
    public let query: String
    public let scenario: String

    public init(query: String, scenario: String) {
        self.query = query
        self.scenario = scenario
    }
}

public enum SkillType: String, Sendable, Equatable, Codable {
    case device
    case content
    case network
}

public enum SkillActivationMode: String, Sendable, Equatable, Codable {
    case prompt
    case instructions
    case none

    public var injectsPromptMaterial: Bool {
        self != .none
    }
}

public struct SkillHistoryPolicy: Sendable, Equatable, Codable {
    public let keepActiveSkill: Bool
    public let dropCompletedToolCalls: Bool
    public let summarizeOldEvidence: Bool
    public let preservePendingClarification: Bool

    public init(
        keepActiveSkill: Bool,
        dropCompletedToolCalls: Bool,
        summarizeOldEvidence: Bool,
        preservePendingClarification: Bool
    ) {
        self.keepActiveSkill = keepActiveSkill
        self.dropCompletedToolCalls = dropCompletedToolCalls
        self.summarizeOldEvidence = summarizeOldEvidence
        self.preservePendingClarification = preservePendingClarification
    }

    public static func defaultPolicy(for type: SkillType) -> SkillHistoryPolicy {
        SkillHistoryPolicy(
            keepActiveSkill: type == .device || type == .network,
            dropCompletedToolCalls: true,
            summarizeOldEvidence: true,
            preservePendingClarification: true
        )
    }
}

public enum SkillSideEffectLevel: String, Sendable, Comparable, Codable {
    case none
    case read
    case write
    case destructive

    private var rank: Int {
        switch self {
        case .none: return 0
        case .read: return 1
        case .write: return 2
        case .destructive: return 3
        }
    }

    public static func < (lhs: SkillSideEffectLevel, rhs: SkillSideEffectLevel) -> Bool {
        lhs.rank < rhs.rank
    }
}

public enum SkillConfirmationPolicy: String, Sendable, Equatable, Codable {
    case never
    case lowConfidence = "low_confidence"
    case always
}

public struct SkillToolSideEffectPolicy: Sendable, Equatable, Codable {
    public let level: SkillSideEffectLevel?
    public let requiresExplicitIntent: Bool?
    public let confirmation: SkillConfirmationPolicy?

    public init(
        level: SkillSideEffectLevel?,
        requiresExplicitIntent: Bool?,
        confirmation: SkillConfirmationPolicy?
    ) {
        self.level = level
        self.requiresExplicitIntent = requiresExplicitIntent
        self.confirmation = confirmation
    }
}

public struct EffectiveToolSideEffectPolicy: Sendable, Equatable, Codable {
    public let isDeclared: Bool
    public let level: SkillSideEffectLevel
    public let requiresExplicitIntent: Bool
    public let confirmation: SkillConfirmationPolicy

    public init(
        isDeclared: Bool,
        level: SkillSideEffectLevel,
        requiresExplicitIntent: Bool,
        confirmation: SkillConfirmationPolicy
    ) {
        self.isDeclared = isDeclared
        self.level = level
        self.requiresExplicitIntent = requiresExplicitIntent
        self.confirmation = confirmation
    }
}

public struct SkillSideEffectPolicy: Sendable, Equatable, Codable {
    public let isDeclared: Bool
    public let level: SkillSideEffectLevel
    public let tools: [String: SkillToolSideEffectPolicy]

    public init(
        isDeclared: Bool,
        level: SkillSideEffectLevel,
        tools: [String: SkillToolSideEffectPolicy]
    ) {
        self.isDeclared = isDeclared
        self.level = level
        self.tools = tools
    }

    public static let undeclared = SkillSideEffectPolicy(
        isDeclared: false,
        level: .none,
        tools: [:]
    )

    public func effectivePolicy(forTool toolName: String) -> EffectiveToolSideEffectPolicy {
        let toolPolicy = tools[toolName]
        let effectiveLevel = toolPolicy?.level ?? level
        let effectiveConfirmation = toolPolicy?.confirmation
            ?? (effectiveLevel == .destructive ? .always : .never)

        return EffectiveToolSideEffectPolicy(
            isDeclared: isDeclared || toolPolicy != nil,
            level: effectiveLevel,
            requiresExplicitIntent: toolPolicy?.requiresExplicitIntent ?? false,
            confirmation: effectiveConfirmation
        )
    }
}

public struct ParsedSkillMetadata: Equatable, Sendable {
    public let id: String
    public let name: String
    public let localizedNameZh: String?
    public let description: String
    public let version: String
    public let icon: String
    public let disabled: Bool
    public let type: SkillType
    public let activationMode: SkillActivationMode
    public let history: SkillHistoryPolicy
    public let sideEffects: SkillSideEffectPolicy
    public let requiresTimeAnchor: Bool
    public let triggers: [String]
    public let allowedTools: [String]
    public let examples: [SkillExample]
    public let chipPrompt: String?
    public let chipLabel: String?

    public init(
        id: String,
        name: String,
        localizedNameZh: String?,
        description: String,
        version: String,
        icon: String,
        disabled: Bool,
        type: SkillType,
        activationMode: SkillActivationMode,
        history: SkillHistoryPolicy,
        sideEffects: SkillSideEffectPolicy,
        requiresTimeAnchor: Bool,
        triggers: [String],
        allowedTools: [String],
        examples: [SkillExample],
        chipPrompt: String?,
        chipLabel: String?
    ) {
        self.id = id
        self.name = name
        self.localizedNameZh = localizedNameZh
        self.description = description
        self.version = version
        self.icon = icon
        self.disabled = disabled
        self.type = type
        self.activationMode = activationMode
        self.history = history
        self.sideEffects = sideEffects
        self.requiresTimeAnchor = requiresTimeAnchor
        self.triggers = triggers
        self.allowedTools = allowedTools
        self.examples = examples
        self.chipPrompt = chipPrompt
        self.chipLabel = chipLabel
    }

    public func displayName(isChinese: Bool) -> String {
        if isChinese,
           let localizedNameZh,
           !localizedNameZh.isEmpty {
            return localizedNameZh
        }
        return name
    }
}

public struct ParsedSkillDefinition: Equatable, Sendable {
    public let id: String
    public let metadata: ParsedSkillMetadata
    public let body: String

    public init(id: String, metadata: ParsedSkillMetadata, body: String) {
        self.id = id
        self.metadata = metadata
        self.body = body
    }
}

/// 纯跨平台 SKILL.md 解析器（不依赖 Bundle.main 或 UI）。
/// 支持注入外部 YAML 解析器（如主工程中的 Yams），未注入时自动使用内置轻量 YAML Frontmatter 解析器。
public enum SkillMarkdownParser {

    public static func parse(
        id: String,
        content: String,
        frontmatterYAMLParser: ((String) -> [String: Any]?)? = nil
    ) -> ParsedSkillDefinition? {
        guard let frontmatter = parseFrontmatter(content, frontmatterYAMLParser: frontmatterYAMLParser) else {
            return nil
        }

        let typeRaw = (frontmatter["type"] as? String)?.lowercased() ?? "device"
        let type = SkillType(rawValue: typeRaw) ?? .device
        let activationMode = parseActivationMode(frontmatter["activation"])
        let history = parseHistoryPolicy(frontmatter["history"], defaultFor: type)
        let sideEffects = parseSideEffectPolicy(frontmatter["side_effects"] ?? frontmatter["side-effects"])

        let metadata = ParsedSkillMetadata(
            id: id,
            name: frontmatter["name"] as? String ?? id,
            localizedNameZh: frontmatter["name-zh"] as? String,
            description: frontmatter["description"] as? String ?? "",
            version: frontmatter["version"] as? String ?? "1.0.0",
            icon: frontmatter["icon"] as? String ?? "wrench",
            disabled: frontmatter["disabled"] as? Bool ?? false,
            type: type,
            activationMode: activationMode,
            history: history,
            sideEffects: sideEffects,
            requiresTimeAnchor: frontmatter["requires-time-anchor"] as? Bool ?? false,
            triggers: frontmatter["triggers"] as? [String] ?? [],
            allowedTools: frontmatter["allowed-tools"] as? [String] ?? [],
            examples: parseExamples(frontmatter["examples"]),
            chipPrompt: (frontmatter["chip_prompt"] as? String)?.trimmingCharacters(in: .whitespaces),
            chipLabel: (frontmatter["chip_label"] as? String)?.trimmingCharacters(in: .whitespaces)
        )

        return ParsedSkillDefinition(
            id: id,
            metadata: metadata,
            body: parseBody(content)
        )
    }

    public static func parseFrontmatter(
        _ content: String,
        frontmatterYAMLParser: ((String) -> [String: Any]?)? = nil
    ) -> [String: Any]? {
        guard let yamlString = extractFrontmatterYAML(from: content) else {
            return nil
        }
        if let frontmatterYAMLParser {
            return frontmatterYAMLParser(yamlString)
        }
        return LightweightFrontmatterYAMLParser.parse(yamlString)
    }

    public static func extractFrontmatterYAML(from content: String) -> String? {
        let normalized = content
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        guard let regex = try? NSRegularExpression(
            pattern: "^---\\s*\\n(.*?)\\n---(?:\\s*\\n|$)",
            options: .dotMatchesLineSeparators
        ) else { return nil }

        let range = NSRange(normalized.startIndex..., in: normalized)
        guard let match = regex.firstMatch(in: normalized, range: range),
              let yamlRange = Range(match.range(at: 1), in: normalized) else { return nil }
        return String(normalized[yamlRange])
    }

    public static func parseBody(_ content: String) -> String {
        let normalized = content
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        guard let regex = try? NSRegularExpression(
            pattern: "^---\\s*\\n.*?\\n---(?:\\s*\\n(.*))?$",
            options: .dotMatchesLineSeparators
        ) else { return normalized }

        let range = NSRange(normalized.startIndex..., in: normalized)
        if let match = regex.firstMatch(in: normalized, range: range) {
            if match.range(at: 1).location != NSNotFound,
               let bodyRange = Range(match.range(at: 1), in: normalized) {
                return String(normalized[bodyRange]).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            return ""
        }
        return normalized.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func parseActivationMode(_ raw: Any?) -> SkillActivationMode {
        let rawMode: String?
        if let dict = raw as? [String: Any] {
            rawMode = dict["mode"] as? String
        } else {
            rawMode = raw as? String
        }
        let normalized = rawMode?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        return normalized.flatMap(SkillActivationMode.init(rawValue:)) ?? .prompt
    }

    private static func parseHistoryPolicy(_ raw: Any?, defaultFor type: SkillType) -> SkillHistoryPolicy {
        let defaults = SkillHistoryPolicy.defaultPolicy(for: type)
        guard let dict = raw as? [String: Any] else { return defaults }

        return SkillHistoryPolicy(
            keepActiveSkill: boolValue(dict, keys: ["keep_active_skill", "keep-active-skill"]) ?? defaults.keepActiveSkill,
            dropCompletedToolCalls: boolValue(dict, keys: ["drop_completed_tool_calls", "drop-completed-tool-calls"]) ?? defaults.dropCompletedToolCalls,
            summarizeOldEvidence: boolValue(dict, keys: ["summarize_old_evidence", "summarize-old-evidence"]) ?? defaults.summarizeOldEvidence,
            preservePendingClarification: boolValue(dict, keys: ["preserve_pending_clarification", "preserve-pending-clarification"]) ?? defaults.preservePendingClarification
        )
    }

    private static func parseSideEffectPolicy(_ raw: Any?) -> SkillSideEffectPolicy {
        guard let dict = raw as? [String: Any] else {
            return .undeclared
        }

        let defaultLevel = sideEffectLevel(dict["level"]) ?? .none
        let rawTools = (dict["tools"] as? [String: Any]) ?? [:]
        var tools: [String: SkillToolSideEffectPolicy] = [:]
        for (toolName, rawToolPolicy) in rawTools {
            if let level = sideEffectLevel(rawToolPolicy) {
                tools[toolName] = SkillToolSideEffectPolicy(
                    level: level,
                    requiresExplicitIntent: nil,
                    confirmation: nil
                )
                continue
            }

            guard let toolDict = rawToolPolicy as? [String: Any] else { continue }
            tools[toolName] = SkillToolSideEffectPolicy(
                level: sideEffectLevel(toolDict["level"]),
                requiresExplicitIntent: boolValue(
                    toolDict,
                    keys: ["requires_explicit_intent", "requires-explicit-intent"]
                ),
                confirmation: confirmationPolicy(
                    toolDict["confirmation"] ?? toolDict["confirm"]
                )
            )
        }

        return SkillSideEffectPolicy(
            isDeclared: true,
            level: defaultLevel,
            tools: tools
        )
    }

    private static func sideEffectLevel(_ raw: Any?) -> SkillSideEffectLevel? {
        guard let normalized = normalizedString(raw) else { return nil }
        return SkillSideEffectLevel(rawValue: normalized)
    }

    private static func confirmationPolicy(_ raw: Any?) -> SkillConfirmationPolicy? {
        if let value = raw as? Bool {
            return value ? .always : .never
        }
        guard let normalized = normalizedString(raw) else { return nil }
        switch normalized {
        case "low-confidence", "low_confidence":
            return .lowConfidence
        default:
            return SkillConfirmationPolicy(rawValue: normalized)
        }
    }

    private static func normalizedString(_ raw: Any?) -> String? {
        (raw as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
    }

    private static func boolValue(_ dict: [String: Any], keys: [String]) -> Bool? {
        for key in keys {
            if let value = dict[key] as? Bool {
                return value
            }
            if let value = dict[key] as? String {
                switch value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
                case "1", "true", "yes", "on":
                    return true
                case "0", "false", "no", "off":
                    return false
                default:
                    continue
                }
            }
        }
        return nil
    }

    private static func parseExamples(_ raw: Any?) -> [SkillExample] {
        guard let list = raw as? [[String: Any]] else { return [] }
        return list.compactMap { dict in
            guard let query = dict["query"] as? String,
                  let scenario = dict["scenario"] as? String else { return nil }
            return SkillExample(query: query, scenario: scenario)
        }
    }
}

/// 零外部依赖的轻量 YAML Frontmatter 解析器，覆盖技能描述文件的键值对、列表、嵌套映射及对象数组语法。
private enum LightweightFrontmatterYAMLParser {
    private struct Line {
        let indent: Int
        let text: String
    }

    static func parse(_ yaml: String) -> [String: Any]? {
        let lines: [Line] = yaml
            .components(separatedBy: "\n")
            .compactMap { rawLine in
                let cleaned = stripInlineComment(rawLine)
                let trimmed = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty, !trimmed.hasPrefix("#") else { return nil }
                let indent = cleaned.prefix(while: { $0 == " " }).count
                return Line(indent: indent, text: trimmed)
            }
        guard !lines.isEmpty else { return [:] }
        var index = 0
        return parseMapping(lines: lines, index: &index, expectedIndent: lines[0].indent)
    }

    private static func parseMapping(lines: [Line], index: inout Int, expectedIndent: Int) -> [String: Any] {
        var dict: [String: Any] = [:]
        while index < lines.count {
            let line = lines[index]
            if line.indent < expectedIndent { break }
            if line.indent > expectedIndent {
                // 非法缩进或孤立行，跳过防止死循环
                index += 1
                continue
            }
            if line.text.hasPrefix("- ") || line.text == "-" {
                break
            }
            guard let colonIndex = findKeyValueSeparator(in: line.text) else {
                index += 1
                continue
            }
            let key = unquote(String(line.text[..<colonIndex]).trimmingCharacters(in: .whitespaces))
            let rest = String(line.text[line.text.index(after: colonIndex)...]).trimmingCharacters(in: .whitespaces)
            index += 1

            if !rest.isEmpty {
                dict[key] = parseScalarOrInline(rest)
            } else if index < lines.count, lines[index].indent > expectedIndent {
                let childIndent = lines[index].indent
                if lines[index].text.hasPrefix("- ") || lines[index].text == "-" {
                    dict[key] = parseSequence(lines: lines, index: &index, expectedIndent: childIndent)
                } else {
                    dict[key] = parseMapping(lines: lines, index: &index, expectedIndent: childIndent)
                }
            } else {
                dict[key] = [:]
            }
        }
        return dict
    }

    private static func parseSequence(lines: [Line], index: inout Int, expectedIndent: Int) -> [Any] {
        var list: [Any] = []
        while index < lines.count {
            let line = lines[index]
            if line.indent < expectedIndent { break }
            guard line.indent == expectedIndent, line.text.hasPrefix("- ") || line.text == "-" else {
                break
            }
            let itemBody = line.text == "-"
                ? ""
                : String(line.text.dropFirst(2)).trimmingCharacters(in: .whitespaces)
            index += 1

            if itemBody.isEmpty {
                if index < lines.count, lines[index].indent > expectedIndent {
                    let childIndent = lines[index].indent
                    if lines[index].text.hasPrefix("- ") {
                        list.append(parseSequence(lines: lines, index: &index, expectedIndent: childIndent))
                    } else {
                        list.append(parseMapping(lines: lines, index: &index, expectedIndent: childIndent))
                    }
                }
                continue
            }

            if let colonIndex = findKeyValueSeparator(in: itemBody) {
                var itemDict: [String: Any] = [:]
                let firstKey = unquote(String(itemBody[..<colonIndex]).trimmingCharacters(in: .whitespaces))
                let firstRest = String(itemBody[itemBody.index(after: colonIndex)...]).trimmingCharacters(in: .whitespaces)
                if !firstRest.isEmpty {
                    itemDict[firstKey] = parseScalarOrInline(firstRest)
                } else if index < lines.count, lines[index].indent > expectedIndent + 2 {
                    itemDict[firstKey] = parseMapping(lines: lines, index: &index, expectedIndent: lines[index].indent)
                }
                if index < lines.count, lines[index].indent > expectedIndent {
                    let continuationIndent = lines[index].indent
                    let extra = parseMapping(lines: lines, index: &index, expectedIndent: continuationIndent)
                    for (k, v) in extra { itemDict[k] = v }
                }
                list.append(itemDict)
            } else {
                list.append(parseScalarOrInline(itemBody))
            }
        }
        return list
    }

    private static func findKeyValueSeparator(in text: String) -> String.Index? {
        var inSingle = false
        var inDouble = false
        var previous: Character?
        for idx in text.indices {
            let ch = text[idx]
            if ch == "'" && !inDouble {
                inSingle.toggle()
            } else if ch == "\"" && !inSingle && previous != "\\" {
                inDouble.toggle()
            } else if ch == ":" && !inSingle && !inDouble {
                let nextIndex = text.index(after: idx)
                if nextIndex == text.endIndex || text[nextIndex] == " " {
                    return idx
                }
            }
            previous = ch
        }
        return nil
    }

    private static func stripInlineComment(_ line: String) -> String {
        var inSingle = false
        var inDouble = false
        var previous: Character?
        for idx in line.indices {
            let ch = line[idx]
            if ch == "'" && !inDouble {
                inSingle.toggle()
            } else if ch == "\"" && !inSingle && previous != "\\" {
                inDouble.toggle()
            } else if ch == "#" && !inSingle && !inDouble {
                if idx == line.startIndex || previous == " " || previous == "\t" {
                    return String(line[..<idx])
                }
            }
            previous = ch
        }
        return line
    }

    private static func parseScalarOrInline(_ raw: String) -> Any {
        if raw == "[]" { return [String]() }
        if raw == "{}" { return [String: Any]() }
        if raw.hasPrefix("[") && raw.hasSuffix("]") {
            let inner = String(raw.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
            if inner.isEmpty { return [String]() }
            return inner.split(separator: ",").map { unquote(String($0).trimmingCharacters(in: .whitespaces)) }
        }
        if (raw.hasPrefix("\"") && raw.hasSuffix("\"")) || (raw.hasPrefix("'") && raw.hasSuffix("'")) {
            return unquote(raw)
        }
        switch raw.lowercased() {
        case "true": return true
        case "false": return false
        default: return raw
        }
    }

    private static func unquote(_ text: String) -> String {
        guard text.count >= 2 else { return text }
        if text.hasPrefix("\"") && text.hasSuffix("\"") {
            let inner = String(text.dropFirst().dropLast())
            return inner
                .replacingOccurrences(of: "\\\"", with: "\"")
                .replacingOccurrences(of: "\\n", with: "\n")
                .replacingOccurrences(of: "\\\\", with: "\\")
        }
        if text.hasPrefix("'") && text.hasSuffix("'") {
            return String(text.dropFirst().dropLast())
                .replacingOccurrences(of: "''", with: "'")
        }
        return text
    }
}
