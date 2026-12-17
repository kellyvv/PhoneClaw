import Foundation
import XCTest
@testable import PhoneClawCore

final class WebGroundedAnswerContractTests: XCTestCase {

    private func makeRenderer(locale: PromptLocale = .zhHans) -> PromptCoreRenderer {
        PromptCoreRenderer(
            locale: locale,
            timeAnchorProvider: { "2026-04-21 星期二 13:00" }
        )
    }

    // MARK: - 1. 搜索回答与修复提示词的结构及排序语义

    func testWebSearchAnswerPromptRequiresScannableStructureAndRecencyOrdering() {
        let zhPrompt = makeRenderer(locale: .zhHans).buildCompactToolAnswerPrompt(
            userQuestion: "最近苹果发布了什么新品？",
            toolName: "web-search",
            toolResultSummary: "1. 示例新闻摘要"
        )
        XCTAssertTrue(zhPrompt.contains("不要写成单段长文"))
        XCTAssertTrue(zhPrompt.contains("逐条列出 3-6 个不同的事件"))
        XCTAssertTrue(zhPrompt.contains("时效性用来排序而不是用来拒答"))
        XCTAssertTrue(zhPrompt.contains("没有找到更新的，以下是检索到的最新内容"))
        XCTAssertFalse(zhPrompt.contains("freshness_relevant_result_count"))
        XCTAssertFalse(zhPrompt.contains("多条新闻/趋势按主题合并"))

        let enPrompt = makeRenderer(locale: .en).buildCompactToolAnswerPrompt(
            userQuestion: "What are the latest Apple releases?",
            toolName: "web-search",
            toolResultSummary: "1. Example news"
        )
        XCTAssertTrue(enPrompt.contains("Use a table only when ranking, comparison, pricing, specifications, or timeline data clearly benefits from it."))
        XCTAssertTrue(enPrompt.contains("enumerate 3-6 distinct events"))
        XCTAssertTrue(enPrompt.contains("Use recency to order, not to refuse"))
        XCTAssertFalse(enPrompt.contains("low freshness relevance"))
    }

    func testWebAnswerRepairPromptPreservesTwoSectionsAndDropsFreshnessGate() {
        let zhRepair = makeRenderer(locale: .zhHans).buildWebAnswerRepairPrompt(
            userQuestion: "今天金价如何",
            toolName: "web-search",
            toolResultSummary: "金价摘要",
            draftAnswer: "这是一段未分段的草稿。",
            validationIssues: ["缺少独立的“总结”段。"]
        )
        XCTAssertTrue(zhRepair.contains("你正在修复一个联网搜索回答"))
        XCTAssertTrue(zhRepair.contains("“总结”必须是可扫描的结构化 Markdown"))
        XCTAssertTrue(zhRepair.contains("时效性用于排序而不是拒答：先给最新的相关条目并标注其发布时间"))
        XCTAssertFalse(zhRepair.contains("freshness_relevant=false"))

        let enRepair = makeRenderer(locale: .en).buildWebAnswerRepairPrompt(
            userQuestion: "Gold price today",
            toolName: "web-search",
            toolResultSummary: "Gold price summary",
            draftAnswer: "Draft",
            validationIssues: ["Missing separate Summary section."]
        )
        XCTAssertTrue(enRepair.contains("Recency orders, it does not refuse"))
    }

    // MARK: - 2. 联网回答校验器行为与日语双段支持

