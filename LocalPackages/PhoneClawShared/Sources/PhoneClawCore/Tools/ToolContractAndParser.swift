import Foundation

// MARK: - 工具契约、运行时工具调用与纯跨平台文本解析器

public struct CanonicalToolResult: Sendable, Equatable {
    public let success: Bool
    public let summary: String
    public let detail: String
    public let errorCode: String?

    public init(
        success: Bool,
        summary: String,
        detail: String,
        errorCode: String? = nil
    ) {
        self.success = success
        self.summary = summary
        self.detail = detail
        self.errorCode = errorCode
    }
}

public enum RuntimeToolCallSource: String, Sendable, Equatable {
    case textProtocol
    case nativeToolCall
}

public struct RuntimeToolCall: @unchecked Sendable {
    public let name: String
    public let arguments: [String: Any]
    public let source: RuntimeToolCallSource
    public let callID: String?
    public let rawPayload: String?

    public init(
        name: String,
        arguments: [String: Any],
        source: RuntimeToolCallSource,
        callID: String? = nil,
        rawPayload: String? = nil
    ) {
        self.name = name
        self.arguments = arguments
        self.source = source
        self.callID = callID
        self.rawPayload = rawPayload
    }

    public var textProtocolEnvelope: String {
        Self.textProtocolEnvelope(name: name, arguments: arguments)
    }

    public static func textProtocolEnvelope(name: String, arguments: [String: Any]) -> String {
        let payload: [String: Any] = [
            "name": name,
            "arguments": jsonCompatibleDictionary(arguments)
        ]
        guard JSONSerialization.isValidJSONObject(payload),
              let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]),
              let json = String(data: data, encoding: .utf8) else {
            return "<tool_call>{\"name\":\"\(escapedJSONString(name))\",\"arguments\":{}}</tool_call>"
        }
        return "<tool_call>\(json)</tool_call>"
    }

    private static func jsonCompatibleDictionary(_ dictionary: [String: Any]) -> [String: Any] {
        var result: [String: Any] = [:]
        for (key, value) in dictionary {
            result[key] = jsonCompatibleValue(value)
        }
        return result
    }

    private static func jsonCompatibleValue(_ value: Any) -> Any {
        switch value {
        case let string as String:
            return string
        case let number as NSNumber:
            return number
        case let bool as Bool:
            return bool
        case let int as Int:
            return int
        case let double as Double:
            return double
        case let float as Float:
            return Double(float)
        case let dictionary as [String: Any]:
            return jsonCompatibleDictionary(dictionary)
        case let array as [Any]:
            return array.map(jsonCompatibleValue)
        case let null as NSNull:
            return null
        default:
            return String(describing: value)
        }
    }

    private static func escapedJSONString(_ value: String) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: [value]),
              let json = String(data: data, encoding: .utf8),
              json.count >= 4 else {
            return value
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"")
        }
        // JSONSerialization 对 [value] 生成 `["..."]`，需剥离首尾的 `["` 与 `"]` 才可嵌入外层双引号。
        return String(json.dropFirst(2).dropLast(2))
    }
}

public struct RuntimeToolScope: Sendable, Equatable {
    public let toolNames: [String]

    public init(toolNames: [String] = []) {
        var seen = Set<String>()
        var normalized: [String] = []
        for name in toolNames {
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !seen.contains(trimmed) else { continue }
            seen.insert(trimmed)
            normalized.append(trimmed)
        }
        self.toolNames = normalized.sorted()
    }

    public var isEmpty: Bool {
        toolNames.isEmpty
    }
}

// MARK: - PhoneGround Contracts

public struct PhoneGroundToolContract: Sendable, Equatable {
    public let evidenceTypes: [PhoneGroundEvidenceType]
    public let answerContract: PhoneGroundAnswerContract
    public let freshness: PhoneGroundFreshnessRequirement
    public let supportsRecovery: Bool

    public init(
        evidenceTypes: [PhoneGroundEvidenceType],
        answerContract: PhoneGroundAnswerContract,
        freshness: PhoneGroundFreshnessRequirement = .unspecified,
        supportsRecovery: Bool = false
    ) {
        self.evidenceTypes = evidenceTypes
        self.answerContract = answerContract
        self.freshness = freshness
        self.supportsRecovery = supportsRecovery
    }
}

public enum PhoneGroundEvidenceType: String, Codable, Sendable, Equatable {
    case web
    case health
    case calendar
    case contacts
    case reminders
    case clipboard
    case file
    case system
}

