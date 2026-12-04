import Foundation

// MARK: - iOS 27 FoundationModels 纯跨平台候选、路由决策与工具 Schema 描述模型

public struct IOS27FoundationSkillToolCandidate: Equatable, Sendable {
    public let name: String
    public let description: String
    public let parameters: String
    public let isParameterless: Bool

    public init(
        name: String,
        description: String,
        parameters: String,
        isParameterless: Bool
    ) {
        self.name = name
        self.description = description
        self.parameters = parameters
        self.isParameterless = isParameterless
    }
}

public struct IOS27FoundationSkillCandidate: Equatable, Sendable {
    public let id: String
    public let displayName: String
    public let description: String
    public let type: String
    public let triggers: [String]
    public let exampleQueries: [String]
    public let tools: [IOS27FoundationSkillToolCandidate]

    public init(
        id: String,
        displayName: String,
        description: String,
        type: String,
        triggers: [String],
        exampleQueries: [String],
        tools: [IOS27FoundationSkillToolCandidate]
    ) {
        self.id = id
        self.displayName = displayName
        self.description = description
        self.type = type
        self.triggers = triggers
        self.exampleQueries = exampleQueries
        self.tools = tools
    }

    public var promptBlock: String {
        let toolText = tools.isEmpty
            ? "none"
            : tools.map { tool in
                let suffix = tool.isParameterless ? " (no arguments)" : ""
                let parameters = Self.compact(tool.parameters, limit: 180)
                let parameterText = parameters.isEmpty ? "" : " Parameters: \(parameters)"
                return "\(tool.name)\(suffix): \(Self.compact(tool.description, limit: 120)).\(parameterText)"
            }.joined(separator: "; ")
        let triggerText = triggers.isEmpty
            ? "none"
            : triggers.prefix(10).map { Self.compact($0, limit: 40) }.joined(separator: ", ")
        let exampleText = exampleQueries.isEmpty
            ? "none"
            : exampleQueries.prefix(4).map { Self.compact($0, limit: 80) }.joined(separator: " | ")

        return """
        - id: \(id)
          name: \(Self.compact(displayName, limit: 80))
          type: \(type)
          description: \(Self.compact(description, limit: 180))
          tools: \(toolText)
          triggers: \(triggerText)
          examples: \(exampleText)
        """
    }

    private static func compact(_ rawValue: String, limit: Int) -> String {
        let normalized = rawValue
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard normalized.count > limit else { return normalized }
        return String(normalized.prefix(limit))
    }
}

public struct IOS27GeneratedSkillRoute: Equatable, Sendable {
    public let action: String
    public let skillID: String
    public let toolName: String
    public let confidence: Double
    public let reason: String

    public init(
        action: String,
        skillID: String,
        toolName: String,
        confidence: Double,
        reason: String
    ) {
        self.action = action
        self.skillID = skillID
        self.toolName = toolName
        self.confidence = confidence
        self.reason = reason
    }
}

public enum IOS27SkillRouteDecisionMapper {

    public static let routerInstructions = """
    You are PhoneClaw's conservative fallback skill router.
    Use the provided schema. Return useSkill only when the user clearly asks PhoneClaw
    to perform an action through one of the listed Skills. Return answerDirectly only
    for explanation, definition, summary, or ordinary chat requests that need no tool.
    Return askClarification when a matching Skill exists but required details are missing.
    Do not invent skill IDs or tool names.
    """

    public static func buildPrompt(
        for request: String,
        candidates: [IOS27FoundationSkillCandidate]
    ) -> String {
        let availableSkills = candidates
            .sorted { $0.id < $1.id }
            .map(\.promptBlock)
            .joined(separator: "\n")

        return """
        Route this request.

        User request:
        \(request)

        Available Skills (use the id exactly):
        \(availableSkills)

        Decision hints:
        - Return useSkill only when the request clearly matches one listed skill id, name, description, trigger, example, or tool.
        - Return askClarification when one listed skill matches but required details appear missing.
        - For skillID, choose one schema-provided skill id exactly.
        - For toolName, choose one schema-provided tool name for that skill, or none when tool choice should be decided later.
        - Explanation, definition, introduction, or summary requests => answerDirectly/none/none.
        - Never answerDirectly for a request that should read or change private device/app state.
        - Do not invent skill IDs or tool names that are not listed above.
        """
    }

    public static func skillIDChoices(from candidates: [IOS27FoundationSkillCandidate]) -> [String] {
        uniqueSorted(candidates.map(\.id) + ["none"])
    }

    public static func toolChoices(from candidates: [IOS27FoundationSkillCandidate]) -> [String] {
        uniqueSorted(candidates.flatMap { $0.tools.map(\.name) } + ["none"])
    }

