import CoreImage
import Foundation
import PhoneClawCore

extension AgentEngine {

    func modelPlannedWebQueries(
        userQuestion: String,
        initialQuery: String,
        images: [CIImage],
        turnContext: GenerationTurnContext? = nil
    ) async -> [String] {
        let trimmedQuestion = userQuestion.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedQuery = initialQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedQuestion.isEmpty || !trimmedQuery.isEmpty else {
            return []
        }

        let prompt = PromptBuilder.buildWebQueryPlanPrompt(
            userQuestion: trimmedQuestion.isEmpty ? trimmedQuery : trimmedQuestion,
            initialQuery: trimmedQuery.isEmpty ? trimmedQuestion : trimmedQuery,
            currentImageCount: images.count
        )
        guard let raw = await streamLLM(prompt: prompt, images: images, turnContext: turnContext),
              let payload = parseJSONObject(raw) ?? parseJSONObject(cleanOutput(raw)) else {
            return []
        }

        let rawQueries = (payload["queries"] as? [Any])?.compactMap { $0 as? String } ?? []
        let cleanedQueries = sanitizedWebQueryPlan(
            rawQueries,
            userQuestion: trimmedQuestion,
            initialQuery: trimmedQuery
        )
        if !cleanedQueries.isEmpty {
            log("[Agent] web-search model query plan: \(cleanedQueries.joined(separator: " | "))")
        }
        return cleanedQueries
    }

