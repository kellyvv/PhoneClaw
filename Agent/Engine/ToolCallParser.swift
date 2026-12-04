import Foundation
import PhoneClawCore

extension AgentEngine {

    // MARK: - 工具名归一化

    func canonicalToolName(
        _ toolName: String,
        arguments: [String: Any],
        preferredSkillId: String? = nil
    ) -> String {
        _ = arguments
        return ToolCallTextParser.canonicalToolName(
            toolName,
            preferredSkillId: preferredSkillId,
            canonicalLookup: { self.toolRegistry.canonicalName(for: $0) },
            skillAllowedToolsProvider: { rawSkillId in
                let resolvedSkillId = self.skillRegistry.canonicalSkillId(for: rawSkillId)
                return self.registeredTools(for: resolvedSkillId).map(\.name)
            }
        )
    }

    // MARK: - JSON 解析

    func parseJSONObject(_ text: String) -> [String: Any]? {
        ToolCallTextParser.parseJSONObject(text)
    }

    private func normalizeLoadSkillArguments(_ arguments: [String: Any]) -> [String: Any]? {
        let rawSkillName = ((arguments["skill"] as? String) ?? (arguments["name"] as? String) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawSkillName.isEmpty else { return nil }

        let directSkillId = skillRegistry.canonicalSkillId(for: rawSkillName)
        let resolvedSkillId: String? = {
            if let def = skillRegistry.getDefinition(directSkillId), def.isEnabled {
                return directSkillId
            }

            return skillRegistry.discoverSkills().first { definition in
                guard definition.isEnabled else { return false }
                let candidates = [
                    definition.id,
                    definition.metadata.name,
                    definition.metadata.localizedNameZh ?? "",
                    definition.metadata.displayName
                ]
                return candidates.contains { candidate in
                    guard !candidate.isEmpty else { return false }
                    if candidate.compare(
                        rawSkillName,
                        options: [.caseInsensitive, .diacriticInsensitive],
                        range: nil,
                        locale: .current
                    ) == .orderedSame {
                        return true
                    }
                    return rawSkillName.localizedCaseInsensitiveContains(candidate)
                }
            }?.id
        }()

        guard let resolvedSkillId else { return nil }

        var normalizedArguments = arguments
        normalizedArguments["skill"] = resolvedSkillId
        return normalizedArguments
    }

    // MARK: - tool_call 文本解析

    func parseToolCall(_ text: String) -> (name: String, arguments: [String: Any])? {
        return parseAllToolCalls(text).first
    }

    func parseAllToolCalls(_ text: String) -> [(name: String, arguments: [String: Any])] {
        parseRuntimeToolCalls(text).map { ($0.name, $0.arguments) }
    }

    func parseRuntimeToolCalls(_ text: String) -> [RuntimeToolCall] {
        let raw = ToolCallTextParser.rawParseToolCalls(text)
        return raw.compactMap { call in
            let canonical = canonicalToolName(call.name, arguments: call.arguments)
            if canonical == "load_skill" {
                guard let normalizedArguments = normalizeLoadSkillArguments(call.arguments) else {
                    log("[Parser] dropped invalid load_skill request: \(call.arguments)")
                    return nil
                }
                return RuntimeToolCall(
                    name: canonical,
                    arguments: normalizedArguments,
                    source: call.source,
                    callID: call.callID,
                    rawPayload: call.rawPayload
                )
            }
            if ToolCallTextParser.protocolTools.contains(canonical) {
                return RuntimeToolCall(
                    name: canonical,
                    arguments: call.arguments,
                    source: call.source,
                    callID: call.callID,
                    rawPayload: call.rawPayload
                )
            }
            if toolRegistry.find(name: canonical) != nil {
                return RuntimeToolCall(
                    name: canonical,
                    arguments: call.arguments,
                    source: call.source,
                    callID: call.callID,
                    rawPayload: call.rawPayload
                )
            }
            log("[Parser] dropped invalid tool_call: \(call.name) (canonical: \(canonical))")
            return nil
        }
    }
}