    public static func decision(
        from route: IOS27GeneratedSkillRoute,
        candidates: [IOS27FoundationSkillCandidate],
        minimumConfidence: Double = 0.82
    ) -> GuardedSkillRouteDecision? {
        guard route.confidence >= minimumConfidence else {
            return nil
        }

        switch route.action {
        case "answerDirectly":
            return GuardedSkillRouteDecision(
                action: .answerDirectly,
                skillID: nil,
                reason: "foundation_direct_answer"
            )
        case "useSkill", "askClarification":
            guard let skillID = resolvedSkillID(route.skillID, candidates: candidates),
                  let candidate = candidates.first(where: { $0.id == skillID }),
                  isSupportedRoute(candidate: candidate, toolName: route.toolName) else {
                return nil
            }
            let reasonPrefix = route.action == "askClarification"
                ? "foundation_clarification"
                : "foundation"
            return GuardedSkillRouteDecision(
                action: .useSkill,
                skillID: skillID,
                reason: "\(reasonPrefix)_\(normalizedReason(route.reason))"
            )
        default:
            return nil
        }
    }

    public static func noDecisionReason(
        for route: IOS27GeneratedSkillRoute,
        candidates: [IOS27FoundationSkillCandidate],
        minimumConfidence: Double = 0.82
    ) -> String {
        guard route.confidence >= minimumConfidence else {
            return "below_confidence"
        }

        switch route.action {
        case "useSkill", "askClarification":
            guard let skillID = resolvedSkillID(route.skillID, candidates: candidates) else {
                return "missing_skill"
            }
            guard let candidate = candidates.first(where: { $0.id == skillID }),
                  isSupportedRoute(candidate: candidate, toolName: route.toolName) else {
                return "unsupported_tool"
            }
            return "unhandled_skill"
        case "answerDirectly":
            return "direct_answer"
        default:
            return "unknown_action"
        }
    }

    public static func resolvedSkillID(
        _ rawValue: String,
        candidates: [IOS27FoundationSkillCandidate]
    ) -> String? {
        let normalized = normalizedIdentifier(rawValue)
        guard !normalized.isEmpty, normalized != "null", normalized != "none" else { return nil }

        for candidate in candidates {
            let ids = [candidate.id, candidate.displayName]
            if ids.contains(where: { normalizedIdentifier($0) == normalized }) {
                return candidate.id
            }
        }
        return nil
    }

    public static func isSupportedRoute(
        candidate: IOS27FoundationSkillCandidate,
        toolName: String
    ) -> Bool {
        let normalizedTool = normalizedIdentifier(toolName)
        if normalizedTool.isEmpty || normalizedTool == "null" || normalizedTool == "none" {
            return true
        }

        return candidate.tools.contains { tool in
            normalizedIdentifier(tool.name) == normalizedTool
        }
    }

    public static func decodedRoute(fromJSONString jsonString: String) -> IOS27GeneratedSkillRoute? {
        guard let data = jsonString.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }

        return IOS27GeneratedSkillRoute(
            action: stringValue(object["action"]),
            skillID: stringValue(object["skillID"]),
            toolName: stringValue(object["toolName"]),
            confidence: doubleValue(object["confidence"]),
            reason: stringValue(object["reason"])
        )
    }

    private static func uniqueSorted(_ values: [String]) -> [String] {
        Array(Set(values.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }))
            .sorted()
    }

    private static func stringValue(_ value: Any?) -> String {
        switch value {
        case let value as String:
            return value
        case let value as NSNumber:
            return value.stringValue
        case _ as NSNull, .none:
            return "none"
        default:
            return String(describing: value ?? "none")
        }
    }

    private static func doubleValue(_ value: Any?) -> Double {
        switch value {
        case let value as Double:
            return value
        case let value as NSNumber:
            return value.doubleValue
        case let value as String:
            return Double(value) ?? 0
        default:
            return 0
        }
    }

    private static func normalizedIdentifier(_ rawValue: String) -> String {
        rawValue
            .folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: .current)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "_", with: "-")
            .lowercased()
    }

    private static func normalizedReason(_ rawValue: String) -> String {
        let lowered = rawValue.lowercased()
        let scalars = lowered.unicodeScalars.map { scalar -> Character in
            if CharacterSet.alphanumerics.contains(scalar) || scalar == "_" || scalar == "-" {
                return Character(scalar)
            }
            return "_"
        }
        let compacted = String(scalars)
            .split(separator: "_")
            .joined(separator: "_")
            .trimmingCharacters(in: CharacterSet(charactersIn: "_-"))
        guard !compacted.isEmpty else { return "model_reason" }
        return String(compacted.prefix(64))
    }
}