    func testValidatorRejectsUnstructuredParagraphsAndEnforcesSummaryAndSources() {
        let longSingleParagraph = "今天国际现货黄金价格在亚盘时段呈现震荡上行走势，盘中一度触及高位后小幅回落。市场整体交投较为谨慎，投资者正在等待晚间即将公布的多项宏观经济数据指引。与此同时多家机构发布研报上调了今年年底的目标价区间，并提醒短线波动风险依然较高，建议密切留意美元指数与实际利率走势变化。"
        XCTAssertTrue(WebAnswerValidator.webAnswerLooksUnstructured(longSingleParagraph))

        let bulletedBody = """
        - 走势：盘中震荡上行，交投谨慎。
        - 机构观点：多家机构上调年底目标价区间。
        """
        XCTAssertFalse(WebAnswerValidator.webAnswerLooksUnstructured(bulletedBody))

        // 验证自动补全中/英/日总结标题
        XCTAssertTrue(
            WebAnswerValidator.ensureLeadingSummaryHeading("- 要点一：测试", language: .zhHans)
                .hasPrefix("总结\n")
        )
        XCTAssertTrue(
            WebAnswerValidator.ensureLeadingSummaryHeading("- Point 1: test", language: .en)
                .hasPrefix("Summary\n")
        )
        XCTAssertTrue(
            WebAnswerValidator.ensureLeadingSummaryHeading("- 要点1：テスト", language: .ja)
                .hasPrefix("まとめ\n")
        )
        XCTAssertTrue(WebAnswerValidator.isSummarySectionHeading("まとめ"))
        XCTAssertTrue(WebAnswerValidator.isSummarySectionHeading("要約"))
        XCTAssertTrue(WebAnswerValidator.isSummarySectionHeading("総結"))

        let toolDetail = """
        {
          "results": [
            {
              "url": "https://news.example.com/gold-2026",
              "title": "黄金市场最新走势",
              "snippet": "现货黄金今日走势分析",
              "confidence": "high",
              "query_relevant": true
            }
          ]
        }
        """

        // 单段无标题且缺引用段应报告问题
        let badResult = WebAnswerValidator.validateGroundedWebAnswer(
            longSingleParagraph,
            toolName: "web-search",
            toolResultDetail: toolDetail,
            language: .zhHans
        )
        XCTAssertTrue(badResult.shouldRepair)
        XCTAssertTrue(badResult.issues.contains("缺少独立的“总结”段。"))
        XCTAssertTrue(badResult.issues.contains("总结正文是单段长文，缺少可扫描结构。"))
        XCTAssertTrue(badResult.issues.contains("缺少独立的“引用网址”段。"))

        // 正文混入内联 URL 或“来源：”应当被捕获
        let inlineLeakAnswer = """
        总结
        - 黄金今日价格震荡上涨（来源：https://news.example.com/gold-2026）。
        - 具体分析见 https://news.example.com/gold-2026 。

        引用网址
        1. [news.example.com](https://news.example.com/gold-2026)
        """
        let leakResult = WebAnswerValidator.validateGroundedWebAnswer(
            inlineLeakAnswer,
            toolName: "web-search",
            toolResultDetail: toolDetail,
            language: .zhHans
        )
        XCTAssertTrue(leakResult.shouldRepair)
        XCTAssertTrue(leakResult.issues.contains("总结正文仍混入 URL 或来源链接。"))
        XCTAssertTrue(leakResult.issues.contains("总结正文仍混入来源括号或来源标记。"))

        // 规范的日语双段回答（総結 + 出典）应当通过校验
        let validJapaneseAnswer = """
        総結
        - 価格動向：本日の金価格は堅調に推移しています。
        - 見通し：複数の機関が年末目標を引き上げました。

        出典
        1. [news.example.com](https://news.example.com/gold-2026)
        """
        let jaResult = WebAnswerValidator.validateGroundedWebAnswer(
            validJapaneseAnswer,
            toolName: "web-search",
            toolResultDetail: toolDetail,
            language: .ja
        )
        XCTAssertFalse(jaResult.shouldRepair)
        XCTAssertTrue(jaResult.issues.isEmpty)

        // 对抗回归（P0-5）：日语模式下若模型输出 100% 纯中文正文，
        // 即使经 appendSourceCitation / ensureLeadingSummaryHeading 自动注入了 3 个平假名的 "まとめ" 标题，
        // 校验器也必须先剥离标题再统计假名，100% 检出语言不一致并触发修复。
        let pureChineseDraftInJapaneseMode = """
        - 价格走势：今天国际现货黄金价格继续震荡上行，交投保持活跃。
        - 机构观点：多家投行在最新研报中上调了年底目标价区间。
        """
        let autoFormattedWithMatomeHeading = WebAnswerValidator.appendSourceCitation(
            to: pureChineseDraftInJapaneseMode,
            toolResultDetail: toolDetail,
            language: .ja
        )
        XCTAssertTrue(autoFormattedWithMatomeHeading.hasPrefix("まとめ\n"))
        let mismatchResult = WebAnswerValidator.validateGroundedWebAnswer(
            autoFormattedWithMatomeHeading,
            toolName: "web-search",
            toolResultDetail: toolDetail,
            language: .ja
        )
        XCTAssertTrue(
            mismatchResult.shouldRepair,
            "自动补全的 'まとめ' 标题严禁充当假名配额放行纯中文正文"
        )
        XCTAssertTrue(
            mismatchResult.issues.contains("回答の言語が現在の会話の言語と一致していません。"),
            "应报告日语语言不匹配问题，实际 issues: \(mismatchResult.issues)"
        )

        // 同行冒号标题 "まとめ：..." 后跟纯中文正文同样必须被拦截
        let inlineMatomeChineseAnswer = """
        まとめ：今日黄金市场核心要点
        - 价格走势：国际金价维持高位震荡格局。
        - 机构研判：短期需关注美元指数与利率变化。

        出典
        1. [news.example.com](https://news.example.com/gold-2026)
        """
        let inlineMismatchResult = WebAnswerValidator.validateGroundedWebAnswer(
            inlineMatomeChineseAnswer,
            toolName: "web-search",
            toolResultDetail: toolDetail,
            language: .ja
        )
        XCTAssertTrue(inlineMismatchResult.shouldRepair)
        XCTAssertTrue(inlineMismatchResult.issues.contains("回答の言語が現在の会話の言語と一致していません。"))

        // P2-2: Markdown 加粗、全角括号、圆括号与日文引号变体配短纯中文正文（< 20 汉字），
        // 即使经 appendSourceCitation 规范化后也严禁凭借残留标题平假名蒙混通过日语一致性校验；
        // 同时括号内加粗的同行标题（如 "【**总结**】：正文" / "（まとめ）：正文"）严禁在剥离标题时误吞同行正文。
        for headingVariant in [
            "**まとめ**：今天北京晴朗气温二十五度。",
            "【まとめ】今天北京晴朗气温二十五度。",
            "【**まとめ**】：今天北京晴朗气温二十五度。",
            "「まとめ」今天北京晴朗气温二十五度。",
            "『まとめ』今天北京晴朗气温二十五度。",
            "（まとめ）今天北京晴朗气温二十五度。"
        ] {
            let normalizedVariant = WebAnswerValidator.appendSourceCitation(
                to: headingVariant,
                toolResultDetail: toolDetail,
                language: .ja
            )
            let variantValidation = WebAnswerValidator.validateGroundedWebAnswer(
                normalizedVariant,
                toolName: "web-search",
                toolResultDetail: toolDetail,
                language: .ja
            )
            XCTAssertTrue(
                variantValidation.issues.contains("回答の言語が現在の会話の言語と一致していません。"),
                "标题变体不得让短纯中文正文绕过日语校验: \(headingVariant), issues=\(variantValidation.issues)"
            )
        }

        XCTAssertEqual(
            WebAnswerValidator.strippingLeadingSummaryHeading("【**总结**】：今天北京晴朗，最高气温二十五摄氏度，微风适宜出行。"),
            "今天北京晴朗，最高气温二十五摄氏度，微风适宜出行。",
            "括号内加粗的同行总结标题在剥离前缀时严禁误删冒号后的有效正文"
        )
        XCTAssertEqual(
            WebAnswerValidator.strippingLeadingSummaryHeading("（まとめ）：今日の東京は晴れで最高気温は25度です。"),
            "今日の東京は晴れで最高気温は25度です。",
            "全角圆括号同行总结标题在剥离前缀时必须完整保留同行日文正文"
        )
        XCTAssertFalse(
            WebAnswerValidator.isSummarySectionHeading("总结经验教训在软件工程中非常重要。"),
            "以“总结”开头的常规正文句子不得被误判为总结段标题"
        )
    }

