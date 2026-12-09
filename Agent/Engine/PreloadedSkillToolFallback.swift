import CoreImage
import Foundation
import PhoneClawCore

enum SingleToolExtractionOutcome {
    case toolCall(name: String, arguments: [String: Any])
    case needsClarification(String)
    case failed
}

extension AgentEngine {

    // MARK: - 单 Skill 自动 / 引导式工具调用

    func autoToolCallForLoadedSkills(
        skillIds: [String],
        allowedToolNames: [String]? = nil
    ) -> (name: String, arguments: [String: Any])? {
        let uniqueSkillIds = Array(NSOrderedSet(array: skillIds)) as? [String] ?? skillIds

        guard uniqueSkillIds.count == 1,
              let skillId = uniqueSkillIds.first,
              skillRegistry.isSkillEnabled(skillId) else {
            return nil
        }

        let tools = registeredTools(for: skillId, allowedToolNames: allowedToolNames)
        guard tools.count == 1,
              let tool = tools.first,
              tool.isParameterless else {
            return nil
        }

        return (tool.name, [:])
    }

    func extractToolCallForLoadedSkills(
        originalPrompt: String,
        userQuestion: String,
        skillInstructions: String,
        skillIds: [String],
        images: [CIImage],
        allowedToolNames: [String]? = nil,
        turnContext: GenerationTurnContext? = nil
    ) async -> SingleToolExtractionOutcome {
        let uniqueSkillIds = Array(NSOrderedSet(array: skillIds)) as? [String] ?? skillIds
        guard uniqueSkillIds.count == 1,
              let skillId = uniqueSkillIds.first else {
            return .failed
        }

        let tools = registeredTools(for: skillId, allowedToolNames: allowedToolNames)
            .filter { !$0.isParameterless }
        guard !tools.isEmpty else {
            return .failed
        }

        if tools.count == 1, let tool = tools.first {
            let extractionPrompt = PromptBuilder.buildSingleToolArgumentsPrompt(
                originalPrompt: originalPrompt,
                userQuestion: userQuestion,
                skillInstructions: skillInstructions,
                toolName: tool.name,
                toolParameters: tool.parameters,
                includeTimeAnchor: requiresTimeAnchor(forSkillId: skillId),
                currentImageCount: images.count
            )

            if let raw = await streamLLM(prompt: extractionPrompt, images: images, turnContext: turnContext) {
                let cleaned = cleanOutput(raw)
                if let payload = parseJSONObject(cleaned) {
                    if let clarification = payload["_needs_clarification"] as? String,
                       !clarification.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines).isEmpty {
                        return .needsClarification(clarification)
                    }

                    if toolRegistry.validatesArguments(payload, for: tool.name) {
                        return .toolCall(name: tool.name, arguments: payload)
                    }
                }
            }

            return .failed
        }

        let allowedToolsSummary = tools.map {
            "- \($0.name): \($0.description)\n  参数: \($0.parameters)"
        }.joined(separator: "\n")

        let extractionPrompt = PromptBuilder.buildSkillToolSelectionPrompt(
            originalPrompt: originalPrompt,
            userQuestion: userQuestion,
            skillInstructions: skillInstructions,
            allowedToolsSummary: allowedToolsSummary,
            includeTimeAnchor: requiresTimeAnchor(forSkillId: skillId),
            currentImageCount: images.count
        )