public enum PhoneGroundAnswerContract: String, Codable, Sendable, Equatable {
    case none
    case groundedSources
    case groundedDataSummary
}

public enum PhoneGroundFreshnessRequirement: String, Codable, Sendable, Equatable {
    case realtime
    case recent
    case staticKnowledge
    case userScopedData
    case unspecified
}

// MARK: - 纯跨平台工具契约注册表与文本调用解析器

public struct ToolContractDescriptor: Sendable, Equatable {
    public let name: String
    public let description: String
    public let parameters: String
    public let phoneGroundContract: PhoneGroundToolContract?
    public let requiredParameters: [String]
    public let requiredAnyOfParameters: [String]
    public let aliases: [String]
    public let isParameterless: Bool
    public let skipFollowUp: Bool

    public init(
        name: String,
        description: String,
        parameters: String,
        phoneGroundContract: PhoneGroundToolContract? = nil,
        requiredParameters: [String] = [],
        requiredAnyOfParameters: [String] = [],
        aliases: [String] = [],
        isParameterless: Bool = false,
        skipFollowUp: Bool = false
    ) {
        self.name = name
        self.description = description
        self.parameters = parameters
        self.phoneGroundContract = phoneGroundContract
        self.requiredParameters = requiredParameters
        self.requiredAnyOfParameters = requiredAnyOfParameters
        self.aliases = aliases
        self.isParameterless = isParameterless
        self.skipFollowUp = skipFollowUp
    }

    public func validates(arguments: [String: Any]) -> Bool {
        if isParameterless {
            return arguments.isEmpty
        }

        for parameter in requiredParameters {
            guard Self.hasMeaningfulValue(arguments[parameter]) else {
                return false
            }
        }

        if !requiredAnyOfParameters.isEmpty,
           !requiredAnyOfParameters.contains(where: { Self.hasMeaningfulValue(arguments[$0]) }) {
            return false
        }

        return true
    }

    private static func hasMeaningfulValue(_ value: Any?) -> Bool {
        switch value {
        case let string as String:
            return !string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case let array as [Any]:
            return !array.isEmpty
        case let dictionary as [String: Any]:
            return !dictionary.isEmpty
        case nil, is NSNull:
            return false
        default:
            return true
        }
    }
}

public final class ToolContractRegistry {
    private var tools: [String: ToolContractDescriptor] = [:]
    private var aliasIndex: [String: String] = [:]

    public init(descriptors: [ToolContractDescriptor] = []) {
        for descriptor in descriptors {
            register(descriptor)
        }
    }

    public func register(_ descriptor: ToolContractDescriptor) {
        tools[descriptor.name] = descriptor
        let normalizedCanonical = Self.normalizeLookupKey(descriptor.name)
        if !normalizedCanonical.isEmpty && normalizedCanonical != descriptor.name {
            aliasIndex[normalizedCanonical] = descriptor.name
        }
        for alias in descriptor.aliases {
            let normalizedAlias = Self.normalizeLookupKey(alias)
            guard !normalizedAlias.isEmpty else { continue }
            aliasIndex[normalizedAlias] = descriptor.name
        }
    }

    public func unregister(name: String) {
        let canonical = canonicalName(for: name) ?? name
        tools.removeValue(forKey: canonical)
        aliasIndex = aliasIndex.filter { $0.value != canonical }
    }

    public func find(name: String) -> ToolContractDescriptor? {
        if let tool = tools[name] { return tool }
        if let resolved = canonicalName(for: name) { return tools[resolved] }
        return nil
    }

    public var allToolNames: [String] {
        Array(tools.keys).sorted()
    }

    public func canonicalName(for rawName: String) -> String? {
        let normalized = Self.normalizeLookupKey(rawName)
        guard !normalized.isEmpty else { return nil }
        if tools[normalized] != nil { return normalized }
        if let mapped = aliasIndex[normalized] { return mapped }
        return nil
    }

    public func validatesArguments(_ arguments: [String: Any], for toolName: String) -> Bool {
        find(name: toolName)?.validates(arguments: arguments) ?? false
    }

    public func phoneGroundContract(for toolName: String) -> PhoneGroundToolContract? {
        find(name: toolName)?.phoneGroundContract
    }

    private static func normalizeLookupKey(_ rawName: String) -> String {
        rawName
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "_", with: "-")
            .lowercased()
    }
}

public enum ToolCallTextParser {
    public static let protocolTools: Set<String> = ["load_skill", "list_skills"]

