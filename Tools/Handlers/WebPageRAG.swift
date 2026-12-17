import Foundation
import PhoneClawCore

extension WebTools {
    // MARK: - Ephemeral Web RAG

    /// Remove injected absolute-date tokens ("2026-06-06", "2026/6/6", "2026年6月6日")
    /// from a planned query. These are recency the planner shouldn't put in the query
    /// text — search engines exact-match them to calendar/year pages. Recency is carried
    /// by the provider time filter (df) + recency ranking instead. Bare years ("2008")
    /// and the user's own time range are intentionally left intact (not full Y-M-D dates).
    static func stripInjectedDateTokens(_ query: String) -> String {
        var result = query
        let datePatterns = [
            #"\d{4}\s*[-/.]\s*\d{1,2}\s*[-/.]\s*\d{1,2}"#,
            #"\d{4}\s*年\s*\d{1,2}\s*月\s*\d{1,2}\s*日?"#
        ]
        for pattern in datePatterns {
            result = result.replacingOccurrences(of: pattern, with: " ", options: .regularExpression)
        }
        return normalizeWhitespace(result)
    }

    static func makeSearchPlan(
        originalQuery: String,
        normalizedQuery: String,
        fetchedAt: String,
        plannedQueries: [String] = []
    ) -> SearchPlan {
        let cleanedPlanned = uniqueTerms(plannedQueries.map(normalizeWhitespace))
            .filter { !$0.isEmpty && $0.count <= 120 }
        var candidates: [String]
        let planner: String
        let strategy: String
        if !cleanedPlanned.isEmpty {
            // Strip injected absolute-date tokens the model sometimes adds for recency
            // (e.g. "AI 新闻 2026-06-06"). Search engines treat them as required keywords
            // and match calendar/year/schedule pages; recency is handled by the provider
            // time filter (df) + recency ranking. Same philosophy as the tool_default
            // branch below — the model path just didn't enforce it. Bare years and the
            // user's own time range survive (only full Y-M-D dates are removed).
            let stripped = uniqueTerms(cleanedPlanned.map(stripInjectedDateTokens))
                .filter { !$0.isEmpty }
            candidates = stripped.isEmpty ? cleanedPlanned : stripped
            planner = "agent_model"
            strategy = "web_rag_v2_model_query_plan"
        } else {
            candidates = [normalizedQuery, originalQuery]

            let conceptQuery = significantQueryConcepts(originalQuery)
                .compactMap(\.first)
                .filter { !$0.isEmpty }
                .joined(separator: " ")
            if !conceptQuery.isEmpty {
                candidates.append(conceptQuery)
            }

            // Deliberately do NOT append a literal date token (e.g. "2026-06-06")
            // to the query. Search engines treat it as a required keyword and it
            // hurts recall; recency is handled by the provider time filter (df)
            // and recency-weighted ranking instead.
            planner = "tool_default"
            strategy = "web_rag_v1_generic_query_plan"
        }

        let queries = uniqueTerms(candidates.map(normalizeWhitespace))
            .filter { !$0.isEmpty }
            .prefix(4)
        return SearchPlan(
            originalQuery: originalQuery,
            normalizedQuery: normalizedQuery,
            queries: Array(queries),
            freshness: queryNeedsFreshness(originalQuery) ? "current" : "unspecified",
            locale: LanguageService.shared.current.isJapanese ? "ja-JP" : (LanguageService.shared.current.isChinese ? "zh-CN" : "en-US"),
            generatedAt: fetchedAt,
            planner: planner,
            strategy: strategy
        )
    }