    // MARK: - 3. 来源过滤、陈旧日期剔除与概念匹配

    func testSourceFilterRejectsLowQualityHomepageAndStaleDatedResults() throws {
        let formatter = ISO8601DateFormatter()
        let referenceNow = try XCTUnwrap(formatter.date(from: "2026-04-21T13:00:00Z"))
        let window = WebFreshness.Window.week

        let freshRelevant: [String: Any] = [
            "url": "https://tech.example.com/articles/2026-04-20-release",
            "title": "新品发布详情",
            "published_at": "2026-04-20T09:00:00Z",
            "confidence": "high",
            "query_relevant": true,
            "is_homepage_like": false,
            "freshness_relevant": false // 旧标记不应再拦截实际落在窗口内的有效结果
        ]
        XCTAssertTrue(WebSourceFilter.isUsableSourceResult(freshRelevant, window: window, now: referenceNow))

        let irrelevantResult: [String: Any] = [
            "url": "https://tech.example.com/other",
            "query_relevant": false,
            "published_at": "2026-04-20T09:00:00Z"
        ]
        XCTAssertFalse(WebSourceFilter.isUsableSourceResult(irrelevantResult, window: window, now: referenceNow))

        let lowConfidenceResult: [String: Any] = [
            "url": "https://tech.example.com/rumor",
            "confidence": "low",
            "published_at": "2026-04-20T09:00:00Z"
        ]
        XCTAssertFalse(WebSourceFilter.isUsableSourceResult(lowConfidenceResult, window: window, now: referenceNow))

        let homepageResult: [String: Any] = [
            "url": "https://tech.example.com/",
            "is_homepage_like": true,
            "published_at": "2026-04-20T09:00:00Z"
        ]
        XCTAssertFalse(WebSourceFilter.isUsableSourceResult(homepageResult, window: window, now: referenceNow))

        let staleDatedResult: [String: Any] = [
            "url": "https://tech.example.com/archive/2024-01-10",
            "title": "2024-01-10 旧闻回顾",
            "published_at": "2024-01-10T09:00:00Z",
            "confidence": "high",
            "query_relevant": true
        ]
        XCTAssertFalse(WebSourceFilter.isUsableSourceResult(staleDatedResult, window: window, now: referenceNow))

        // 验证 detail JSON 来源提取按窗口过滤
        let detailPayload: [String: Any] = [
            "recency_window": "week",
            "results": [
                staleDatedResult,
                freshRelevant
            ]
        ]
        let detailData = try JSONSerialization.data(withJSONObject: detailPayload)
        let detailJSON = String(decoding: detailData, as: UTF8.self)
        let extracted = WebSourceFilter.sourceURLs(fromToolResultDetail: detailJSON, now: referenceNow)
        XCTAssertEqual(extracted, ["https://tech.example.com/articles/2026-04-20-release"])

        // 概念分词自动去除停用词（含联网搜索指令前缀，避免把“联网”当成正文必含概念误杀真实网页）
        let concepts = WebQueryConcepts.significantConcepts(for: "帮我查一下今天的黄金价格")
        XCTAssertGreaterThanOrEqual(WebQueryConcepts.relevanceCoverage("国际黄金价格上涨", concepts: concepts), 1)
        let webCommandConcepts = WebQueryConcepts.significantConcepts(for: "联网搜索旗舰耳机官方价格是多少")
        XCTAssertFalse(webCommandConcepts.flatMap { $0 }.contains("联网"))
        XCTAssertTrue(WebQueryConcepts.contentMatchesConcepts("旗舰耳机官方价格公布，国行旗舰耳机官方价格定价 ¥2499。", concepts: webCommandConcepts))
    }