    public static func canonicalToolName(
        _ toolName: String,
        preferredSkillId: String? = nil,
        canonicalLookup: (String) -> String?,
        skillAllowedToolsProvider: ((String) -> [String])? = nil
    ) -> String {
        let normalizedToolName = toolName
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "_", with: "-")
            .lowercased()

        switch normalizedToolName {
        case "load-skill":
            return "load_skill"
        case "list-skills", "list-skill", "listskills":
            return "list_skills"
        default:
            break
        }

        if let canonical = canonicalLookup(normalizedToolName) {
            return canonical
        }

        if let preferredSkillId, let allowedTools = skillAllowedToolsProvider?(preferredSkillId) {
            if allowedTools.contains(normalizedToolName) {
                return normalizedToolName
            }

            let prefix = preferredSkillId.lowercased() + "-"
            let suffixMatches = allowedTools.filter { allowedTool in
                let normalizedAllowed = allowedTool.lowercased()
                if normalizedAllowed.hasSuffix("-" + normalizedToolName) {
                    return true
                }
                return normalizedAllowed.replacingOccurrences(of: prefix, with: "") == normalizedToolName
            }
            if suffixMatches.count == 1, let match = suffixMatches.first {
                return match
            }

            if allowedTools.count == 1, let onlyTool = allowedTools.first {
                let strippedPrefix = onlyTool.lowercased().replacingOccurrences(of: prefix, with: "")
                if strippedPrefix.contains(normalizedToolName) || normalizedToolName.contains(strippedPrefix) {
                    return onlyTool
                }
            }
        }

        return normalizedToolName
    }

    public static func parseJSONObject(_ text: String) -> [String: Any]? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let candidates: [String] = {
            if trimmed.hasPrefix("```json") || trimmed.hasPrefix("```") {
                let stripped = trimmed
                    .replacingOccurrences(of: "```json", with: "")
                    .replacingOccurrences(of: "```", with: "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                return [stripped]
            }

            if let start = trimmed.firstIndex(of: "{"),
               let end = trimmed.lastIndex(of: "}"),
               start <= end {
                return [trimmed, String(trimmed[start...end])]
            }

            return [trimmed]
        }()

        for candidate in candidates {
            guard let data = candidate.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                continue
            }
            return object
        }

        return nil
    }

    public static func rawParseToolCalls(_ text: String) -> [RuntimeToolCall] {
        var results: [RuntimeToolCall] = []
        let patterns = [
            "<tool_call>\\s*(\\{.*?\\})\\s*</tool_call>",
            "```json\\s*(\\{.*?\\})\\s*```",
            "<function_call>\\s*(\\{.*?\\})\\s*</function_call>"
        ]
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: .dotMatchesLineSeparators) else { continue }
            let range = NSRange(text.startIndex..., in: text)
            let matches = regex.matches(in: text, range: range)
            for match in matches {
                if let jsonRange = Range(match.range(at: 1), in: text) {
                    let json = String(text[jsonRange])
                    if let data = json.data(using: .utf8),
                       let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                       let name = dict["name"] as? String {
                        results.append(
                            RuntimeToolCall(
                                name: name,
                                arguments: dict["arguments"] as? [String: Any] ?? [:],
                                source: .textProtocol,
                                rawPayload: json
                            )
                        )
                    }
                }
            }
            if !results.isEmpty { break }
        }
        return results
    }

    public static func parseRuntimeToolCalls(
        _ text: String,
        registry: ToolContractRegistry,
        loadSkillNormalizer: (([String: Any]) -> [String: Any]?)? = nil
    ) -> [RuntimeToolCall] {
        rawParseToolCalls(text).compactMap { call in
            let canonical = canonicalToolName(
                call.name,
                canonicalLookup: { registry.canonicalName(for: $0) }
            )
            if canonical == "load_skill" {
                let normalizedArgs: [String: Any]
                if let loadSkillNormalizer {
                    guard let normalized = loadSkillNormalizer(call.arguments) else {
                        return nil
                    }
                    normalizedArgs = normalized
                } else {
                    normalizedArgs = call.arguments
                }
                return RuntimeToolCall(
                    name: canonical,
                    arguments: normalizedArgs,
                    source: call.source,
                    callID: call.callID,
                    rawPayload: call.rawPayload
                )
            }
            if protocolTools.contains(canonical) || registry.find(name: canonical) != nil {
                return RuntimeToolCall(
                    name: canonical,
                    arguments: call.arguments,
                    source: call.source,
                    callID: call.callID,
                    rawPayload: call.rawPayload
                )
            }
            return nil
        }
    }
}
