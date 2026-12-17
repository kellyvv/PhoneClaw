import Foundation
import PhoneClawCore

enum WebTools {

    enum EvidenceConfidence: String {
        case high
        case medium
        case low
    }

    struct SearchResult: Sendable {
        let title: String
        let url: String
        let snippet: String
        let source: String
        let publishedAt: String?

        func dictionary(rank: Int) -> [String: Any] {
            let homepageLike = WebTools.isHomepageLikeURL(url)
            let hasConcreteData = WebTools.hasConcreteDataSignal(snippet)
                || ((publishedAt?.isEmpty == false) && snippet.count >= 40)
            let needsFetch = homepageLike || !hasConcreteData
            let confidence: EvidenceConfidence = {
                if homepageLike { return .low }
                if hasConcreteData && snippet.count >= 120 { return .high }
                if hasConcreteData { return .medium }
                if snippet.isEmpty { return .low }
                return .medium
            }()
            var value: [String: Any] = [
                "rank": rank,
                "title": title,
                "url": url,
                "host": WebTools.hostName(from: url),
                "snippet": snippet,
                "source": source,
                "confidence": confidence.rawValue,
                "needs_fetch": needsFetch,
                "is_homepage_like": homepageLike,
                "has_concrete_data": hasConcreteData,
                "directly_usable": !homepageLike && !snippet.isEmpty && !needsFetch && confidence != .low
            ]
            if let publishedAt, !publishedAt.isEmpty {
                value["published_at"] = publishedAt
            }
            return value
        }
    }

    struct SearchPlan: Sendable {
        let originalQuery: String
        let normalizedQuery: String
        let queries: [String]
        let freshness: String
        let locale: String
        let generatedAt: String
        let planner: String
        let strategy: String

        var dictionary: [String: Any] {
            [
                "original_query": originalQuery,
                "normalized_query": normalizedQuery,
                "queries": queries,
                "freshness": freshness,
                "locale": locale,
                "generated_at": generatedAt,
                "planner": planner,
                "strategy": strategy
            ]
        }
    }

    struct SearchDocument: Sendable {
        let title: String
        let url: String
        let host: String
        let content: String
        let sourceRank: Int
        let publishedAt: String?
        let fetchedAt: String
        let truncated: Bool
    }

    struct EvidenceChunk: Sendable {
        let id: String
        let title: String
        let url: String
        let host: String
        let text: String
        let sourceType: String
        let sourceRank: Int
        let score: Double
        let matchedConcepts: Int
        let hasConcreteData: Bool
        let publishedAt: String?
        let fetchedAt: String?

        var dictionary: [String: Any] {
            var value: [String: Any] = [
                "id": id,
                "title": title,
                "url": url,
                "host": host,
                "text": text,
                "source_type": sourceType,
                "source_rank": sourceRank,
                "score": score,
                "matched_concepts": matchedConcepts,
                "has_concrete_data": hasConcreteData
            ]
            if let publishedAt, !publishedAt.isEmpty {
                value["published_at"] = publishedAt
            }
            if let fetchedAt, !fetchedAt.isEmpty {
                value["fetched_at"] = fetchedAt
            }
            return value
        }
    }

    struct WebRAGPack: Sendable {
        let sufficiency: String
        let chunks: [EvidenceChunk]
        let fetchedDocumentCount: Int
        let failedFetchCount: Int

        var hasSufficientEvidence: Bool {
            sufficiency == "sufficient"
        }

        var dictionary: [String: Any] {
            [
                "version": "web_rag_v1",
                "phone_ground": [
                    "version": "phoneground_v0",
                    "evidence_type": PhoneGroundEvidenceType.web.rawValue,
                    "answer_contract": PhoneGroundAnswerContract.groundedSources.rawValue
                ],
                "sufficiency": sufficiency,
                "chunk_count": chunks.count,
                "fetched_document_count": fetchedDocumentCount,
                "failed_fetch_count": failedFetchCount,
                "chunks": chunks.map(\.dictionary)
            ]
        }
    }