    static func buildEvidencePack(
        plan: SearchPlan,
        fetchedAt: String,
        results: [SearchResult],
        window: WebFreshness.Window,
        now: Date = Date()
    ) async -> WebRAGPack {
        // Relevance matches against the cleaned search query (no command words),
        // not the raw question. Freshness uses the raw question (handled upstream
        // via `window`), so temporal words like 今天/昨天 are preserved there.
        let relevanceQuery = plan.normalizedQuery
        // No freshness pre-filter: stale-for-query items rank lower (recency
        // weight below), they are never dropped. Dropping them is what made the
        // pack empty and forced a refusal even when fresh news existed.
        let snippetChunks = searchSnippetEvidenceChunks(
            results: results,
            fetchedAt: fetchedAt
        )
        let fetchOutcome = await fetchDocuments(
            results: Array(results.prefix(4)),
            fetchedAt: fetchedAt
        )
        let documentChunks = fetchOutcome.documents.flatMap { document in
            documentEvidenceChunks(
                document: document,
                originalQuery: relevanceQuery
            )
        }
        let rankedChunks = rankEvidenceChunks(
            snippetChunks + documentChunks,
            originalQuery: relevanceQuery,
            window: window,
            now: now
        )
        // Diversify across sources so one dense aggregator page can't monopolize
        // the pack. A small model turns a diverse set of distinct items into
        // several bullets; 8 near-duplicate chunks from one host collapse into a
        // single vague point.
        let topChunks = diversifyEvidenceChunks(rankedChunks, limit: 8, perHostCap: 2)
        return WebRAGPack(
            sufficiency: evidenceSufficiency(topChunks, originalQuery: relevanceQuery),
            chunks: topChunks,
            fetchedDocumentCount: fetchOutcome.documents.count,
            failedFetchCount: fetchOutcome.failedCount
        )
    }

    /// Pick the top `limit` chunks but allow at most `perHostCap` from any one
    /// host on the first pass, so a single aggregator/homepage page can't fill
    /// the whole pack. Remaining slots are filled from leftovers (cap relaxed).
    static func diversifyEvidenceChunks(
        _ ranked: [EvidenceChunk],
        limit: Int,
        perHostCap: Int
    ) -> [EvidenceChunk] {
        var picked: [EvidenceChunk] = []
        var hostCount: [String: Int] = [:]
        for chunk in ranked {
            let key = chunk.host.isEmpty ? chunk.url : chunk.host
            if (hostCount[key] ?? 0) >= perHostCap { continue }
            picked.append(chunk)
            hostCount[key, default: 0] += 1
            if picked.count >= limit { return picked }
        }
        if picked.count < limit {
            let pickedIDs = Set(picked.map(\.id))
            for chunk in ranked where !pickedIDs.contains(chunk.id) {
                picked.append(chunk)
                if picked.count >= limit { break }
            }
        }
        return picked
    }

    static func searchSnippetEvidenceChunks(
        results: [SearchResult],
        fetchedAt: String
    ) -> [EvidenceChunk] {
        results.enumerated().compactMap { index, result in
            let text = result.snippet.trimmingCharacters(in: .whitespacesAndNewlines)
            guard text.count >= 40 else { return nil }
            return EvidenceChunk(
                id: "s\(index + 1)",
                title: result.title,
                url: result.url,
                host: hostName(from: result.url),
                text: clippedText(text, maxCharacters: 650).text,
                sourceType: "search_snippet",
                sourceRank: index + 1,
                score: 0,
                matchedConcepts: 0,
                hasConcreteData: hasConcreteDataSignal(text),
                publishedAt: result.publishedAt,
                fetchedAt: fetchedAt
            )
        }
    }

