import Foundation
import PhoneClawCore

// MARK: - Prompt 构造器（委托 PhoneClawCore.PromptCoreRenderer，保持主工程静态签名 100% 兼容）

struct PromptBuilder {

    private static var renderer: PromptCoreRenderer {
        PromptCoreRenderer(locale: PromptLocale.current)
    }

    static var defaultSystemPrompt: String {
        PromptLocale.current.defaultSystemPromptShort
    }

    static func multimodalSystemPrompt(hasImages: Bool, hasAudio: Bool, enableThinking: Bool = false) -> String {
        renderer.multimodalSystemPrompt(hasImages: hasImages, hasAudio: hasAudio, enableThinking: enableThinking)
    }

    // internal (not private): 被 LLM/LiveVoice/PromptBuilder+LiveVoice.swift 复用
    static func imagePromptSuffix(count: Int) -> String {
        PromptCoreRenderer.imagePromptSuffix(count: count)
    }

    // internal (not private): 被 LLM/LiveVoice/PromptBuilder+LiveVoice.swift 复用
    static func sanitizedAssistantHistoryContent(_ text: String) -> String {
        PromptCoreRenderer.sanitizedAssistantHistoryContent(text)
    }

    struct PreloadedSkill {
        let id: String
        let displayName: String
        let type: SkillType
        let activationMode: SkillActivationMode
        let body: String
        let allowedTools: [String]
        let compactSchema: String

        static func makeCompactSchema(
            skillName: String,
            tools: [(name: String, description: String, parameters: String, requiredParameters: [String])]
        ) -> String {
            PromptPreloadedSkill.makeCompactSchema(
                skillName: skillName,
                tools: tools,
                language: PromptLocale.current.language
            )
        }

        fileprivate var coreModel: PromptPreloadedSkill {
            PromptPreloadedSkill(
                id: id,
                displayName: displayName,
                type: type,
                activationMode: activationMode,
                body: body,
                allowedTools: allowedTools,
                compactSchema: compactSchema
            )
        }
    }

    private static func mapTools(_ tools: [SkillInfo]) -> [PromptSkillDescriptor] {
        tools.map {
            PromptSkillDescriptor(name: $0.name, description: $0.description, type: $0.type)
        }
    }

    private static func mapHistory(_ history: [ChatMessage]) -> [PromptMessageRecord] {
        history.map { msg in
            let role: PromptMessageRole
            switch msg.role {
            case .user: role = .user
            case .assistant: role = .assistant
            case .system: role = .system
            case .skillResult: role = .skillResult
            }
            let kind: PromptSkillResultKind? = msg.skillResultKind.map {
                switch $0 {
                case .skillInstructions: return .skillInstructions
                case .toolExecution: return .toolExecution
                case .generatedContent: return .generatedContent
                }
            }
            return PromptMessageRecord(
                id: msg.id,
                role: role,
                content: msg.content,
                hasImages: !msg.images.isEmpty,
                skillName: msg.skillName,
                skillResultKind: kind
            )
        }
    }

    static func build(
        userMessage: String,
        currentImageCount: Int = 0,
        tools: [SkillInfo],
        includeTimeAnchor: Bool = false,
        includeImageHistoryMarkers: Bool = false,
        imageFollowUpBridgeSummary: String? = nil,
        history: [ChatMessage] = [],
        systemPrompt: String? = nil,
        enableThinking: Bool = false,
        historyDepth: Int = 4,
        showListSkillsHint: Bool = false,
        preloadedSkills: [PreloadedSkill] = []
    ) -> String {
        renderer.build(
            userMessage: userMessage,
            currentImageCount: currentImageCount,
            tools: mapTools(tools),
            includeTimeAnchor: includeTimeAnchor,
            includeImageHistoryMarkers: includeImageHistoryMarkers,
            imageFollowUpBridgeSummary: imageFollowUpBridgeSummary,
            history: mapHistory(history),
            systemPrompt: systemPrompt,
            enableThinking: enableThinking,
            historyDepth: historyDepth,
            showListSkillsHint: showListSkillsHint,
            preloadedSkills: preloadedSkills.map(\.coreModel)
        )
    }