    // MARK: - 4. 搜索提供方熔断器（虚拟时钟）

    func testCircuitBreakerOpensAfterRepeatedTimeoutsAndRecoversAfterCooldown() async {
        let breaker = SearchProviderCircuitBreaker(timeoutThreshold: 2, cooldown: 300)
        let t0 = Date(timeIntervalSince1970: 1_780_000_000)
        let timeoutError = URLError(.timedOut)
        let nonTimeoutError = URLError(.cannotFindHost)

        // 非超时错误不触发熔断
        let nonTimeoutLog = await breaker.recordFailure(provider: "duckduckgo-html", error: nonTimeoutError, now: t0)
        XCTAssertNil(nonTimeoutLog)
        let reason0 = await breaker.skipReason(for: "duckduckgo-html", now: t0)
        XCTAssertNil(reason0)

        // 第 1 次超时尚未达到阈值 2
        let firstTimeoutLog = await breaker.recordFailure(provider: "duckduckgo-html", error: timeoutError, now: t0)
        XCTAssertNil(firstTimeoutLog)

        // 第 2 次超时触发熔断冷却
        let secondTimeoutLog = await breaker.recordFailure(provider: "duckduckgo-html", error: timeoutError, now: t0.addingTimeInterval(5))
        XCTAssertNotNil(secondTimeoutLog)
        XCTAssertTrue(secondTimeoutLog?.contains("provider-circuit: disabled duckduckgo-html") ?? false)

        // 冷却期内拒绝请求并返回倒计时提示
        let coolingReason = await breaker.skipReason(for: "duckduckgo-html", now: t0.addingTimeInterval(100))
        XCTAssertTrue(coolingReason?.contains("provider cooling down after repeated timeouts") ?? false)

        // 跨越 300 秒冷却窗口后自动恢复放行
        let recoveredReason = await breaker.skipReason(for: "duckduckgo-html", now: t0.addingTimeInterval(310))
        XCTAssertNil(recoveredReason)

        // 成功后计数清零
        _ = await breaker.recordFailure(provider: "bing-rss", error: timeoutError, now: t0)
        await breaker.recordSuccess(provider: "bing-rss")
        let afterSuccessSecondFailure = await breaker.recordFailure(provider: "bing-rss", error: timeoutError, now: t0.addingTimeInterval(1))
        XCTAssertNil(afterSuccessSecondFailure)

        // reset() 清空全部冷却与失败计数
        _ = await breaker.recordFailure(provider: "bing-rss", error: timeoutError, now: t0.addingTimeInterval(2))
        let trippedBeforeReset = await breaker.skipReason(for: "bing-rss", now: t0.addingTimeInterval(3))
        XCTAssertNotNil(trippedBeforeReset)
        await breaker.reset()
        let reasonAfterReset = await breaker.skipReason(for: "bing-rss", now: t0.addingTimeInterval(3))
        XCTAssertNil(reasonAfterReset)
    }

