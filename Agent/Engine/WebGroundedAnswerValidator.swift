import CoreImage
import Foundation
import PhoneClawCore

struct PhoneGroundAnswerValidation {
    let issues: [String]
    let shouldTryAlternativeFetch: Bool

    var shouldRepair: Bool {
        !issues.isEmpty
    }
}

extension AgentEngine {

    func appendSourceCitationIfNeeded(
        to answer: String,
        toolName: String,
        toolResultDetail: String
    ) -> String {
        guard usesGroundedSourcesContract(toolName) else {
            return answer
        }
        return WebAnswerValidator.appendSourceCitation(
            to: answer,
            toolResultDetail: toolResultDetail,
            language: PromptLocale.current.language
        )
    }

    func finalizeWebAnswer(
        _ answer: String,
        toolName: String,
        toolResultSummary: String,
        toolResultDetail: String,
        userQuestion: String,
        images: [CIImage],
        turnContext: GenerationTurnContext? = nil
    ) async -> String {
        guard usesGroundedSourcesContract(toolName) else {
            return answer
        }

        let normalized = appendSourceCitationIfNeeded(
            to: answer,
            toolName: toolName,
            toolResultDetail: toolResultDetail
        )
        let validation = validateGroundedWebAnswer(
            normalized,
            toolName: toolName,
            toolResultDetail: toolResultDetail
        )
        guard validation.shouldRepair else {
            return normalized
        }

        log("[Agent] web answer repair needed: \(validation.issues.joined(separator: "; "))")
        let repairPrompt = PromptBuilder.buildWebAnswerRepairPrompt(
            userQuestion: userQuestion,
            toolName: toolName,
            toolResultSummary: toolResultSummary,
            draftAnswer: normalized,
            validationIssues: validation.issues,
            currentImageCount: images.count
        )
        // Generate the repair headlessly (no msgIndex) so it does NOT re-stream
        // over the already-visible answer. The caller writes the returned text to
        // the message exactly once, so the user sees the answer settle, not a
        // jarring refresh + re-output.
        guard let repairedText = await streamLLM(prompt: repairPrompt, images: images, turnContext: turnContext) else {
            return normalized
        }

        let repaired = cleanOutput(repairedText)
        guard !repaired.isEmpty,
              !looksLikeStructuredIntermediateOutput(repaired),
              !looksLikePromptEcho(repaired) else {
            return normalized
        }

        let repairedNormalized = appendSourceCitationIfNeeded(
            to: repaired,
            toolName: toolName,
            toolResultDetail: toolResultDetail
        )
        let repairedValidation = validateGroundedWebAnswer(
            repairedNormalized,
            toolName: toolName,
            toolResultDetail: toolResultDetail
        )
        return repairedValidation.issues.count <= validation.issues.count
            ? repairedNormalized
            : normalized
    }

    func sourceURLs(fromToolResultDetail detail: String) -> [String] {
        WebSourceFilter.sourceURLs(fromToolResultDetail: detail)
    }

    func validateGroundedWebAnswer(
        _ answer: String,
        toolName: String,
        toolResultDetail: String
    ) -> PhoneGroundAnswerValidation {
        guard usesGroundedSourcesContract(toolName) else {
            return PhoneGroundAnswerValidation(issues: [], shouldTryAlternativeFetch: false)
        }
        let result = WebAnswerValidator.validateGroundedWebAnswer(
            answer,
            toolName: toolName,
            toolResultDetail: toolResultDetail,
            language: PromptLocale.current.language
        )
        return PhoneGroundAnswerValidation(
            issues: result.issues,
            shouldTryAlternativeFetch: result.shouldTryAlternativeFetch
        )
    }

    func usesGroundedSourcesContract(_ toolName: String) -> Bool {
        toolRegistry.answerContract(for: toolName) == .groundedSources
    }

    func webFetchResultNeedsSourceFallback(_ detail: String, userQuestion: String? = nil) -> Bool {
        guard let data = detail.data(using: .utf8),
              let payload = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return true
        }
        guard (payload["success"] as? Bool) == true else {
            return true
        }
        if payload["looks_like_boilerplate"] as? Bool == true {
            return true
        }
        if payload["has_concrete_data"] as? Bool == false {
            return true
        }
        let content = ((payload["content"] as? String) ?? (payload["result"] as? String) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard content.count >= 300 else {
            return true
        }
        let lower = content.lowercased()
        let failureMarkers = [
            "oops, something went wrong",
            "something went wrong",
            "access denied",
            "temporarily unavailable",
            "please try another search",
            "popular searches",
            "get 50% off",
            "free sign up",
            "sign in free sign up",
            "open in app",
            "enable javascript",
            "please enable javascript",
            "captcha",
            "not available right now",
            "advertisement advertisement advertisement",
            "loading score",
            "載入比分中",
            "加载比分中",
            "載入中",
            "加载中",
            "著作權所有",
            "服務條款",
            "服务条款",
            "會員中心",
            "会员中心"
        ]
        if failureMarkers.contains(where: { lower.contains($0) }) {
            return true
        }

        let title = (payload["title"] as? String) ?? ""
        if let userQuestion,
           !fetchedPageLooksRelevant(title: title, content: content, userQuestion: userQuestion) {
            return true
        }

        return false
    }

    /// Normalize web sources for final-answer exits that bypass the full
    /// `finalizeWebAnswer` (the duplicate-tool-skip path, load_skill paths, the
    /// Planner synthesis). Replaces whatever URLs the model wrote — typically raw,
    /// long URLs — with the deterministic short-host Markdown "引用网址" section
    /// built from this turn's most recent web tool result. No-op (returns the
    /// answer unchanged) when the turn ran no web tool, so it is safe to apply at
    /// generic answer exits. Synchronous + deterministic — never re-streams.
    func normalizeWebSourcesFromRecentTurn(_ answer: String) -> String {
        let lastUserIdx = messages.lastIndex(where: { $0.role == .user }) ?? -1
        let currentTurnSlice = lastUserIdx >= 0 ? Array(messages.suffix(from: lastUserIdx)) : Array(messages)
        guard let webResult = currentTurnSlice.last(where: {
            $0.role == .skillResult
                && $0.skillResultKind == .toolExecution
                && ($0.skillName == "web-search" || $0.skillName == "web-fetch")
        }), let toolName = webResult.skillName else {
            return answer
        }
        return appendSourceCitationIfNeeded(
            to: answer,
            toolName: toolName,
            toolResultDetail: webResult.content
        )
    }

    func fetchedPageLooksRelevant(title: String, content: String, userQuestion: String) -> Bool {
        _ = title
        let concepts = WebQueryConcepts.significantConcepts(for: userQuestion)
        return WebQueryConcepts.contentMatchesConcepts(content, concepts: concepts)
    }

    func groundedFallbackReplyForEmptyToolFollowUp(
        toolName: String,
        toolResultSummary: String,
        toolResultDetail: String
    ) -> String {
        guard usesGroundedSourcesContract(toolName) else {
            return WebGroundedFallbackFormatter.format(
                toolResultSummary: toolResultSummary,
                toolResultDetail: toolResultDetail,
                language: PromptLocale.current.language
            )
        }
        return WebGroundedFallbackFormatter.format(
            toolResultSummary: toolResultSummary,
            toolResultDetail: toolResultDetail,
            language: PromptLocale.current.language
        )
    }

    func clippedPlainText(_ text: String, maxCharacters: Int) -> String {
        WebGroundedFallbackFormatter.clippedPlainText(text, maxCharacters: maxCharacters)
    }

}