    static func buildLightweightTextPrompt(
        userMessage: String,
        history: [ChatMessage] = [],
        systemPrompt: String? = nil,
        enableThinking: Bool = false,
        historyDepth: Int = 2,
        includeImageHistoryMarkers: Bool = false,
        imageFollowUpBridgeSummary: String? = nil
    ) -> String {
        renderer.buildLightweightTextPrompt(
            userMessage: userMessage,
            history: mapHistory(history),
            systemPrompt: systemPrompt,
            enableThinking: enableThinking,
            historyDepth: historyDepth,
            includeImageHistoryMarkers: includeImageHistoryMarkers,
            imageFollowUpBridgeSummary: imageFollowUpBridgeSummary
        )
    }

    static func buildImageFollowUpDecisionPrompt(
        assistantSummary: String,
        userQuestion: String
    ) -> String {
        renderer.buildImageFollowUpDecisionPrompt(
            assistantSummary: assistantSummary,
            userQuestion: userQuestion
        )
    }

    static func buildSkillIntentRoutingPrompt(
        userQuestion: String,
        availableSkillsSummary: String
    ) -> String {
        renderer.buildSkillIntentRoutingPrompt(
            userQuestion: userQuestion,
            availableSkillsSummary: availableSkillsSummary
        )
    }

    static func buildDialogueActPrompt(
        userQuestion: String,
        previousContextKind: String = "tool_result",
        previousSourceName: String,
        previousToolName: String?,
        previousResultSummary: String
    ) -> String {
        renderer.buildDialogueActPrompt(
            userQuestion: userQuestion,
            previousContextKind: previousContextKind,
            previousSourceName: previousSourceName,
            previousToolName: previousToolName,
            previousResultSummary: previousResultSummary
        )
    }

    static func buildPreviousContextArtifactReplyPrompt(
        userQuestion: String,
        dialogueAct: String,
        contextKind: String,
        previousSourceName: String,
        previousToolName: String?,
        previousVisibleAnswer: String?,
        previousResultSummary: String,
        previousResultDetail: String,
        enableThinking: Bool = false
    ) -> String {
        renderer.buildPreviousContextArtifactReplyPrompt(
            userQuestion: userQuestion,
            dialogueAct: dialogueAct,
            contextKind: contextKind,
            previousSourceName: previousSourceName,
            previousToolName: previousToolName,
            previousVisibleAnswer: previousVisibleAnswer,
            previousResultSummary: previousResultSummary,
            previousResultDetail: previousResultDetail,
            enableThinking: enableThinking
        )
    }

    static func buildPreviousToolObservationReplyPrompt(
        userQuestion: String,
        dialogueAct: String,
        previousSkillName: String,
        previousToolName: String,
        previousResultSummary: String,
        previousResultDetail: String,
        enableThinking: Bool = false
    ) -> String {
        renderer.buildPreviousToolObservationReplyPrompt(
            userQuestion: userQuestion,
            dialogueAct: dialogueAct,
            previousSkillName: previousSkillName,
            previousToolName: previousToolName,
            previousResultSummary: previousResultSummary,
            previousResultDetail: previousResultDetail,
            enableThinking: enableThinking
        )
    }

    static func buildImageFollowUpTextPrompt(
        userMessage: String,
        assistantSummary: String,
        systemPrompt: String? = nil,
        enableThinking: Bool = false
    ) -> String {
        renderer.buildImageFollowUpTextPrompt(
            userMessage: userMessage,
            assistantSummary: assistantSummary,
            systemPrompt: systemPrompt,
            enableThinking: enableThinking
        )
    }