    // MARK: - 5. 兜底结构化回复生成

    func testGroundedFallbackReplyIsStructuredAndCitesUsableSources() {
        let detailWithChunk = """
        {
          "evidence_pack": {
            "chunks": [
              {
                "url": "https://finance.example.com/gold",
                "text": "现货黄金今日报价保持在每克 780 元附近。",
                "score": 180.0,
                "source_rank": 1
              }
            ]
          },
          "results": [
            {
              "url": "https://finance.example.com/gold",
              "confidence": "high",
              "query_relevant": true
            }
          ]
        }
        """

        let zhWithChunk = WebGroundedFallbackFormatter.format(
            toolResultSummary: "",
            toolResultDetail: detailWithChunk,
            language: .zhHans
        )
        XCTAssertTrue(zhWithChunk.contains("- 结论：我找到了可用的搜索证据。"))
        XCTAssertTrue(zhWithChunk.contains("- 关键证据：现货黄金今日报价保持在每克 780 元附近。"))
        XCTAssertTrue(zhWithChunk.contains("引用网址\n1. [finance.example.com](https://finance.example.com/gold)"))

        let enWithChunk = WebGroundedFallbackFormatter.format(
            toolResultSummary: "",
            toolResultDetail: detailWithChunk,
            language: .en
        )
        XCTAssertTrue(enWithChunk.contains("- Conclusion: I found usable search evidence."))
        XCTAssertTrue(enWithChunk.contains("Sources\n1. [finance.example.com](https://finance.example.com/gold)"))

        let zhEmpty = WebGroundedFallbackFormatter.format(
            toolResultSummary: "",
            toolResultDetail: "{}",
            language: .zhHans
        )
        XCTAssertTrue(zhEmpty.contains("- 结果：这次工具返回了可检查的来源，但没有稳定生成自然语言结论。"))
        XCTAssertTrue(zhEmpty.contains("引用网址\n无可用来源"))

        let enEmpty = WebGroundedFallbackFormatter.format(
            toolResultSummary: "",
            toolResultDetail: "{}",
            language: .en
        )
        XCTAssertTrue(enEmpty.contains("- Result: The tool returned checkable sources, but a natural-language conclusion was not generated reliably."))
        XCTAssertTrue(enEmpty.contains("Sources\nNo usable sources."))
    }
}