// MARK: - iOS 27 原生工具 Schema 纯描述与解析器

public enum IOS27ToolSchemaFieldType: String, Sendable, Equatable {
    case string
    case boolean
    case integer
    case number
    case array
    case object

    public init(rawTypeName: String) {
        switch rawTypeName.lowercased() {
        case "boolean", "bool":
            self = .boolean
        case "integer", "int":
            self = .integer
        case "number", "double", "float":
            self = .number
        case "array":
            self = .array
        case "object":
            self = .object
        default:
            self = .string
        }
    }
}

public struct IOS27ToolSchemaPropertySpec: Sendable, Equatable {
    public let name: String
    public let description: String?
    public let type: IOS27ToolSchemaFieldType
    public let isOptional: Bool

    public init(
        name: String,
        description: String?,
        type: IOS27ToolSchemaFieldType,
        isOptional: Bool
    ) {
        self.name = name
        self.description = description
        self.type = type
        self.isOptional = isOptional
    }
}

public struct IOS27ToolSchemaDescriptor: Sendable, Equatable {
    public let schemaName: String
    public let schemaDescription: String
    public let properties: [IOS27ToolSchemaPropertySpec]

    public init(
        schemaName: String,
        schemaDescription: String,
        properties: [IOS27ToolSchemaPropertySpec]
    ) {
        self.schemaName = schemaName
        self.schemaDescription = schemaDescription
        self.properties = properties
    }
}

public enum IOS27ToolSchemaBuilder {
    private static let schemaNamePrefix = "PhoneClawToolArguments_"

    public static func buildDescriptor(for tool: ToolContractDescriptor) -> IOS27ToolSchemaDescriptor {
        IOS27ToolSchemaDescriptor(
            schemaName: schemaName(for: tool.name),
            schemaDescription: schemaDescription(for: tool),
            properties: schemaProperties(for: tool)
        )
    }

    public static func schemaName(for rawName: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "_"))
        let cleaned = rawName.unicodeScalars.map { scalar in
            allowed.contains(scalar) ? Character(scalar) : "_"
        }
        return schemaNamePrefix + String(cleaned)
    }

    public static func schemaDescription(for tool: ToolContractDescriptor) -> String {
        var parts = ["Arguments for \(tool.name). \(tool.parameters)"]
        if !tool.requiredAnyOfParameters.isEmpty {
            parts.append("At least one of these parameters should be present: \(tool.requiredAnyOfParameters.joined(separator: ", ")).")
        }
        return parts.joined(separator: " ")
    }

    public static func schemaProperties(for tool: ToolContractDescriptor) -> [IOS27ToolSchemaPropertySpec] {
        if tool.isParameterless {
            return []
        }
        if let jsonProperties = jsonParameterProperties(for: tool) {
            return jsonProperties
        }
        return colonParameterProperties(for: tool)
    }

    public static func jsonParameterProperties(for tool: ToolContractDescriptor) -> [IOS27ToolSchemaPropertySpec]? {
        guard let data = tool.parameters.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }

        let properties = object.keys.sorted().compactMap { name -> IOS27ToolSchemaPropertySpec? in
            guard let spec = object[name] as? [String: Any] else { return nil }
            let description = spec["description"] as? String
            let typeName = (spec["type"] as? String) ?? "string"
            let required = (spec["required"] as? Bool) ?? tool.requiredParameters.contains(name)
            return IOS27ToolSchemaPropertySpec(
                name: name,
                description: description,
                type: IOS27ToolSchemaFieldType(rawTypeName: typeName),
                isOptional: !required
            )
        }
        return properties.isEmpty ? nil : properties
    }

    public static func colonParameterProperties(for tool: ToolContractDescriptor) -> [IOS27ToolSchemaPropertySpec] {
        let separators = CharacterSet(charactersIn: ",，;；\n")
        return tool.parameters
            .components(separatedBy: separators)
            .compactMap { segment -> IOS27ToolSchemaPropertySpec? in
                let parts = segment.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
                guard parts.count == 2 else { return nil }
                let name = parts[0]
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .replacingOccurrences(of: " ", with: "_")
                guard !name.isEmpty,
                      name.range(of: #"^[A-Za-z_][A-Za-z0-9_-]*$"#, options: .regularExpression) != nil else {
                    return nil
                }
                let description = parts[1].trimmingCharacters(in: .whitespacesAndNewlines)
                return IOS27ToolSchemaPropertySpec(
                    name: name,
                    description: description.isEmpty ? nil : description,
                    type: .string,
                    isOptional: !tool.requiredParameters.contains(name)
                )
            }
    }
}