    static func fetchDocuments(
        results: [SearchResult],
        fetchedAt: String
    ) async -> (documents: [SearchDocument], failedCount: Int) {
        guard !Task.isCancelled else { return ([], 0) }
        return await withTaskGroup(of: SearchDocument?.self) { group in
            for (index, result) in results.enumerated() {
                guard !Task.isCancelled else { break }
                guard let url = URL(string: result.url),
                      isAllowedExternalWebURL(url) else { continue }
                group.addTask {
                    guard !Task.isCancelled else { return nil }
                    do {
                        let fetched = try await fetchReadablePage(url: httpsUpgradedURLIfNeeded(url), maxCharacters: 9_000)
                        let content = fetched.content.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard content.count >= 180,
                              !looksLikeBoilerplatePage(content) else {
                            return nil
                        }
                        return SearchDocument(
                            title: fetched.title.isEmpty ? result.title : fetched.title,
                            url: fetched.finalURL,
                            host: hostName(from: fetched.finalURL),
                            content: content,
                            sourceRank: index + 1,
                            publishedAt: fetched.publishedAt ?? result.publishedAt,
                            fetchedAt: fetchedAt,
                            truncated: fetched.truncated
                        )
                    } catch {
                        return nil
                    }
                }
            }

            var documents: [SearchDocument] = []
            var completed = 0
            for await document in group {
                completed += 1
                if let document {
                    documents.append(document)
                }
            }
            return (
                documents.sorted { $0.sourceRank < $1.sourceRank },
                max(0, completed - documents.count)
            )
        }
    }

    static func documentEvidenceChunks(
        document: SearchDocument,
        originalQuery: String
    ) -> [EvidenceChunk] {
        splitIntoEvidenceWindows(document.content, maxCharacters: 600).enumerated().map { index, text in
            EvidenceChunk(
                id: "d\(document.sourceRank)-\(index + 1)",
                title: document.title,
                url: document.url,
                host: document.host,
                text: text,
                sourceType: "web_page",
                sourceRank: document.sourceRank,
                score: 0,
                matchedConcepts: 0,
                hasConcreteData: hasConcreteDataSignal(text),
                publishedAt: document.publishedAt,
                fetchedAt: document.fetchedAt
            )
        }
    }

    static func splitIntoEvidenceWindows(_ content: String, maxCharacters: Int) -> [String] {
        let paragraphs = content
            .components(separatedBy: .newlines)
            .map { normalizeWhitespace($0) }
            .filter { $0.count >= 20 }
        var chunks: [String] = []
        var current = ""

        for paragraph in paragraphs {
            if paragraph.count > maxCharacters {
                if !current.isEmpty {
                    chunks.append(current)
                    current = ""
                }
                var remaining = paragraph
                while remaining.count > maxCharacters {
                    let end = remaining.index(remaining.startIndex, offsetBy: maxCharacters)
                    chunks.append(String(remaining[..<end]).trimmingCharacters(in: .whitespacesAndNewlines))
                    remaining = String(remaining[end...])
                }
                if !remaining.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    current = remaining.trimmingCharacters(in: .whitespacesAndNewlines)
                }
                continue
            }

            let candidate = current.isEmpty ? paragraph : "\(current)\n\(paragraph)"
            if candidate.count > maxCharacters {
                chunks.append(current)
                current = paragraph
            } else {
                current = candidate
            }
        }

