import Foundation
import PhoneClawCore
import XCTest
@testable import PhoneClaw

final class ToolsAndWebRAGTests: XCTestCase {

    // MARK: - 1. WebPageRAG 分块、召回排序与来源多样性

    func testStripInjectedDateTokensAndMakeSearchPlan() {
        XCTAssertEqual(
            WebTools.stripInjectedDateTokens("AI 新闻 2026-06-06 2026年6月6日 2008 奥运会"),
            "AI 新闻 2008 奥运会"
        )

        let planned = WebTools.makeSearchPlan(
            originalQuery: "今天最新的 AI 模型发布",
            normalizedQuery: "最新 AI 模型发布",
            fetchedAt: "2026-12-07T10:00:00Z",
            plannedQueries: [
                "AI 模型发布 2026-12-07",
                "AI 模型发布 2026/12/07",
                "大模型 2026年12月7日 发布",
                String(repeating: "x", count: 130), // 超过 120 字符应过滤
                "OpenAI Anthropic release",
                "Google Gemini update",
                "Fifth query capped out",
            ]
        )
        XCTAssertEqual(planned.planner, "agent_model")
        XCTAssertEqual(planned.freshness, "current")
        XCTAssertLessThanOrEqual(planned.queries.count, 4)
        XCTAssertFalse(planned.queries.joined(separator: " ").contains("2026-12-07"))

        let defaultPlan = WebTools.makeSearchPlan(
            originalQuery: "Swift 并发 actor 原理",
            normalizedQuery: "Swift 并发 actor 原理",
            fetchedAt: "2026-12-07T10:00:00Z"
        )
        XCTAssertEqual(defaultPlan.planner, "tool_default")
        XCTAssertFalse(defaultPlan.queries.isEmpty)
    }

    func testSplitIntoEvidenceWindowsFiltersShortNoiseAndSlicesLongParagraphs() {
        let shortLine = "太短"
        let p1 = "第一段足够长的正文内容，详细描述了端侧推理引擎的量化与内存预算机制。"
        let p2 = "第二段同样超过二十个字符，用于验证窗口聚合与超长段落切分逻辑是否不丢数据。"
        let giant = String(repeating: "长文段落数据", count: 40) // 240 chars > maxCharacters 100

        let content = [shortLine, p1, p2, giant].joined(separator: "\n")
        let windows = WebTools.splitIntoEvidenceWindows(content, maxCharacters: 100)

        XCTAssertFalse(windows.contains(where: { $0.contains("太短") }))
        XCTAssertTrue(windows.allSatisfy { $0.count <= 100 })
        let reconstructedGiant = windows.filter { $0.contains("长文段落数据") }.joined()
        XCTAssertEqual(reconstructedGiant, giant)
    }

    func testRankDiversifyAndSufficiencyEvaluation() {
        let nowISO = ISO8601DateFormatter().string(from: Date())
        let staleISO = "2023-01-01T00:00:00Z"

        let chunks: [WebTools.EvidenceChunk] = [
            // 同 host 3 条高分内容，检验 perHostCap=2 防止单站垄断
            makeChunk(id: "a1", host: "news.example.com", title: "Swift 6 并发发布", text: "Swift 6 并发安全特性于今日正式发布，性能提升 25%。", rank: 1, concrete: true, publishedAt: nowISO),
            makeChunk(id: "a2", host: "news.example.com", title: "Swift 6 并发详解", text: "Swift 6 并发模型引入编译期数据竞争检查，覆盖率 100%。", rank: 2, concrete: true, publishedAt: nowISO),
            makeChunk(id: "a3", host: "news.example.com", title: "Swift 6 并发案例", text: "Swift 6 并发迁移案例与基准数据 42ms。", rank: 3, concrete: true, publishedAt: nowISO),
            // 另一 host 较旧内容
            makeChunk(id: "b1", host: "blog.other.org", title: "Swift 6 早期讨论", text: "Swift 6 并发路线图早期讨论文档。", rank: 4, concrete: false, publishedAt: staleISO),
            // 完全跑题内容（0 概念命中，应被 rank 过滤掉）
            makeChunk(id: "off", host: "recipes.example.net", title: "红烧肉做法", text: "五花肉切块焯水后加冰糖慢炖一小时。", rank: 1, concrete: true, publishedAt: nowISO),
        ]

        let ranked = WebTools.rankEvidenceChunks(chunks, originalQuery: "Swift 6 并发", window: .week)
        XCTAssertFalse(ranked.contains(where: { $0.id == "off" }))
        XCTAssertEqual(ranked.first?.id, "a1")

        let diversified = WebTools.diversifyEvidenceChunks(ranked, limit: 3, perHostCap: 2)
        XCTAssertEqual(diversified.map(\.id), ["a1", "a2", "b1"])

        // 如果剩余槽位还有空缺，允许放宽 cap 回填
        let backfilled = WebTools.diversifyEvidenceChunks(ranked, limit: 4, perHostCap: 2)
        XCTAssertEqual(backfilled.map(\.id), ["a1", "a2", "b1", "a3"])

        XCTAssertEqual(WebTools.evidenceSufficiency([], originalQuery: "Swift 6 并发"), "empty")
        XCTAssertEqual(WebTools.evidenceSufficiency(diversified, originalQuery: "Swift 6 并发"), "sufficient")

        // hasSufficientDirectEvidence 边界
        XCTAssertFalse(WebTools.hasSufficientDirectEvidence(directCount: 0, needsFetchCount: 0, totalCount: 0))
        XCTAssertTrue(WebTools.hasSufficientDirectEvidence(directCount: 1, needsFetchCount: 0, totalCount: 1))
        XCTAssertFalse(WebTools.hasSufficientDirectEvidence(directCount: 1, needsFetchCount: 2, totalCount: 3))
        XCTAssertTrue(WebTools.hasSufficientDirectEvidence(directCount: 2, needsFetchCount: 1, totalCount: 3))

        // URL 大小写去重
        let deduped = WebTools.uniqueResults([
            WebTools.SearchResult(title: "A", url: "https://Example.com/news", snippet: "s1", source: "ddg", publishedAt: nil),
            WebTools.SearchResult(title: "A dup", url: "https://example.com/news", snippet: "s2", source: "bing", publishedAt: nil),
        ])
        XCTAssertEqual(deduped.count, 1)
    }