    enum WebToolError: LocalizedError {
        case invalidURL
        case unsupportedURLScheme
        case blockedPrivateAddress(String)
        case tooManyRedirects
        case invalidResponse
        case httpStatus(Int)
        case blocked(String)
        case emptyResponse

        var errorDescription: String? {
            switch self {
            case .invalidURL:
                return tr("URL 无效", "Invalid URL", "URL が無効です")
            case .unsupportedURLScheme:
                return tr("只支持 http/https URL", "Only http/https URLs are supported", "http/https の URL のみ対応しています")
            case .blockedPrivateAddress(let host):
                return tr(
                    "出于安全原因，禁止访问本机或局域网地址：\(host)",
                    "Access to local or private network addresses is blocked for security: \(host)",
                    "セキュリティのため、ローカルまたはプライベートネットワークのアドレスへのアクセスは禁止されています：\(host)"
                )
            case .tooManyRedirects:
                return tr("网页重定向次数过多", "Too many webpage redirects", "ウェブページのリダイレクト回数が多すぎます")
            case .invalidResponse:
                return tr("服务器未返回有效的 HTTP 响应", "Server did not return a valid HTTP response", "サーバーから有効な HTTP 応答が返されませんでした")
            case .httpStatus(let status):
                return tr("HTTP \(status)", "HTTP \(status)", "HTTP \(status)")
            case .blocked(let provider):
                return tr("\(provider) 暂时拒绝了自动搜索请求", "\(provider) temporarily blocked automated search", "\(provider) が自動検索リクエストを一時的に拒否しました")
            case .emptyResponse:
                return tr("网页没有返回可读取内容", "The page returned no readable content", "ページから読み取れる内容が返されませんでした")
            }
        }
    }

    static let providerCircuitBreaker = SearchProviderCircuitBreaker()

    static func register(into registry: ToolRegistry) {
        registry.register(RegisteredTool(
            name: "web-search",
            description: tr(
                "免费联网搜索实时网页信息；无需 API key，默认使用公开搜索结果页，失败时会自动尝试备用来源",
                "Search the live web for current information for free; no API key required, using public search result pages with fallback sources",
                "リアルタイムのウェブ情報を無料で検索します。API キー不要で、公開の検索結果ページを使用し、失敗時には自動で代替ソースを試します"
            ),
            parameters: tr(
                "query: 搜索关键词, question: 用户原问题（可选，用于保留时间/地点/约束）, planned_queries: 查询规划器生成的 2-4 条搜索词（可选）, max_results: 返回结果数（可选，默认 5，最多 8）。保留用户原始时间、地点和主体；不要把“今天/最新”机械改写成年份。",
                "query: search query, question: original user question (optional, preserves time/location/constraints), planned_queries: 2-4 search queries generated by the query planner (optional), max_results: number of results (optional, default 5, max 8). Preserve the user's original time, location, and subject; do not mechanically rewrite “today/latest” into a year.",
                "query: 検索キーワード, question: ユーザーの元の質問（任意。時間/場所/制約を保持するため）, planned_queries: クエリプランナーが生成した 2〜4 件の検索語（任意）, max_results: 返す結果数（任意。デフォルト 5、最大 8）。ユーザー本来の時間・場所・主体を保持し、「今日/最新」を機械的に年に書き換えないこと。"
            ),
            phoneGroundContract: PhoneGroundToolContract(
                evidenceTypes: [.web],
                answerContract: .groundedSources,
                freshness: .realtime,
                supportsRecovery: true
            ),
            requiredParameters: ["query"],
            aliases: ["web_search", "search-web", "search_web"],
            execute: { args in
                await searchCanonical(args).detail
            },
            executeCanonical: { args in
                await searchCanonical(args)
            }
        ))

        registry.register(RegisteredTool(
            name: "web-fetch",
            description: tr(
                "读取公开网页正文并转换成适合模型使用的纯文本摘要",
                "Fetch a public webpage and convert the readable body to plain text for the model",
                "公開ウェブページの本文を読み取り、モデルが使いやすいプレーンテキストに変換します"
            ),
            parameters: tr(
                "url: 要读取的网页 URL, max_characters: 最大返回字符数（可选，默认 6000，最多 12000）",
                "url: webpage URL to read, max_characters: maximum returned characters (optional, default 6000, max 12000)",
                "url: 読み取るウェブページの URL, max_characters: 返す最大文字数（任意。デフォルト 6000、最大 12000）"
            ),
            phoneGroundContract: PhoneGroundToolContract(
                evidenceTypes: [.web],
                answerContract: .groundedSources,
                freshness: .realtime,
                supportsRecovery: true
            ),
            requiredParameters: ["url"],
            aliases: ["web_fetch", "fetch-web", "fetch_web", "read-url"],
            execute: { args in
                await fetchCanonical(args).detail
            },
            executeCanonical: { args in
                await fetchCanonical(args)
            }
        ))
    }