        if !current.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            chunks.append(current)
        }
        return chunks
    }

    static func rankEvidenceChunks(
        _ chunks: [EvidenceChunk],
        originalQuery: String,
        window: WebFreshness.Window,
        now: Date = Date()
    ) -> [EvidenceChunk] {
        let concepts = significantQueryConcepts(originalQuery)
        let scored = chunks.compactMap { chunk -> EvidenceChunk? in
            let coverage = relevanceCoverage("\(chunk.title)\n\(chunk.text)", concepts: concepts)
            // Graded relevance: drop only the truly off-topic (zero coverage).
            // Ordering here only needs to surface a sensible *candidate set*
            // (relevance + recency + source order) — the real relevance judgment
            // and fact extraction are done by the model curation step downstream,
            // not by hand-tuned weights here.
            guard concepts.isEmpty || coverage > 0 else { return nil }
            var score = coverage * 100
            if window != .none {
                score += WebFreshness.recencyBoost(
                    publishedAt: chunk.publishedAt ?? "\(chunk.title)\n\(chunk.text)",
                    now: now,
                    window: window,
                    maxBoost: 60
                )
            }
            score += Double(max(0, 12 - chunk.sourceRank))
            return EvidenceChunk(
                id: chunk.id,
                title: chunk.title,
                url: chunk.url,
                host: chunk.host,
                text: chunk.text,
                sourceType: chunk.sourceType,
                sourceRank: chunk.sourceRank,
                score: score,
                matchedConcepts: Int((coverage * Double(concepts.count)).rounded()),
                hasConcreteData: chunk.hasConcreteData,
                publishedAt: chunk.publishedAt,
                fetchedAt: chunk.fetchedAt
            )
        }
        return scored.sorted { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            return lhs.sourceRank < rhs.sourceRank
        }
    }

    /// Continuous query coverage in [0,1]: the fraction of query concept-groups
    /// present in `text`. Graded, not a yes/no gate — a partial match ranks lower
    /// instead of being hard-mislabeled. General: no domain/keyword lists.
    static func relevanceCoverage(_ text: String, concepts: [[String]]) -> Double {
        guard !concepts.isEmpty else { return 1 }
        let haystack = text.lowercased()
        let matched = concepts.reduce(into: 0) { count, alternatives in
            if alternatives.contains(where: { haystack.contains($0.lowercased()) }) {
                count += 1
            }
        }
        return Double(matched) / Double(concepts.count)
    }

    static func evidenceSufficiency(
        _ chunks: [EvidenceChunk],
        originalQuery: String
    ) -> String {
        guard let best = chunks.first else { return "empty" }
        let concepts = significantQueryConcepts(originalQuery)
        let requiredMatches = concepts.count >= 2 ? 2 : 1
        if best.matchedConcepts >= requiredMatches,
           (best.hasConcreteData || chunks.count >= 2 || best.score >= 150) {
            return "sufficient"
        }
        return "thin"
    }

    static func evidencePackSummary(_ pack: WebRAGPack) -> String {
        guard !pack.chunks.isEmpty else {
            return tr(
                "evidence_pack: 没有抽取到可用证据片段。",
                "evidence_pack: no usable evidence snippets were extracted.",
                "evidence_pack: 利用できる証拠スニペットを抽出できませんでした。"
            )
        }
        let lines = pack.chunks.prefix(8).map { chunk in
            let text = clippedText(chunk.text, maxCharacters: 240).text
            let meta = [
                "id=\(chunk.id)",
                "score=\(Int(chunk.score))",
                "source=\(chunk.sourceType)",
                "host=\(chunk.host)"
            ].joined(separator: ", ")
            return "[\(meta)] \(chunk.title)\nURL: \(chunk.url)\nEvidence: \(text)"
        }.joined(separator: "\n\n")
        return tr(
            "evidence_pack sufficiency=\(pack.sufficiency), chunks=\(pack.chunks.count), fetched_documents=\(pack.fetchedDocumentCount):\n\(lines)",
            "evidence_pack sufficiency=\(pack.sufficiency), chunks=\(pack.chunks.count), fetched_documents=\(pack.fetchedDocumentCount):\n\(lines)",
            "evidence_pack sufficiency=\(pack.sufficiency), chunks=\(pack.chunks.count), fetched_documents=\(pack.fetchedDocumentCount):\n\(lines)"
        )
    }


    static func isDirectlyUsableSearchEvidence(_ evidence: [String: Any]) -> Bool {
        let snippet = (evidence["snippet"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !snippet.isEmpty else { return false }
        guard (evidence["is_homepage_like"] as? Bool) != true else { return false }
        guard (evidence["needs_fetch"] as? Bool) != true else { return false }
        guard (evidence["confidence"] as? String) != EvidenceConfidence.low.rawValue else { return false }
        guard (evidence["query_relevant"] as? Bool) != false else { return false }
        guard (evidence["freshness_ok"] as? Bool) != false else { return false }
        return true
    }

    static func hasSufficientDirectEvidence(
        directCount: Int,
        needsFetchCount: Int,
        totalCount: Int
    ) -> Bool {
        guard directCount > 0 else { return false }

        // One isolated snippet among mostly fetch-required entries is too weak for current/live facts.
        // This is a coverage rule, not a domain keyword rule: if search evidence is mixed and thin,
        // the agent should read a source page before producing the final answer.
        if directCount == 1 {
            return needsFetchCount == 0 || totalCount == 1
        }

        // Direct answer should mean the returned snippets broadly cover the question.
        // If multiple top results still require reading the page, keep the agent in
        // evidence-gathering mode instead of letting a thin snippet decide the answer.
        return needsFetchCount <= 1 && directCount >= max(2, totalCount - 1)
    }

    static func searchResultSort(
        _ lhs: SearchResult,
        _ rhs: SearchResult,
        query: String,
        now: Date = Date()
    ) -> Bool {
        let lhsRelevant = searchResultMatchesQuery(lhs, query: query)
        let rhsRelevant = searchResultMatchesQuery(rhs, query: query)
        if lhsRelevant != rhsRelevant { return lhsRelevant }

        // For time-sensitive queries, quantize recency boost into deterministic
        // discrete buckets against a single `now` timestamp so the comparator
        // satisfies strict weak ordering (irreflexive, antisymmetric, transitive)
        // while tiny recency differences still fall through to evidence priority.
        let window = WebFreshness.window(for: query)
        if window != .none {
            let lhsBucket = Int((searchResultRecencyBoost(lhs, window: window, now: now) / 2.0).rounded(.down))
            let rhsBucket = Int((searchResultRecencyBoost(rhs, window: window, now: now) / 2.0).rounded(.down))
            if lhsBucket != rhsBucket { return lhsBucket > rhsBucket }
        }

        let lhsRank = searchResultPriority(lhs)
        let rhsRank = searchResultPriority(rhs)
        if lhsRank != rhsRank { return lhsRank < rhsRank }
        let titleOrder = lhs.title.localizedCaseInsensitiveCompare(rhs.title)
        if titleOrder != .orderedSame { return titleOrder == .orderedAscending }
        return lhs.url.localizedCaseInsensitiveCompare(rhs.url) == .orderedAscending
    }


    static func searchResultPriority(_ result: SearchResult) -> Int {
        let evidence = result.dictionary(rank: 0)
        if evidence["directly_usable"] as? Bool == true { return 0 }
        if evidence["is_homepage_like"] as? Bool == true { return 4 }
        if evidence["has_concrete_data"] as? Bool == true { return 1 }
        if (result.publishedAt?.isEmpty == false) { return 2 }
        if !result.snippet.isEmpty { return 3 }
        return 5
    }

    static func searchResultMatchesQuery(_ result: SearchResult, query: String) -> Bool {
        let concepts = significantQueryConcepts(query)
        guard !concepts.isEmpty else { return true }
        // Graded coverage with a soft floor: any genuine query-term overlap counts
        // as on-topic. The old "match 2 of N concepts" gate mislabeled real
        // results whenever a command word ("联网") inflated the concept count.
        return relevanceCoverage("\(result.title)\n\(result.snippet)", concepts: concepts) > 0
    }

    static func significantQueryConcepts(_ query: String) -> [[String]] {
        WebQueryConcepts.significantConcepts(for: query)
    }

    static func uniqueTerms(_ terms: [String]) -> [String] {
        WebQueryConcepts.uniqueTerms(terms)
    }

    static func uniqueResults(_ results: [SearchResult]) -> [SearchResult] {
        var seen = Set<String>()
        var output: [SearchResult] = []
        for result in results {
            let key = result.url.lowercased()
            guard !seen.contains(key) else { continue }
            seen.insert(key)
            output.append(result)
        }
        return output
    }

}