    // MARK: - 2. WebSearchProviders 响应与元数据解析

    func testDuckDuckGoHTMLAndLiteAnchorsMetadataAndReadableTextParsing() {
        let ddgHTML = """
        <html>
          <head><title>DuckDuckGo &amp; Results</title><style>.x{color:red}</style></head>
          <body>
            <div class="result">
              <a class="result__a" href="https://duckduckgo.com/l/?uddg=https%3A%2F%2Fapple.com%2Fios-26&amp;rut=1">Apple <b>iOS 26</b></a>
              <a class="result__snippet">Official iOS 26 &amp; Swift 6 overview with 40% faster neural engine.</a>
            </div>
            <div class="result">
              <a class="result__a" href="https://duckduckgo.com/l/?uddg=https%3A%2F%2Fswift.org%2Fblog%2Fswift-6">Swift.org Blog</a>
              <div class="result__snippet">Concurrency &amp; memory safety updates.</div>
            </div>
            <div class="result">
              <a class="result__a" href="https://duckduckgo.com/l/?uddg=https%3A%2F%2Fapple.com%2Fios-26">Duplicate Apple</a>
            </div>
          </body>
        </html>
        """

        let parsed = WebTools.parseDuckDuckGoResultAnchors(ddgHTML, maxResults: 5)
        XCTAssertEqual(parsed.count, 2)
        XCTAssertEqual(parsed[0].title, "Apple iOS 26")
        XCTAssertEqual(parsed[0].url, "https://apple.com/ios-26")
        XCTAssertEqual(parsed[0].snippet, "Official iOS 26 & Swift 6 overview with 40% faster neural engine.")
        XCTAssertEqual(parsed[1].url, "https://swift.org/blog/swift-6")

        // Lite fallback
        let liteHTML = """
        <table><tr><td>
          <a href="/l/?uddg=https%3A%2F%2Fexample.org%2Farticle">Lite Result</a>
        </td></tr><tr><td class="result-snippet">Lite snippet content here.</td></tr></table>
        """
        let liteParsed = WebTools.parseDuckDuckGoLiteAnchors(liteHTML, maxResults: 5)
        XCTAssertEqual(liteParsed.count, 1)
        XCTAssertEqual(liteParsed[0].url, "https://example.org/article")
        XCTAssertEqual(liteParsed[0].snippet, "Lite snippet content here.")

        // 发布时间元数据提取（OpenGraph / 反向属性顺序 / JSON-LD / <time>）
        XCTAssertEqual(
            WebTools.extractPublishedAt(from: #"<meta property="article:published_time" content="2026-12-06T08:30:00Z">"#),
            "2026-12-06T08:30:00Z"
        )
        XCTAssertEqual(
            WebTools.extractPublishedAt(from: #"<meta content="2026-12-05" name="date">"#),
            "2026-12-05"
        )
        XCTAssertEqual(
            WebTools.extractPublishedAt(from: #"<script type="application/ld+json">{"datePublished": "2026-12-04T12:00:00Z"}</script>"#),
            "2026-12-04T12:00:00Z"
        )
        XCTAssertEqual(
            WebTools.extractPublishedAt(from: #"<time datetime="2026-12-03">Dec 3</time>"#),
            "2026-12-03"
        )
        XCTAssertNil(WebTools.extractPublishedAt(from: "<html><body>No date</body></html>"))

        // 可读正文剥离 script/style/svg/comment 并保留段落换行
        let pageHTML = """
        <html>
          <head><title>Article &amp; News</title><script>var secret = 1;</script><style>body{}</style></head>
          <body>
            <!-- hidden comment -->
            <svg><path d="M0 0"/></svg>
            <h1>主标题</h1>
            <p>第一段<br/>换行继续</p>
          </body>
        </html>
        """
        XCTAssertEqual(WebTools.extractTitle(from: pageHTML), "Article & News")
        let readable = WebTools.readableText(from: pageHTML)
        XCTAssertTrue(readable.contains("主标题"))
        XCTAssertTrue(readable.contains("第一段"))
        XCTAssertFalse(readable.contains("secret"))
        XCTAssertFalse(readable.contains("hidden comment"))
    }

    func testBingRSSXMLParserExtractsItemsAndSkipsIncompleteEntries() {
        let rssXML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <rss version="2.0">
          <channel>
            <title>Bing News</title>
            <item>
              <title>PhoneClaw &amp; On-Device AI</title>
              <link>https://news.example.com/phoneclaw</link>
              <description>&lt;b&gt;Local&lt;/b&gt; inference benchmark.</description>
              <pubDate>Mon, 07 Dec 2026 08:00:00 GMT</pubDate>
            </item>
            <item>
              <title>Missing Link Should Skip</title>
              <description>No link</description>
            </item>
          </channel>
        </rss>
        """
        let results = WebTools.parseBingRSS(Data(rssXML.utf8), source: "bing-news-rss")
        XCTAssertEqual(results.count, 1)
        XCTAssertEqual(results[0].title, "PhoneClaw & On-Device AI")
        XCTAssertEqual(results[0].url, "https://news.example.com/phoneclaw")
        XCTAssertEqual(results[0].snippet, "Local inference benchmark.")
        XCTAssertEqual(results[0].source, "bing-news-rss")
        XCTAssertEqual(results[0].publishedAt, "Mon, 07 Dec 2026 08:00:00 GMT")
    }

    func testBingRSSXMLParserSupportsCDATAAndMixedCharacterNodes() {
        let rssXML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <rss version="2.0">
          <channel>
            <title><![CDATA[Bing News Feed]]></title>
            <item>
              <title><![CDATA[PhoneClaw &amp; Swift 6 — CDATA Title]]></title>
              <link><![CDATA[https://news.example.com/cdata?ref=bing&lang=zh]]></link>
              <description>Prefix <![CDATA[<p><b>On-device</b> inference &amp; RAG.</p>]]> Suffix</description>
              <pubDate><![CDATA[Mon, 07 Dec 2026 09:30:00 GMT]]></pubDate>
            </item>
            <item>
              <title><![CDATA[]]></title>
              <link><![CDATA[https://news.example.com/empty-title]]></link>
              <description><![CDATA[Should skip empty CDATA title]]></description>
            </item>
          </channel>
        </rss>
        """
        let results = WebTools.parseBingRSS(Data(rssXML.utf8), source: "bing-rss")
        XCTAssertEqual(results.count, 1)
        XCTAssertEqual(results[0].title, "PhoneClaw & Swift 6 — CDATA Title")
        XCTAssertEqual(results[0].url, "https://news.example.com/cdata?ref=bing&lang=zh")
        XCTAssertEqual(results[0].snippet, "Prefix On-device inference & RAG. Suffix")
        XCTAssertEqual(results[0].source, "bing-rss")
        XCTAssertEqual(results[0].publishedAt, "Mon, 07 Dec 2026 09:30:00 GMT")

        // 紧邻分段 CDATA（转义 ]]>）、纯空白 CDATA pubDate、以及 <item> 内嵌套子元素的同名 <title> 不得覆写主标题
        let edgeRSS = """
        <?xml version="1.0" encoding="UTF-8"?>
        <rss version="2.0" xmlns:media="http://search.yahoo.com/mrss/">
          <channel>
            <item>
              <title><![CDATA[Alpha]]]]><![CDATA[>Beta]]></title>
              <media:content url="https://cdn.example.com/thumb.jpg">
                <title><![CDATA[Thumbnail Caption Should Not Override]]></title>
              </media:content>
              <link><![CDATA[https://news.example.com/nested]]></link>
              <description><![CDATA[Raw &amp; <em>styled</em> text]]></description>
              <pubDate><![CDATA[   ]]></pubDate>
            </item>
          </channel>
        </rss>
        """
        let edgeResults = WebTools.parseBingRSS(Data(edgeRSS.utf8), source: "bing-news-rss")
        XCTAssertEqual(edgeResults.count, 1)
        XCTAssertEqual(edgeResults[0].title, "Alpha]]>Beta")
        XCTAssertEqual(edgeResults[0].url, "https://news.example.com/nested")
        XCTAssertEqual(edgeResults[0].snippet, "Raw & styled text")
        XCTAssertNil(edgeResults[0].publishedAt)
    }

    // MARK: - 3. ToolRegistry 分发、契约校验与权限查询

    func testToolRegistryBuiltInsCustomDispatchCanonicalFallbackAndPermissionStatuses() async throws {
        let registry = ToolRegistry.shared

        // 内置核心工具均已注册且具备正确 PhoneGround 契约
        XCTAssertTrue(registry.hasToolNamed("web-search"))
        XCTAssertTrue(registry.hasToolNamed("calendar-query-events"))
        XCTAssertTrue(registry.hasToolNamed("clipboard-read"))
        XCTAssertEqual(registry.answerContract(for: "web-search"), .groundedSources)
        XCTAssertEqual(registry.allToolNames, registry.allToolNames.sorted())

        // 未知工具返回结构化错误 JSON 与 CanonicalToolResult(success: false)
        let unknownRaw = try await registry.execute(name: "no-such-tool-xyz", args: [:])
        XCTAssertTrue(unknownRaw.contains("\"success\": false"))
        let unknownCanonical = try await registry.executeCanonical(name: "no-such-tool-xyz", args: [:])
        XCTAssertFalse(unknownCanonical.success)

        // 自定义工具：别名查找 + executeCanonical 优先 + 参数校验
        let customName = "unit-custom-\(UUID().uuidString.prefix(8).lowercased())"
        let customAlias = customName.replacingOccurrences(of: "-", with: "_") + "_alias"
        registry.register(
            RegisteredTool(
                name: customName,
                description: "Custom unit test tool",
                parameters: "{\"target\":\"string\"}",
                phoneGroundContract: PhoneGroundToolContract(
                    evidenceTypes: [.system],
                    answerContract: .groundedDataSummary,
                    freshness: .realtime,
                    supportsRecovery: true
                ),
                requiredParameters: ["target"],
                aliases: [customAlias],
                skipFollowUp: true,
                execute: { args in
                    "{\"success\": true, \"result\": \"raw:\(args["target"] ?? "")\"}"
                },
                executeCanonical: { args in
                    CanonicalToolResult(
                        success: true,
                        summary: "canonical:\(args["target"] ?? "")",
                        detail: "detail:\(args["target"] ?? "")"
                    )
                }
            )
        )
        defer { registry.unregister(name: customName) }

        XCTAssertEqual(registry.canonicalName(for: customAlias.uppercased()), customName)
        XCTAssertTrue(registry.validatesArguments(["target": "ok"], for: customAlias))
        XCTAssertFalse(registry.validatesArguments(["target": "   "], for: customName))
        XCTAssertTrue(registry.shouldSkipFollowUp(for: customAlias))
        XCTAssertTrue(registry.supportsPhoneGroundRecovery(for: customAlias))

        let rawOut = try await registry.execute(name: customAlias, args: ["target": "42"])
        XCTAssertTrue(rawOut.contains("raw:42"))

        let canonicalOut = try await registry.executeCanonical(name: customAlias, args: ["target": "42"])
        XCTAssertEqual(canonicalOut, CanonicalToolResult(success: true, summary: "canonical:42", detail: "detail:42"))

        // 注销后主名与别名均不可再查找
        registry.unregister(name: customName)
        XCTAssertFalse(registry.hasToolNamed(customName))
        XCTAssertNil(registry.canonicalName(for: customAlias))

        // 权限状态查询覆盖全部 7 种权限类型且不崩溃
        let statuses = registry.allPermissionStatuses()
        XCTAssertEqual(statuses.count, AppPermissionKind.allCases.count)
        for kind in AppPermissionKind.allCases {
            XCTAssertNotNil(statuses[kind])
            XCTAssertFalse(kind.icon.isEmpty)
        }
    }

    // MARK: - Helper

    private func makeChunk(
        id: String,
        host: String,
        title: String,
        text: String,
        rank: Int,
        concrete: Bool,
        publishedAt: String?
    ) -> WebTools.EvidenceChunk {
        WebTools.EvidenceChunk(
            id: id,
            title: title,
            url: "https://\(host)/\(id)",
            host: host,
            text: text,
            sourceType: "web_page",
            sourceRank: rank,
            score: 0,
            matchedConcepts: 0,
            hasConcreteData: concrete,
            publishedAt: publishedAt,
            fetchedAt: "2026-12-07T10:00:00Z"
        )
    }
}