    static func buildImageFollowUpRepairPrompt(
        userMessage: String,
        assistantSummary: String,
        partialAnswer: String,
        systemPrompt: String? = nil,
        enableThinking: Bool = false
    ) -> String {
        renderer.buildImageFollowUpRepairPrompt(
            userMessage: userMessage,
            assistantSummary: assistantSummary,
            partialAnswer: partialAnswer,
            systemPrompt: systemPrompt,
            enableThinking: enableThinking
        )
    }

    static func buildLoadedSkillPrompt(
        originalPrompt: String,
        userQuestion: String,
        skillInstructions: String,
        availableTools: [String],
        includeTimeAnchor: Bool = false,
        currentImageCount: Int = 0,
        forceResponse: Bool = false
    ) -> String {
        renderer.buildLoadedSkillPrompt(
            originalPrompt: originalPrompt,
            userQuestion: userQuestion,
            skillInstructions: skillInstructions,
            availableTools: availableTools,
            includeTimeAnchor: includeTimeAnchor,
            currentImageCount: currentImageCount,
            forceResponse: forceResponse
        )
    }

    static func appendToolResult(
        toR1Prompt r1Prompt: String,
        r1Output: String,
        toolName: String,
        toolResultSummary: String
    ) -> String {
        renderer.appendToolResult(
            toR1Prompt: r1Prompt,
            r1Output: r1Output,
            toolName: toolName,
            toolResultSummary: toolResultSummary
        )
    }

    static func buildCompactToolAnswerPrompt(
        userQuestion: String,
        toolName: String,
        toolResultSummary: String,
        currentImageCount: Int = 0,
        enableThinking: Bool = false
    ) -> String {
        renderer.buildCompactToolAnswerPrompt(
            userQuestion: userQuestion,
            toolName: toolName,
            toolResultSummary: toolResultSummary,
            currentImageCount: currentImageCount,
            enableThinking: enableThinking
        )
    }

    static func buildWebQueryPlanPrompt(
        userQuestion: String,
        initialQuery: String,
        currentImageCount: Int = 0
    ) -> String {
        renderer.buildWebQueryPlanPrompt(
            userQuestion: userQuestion,
            initialQuery: initialQuery,
            currentImageCount: currentImageCount
        )
    }

    static func buildWebQueryReplanPrompt(
        userQuestion: String,
        previousSearchSummary: String,
        currentImageCount: Int = 0
    ) -> String {
        renderer.buildWebQueryReplanPrompt(
            userQuestion: userQuestion,
            previousSearchSummary: previousSearchSummary,
            currentImageCount: currentImageCount
        )
    }

    static func buildWebCurationPrompt(
        userQuestion: String,
        candidates: String,
        currentImageCount: Int
    ) -> String {
        renderer.buildWebCurationPrompt(
            userQuestion: userQuestion,
            candidates: candidates,
            currentImageCount: currentImageCount
        )
    }

    static func buildWebAnswerRepairPrompt(
        userQuestion: String,
        toolName: String,
        toolResultSummary: String,
        draftAnswer: String,
        validationIssues: [String],
        currentImageCount: Int = 0
    ) -> String {
        renderer.buildWebAnswerRepairPrompt(
            userQuestion: userQuestion,
            toolName: toolName,
            toolResultSummary: toolResultSummary,
            draftAnswer: draftAnswer,
            validationIssues: validationIssues,
            currentImageCount: currentImageCount
        )
    }

    static func buildToolAnswerPrompt(
        originalPrompt: String,
        toolName: String,
        toolResultSummary: String,
        userQuestion: String,
        currentImageCount: Int = 0
    ) -> String {
        renderer.buildToolAnswerPrompt(
            originalPrompt: originalPrompt,
            toolName: toolName,
            toolResultSummary: toolResultSummary,
            userQuestion: userQuestion,
            currentImageCount: currentImageCount
        )
    }