    func sanitizedWebQueryPlan(
        _ queries: [String],
        userQuestion: String,
        initialQuery: String
    ) -> [String] {
        var seen = Set<String>()
        var output: [String] = []
        for query in queries {
            let normalized = query
                .replacingOccurrences(of: "\r", with: " ")
                .replacingOccurrences(of: "\n", with: " ")
                .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard normalized.count >= 2, normalized.count <= 120 else {
                continue
            }
            guard !normalized.contains("<tool_call>"),
                  !normalized.contains("{"),
                  !normalized.contains("}") else {
                continue
            }
            let key = normalized.lowercased()
            guard !seen.contains(key) else { continue }
            seen.insert(key)
            output.append(normalized)
            if output.count >= 4 { break }
        }

        let fallback = initialQuery.isEmpty ? userQuestion : initialQuery
        if output.isEmpty, !fallback.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return [fallback.trimmingCharacters(in: .whitespacesAndNewlines)]
        }
        return output
    }

    /// Model-driven evidence curation (the SourceCurator step of a mature search
    /// agent). One headless LLM call reads the candidate sources and extracts only
    /// the facts that answer the question, preserving verbatim values and dropping
    /// irrelevant sources. Returns a clean fact digest for synthesis, or nil when
    /// nothing usable is extracted (synthesis then falls back to the raw evidence).
    /// This replaces hand-tuned heuristic ranking — the model judges relevance and
    /// pulls the answer, so it generalizes across domains.
    func curateWebEvidence(
        userQuestion: String,
        toolResultDetail: String,
        images: [CIImage],
        turnContext: GenerationTurnContext? = nil
    ) async -> String? {
        let candidates = webEvidenceCandidatesText(fromToolResultDetail: toolResultDetail)
        guard candidates.count >= 40 else { return nil }

        let prompt = PromptBuilder.buildWebCurationPrompt(
            userQuestion: userQuestion,
            candidates: candidates,
            currentImageCount: images.count
        )
        guard let raw = await streamLLM(prompt: prompt, images: images, turnContext: turnContext) else { return nil }
        let digest = cleanOutput(raw).trimmingCharacters(in: .whitespacesAndNewlines)
        guard digest.count >= 8,
              !looksLikePromptEcho(digest),
              !digest.contains("<tool_call>") else {
            return nil
        }
        let lowered = digest.lowercased()
        if lowered.contains("无相关事实") || lowered.contains("no relevant facts") {
            log("[Agent] web curation: no relevant facts extracted")
            return nil
        }
        log("[Agent] web curation digest (\(digest.count) chars): \(digest.prefix(100))")
        return digest
    }

    /// Build a clean, numbered candidate list for curation from a web tool result.
    /// Prefers fetched-page passages + snippet chunks (evidence_pack), supplemented
    /// by the search-result snippets (already query-focused summaries). Deduplicated
    /// by source; each entry tagged so the curation can cite [source N].
    func webEvidenceCandidatesText(fromToolResultDetail detail: String) -> String {
        guard let data = detail.data(using: .utf8),
              let payload = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return ""
        }
        var lines: [String] = []
        var seen = Set<String>()

        func append(title: String, host: String, date: String, text: String, url: String) {
            let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard body.count >= 20, lines.count < 10 else { return }
            let key = normalizedSourceKey(url) + "|" + String(body.prefix(48))
            guard !seen.contains(key) else { return }
            seen.insert(key)
            let datePart = date.isEmpty ? "" : ", \(tr("发布", "published", "公開")) \(date)"
            let clipped = String(body.prefix(340))
            lines.append("[\(tr("来源", "source", "ソース"))\(lines.count + 1)] \(title) (\(host)\(datePart))\n\(clipped)")
        }

        if let pack = payload["evidence_pack"] as? [String: Any],
           let chunks = pack["chunks"] as? [[String: Any]] {
            for chunk in chunks.prefix(8) {
                append(
                    title: (chunk["title"] as? String) ?? "",
                    host: (chunk["host"] as? String) ?? "",
                    date: (chunk["published_at"] as? String) ?? "",
                    text: (chunk["text"] as? String) ?? "",
                    url: (chunk["url"] as? String) ?? ""
                )
            }
        }
        if let results = payload["results"] as? [[String: Any]] {
            for result in results.prefix(8) {
                append(
                    title: (result["title"] as? String) ?? "",
                    host: (result["host"] as? String) ?? "",
                    date: (result["published_at"] as? String) ?? "",
                    text: (result["snippet"] as? String) ?? "",
                    url: (result["url"] as? String) ?? ""
                )
            }
        }
        return lines.joined(separator: "\n\n")
    }

    func modelReplannedWebQueries(
        userQuestion: String,
        previousSearchDetail: String,
        images: [CIImage],
        turnContext: GenerationTurnContext? = nil
    ) async -> [String] {
        guard webSearchResultNeedsReplan(previousSearchDetail) else {
            return []
        }

        let prompt = PromptBuilder.buildWebQueryReplanPrompt(
            userQuestion: userQuestion,
            previousSearchSummary: compactWebSearchDetailForReplan(previousSearchDetail),
            currentImageCount: images.count
        )
        guard let raw = await streamLLM(prompt: prompt, images: images, turnContext: turnContext),
              let payload = parseJSONObject(raw) ?? parseJSONObject(cleanOutput(raw)) else {
            return []
        }

        let previousQueries = Set(webSearchQueries(fromDetail: previousSearchDetail).map { $0.lowercased() })
        let rawQueries = (payload["queries"] as? [Any])?.compactMap { $0 as? String } ?? []
        let cleanedQueries = sanitizedWebQueryPlan(
            rawQueries,
            userQuestion: userQuestion,
            initialQuery: userQuestion
        )
        .filter { !previousQueries.contains($0.lowercased()) }

        if !cleanedQueries.isEmpty {
            log("[Agent] web-search replan queries: \(cleanedQueries.joined(separator: " | "))")
        }
        return Array(cleanedQueries.prefix(4))
    }

    func retryWebSearchWithReplannedQueriesIfNeeded(
        searchDetail: String,
        userQuestion: String,
        images: [CIImage],
        turnContext: GenerationTurnContext? = nil
    ) async -> CanonicalToolResult? {
        guard !Task.isCancelled else { return nil }
        let queries = await modelReplannedWebQueries(
            userQuestion: userQuestion,
            previousSearchDetail: searchDetail,
            images: images,
            turnContext: turnContext
        )
        guard !Task.isCancelled, !queries.isEmpty else { return nil }

        do {
            let result = try await handleToolExecutionCanonical(
                toolName: "web-search",
                args: [
                    "query": queries.first ?? userQuestion,
                    "question": userQuestion,
                    "planned_queries": queries,
                    "max_results": 6
                ]
            )
            guard !Task.isCancelled, result.errorCode != "WEB_SEARCH_CANCELLED" else {
                return nil
            }
            log("[Agent] web-search second-pass completed queries=\(queries.count)")
            return result
        } catch {
            log("[Agent] web-search second-pass failed: \(error.localizedDescription)")
            return nil
        }
    }

    func webSearchResultNeedsReplan(_ detail: String) -> Bool {
        guard let data = detail.data(using: .utf8),
              let payload = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (payload["success"] as? Bool) == true else {
            return false
        }

        if payload["answerability"] as? String == "direct" {
            return false
        }
        if payload["direct_evidence_sufficient"] as? Bool == true {
            return false
        }
        if let evidencePack = payload["evidence_pack"] as? [String: Any] {
            if evidencePack["sufficiency"] as? String == "sufficient" {
                return false
            }
            let chunkCount = (evidencePack["chunk_count"] as? Int)
                ?? ((evidencePack["chunks"] as? [[String: Any]])?.count ?? 0)
            let fetchedCount = evidencePack["fetched_document_count"] as? Int ?? 0
            if chunkCount >= 2 && fetchedCount > 0 {
                return false
            }
        }

        let directCount = payload["direct_answer_result_count"] as? Int ?? 0
        return directCount == 0 || (payload["answerability"] as? String) == "needs_fetch"
    }

    func webSearchQueries(fromDetail detail: String) -> [String] {
        guard let data = detail.data(using: .utf8),
              let payload = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let queryPlan = payload["query_plan"] as? [String: Any] else {
            return []
        }
        return (queryPlan["queries"] as? [Any])?.compactMap { $0 as? String } ?? []
    }

    func compactWebSearchDetailForReplan(_ detail: String) -> String {
        guard let data = detail.data(using: .utf8),
              let payload = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return detail
        }
        var lines: [String] = []
        if let queryPlan = payload["query_plan"] as? [String: Any] {
            let queries = (queryPlan["queries"] as? [Any])?.compactMap { $0 as? String } ?? []
            if !queries.isEmpty {
                lines.append("queries: \(queries.joined(separator: " | "))")
            }
            if let planner = queryPlan["planner"] as? String {
                lines.append("planner: \(planner)")
            }
        }
        if let answerability = payload["answerability"] as? String {
            lines.append("answerability: \(answerability)")
        }
        if let evidencePack = payload["evidence_pack"] as? [String: Any] {
            let sufficiency = evidencePack["sufficiency"] as? String ?? "unknown"
            let chunkCount = (evidencePack["chunk_count"] as? Int)
                ?? ((evidencePack["chunks"] as? [[String: Any]])?.count ?? 0)
            lines.append("evidence_pack: sufficiency=\(sufficiency), chunks=\(chunkCount)")
        }
        if let results = payload["results"] as? [[String: Any]] {
            let resultLines = results.prefix(6).enumerated().map { index, result in
                let title = (result["title"] as? String) ?? ""
                let host = (result["host"] as? String) ?? ""
                let confidence = (result["confidence"] as? String) ?? ""
                let needsFetch = (result["needs_fetch"] as? Bool) == true
                return "\(index + 1). \(title) host=\(host) confidence=\(confidence) needs_fetch=\(needsFetch)"
            }
            lines.append("results:\n\(resultLines.joined(separator: "\n"))")
        }
        return lines.isEmpty ? detail : lines.joined(separator: "\n")
    }

    func fallbackWebFetchFromRecentSearch(excluding attemptedURL: String?, userQuestion: String) async -> CanonicalToolResult? {
        let attemptedKey = normalizedSourceKey(attemptedURL ?? "")
        let lastUserIdx = messages.lastIndex(where: { $0.role == .user }) ?? -1
        let currentTurnSlice = lastUserIdx >= 0 ? Array(messages.suffix(from: lastUserIdx)) : Array(messages)
        guard let searchResult = currentTurnSlice.last(where: {
            $0.role == .skillResult
                && $0.skillResultKind == .toolExecution
                && $0.skillName == "web-search"
        }) else {
            return nil
        }

        let candidateURLs = sourceURLs(fromToolResultDetail: searchResult.content)
            .filter { normalizedSourceKey($0) != attemptedKey }
            .prefix(6)

        for url in candidateURLs {
            guard !Task.isCancelled else { return nil }
            do {
                let result = try await handleToolExecutionCanonical(
                    toolName: "web-fetch",
                    args: ["url": url, "max_characters": 6000]
                )
                guard !Task.isCancelled, result.errorCode != "WEB_FETCH_CANCELLED" else {
                    return nil
                }
                if !webFetchResultNeedsSourceFallback(result.detail, userQuestion: userQuestion) {
                    log("[Agent] web-fetch fallback source succeeded: \(url)")
                    return result
                }
                log("[Agent] web-fetch fallback source still insufficient: \(url)")
            } catch is CancellationError {
                return nil
            } catch {
                guard !Task.isCancelled else { return nil }
                log("[Agent] web-fetch fallback source failed: \(url) \(error.localizedDescription)")
            }
        }
        return nil
    }

    func webSearchResultNeedsFetch(_ detail: String) -> Bool {
        guard let data = detail.data(using: .utf8),
              let payload = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return false
        }
        return (payload["answerability"] as? String) == "needs_fetch"
    }

    func automaticWebFetchFromSearchResult(_ searchDetail: String, userQuestion: String) async -> CanonicalToolResult? {
        let candidateURLs = sourceURLs(fromToolResultDetail: searchDetail).prefix(6)
        for url in candidateURLs {
            guard !Task.isCancelled else { return nil }
            do {
                let result = try await handleToolExecutionCanonical(
                    toolName: "web-fetch",
                    args: ["url": url, "max_characters": 6000]
                )
                guard !Task.isCancelled, result.errorCode != "WEB_FETCH_CANCELLED" else {
                    return nil
                }
                if !webFetchResultNeedsSourceFallback(result.detail, userQuestion: userQuestion) {
                    log("[Agent] web-search needs_fetch auto-fetched source: \(url)")
                    return result
                }
                log("[Agent] web-search needs_fetch auto-fetch source insufficient: \(url)")
            } catch is CancellationError {
                return nil
            } catch {
                guard !Task.isCancelled else { return nil }
                log("[Agent] web-search needs_fetch auto-fetch source failed: \(url) \(error.localizedDescription)")
            }
        }
        return nil
    }

    func retryWebAnswerWithFallbackSourceIfNeeded(
        answer: String,
        followUpToolName: String,
        toolResultDetail: String,
        userQuestion: String,
        images: [CIImage],
        turnContext: GenerationTurnContext? = nil
    ) async -> (answer: String, toolName: String, toolResultSummary: String, toolResultDetail: String)? {
        let validation = validateGroundedWebAnswer(
            appendSourceCitationIfNeeded(to: answer, toolName: followUpToolName, toolResultDetail: toolResultDetail),
            toolName: followUpToolName,
            toolResultDetail: toolResultDetail
        )
        let expectedSessionID = turnContext?.sessionID ?? sessionStore.currentSessionID
        guard followUpToolName == "web-fetch",
              (WebAnswerValidator.webAnswerLooksInsufficient(answer) || validation.shouldTryAlternativeFetch),
              let attemptedURL = sourceURLs(fromToolResultDetail: toolResultDetail).first,
              let fallbackResult = await fallbackWebFetchFromRecentSearch(
                excluding: attemptedURL,
                userQuestion: userQuestion
              ) else {
            return nil
        }

        // 回退抓取挂起期间若已切会话、任务取消或交易终结，严禁向新会话追加 .skillResult 或继续发起推理。
        guard !Task.isCancelled,
              isActiveTurnContinuationValid(turnContext, expectedSessionID: expectedSessionID) else {
            return nil
        }

        let fallbackResultDetail = normalizePhoneGroundPayloadIfNeeded(
            toolName: "web-fetch",
            detail: fallbackResult.detail
        )
        messages.append(ChatMessage(
            role: .skillResult,
            content: fallbackResultDetail,
            skillName: "web-fetch",
            skillResultKind: .toolExecution
        ))
        let retryPrompt = PromptBuilder.buildCompactToolAnswerPrompt(
            userQuestion: userQuestion,
            toolName: "web-fetch",
            toolResultSummary: fallbackResult.summary,
            currentImageCount: images.count,
            enableThinking: false
        )
        // Headless: generate the fallback re-answer off-screen so the visible
        // message is not cleared to "▍" and re-streamed. It is written once by
        // the caller after finalizeWebAnswer.
        guard let retryText = await streamLLM(
            prompt: retryPrompt,
            images: images,
            turnContext: turnContext,
            capturesUserVisibleDraft: true
        ) else {
            return nil
        }

        let cleaned = cleanOutput(retryText)
        guard !cleaned.isEmpty,
              !looksLikeStructuredIntermediateOutput(cleaned),
              !looksLikePromptEcho(cleaned) else {
            return nil
        }

        log("[Agent] web-fetch answer insufficient; retried with fallback source")
        return (cleaned, "web-fetch", fallbackResult.summary, fallbackResultDetail)
    }

    func normalizedSourceKey(_ rawURL: String) -> String {
        guard var components = URLComponents(string: rawURL.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            return rawURL.lowercased()
        }
        components.scheme = "https"
        components.query = nil
        components.fragment = nil
        return (components.url?.absoluteString ?? rawURL).lowercased()
    }

}