        if let raw = await streamLLM(prompt: extractionPrompt, images: images, turnContext: turnContext) {
            let cleaned = cleanOutput(raw)
            if let payload = parseJSONObject(cleaned) {
                if let clarification = payload["_needs_clarification"] as? String,
                   !clarification.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines).isEmpty {
                    return .needsClarification(clarification)
                }

                if let rawName = payload["name"] as? String,
                   let arguments = payload["arguments"] as? [String: Any] {
                    let toolName = canonicalToolName(rawName, arguments: arguments)
                    if tools.contains(where: { $0.name == toolName }),
                       toolRegistry.validatesArguments(arguments, for: toolName) {
                        return .toolCall(name: toolName, arguments: arguments)
                    }
                }
            }
        }

        return .failed
    }

    func canFallbackToPreloadedSkillTool(
        skillIds: [String],
        preloadedSkills: [PromptBuilder.PreloadedSkill]
    ) -> Bool {
        let scopedToolNames = scopedToolNames(for: skillIds, preloadedSkills: preloadedSkills)
        if autoToolCallForLoadedSkills(skillIds: skillIds, allowedToolNames: scopedToolNames) != nil {
            return true
        }

        let uniqueSkillIds = Array(NSOrderedSet(array: skillIds)) as? [String] ?? skillIds
        guard uniqueSkillIds.count == 1,
              let skillId = uniqueSkillIds.first else {
            return false
        }

        return registeredTools(for: skillId, allowedToolNames: scopedToolNames).contains { !$0.isParameterless }
    }

    func scopedToolNames(
        for skillIds: [String],
        preloadedSkills: [PromptBuilder.PreloadedSkill]
    ) -> [String]? {
        let preloadedById = Dictionary(preloadedSkills.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
        let uniqueSkillIds = Array(NSOrderedSet(array: skillIds)) as? [String] ?? skillIds
        guard uniqueSkillIds.count == 1,
              let skillId = uniqueSkillIds.first,
              let preloaded = preloadedById[skillId] else {
            return nil
        }
        return preloaded.allowedTools
    }

    func inferredPriorToolScopeForCorrection(
        skillIds: [String],
        preloadedSkills: [PromptBuilder.PreloadedSkill],
        userQuestion: String
    ) -> [String]? {
        if scopedToolNames(for: skillIds, preloadedSkills: preloadedSkills)?.count == 1 {
            return nil
        }

        let preloadedById = Dictionary(preloadedSkills.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
        let uniqueSkillIds = Array(NSOrderedSet(array: skillIds)) as? [String] ?? skillIds
        guard uniqueSkillIds.count == 1,
              let skillId = uniqueSkillIds.first,
              let artifact = latestRefreshablePriorToolArtifact(),
              artifact.skillId == skillId,
              let artifactToolName = artifact.toolName?.trimmingCharacters(in: .whitespacesAndNewlines),
              !artifactToolName.isEmpty,
              let request = priorToolRequest(from: artifact),
              request.toolName == artifactToolName,
              lastIntegerMention(in: userQuestion) != nil,
              correctableIntegerArgumentKey(in: request.arguments) != nil else {
            return nil
        }

        let allowedTools =
            preloadedById[skillId]?.allowedTools
            ?? skillRegistry.getDefinition(skillId)?.metadata.allowedTools
            ?? []
        guard allowedTools.isEmpty || allowedTools.contains(artifactToolName) else {
            return nil
        }
        return [artifactToolName]
    }

    func compactSkillInstructionsForToolFallback(
        skillIds: [String],
        preloadedSkills: [PromptBuilder.PreloadedSkill]
    ) -> String {
        let preloadedById = Dictionary(preloadedSkills.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
        let uniqueSkillIds = Array(NSOrderedSet(array: skillIds)) as? [String] ?? skillIds

        return uniqueSkillIds.compactMap { skillId -> String? in
            let activationMode =
                preloadedById[skillId]?.activationMode
                ?? skillRegistry.getDefinition(skillId)?.metadata.activationMode
                ?? .prompt
            guard activationMode.injectsPromptMaterial else { return nil }

            let displayName =
                preloadedById[skillId]?.displayName
                ?? skillRegistry.getDefinition(skillId)?.metadata.name
                ?? skillId
            let tools = registeredTools(
                for: skillId,
                allowedToolNames: preloadedById[skillId]?.allowedTools
            )
            let toolTuples = tools.map {
                (
                    name: $0.name,
                    description: $0.description,
                    parameters: $0.parameters,
                    requiredParameters: $0.requiredParameters
                )
            }
            let schema = PromptBuilder.PreloadedSkill.makeCompactSchema(
                skillName: displayName,
                tools: toolTuples
            )
            return "Skill: \(displayName)\n\(schema)"
        }
        .joined(separator: "\n\n")
    }

    func scopedPriorToolContextInstructions(
        scopedToolNames: [String]?
    ) -> String {
        guard let scopedToolNames,
              scopedToolNames.count == 1,
              let scopedToolName = scopedToolNames.first,
              let artifact = latestRefreshablePriorToolArtifact(),
              artifact.toolName == scopedToolName else {
            return ""
        }

        let summary = artifact.promptSummary
        let detail = String(artifact.detail.prefix(2_000))
        return """

        Previous tool context for parameter correction:
        - tool: \(scopedToolName)
        - source: \(artifact.sourceName)
        - summary:
        \(summary)
        - detail:
        \(detail)

        If the current user only corrects a parameter, call the same tool again.
        Preserve the prior metric/entity/query unless the user explicitly changes it.
        Update only the corrected parameter from the current user message.
        """
    }

    func priorToolRequest(from artifact: RecentContextArtifact) -> (toolName: String, arguments: [String: Any])? {
        guard let payload = parseJSONObject(artifact.detail),
              let request = payload["phoneclaw_tool_request"] as? [String: Any],
              let toolName = request["tool"] as? String,
              !toolName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let arguments = request["arguments"] as? [String: Any] else {
            return nil
        }
        return (toolName, arguments)
    }

    func correctedPriorToolCall(
        userQuestion: String,
        scopedToolNames: [String]?
    ) -> (name: String, arguments: [String: Any])? {
        guard let scopedToolNames,
              scopedToolNames.count == 1,
              let scopedToolName = scopedToolNames.first,
              let artifact = latestRefreshablePriorToolArtifact(),
              artifact.toolName == scopedToolName,
              let request = priorToolRequest(from: artifact),
              request.toolName == scopedToolName,
              let correctedInteger = lastIntegerMention(in: userQuestion),
              let correctedKey = correctableIntegerArgumentKey(in: request.arguments) else {
            return nil
        }

        var corrected = request.arguments
        corrected[correctedKey] = correctedInteger

        guard !NSDictionary(dictionary: corrected).isEqual(to: request.arguments),
              toolRegistry.validatesArguments(corrected, for: scopedToolName) else {
            return nil
        }
        return (scopedToolName, corrected)
    }

    func correctableIntegerArgumentKey(in arguments: [String: Any]) -> String? {
        if arguments.keys.contains("days") {
            return "days"
        }

        let numericKeys = arguments.keys.filter { key in
            guard let value = arguments[key] else { return false }
            if value is Bool { return false }
            if let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() {
                return false
            }
            return value is Int
                || value is Double
                || value is Float
                || Int("\(value)") != nil
        }
        guard numericKeys.count == 1 else { return nil }
        return numericKeys.first
    }

    func lastIntegerMention(in text: String) -> Int? {
        let nsText = text as NSString
        let pattern = #"(?<![\d.])\d{1,3}(?![\d.])"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: nsText.length))
        return matches.last.flatMap { Int(nsText.substring(with: $0.range)) }
    }

    func annotateToolResultDetailWithRequest(
        _ detail: String,
        toolName: String,
        arguments: [String: Any]
    ) -> String {
        guard JSONSerialization.isValidJSONObject(arguments),
              var payload = parseJSONObject(detail) else {
            return detail
        }
        payload["phoneclaw_tool_request"] = [
            "tool": toolName,
            "arguments": arguments
        ]
        guard JSONSerialization.isValidJSONObject(payload),
              let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]),
              let encoded = String(data: data, encoding: .utf8) else {
            return detail
        }
        return encoded
    }

    func executePreloadedSkillToolFallback(
        extractionPromptBase: String,
        toolChainPrompt: String,
        userQuestion: String,
        skillIds: [String],
        preloadedSkills: [PromptBuilder.PreloadedSkill],
        images: [CIImage],
        msgIndex: Int,
        fallbackText: String,
        turnContext: GenerationTurnContext? = nil
    ) async {
        let scopedToolNames =
            inferredPriorToolScopeForCorrection(
                skillIds: skillIds,
                preloadedSkills: preloadedSkills,
                userQuestion: userQuestion
            )
            ?? scopedToolNames(for: skillIds, preloadedSkills: preloadedSkills)
        let skillInstructions = compactSkillInstructionsForToolFallback(
            skillIds: skillIds,
            preloadedSkills: preloadedSkills
        ) + scopedPriorToolContextInstructions(scopedToolNames: scopedToolNames)
        guard !skillInstructions.isEmpty else {
            let finalReply = fallbackReplyAfterPreloadedSkillFallbackFailure(fallbackText)
            if messages.indices.contains(msgIndex) {
                messages[msgIndex].update(content: finalReply)
            }
            finishTurn(context: turnContext)
            return
        }
        guard !Task.isCancelled else {
            abandonTurnIfOwner(turnContext, reason: "preloaded_fallback_task_cancelled")
            return
        }

        if let autoCall = autoToolCallForLoadedSkills(skillIds: skillIds, allowedToolNames: scopedToolNames) {
            log("[Agent] preloaded skill fallback auto tool: \(autoCall.name)")
            let syntheticToolCall = syntheticToolCallText(
                name: autoCall.name,
                arguments: autoCall.arguments
            )
            await executeToolChain(
                prompt: toolChainPrompt,
                fullText: syntheticToolCall,
                userQuestion: userQuestion,
                images: images,
                sessionID: turnContext?.sessionID,
                turnContext: turnContext
            )
            return
        }

        if let correctedCall = correctedPriorToolCall(userQuestion: userQuestion, scopedToolNames: scopedToolNames) {
            log("[Agent] preloaded skill fallback corrected previous tool: \(correctedCall.name)")
            let syntheticToolCall = syntheticToolCallText(
                name: correctedCall.name,
                arguments: correctedCall.arguments
            )
            await executeToolChain(
                prompt: toolChainPrompt,
                fullText: syntheticToolCall,
                userQuestion: userQuestion,
                images: images,
                sessionID: turnContext?.sessionID,
                turnContext: turnContext
            )
            return
        }

        let fallbackSessionID = sessionStore.currentSessionID
        let extraction = await extractToolCallForLoadedSkills(
            originalPrompt: extractionPromptBase,
            userQuestion: userQuestion,
            skillInstructions: skillInstructions,
            skillIds: skillIds,
            images: images,
            allowedToolNames: scopedToolNames,
            turnContext: turnContext
        )
        let safeFallbackDraft = sanitizeUserVisibleAbortDraft(fallbackText)
        let isMemoryPressureTurn = coordinator.currentTransaction?.terminationReason == .memoryPressure
        guard !Task.isCancelled else {
            if sessionStore.currentSessionID == fallbackSessionID {
                settleAbortedHeadlessTurnIfNeeded(
                    for: turnContext,
                    targetMessageIndex: msgIndex,
                    draftFallback: (!isMemoryPressureTurn && !safeFallbackDraft.isEmpty) ? safeFallbackDraft : nil
                )
            }
            abandonTurnIfOwner(turnContext, reason: "preloaded_fallback_task_cancelled")
            return
        }
        guard sessionStore.currentSessionID == fallbackSessionID else {
            log("[Agent] preloaded skill fallback abandoned after session change")
            abandonTurnIfOwner(turnContext, reason: "preloaded_fallback_session_changed")
            return
        }
        guard isActiveTurnContinuationValid(turnContext, expectedSessionID: fallbackSessionID) else {
            log("[Agent] preloaded skill fallback abandoned after turn transaction ended or superseded")
            let isCancelledTurn = coordinator.currentTransaction?.state == .cancelling
                || coordinator.currentTransaction?.terminationReason == .userCancelled
            settleAbortedHeadlessTurnIfNeeded(
                for: turnContext,
                targetMessageIndex: msgIndex,
                draftFallback: (isCancelledTurn && !safeFallbackDraft.isEmpty) ? safeFallbackDraft : nil
            )
            abandonTurnIfOwner(turnContext, reason: "preloaded_fallback_turn_inactive")
            return
        }

        switch extraction {
        case .toolCall(let name, let arguments):
            log("[Agent] preloaded skill fallback extracted tool: \(name)")
            let syntheticToolCall = syntheticToolCallText(name: name, arguments: arguments)
            await executeToolChain(
                prompt: toolChainPrompt,
                fullText: syntheticToolCall,
                userQuestion: userQuestion,
                images: images,
                sessionID: fallbackSessionID,
                turnContext: turnContext
            )

        case .needsClarification(let clarification):
            if messages.indices.contains(msgIndex) {
                messages[msgIndex].update(content: clarification)
            }
            finishTurn(context: turnContext)

        case .failed:
            log("[Agent] preloaded skill fallback extraction failed")
            let finalReply = fallbackReplyAfterPreloadedSkillFallbackFailure(fallbackText)
            if messages.indices.contains(msgIndex) {
                messages[msgIndex].update(content: finalReply)
            }
            finishTurn(context: turnContext)
        }
    }

    func fallbackReplyAfterPreloadedSkillFallbackFailure(_ fallbackText: String) -> String {
        let cleaned = cleanOutput(fallbackText)
        if cleaned.isEmpty
            || looksLikeStructuredIntermediateOutput(cleaned)
            || looksLikePromptEcho(cleaned) {
            return PromptLocale.current.emptyReplyPlaceholder
        }
        return cleaned
    }
}