    // MARK: - Tool Entry Points

    static func searchCanonical(_ args: [String: Any]) async -> CanonicalToolResult {
        let query = stringArgument(args["query"])
        guard !query.isEmpty else {
            return webFailure(
                summary: tr("要搜索什么?", "What should I search for?", "何を検索しますか?"),
                detail: tr("缺少 query 参数", "Missing query parameter", "query パラメータがありません"),
                errorCode: "WEB_SEARCH_QUERY_MISSING"
            )
        }

        let maxResults = clampedInt(args["max_results"], defaultValue: 5, minValue: 1, maxValue: 8)
        let searchNow = Date()
        let fetchedAt = iso8601String(from: searchNow)
        let originalQuestion = {
            let question = stringArgument(args["question"])
            return question.isEmpty ? query : question
        }()
        let providerQuery = normalizedSearchQuery(query)
        let plannedQueries = stringArrayArgument(args["planned_queries"])
        // Temporal intent drives the retrieval-side time filter and stale-result
        // rejection. For explicit "today/latest" questions, old dated fallback
        // results are worse than no result because they can be mistaken for
        // current news.
        let freshnessWindow = WebFreshness.window(for: originalQuestion)
        let plan = makeSearchPlan(
            originalQuery: originalQuestion,
            normalizedQuery: providerQuery,
            fetchedAt: fetchedAt,
            plannedQueries: plannedQueries
        )
        var providerErrors: [String] = []

        let providers: [(String, (String, Int, WebFreshness.Window) async throws -> [SearchResult])] = [
            ("bing-rss", searchBingRSS),
            ("bing-news-rss", searchBingNewsRSS),
            ("duckduckgo-html", searchDuckDuckGo)
        ]

        var allResults: [SearchResult] = []
        var wasCancelled = Task.isCancelled
        queryLoop: for plannedQuery in plan.queries {
            if Task.isCancelled {
                wasCancelled = true
                break queryLoop
            }
            for (providerName, provider) in providers {
                if Task.isCancelled {
                    wasCancelled = true
                    break queryLoop
                }
                let breakerNow = circuitBreakerNowProvider?() ?? Date()
                if let skipReason = await providerCircuitBreaker.skipReason(for: providerName, now: breakerNow) {
                    providerErrors.append("\(providerName) [\(plannedQuery)]: \(skipReason)")
                    continue
                }
                if providerName == "duckduckgo-html",
                   hasEnoughFreshResults(allResults, maxResults: maxResults, window: freshnessWindow, now: searchNow) {
                    providerErrors.append("\(providerName) [\(plannedQuery)]: skipped: enough results from RSS providers")
                    continue
                }
                do {
                    let results = uniqueResults(try await provider(plannedQuery, maxResults, freshnessWindow))
                    await providerCircuitBreaker.recordSuccess(provider: providerName)
                    if results.isEmpty {
                        providerErrors.append("\(providerName) [\(plannedQuery)]: empty")
                    } else {
                        allResults.append(contentsOf: results)
                    }
                } catch is CancellationError {
                    wasCancelled = true
                    break queryLoop
                } catch {
                    if Task.isCancelled {
                        wasCancelled = true
                        break queryLoop
                    }
                    let failureNow = circuitBreakerNowProvider?() ?? Date()
                    if let circuitMessage = await providerCircuitBreaker.recordFailure(provider: providerName, error: error, now: failureNow) {
                        providerErrors.append(circuitMessage)
                    }
                    providerErrors.append("\(providerName) [\(plannedQuery)]: \(error.localizedDescription)")
                }
            }
        }

        if wasCancelled || Task.isCancelled {
            return webFailure(
                summary: tr("联网搜索已取消。", "Web search was cancelled.", "ウェブ検索がキャンセルされました。"),
                detail: tr("联网搜索任务已取消", "Web search task was cancelled", "ウェブ検索タスクがキャンセルされました"),
                errorCode: "WEB_SEARCH_CANCELLED",
                extras: [
                    "query": providerQuery,
                    "original_query": originalQuestion,
                    "query_plan": plan.dictionary,
                    "fetched_at": fetchedAt,
                    "provider": "none",
                    "provider_errors": providerErrors,
                    "results": []
                ]
            )
        }

        let uniqueMergedResults = uniqueResults(allResults)
        let now = Date()
        let freshnessFilteredResults = freshnessFilteredSearchResults(
            uniqueMergedResults,
            window: freshnessWindow,
            now: now
        )
        let staleDroppedCount = uniqueMergedResults.count - freshnessFilteredResults.count
        if staleDroppedCount > 0 {
            providerErrors.append("freshness-filter: dropped \(staleDroppedCount) stale dated result(s)")
        }

        let mergedResults = freshnessFilteredResults
            .sorted { lhs, rhs in
                searchResultSort(lhs, rhs, query: originalQuestion, now: now)
            }
            .prefix(maxResults)
            .map { $0 }
        if !mergedResults.isEmpty {
            let evidencePack = await buildEvidencePack(
                plan: plan,
                fetchedAt: fetchedAt,
                results: mergedResults,
                window: freshnessWindow,
                now: now
            )
            if Task.isCancelled {
                return webFailure(
                    summary: tr("联网搜索已取消。", "Web search was cancelled.", "ウェブ検索がキャンセルされました。"),
                    detail: tr("联网搜索任务已取消", "Web search task was cancelled", "ウェブ検索タスクがキャンセルされました"),
                    errorCode: "WEB_SEARCH_CANCELLED",
                    extras: [
                        "query": providerQuery,
                        "original_query": originalQuestion,
                        "query_plan": plan.dictionary,
                        "fetched_at": fetchedAt,
                        "provider": "none",
                        "provider_errors": providerErrors,
                        "results": []
                    ]
                )
            }
            return searchSuccess(
                originalQuery: query,
                userQuestion: originalQuestion,
                providerQuery: providerQuery,
                plan: plan,
                fetchedAt: fetchedAt,
                provider: "merged",
                results: mergedResults,
                evidencePack: evidencePack,
                window: freshnessWindow,
                providerErrors: providerErrors,
                now: now
            )
        }

        let staleOnly = !uniqueMergedResults.isEmpty && freshnessFilteredResults.isEmpty && freshnessWindow != .none
        let summary = staleOnly
            ? tr(
                "没有找到满足当前时间要求的实时搜索结果。",
                "No live search results matched the requested freshness window.",
                "指定された新しさに合うリアルタイム検索結果が見つかりませんでした。"
            )
            : providerErrors.allSatisfy { $0.contains(": empty") }
            ? tr(
                "没有找到可用的实时搜索结果。",
                "No live search results were available.",
                "利用できるリアルタイム検索結果が見つかりませんでした。"
            )
            : tr(
                "实时搜索失败。免费搜索来源可能暂时限流或网络超时。",
                "Live search failed. Free search sources may be rate-limited or timed out.",
                "リアルタイム検索に失敗しました。無料の検索ソースが一時的に制限されているか、ネットワークがタイムアウトした可能性があります。"
            )
        return webFailure(
            summary: summary,
            detail: providerErrors.joined(separator: "\n"),
            errorCode: "WEB_SEARCH_FAILED",
            extras: [
                "query": providerQuery,
                "original_query": originalQuestion,
                "query_plan": plan.dictionary,
                "fetched_at": fetchedAt,
                "provider": "none",
                "provider_errors": providerErrors,
                "stale_result_count": staleDroppedCount,
                "results": []
            ]
        )
    }