    static func buildSingleToolArgumentsPrompt(
        originalPrompt: String,
        userQuestion: String,
        skillInstructions: String,
        toolName: String,
        toolParameters: String,
        includeTimeAnchor: Bool = false,
        currentImageCount: Int = 0
    ) -> String {
        renderer.buildSingleToolArgumentsPrompt(
            originalPrompt: originalPrompt,
            userQuestion: userQuestion,
            skillInstructions: skillInstructions,
            toolName: toolName,
            toolParameters: toolParameters,
            includeTimeAnchor: includeTimeAnchor,
            currentImageCount: currentImageCount
        )
    }

    static func buildSkillToolSelectionPrompt(
        originalPrompt: String,
        userQuestion: String,
        skillInstructions: String,
        allowedToolsSummary: String,
        includeTimeAnchor: Bool = false,
        currentImageCount: Int = 0
    ) -> String {
        renderer.buildSkillToolSelectionPrompt(
            originalPrompt: originalPrompt,
            userQuestion: userQuestion,
            skillInstructions: skillInstructions,
            allowedToolsSummary: allowedToolsSummary,
            includeTimeAnchor: includeTimeAnchor,
            currentImageCount: currentImageCount
        )
    }

    static func buildSkillSelectionPrompt(
        originalPrompt: String,
        userQuestion: String,
        availableSkillsSummary: String,
        recentContextSummary: String = "",
        currentImageCount: Int = 0
    ) -> String {
        renderer.buildSkillSelectionPrompt(
            originalPrompt: originalPrompt,
            userQuestion: userQuestion,
            availableSkillsSummary: availableSkillsSummary,
            recentContextSummary: recentContextSummary,
            currentImageCount: currentImageCount
        )
    }

    static func buildSkillPlanningPrompt(
        originalPrompt: String,
        userQuestion: String,
        availableSkillsSummary: String,
        recentContextSummary: String = "",
        currentImageCount: Int = 0
    ) -> String {
        renderer.buildSkillPlanningPrompt(
            originalPrompt: originalPrompt,
            userQuestion: userQuestion,
            availableSkillsSummary: availableSkillsSummary,
            recentContextSummary: recentContextSummary,
            currentImageCount: currentImageCount
        )
    }

    static func buildPlannedToolArgumentsPrompt(
        originalPrompt: String,
        userQuestion: String,
        stepIntent: String,
        toolName: String,
        toolParameters: String,
        completedStepSummary: String = "",
        includeTimeAnchor: Bool = false,
        currentImageCount: Int = 0
    ) -> String {
        renderer.buildPlannedToolArgumentsPrompt(
            originalPrompt: originalPrompt,
            userQuestion: userQuestion,
            stepIntent: stepIntent,
            toolName: toolName,
            toolParameters: toolParameters,
            completedStepSummary: completedStepSummary,
            includeTimeAnchor: includeTimeAnchor,
            currentImageCount: currentImageCount
        )
    }

    static func buildContentStepPrompt(
        originalPrompt: String,
        userQuestion: String,
        skillInstructions: String,
        stepIntent: String,
        completedStepSummary: String = "",
        currentImageCount: Int = 0
    ) -> String {
        renderer.buildContentStepPrompt(
            originalPrompt: originalPrompt,
            userQuestion: userQuestion,
            skillInstructions: skillInstructions,
            stepIntent: stepIntent,
            completedStepSummary: completedStepSummary,
            currentImageCount: currentImageCount
        )
    }

    static func buildMultiToolAnswerPrompt(
        originalPrompt: String,
        toolResults: [(toolName: String, result: String)],
        userQuestion: String,
        currentImageCount: Int = 0
    ) -> String {
        renderer.buildMultiToolAnswerPrompt(
            originalPrompt: originalPrompt,
            toolResults: toolResults,
            userQuestion: userQuestion,
            currentImageCount: currentImageCount
        )
    }

    static func buildDeltaTurnPrompt(
        userMessage: String,
        currentImageCount: Int = 0,
        enableThinking: Bool = false
    ) -> String {
        PromptCoreRenderer.buildDeltaTurnPrompt(
            userMessage: userMessage,
            currentImageCount: currentImageCount,
            enableThinking: enableThinking
        )
    }
}
