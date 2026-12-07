import Foundation
import PhoneClawCore

#if canImport(FoundationModels, _version: 2.0) && canImport(CoreAI)
import FoundationModels
#endif

struct IOS27FoundationSkillRouteResult {
    let decision: GuardedSkillRouteDecision?
    let diagnostics: IOS27FoundationSkillRouteDiagnostics
}

struct IOS27FoundationSkillRouteDiagnostics {
    let availability: String
    let prewarmMilliseconds: Int?
    let routeMilliseconds: Int?
    let inputTokens: Int?
    let cachedInputTokens: Int?
    let outputTokens: Int?
    let reasoningTokens: Int?
    let totalTokens: Int?
    let confidence: Double?
    let rawAction: String?
    let rawSkillID: String?
    let rawToolName: String?
    let reason: String
    let errorDescription: String?
}

enum IOS27FoundationSkillRouter {
    static var isSystemModelAvailable: Bool {
        guard HotfixFeatureFlags.enableIOS27FoundationRouter else { return false }
        #if canImport(FoundationModels, _version: 2.0) && canImport(CoreAI)
        if #available(iOS 27.0, macOS 27.0, *) {
            if case .available = SystemLanguageModel.default.availability {
                return true
            }
        }
        return false
        #else
        return false
        #endif
    }

    static func route(
        for userQuestion: String,
        candidates: [IOS27FoundationSkillCandidate],
        minimumConfidence: Double = 0.82
    ) async -> IOS27FoundationSkillRouteResult? {
        guard HotfixFeatureFlags.enableIOS27FoundationRouter else { return nil }
        let routeCandidates = candidates.filter { !$0.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        guard !routeCandidates.isEmpty else { return nil }

        #if canImport(FoundationModels, _version: 2.0) && canImport(CoreAI)
        if #available(iOS 27.0, macOS 27.0, *) {
            return await IOS27FoundationSkillRouterRuntime.route(
                for: userQuestion,
                candidates: routeCandidates,
                minimumConfidence: minimumConfidence
            )
        }
        return nil
        #else
        _ = userQuestion
        _ = minimumConfidence
        return nil
        #endif
    }
}

#if canImport(FoundationModels, _version: 2.0) && canImport(CoreAI)
@available(iOS 27.0, macOS 27.0, *)
private enum IOS27FoundationSkillRouterRuntime {
    static func route(
        for userQuestion: String,
        candidates: [IOS27FoundationSkillCandidate],
        minimumConfidence: Double
    ) async -> IOS27FoundationSkillRouteResult? {
        let normalized = userQuestion.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return nil }

        let model = SystemLanguageModel.default
        let availability = availabilityDescription(model.availability)
        guard case .available = model.availability else {
            return IOS27FoundationSkillRouteResult(
                decision: nil,
                diagnostics: IOS27FoundationSkillRouteDiagnostics(
                    availability: availability,
                    prewarmMilliseconds: nil,
                    routeMilliseconds: nil,
                    inputTokens: nil,
                    cachedInputTokens: nil,
                    outputTokens: nil,
                    reasoningTokens: nil,
                    totalTokens: nil,
                    confidence: nil,
                    rawAction: nil,
                    rawSkillID: nil,
                    rawToolName: nil,
                    reason: "model_unavailable",
                    errorDescription: nil
                )
            )
        }