    static func fetchCanonical(_ args: [String: Any]) async -> CanonicalToolResult {
        let rawURL = stringArgument(args["url"])
        guard !rawURL.isEmpty else {
            return webFailure(
                summary: tr("要读取哪个链接?", "Which URL should I read?", "どのリンクを読み取りますか?"),
                detail: tr("缺少 url 参数", "Missing url parameter", "url パラメータがありません"),
                errorCode: "WEB_FETCH_URL_MISSING"
            )
        }

        guard let parsedURL = URL(string: rawURL.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            return webFailure(
                summary: tr("这个链接格式不对。", "That URL is not valid.", "このリンクの形式が正しくありません。"),
                detail: tr("URL 无效: \(rawURL)", "Invalid URL: \(rawURL)", "無効な URL: \(rawURL)"),
                errorCode: "WEB_FETCH_INVALID_URL"
            )
        }

        guard ["http", "https"].contains((parsedURL.scheme ?? "").lowercased()) else {
            return webFailure(
                summary: tr("只支持读取 http/https 网页。", "Only http/https webpages are supported.", "http/https のウェブページのみ読み取れます。"),
                detail: tr("不支持的 URL scheme: \(parsedURL.scheme ?? "")", "Unsupported URL scheme: \(parsedURL.scheme ?? "")", "サポートされていない URL スキーム: \(parsedURL.scheme ?? "")"),
                errorCode: "WEB_FETCH_UNSUPPORTED_SCHEME"
            )
        }

        do {
            try await validateExternalWebURLAsync(parsedURL)
        } catch {
            return webFailure(
                summary: tr(
                    "出于安全原因，不能读取本机或局域网地址。",
                    "Local or private network URLs cannot be fetched for security.",
                    "セキュリティのため、ローカルまたはプライベートネットワークの URL は読み取れません。"
                ),
                detail: error.localizedDescription,
                errorCode: "WEB_FETCH_BLOCKED_URL",
                extras: ["url": parsedURL.absoluteString]
            )
        }

        let url = httpsUpgradedURLIfNeeded(parsedURL)

        let maxCharacters = clampedInt(args["max_characters"], defaultValue: 6000, minValue: 500, maxValue: 12_000)

        do {
            let fetched = try await fetchReadablePage(url: url, maxCharacters: maxCharacters)
            let summary = formattedFetchSummary(
                title: fetched.title,
                url: fetched.finalURL,
                content: fetched.content,
                truncated: fetched.truncated
            )
            let detail = successPayload(
                result: summary,
                extras: [
                    "phone_ground": webPhoneGroundMetadata(status: "succeeded"),
                    "url": fetched.finalURL,
                    "title": fetched.title,
                    "content": fetched.content,
                    "has_concrete_data": hasConcreteDataSignal(fetched.content),
                    "looks_like_boilerplate": looksLikeBoilerplatePage(fetched.content),
                    "truncated": fetched.truncated,
                    "published_at": fetched.publishedAt ?? "",
                    "fetched_at": iso8601String(from: Date())
                ]
            )
            return CanonicalToolResult(success: true, summary: summary, detail: detail)
        } catch is CancellationError {
            return webFailure(
                summary: tr("网页读取已取消。", "Webpage fetch was cancelled.", "ウェブページの読み取りがキャンセルされました。"),
                detail: tr("网页读取任务已取消", "Webpage fetch task was cancelled", "ウェブページの読み取りタスクがキャンセルされました"),
                errorCode: "WEB_FETCH_CANCELLED",
                extras: ["url": parsedURL.absoluteString]
            )
        } catch let error as WebToolError {
            switch error {
            case .blockedPrivateAddress:
                return webFailure(
                    summary: tr(
                        "出于安全原因，不能读取本机或局域网地址。",
                        "Local or private network URLs cannot be fetched for security.",
                        "セキュリティのため、ローカルまたはプライベートネットワークの URL は読み取れません。"
                    ),
                    detail: error.localizedDescription,
                    errorCode: "WEB_FETCH_BLOCKED_URL",
                    extras: ["url": parsedURL.absoluteString]
                )
            case .unsupportedURLScheme:
                return webFailure(
                    summary: tr(
                        "只支持读取 http/https 网页。",
                        "Only http/https webpages are supported.",
                        "http/https のウェブページのみ読み取れます。"
                    ),
                    detail: error.localizedDescription,
                    errorCode: "WEB_FETCH_UNSUPPORTED_SCHEME",
                    extras: ["url": parsedURL.absoluteString]
                )
            default:
                return webFailure(
                    summary: tr(
                        "网页读取失败：\(error.localizedDescription)",
                        "Webpage fetch failed: \(error.localizedDescription)",
                        "ウェブページの読み取りに失敗しました：\(error.localizedDescription)"
                    ),
                    detail: error.localizedDescription,
                    errorCode: "WEB_FETCH_FAILED"
                )
            }
        } catch {
            return webFailure(
                summary: tr(
                    "网页读取失败：\(error.localizedDescription)",
                    "Webpage fetch failed: \(error.localizedDescription)",
                    "ウェブページの読み取りに失敗しました：\(error.localizedDescription)"
                ),
                detail: error.localizedDescription,
                errorCode: "WEB_FETCH_FAILED"
            )
        }
    }


    // MARK: - Formatting

    static func searchSuccess(
        originalQuery: String,
        userQuestion: String,
        providerQuery: String,
        plan: SearchPlan,
        fetchedAt: String,
        provider: String,
        results: [SearchResult],
        evidencePack: WebRAGPack,
        window: WebFreshness.Window,
        providerErrors: [String],
        now: Date = Date()
    ) -> CanonicalToolResult {
        let parsedDates: [Date?] = results.map {
            WebFreshness.parsePublishedDate($0.publishedAt ?? "\($0.title)\n\($0.snippet)", now: now)
        }
        let evidenceResults = results.enumerated().map { index, item -> [String: Any] in
            var evidence = item.dictionary(rank: index + 1)
            // Relevance matches against the cleaned search query (the model already
            // stripped "联网搜索" etc.), not the raw question — otherwise the command
            // word becomes a required concept and mislabels on-topic results.
            evidence["query_relevant"] = searchResultMatchesQuery(item, query: providerQuery)
            if window != .none {
                evidence["freshness_ok"] = searchResultFreshEnough(item, window: window, now: now)
            }
            if let date = parsedDates[index] {
                evidence["published_at"] = iso8601String(from: date)
                evidence["age_days"] = Int((now.timeIntervalSince(date) / 86_400).rounded())
                if window != .none {
                    evidence["recency_score"] = WebFreshness.recencyScore(
                        ageSeconds: WebFreshness.ageInSeconds(of: date, now: now),
                        halfLifeHours: window.halfLifeHours
                    )
                }
            }
            return evidence
        }
        let directlyUsableResults = evidenceResults.filter { isDirectlyUsableSearchEvidence($0) }
        let needsFetchResults = evidenceResults.filter { ($0["needs_fetch"] as? Bool) == true }
        let directEvidenceSufficient = hasSufficientDirectEvidence(
            directCount: directlyUsableResults.count,
            needsFetchCount: needsFetchResults.count,
            totalCount: evidenceResults.count
        )
        // Freshness never turns a non-empty result set into "insufficient".
        // We answer with the freshest relevant evidence; the model states dates.
        let answerability = evidencePack.hasSufficientEvidence || directEvidenceSufficient ? "direct" : "needs_fetch"
        let freshestDate = parsedDates.compactMap { $0 }.max()
        let freshestAgeDays = freshestDate.map { Int((now.timeIntervalSince($0) / 86_400).rounded()) }
        let resultLines = results.enumerated().map { index, item in
            let title = clippedText(item.title, maxCharacters: 100).text
            let evidence = evidenceResults[index]
            var labels: [String] = []
            if let confidence = evidence["confidence"] as? String {
                labels.append("confidence:\(confidence)")
            }
            if evidence["directly_usable"] as? Bool == true {
                labels.append(tr("可直接用于回答", "directly usable", "回答にそのまま使用可能"))
            }
            if evidence["needs_fetch"] as? Bool == true {
                labels.append(tr("建议读取原文", "fetch recommended", "原文の読み取り推奨"))
            }
            if evidence["is_homepage_like"] as? Bool == true {
                labels.append(tr("可能是首页/入口页", "likely homepage/index", "トップページ/入口ページの可能性"))
            }
            if evidence["query_relevant"] as? Bool == false {
                labels.append(tr("主题相关性低", "low query relevance", "クエリとの関連性が低い"))
            }
            let labelPrefix = labels.isEmpty
                ? ""
                : labels.map { "[\($0)]" }.joined() + " "
            let snippet = clippedText(item.snippet, maxCharacters: 180).text
            let snippetPart = snippet.isEmpty ? "" : "\n   \(snippet)"
            let datePart = parsedDates[index].map {
                "\n   \(tr("发布时间", "Published", "公開日時")): \(freshnessAnnotation($0, now: now))"
            } ?? ""
            return "\(index + 1). \(labelPrefix)\(title)\n   \(tr("来源URL", "Source URL", "ソース URL")): \(item.url)\(datePart)\(snippetPart)"
        }.joined(separator: "\n")

        let ragGuidance = evidencePack.hasSufficientEvidence
            ? tr(
                "已抓取并抽取可用证据片段。最终回答必须只基于 evidence_pack.chunks；每个关键结论保留对应来源 URL/host。",
                "Readable pages were fetched and usable evidence snippets were extracted. The final answer must be grounded only in evidence_pack.chunks, preserving source URLs/hosts for key claims.",
                "読み取れるページを取得し、利用できる証拠スニペットを抽出しました。最終回答は evidence_pack.chunks のみに基づくこと。重要な結論ごとに対応するソースの URL/host を保持してください。"
            )
            : tr(
                "已尝试抓取并抽取证据，但证据仍偏薄；如果搜索结果中还有明显更相关的 URL，可读取原文，否则用现有最相关的结果作答。",
                "Page fetch and evidence extraction were attempted, but evidence is still thin; fetch another clearly relevant URL if available, otherwise answer from the most relevant results at hand.",
                "ページの取得と証拠抽出を試みましたが、証拠はまだ薄いです。検索結果に明らかにより関連性の高い URL があれば原文を読み取り、なければ手元の最も関連性の高い結果で回答してください。"
            )
        let freshnessGuidance = freshnessGuidanceText(window: window, freshestAgeDays: freshestAgeDays)
        let evidenceGuidance = !directEvidenceSufficient && !evidencePack.hasSufficientEvidence
            ? tr(
                "当前结果还不足以直接给出结论；请选择最相关的一个来源调用 web-fetch 读取正文。如果无法读取或正文仍不足，再用现有最相关的结果作答。",
                "The current results are not enough for a direct conclusion; choose the most relevant source and call web-fetch to read the page. If fetching fails or the page is still insufficient, answer from the most relevant results available.",
                "現在の結果だけでは結論を直接出すには不十分です。最も関連性の高いソースを 1 つ選び、web-fetch を呼んで本文を読み取ってください。読み取れない、または本文がなお不十分な場合は、手元の最も関連性の高い結果で回答してください。"
            )
            : tr(
                "其中 \(directlyUsableResults.count) 条结果有可直接使用的摘要/来源。回答时先给结论，保留来源 URL 和搜索时间；如果不同来源不一致，用不确定语气说明。",
                "\(directlyUsableResults.count) result(s) have directly usable snippets/sources. Start with the conclusion, preserve source URLs and search time, and use uncertain wording if sources disagree.",
                "そのうち \(directlyUsableResults.count) 件の結果にそのまま使える要約/ソースがあります。回答ではまず結論を述べ、ソース URL と検索時刻を保持してください。ソース間で内容が一致しない場合は不確実な言い回しで説明してください。"
            )
        let guidanceTail = [freshnessGuidance, evidenceGuidance]
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
        let summary = tr(
            "实时搜索「\(originalQuery)」找到 \(results.count) 条结果（来源: \(provider)，搜索词: \(providerQuery)，搜索时间: \(fetchedAt)，answerability=\(answerability)）：\n\(ragGuidance)\n\(evidencePackSummary(evidencePack))\n\n\(guidanceTail)\n注意：以下是搜索结果条目，不等于已核实结论；confidence=low 或标为[建议读取原文]/[可能是首页/入口页]/[主题相关性低]的结果不能直接当作事实结论。\n\(resultLines)",
            "Live search for \"\(originalQuery)\" found \(results.count) result(s) (source: \(provider), query: \(providerQuery), fetched at: \(fetchedAt), answerability=\(answerability)):\n\(ragGuidance)\n\(evidencePackSummary(evidencePack))\n\n\(guidanceTail)\nNote: these are search result entries, not verified conclusions; confidence=low or items labeled [fetch recommended]/[likely homepage/index]/[low query relevance] must not be treated as final facts.\n\(resultLines)",
            "「\(originalQuery)」のリアルタイム検索で \(results.count) 件の結果が見つかりました（ソース: \(provider)、検索語: \(providerQuery)、検索時刻: \(fetchedAt)、answerability=\(answerability)）：\n\(ragGuidance)\n\(evidencePackSummary(evidencePack))\n\n\(guidanceTail)\n注意：以下は検索結果の一覧であり、検証済みの結論ではありません。confidence=low または [原文の読み取り推奨]/[トップページ/入口ページの可能性]/[クエリとの関連性が低い] と付いた項目をそのまま事実の結論として扱わないでください。\n\(resultLines)"
        )
        var extras: [String: Any] = [
            "query": providerQuery,
            "original_query": originalQuery,
            "user_question": userQuestion,
            "query_plan": plan.dictionary,
            "fetched_at": fetchedAt,
            "provider": provider,
            "phone_ground": webPhoneGroundMetadata(status: "succeeded"),
            "rag_version": "web_rag_v2",
            "evidence_pack": evidencePack.dictionary,
            "answerability": answerability,
            "direct_evidence_sufficient": evidencePack.hasSufficientEvidence || directEvidenceSufficient,
            "search_direct_evidence_sufficient": directEvidenceSufficient,
            "recency_window": String(describing: window),
            "direct_answer_result_count": directlyUsableResults.count,
            "needs_fetch_result_count": needsFetchResults.count,
            "results": evidenceResults
        ]
        if let freshestDate {
            extras["freshest_published_at"] = iso8601String(from: freshestDate)
        }
        if let freshestAgeDays {
            extras["freshest_age_days"] = freshestAgeDays
        }
        if !providerErrors.isEmpty {
            extras["provider_errors"] = providerErrors
        }
        let detail = successPayload(result: summary, extras: extras)
        return CanonicalToolResult(success: true, summary: summary, detail: detail)
    }