        let routeStart = ProcessInfo.processInfo.systemUptime
        var prewarmMilliseconds: Int?
        do {
            let session = LanguageModelSession(
                model: model,
                instructions: IOS27SkillRouteDecisionMapper.routerInstructions
            )
            let prewarmStart = ProcessInfo.processInfo.systemUptime
            session.prewarm()
            prewarmMilliseconds = milliseconds(since: prewarmStart)

            let routeSchema = try routeGenerationSchema(candidates: candidates)
            let response = try await session.respond(
                to: IOS27SkillRouteDecisionMapper.buildPrompt(for: normalized, candidates: candidates),
                schema: routeSchema,
                options: GenerationOptions(
                    samplingMode: .greedy,
                    maximumResponseTokens: 96,
                    toolCallingMode: .disallowed
                ),
                contextOptions: ContextOptions(includeSchemaInPrompt: true),
                metadata: [
                    "phoneclaw_component": "skill_router",
                    "phoneclaw_router": "foundation"
                ]
            )
            guard let route = IOS27SkillRouteDecisionMapper.decodedRoute(fromJSONString: response.content.jsonString) else {
                throw IOS27FoundationRouteDecodeError.invalidContent
            }
            let decision = IOS27SkillRouteDecisionMapper.decision(
                from: route,
                candidates: candidates,
                minimumConfidence: minimumConfidence
            )
            let routeMilliseconds = milliseconds(since: routeStart)

            return IOS27FoundationSkillRouteResult(
                decision: decision,
                diagnostics: IOS27FoundationSkillRouteDiagnostics(
                    availability: availability,
                    prewarmMilliseconds: prewarmMilliseconds,
                    routeMilliseconds: routeMilliseconds,
                    inputTokens: response.usage.input.totalTokenCount,
                    cachedInputTokens: response.usage.input.cachedTokenCount,
                    outputTokens: response.usage.output.totalTokenCount,
                    reasoningTokens: response.usage.output.reasoningTokenCount,
                    totalTokens: response.usage.totalTokenCount,
                    confidence: route.confidence,
                    rawAction: route.action,
                    rawSkillID: route.skillID,
                    rawToolName: route.toolName,
                    reason: decision?.reason ?? IOS27SkillRouteDecisionMapper.noDecisionReason(
                        for: route,
                        candidates: candidates,
                        minimumConfidence: minimumConfidence
                    ),
                    errorDescription: nil
                )
            )
        } catch {
            return IOS27FoundationSkillRouteResult(
                decision: nil,
                diagnostics: IOS27FoundationSkillRouteDiagnostics(
                    availability: availability,
                    prewarmMilliseconds: prewarmMilliseconds,
                    routeMilliseconds: milliseconds(since: routeStart),
                    inputTokens: nil,
                    cachedInputTokens: nil,
                    outputTokens: nil,
                    reasoningTokens: nil,
                    totalTokens: nil,
                    confidence: nil,
                    rawAction: nil,
                    rawSkillID: nil,
                    rawToolName: nil,
                    reason: "route_error",
                    errorDescription: sanitizedLogValue(String(describing: error))
                )
            )
        }
    }

    private static func routeGenerationSchema(candidates: [IOS27FoundationSkillCandidate]) throws -> GenerationSchema {
        let skillIDChoices = IOS27SkillRouteDecisionMapper.skillIDChoices(from: candidates)
        let toolChoices = IOS27SkillRouteDecisionMapper.toolChoices(from: candidates)

        let root = DynamicGenerationSchema(
            name: "PhoneClawSkillRoute",
            description: "A PhoneClaw skill routing decision.",
            properties: [
                DynamicGenerationSchema.Property(
                    name: "action",
                    description: "Routing action.",
                    schema: DynamicGenerationSchema(
                        name: "PhoneClawSkillRouteAction",
                        anyOf: ["answerDirectly", "useSkill", "askClarification"]
                    )
                ),
                DynamicGenerationSchema.Property(
                    name: "skillID",
                    description: "Selected skill identifier. Use none when no skill is selected.",
                    schema: DynamicGenerationSchema(
                        name: "PhoneClawSkillRouteSkillID",
                        anyOf: skillIDChoices
                    )
                ),
                DynamicGenerationSchema.Property(
                    name: "toolName",
                    description: "Selected tool name from the selected skill, or none.",
                    schema: DynamicGenerationSchema(
                        name: "PhoneClawSkillRouteToolName",
                        anyOf: toolChoices
                    )
                ),
                DynamicGenerationSchema.Property(
                    name: "confidence",
                    description: "Confidence from 0.0 to 1.0.",
                    schema: DynamicGenerationSchema(
                        type: Double.self,
                        guides: [.range(0.0...1.0)]
                    )
                ),
                DynamicGenerationSchema.Property(
                    name: "reason",
                    description: "Short reason for the routing decision.",
                    schema: DynamicGenerationSchema(type: String.self)
                )
            ]
        )

        return try GenerationSchema(root: root, dependencies: [])
    }

    private static func availabilityDescription(_ availability: SystemLanguageModel.Availability) -> String {
        switch availability {
        case .available:
            return "available"
        case .unavailable(let reason):
            switch reason {
            case .deviceNotEligible:
                return "unavailable_device_not_eligible"
            case .appleIntelligenceNotEnabled:
                return "unavailable_apple_intelligence_not_enabled"
            case .modelNotReady:
                return "unavailable_model_not_ready"
            @unknown default:
                return "unavailable_unknown"
            }
        @unknown default:
            return "unknown"
        }
    }

    private static func milliseconds(since start: TimeInterval) -> Int {
        Int(((ProcessInfo.processInfo.systemUptime - start) * 1000).rounded())
    }

    private static func sanitizedLogValue(_ rawValue: String) -> String {
        rawValue
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .prefix(160)
            .description
    }
}

@available(iOS 27.0, macOS 27.0, *)
private enum IOS27FoundationRouteDecodeError: Error {
    case invalidContent
}
#endif