    static func formattedFetchSummary(
        title: String,
        url: String,
        content: String,
        truncated: Bool
    ) -> String {
        let suffix = truncated
            ? tr("\n\n（内容较长，已截断。）", "\n\n(Content is long; truncated.)", "\n\n（本文が長いため一部省略されました。）")
            : ""
        return tr(
            "已读取网页：\(title)\n来源：\(url)\n\n\(content)\(suffix)",
            "Fetched webpage: \(title)\nSource: \(url)\n\n\(content)\(suffix)",
            "ウェブページを読み取りました：\(title)\nソース：\(url)\n\n\(content)\(suffix)"
        )
    }

    static func webFailure(
        summary: String,
        detail: String,
        errorCode: String,
        extras: [String: Any] = [:]
    ) -> CanonicalToolResult {
        var payloadExtras = extras
        payloadExtras["error_code"] = errorCode
        payloadExtras["phone_ground"] = webPhoneGroundMetadata(status: "failed")
        let payload = failurePayload(
            error: detail,
            extras: payloadExtras
        )
        return CanonicalToolResult(
            success: false,
            summary: summary,
            detail: payload,
            errorCode: errorCode
        )
    }

    static func webPhoneGroundMetadata(status: String) -> [String: Any] {
        [
            "version": "phoneground_v0",
            "evidence_type": PhoneGroundEvidenceType.web.rawValue,
            "answer_contract": PhoneGroundAnswerContract.groundedSources.rawValue,
            "freshness": PhoneGroundFreshnessRequirement.realtime.rawValue,
            "privacy": "public_web",
            "status": status
        ]
    }

}
