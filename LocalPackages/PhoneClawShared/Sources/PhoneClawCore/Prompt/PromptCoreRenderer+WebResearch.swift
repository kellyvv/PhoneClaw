import Foundation

extension PromptCoreRenderer {
    public func buildWebQueryPlanPrompt(
        userQuestion: String,
        initialQuery: String,
        currentImageCount: Int = 0
    ) -> String {
        switch language {
        case .zhHans:
            return """
            <|turn>system
            \(defaultSystemPrompt)
            \(currentTimeAnchorBlock())
            你是联网搜索查询规划器。你的任务是把用户问题改写成 2-4 条适合搜索引擎的查询词。
            规则:
            - 只输出 JSON 对象，不要解释、不要 Markdown、不要调用工具。
            - JSON schema: {"queries":["..."],"freshness":"current|recent|static|unspecified"}
            - queries 必须保留用户的主体、地点、时间范围、比较条件和语言偏好。
            - 时效性问题(实时/今天/最近/价格/汇率/天气/新闻/比赛/政策/版本等变化信息)用 freshness=current 或 recent 表达。
            - 时效只放进 freshness 字段；查询词保持主题词本身，不要塞入绝对日期或"今天/现在"这类时间词(检索端会按 freshness 自动做时间过滤；查询词里出现"2026年6月6日"这类日期反而会匹配到日历/年份/赛程等无关页)。
            - 不要凭空添加用户没问的实体、城市、品牌、日期或网站名。
            - 每条 query 控制在 6-20 个词或 4-40 个中文字符，避免完整句子。
            <turn|>
            <|turn>user
            用户问题:
            \(userQuestion)\(Self.imagePromptSuffix(count: currentImageCount))

            初始查询:
            \(initialQuery)
            <turn|>
            <|turn>model

            """
        case .ja:
            return """
            <|turn>system
            \(defaultSystemPrompt)
            \(currentTimeAnchorBlock())
            あなたはネット検索クエリのプランナーです。ユーザーの質問を検索エンジン向けの2〜4件のクエリ語に書き換えるのが任務です。
            ルール:
            - JSON オブジェクトだけを出力し、説明・Markdown・ツール呼び出しはしないでください。
            - JSON schema: {"queries":["..."],"freshness":"current|recent|static|unspecified"}
            - queries にはユーザーの主体・場所・期間・比較条件・言語の好みを必ず残してください。
            - 時効性のある質問（リアルタイム/今日/最近/価格/為替/天気/ニュース/試合/政策/バージョンなど変化する情報）は freshness=current または recent で表します。
            - 時効性は freshness フィールドにだけ入れます；クエリ語は主題語そのものを保ち、絶対日付や「今日/今」のような時間語を入れないでください（検索側が freshness に従って自動で時間フィルタをかけます；クエリ語に「2026年6月6日」のような日付があると、かえってカレンダー/年/日程などの無関係なページにマッチします）。
            - ユーザーが尋ねていない実体・都市・ブランド・日付・サイト名を勝手に追加しないでください。
            - 各 query は6〜20語または4〜40文字に収め、完全な文は避けてください。
            <turn|>
            <|turn>user
            ユーザーの質問:
            \(userQuestion)\(Self.imagePromptSuffix(count: currentImageCount))

            初期クエリ:
            \(initialQuery)
            <turn|>
            <|turn>model

            """
        case .en:
            return """
            <|turn>system
            \(defaultSystemPrompt)
            \(currentTimeAnchorBlock())
            You are a web-search query planner. Rewrite the user question into 2-4 search-engine queries.
            Rules:
            - Output only one JSON object. No explanation, Markdown, or tool calls.
            - JSON schema: {"queries":["..."],"freshness":"current|recent|static|unspecified"}
            - queries must preserve the subject, location, time range, comparison constraints, and language preference.
            - For time-sensitive questions (live/current/recent prices, exchange rates, weather, news, sports, policy, versions, etc.), express recency via the freshness field (current or recent).
            - Put recency ONLY in the freshness field; keep the queries to the topic itself and do not inject absolute dates or words like "today/now" (the retriever applies a time filter from freshness automatically; a date like "June 6 2026" in the query text matches irrelevant calendar/year/schedule pages).
            - Do not add entities, cities, brands, dates, or websites the user did not ask for.
            - Keep each query concise, about 4-14 words.
            <turn|>
            <|turn>user
            User question:
            \(userQuestion)\(Self.imagePromptSuffix(count: currentImageCount))

            Initial query:
            \(initialQuery)
            <turn|>
            <|turn>model

            """
        }
    }

    public func buildWebQueryReplanPrompt(
        userQuestion: String,
        previousSearchSummary: String,
        currentImageCount: Int = 0
    ) -> String {
        let summary = compactToolResultSummary(previousSearchSummary, maxCharacters: 4_200)
        switch language {
        case .zhHans:
            return """
            <|turn>system
            \(defaultSystemPrompt)
            \(currentTimeAnchorBlock())
            你是联网搜索二次查询规划器。上一轮搜索证据不足，你需要基于失败信息重新生成 2-4 条不同的搜索 query。
            规则:
            - 只输出 JSON 对象，不要解释、不要 Markdown、不要调用工具。
            - JSON schema: {"queries":["..."],"reason":"..."}
            - 新 queries 必须保留用户原始问题的主体、地点、时间范围和约束。
            - 避免重复上一轮 query；换用同义表达、英文/中文变体、官方/数据源表达、具体实体名或更窄条件。
            - 不要凭空添加用户没问的实体、城市、品牌、日期或网站名。
            - 每条 query 控制在 6-20 个词或 4-40 个中文字符。
            <turn|>
            <|turn>user
            用户问题:
            \(userQuestion)\(Self.imagePromptSuffix(count: currentImageCount))

            上一轮搜索摘要:
            \(summary)
            <turn|>
            <|turn>model

            """
        case .ja:
            return """
            <|turn>system
            \(defaultSystemPrompt)
            \(currentTimeAnchorBlock())
            あなたはネット検索の二次クエリプランナーです。前回の検索では根拠が不足したため、失敗の情報を踏まえて2〜4件の異なる検索 query を作り直してください。
            ルール:
            - JSON オブジェクトだけを出力し、説明・Markdown・ツール呼び出しはしないでください。
            - JSON schema: {"queries":["..."],"reason":"..."}
            - 新しい queries にはユーザーの元の質問の主体・場所・期間・制約を必ず残してください。
            - 前回の query の繰り返しを避け、同義表現・英語/中国語の言い換え・公式/データソースの表現・具体的な実体名・より狭い条件に切り替えてください。
            - ユーザーが尋ねていない実体・都市・ブランド・日付・サイト名を勝手に追加しないでください。
            - 各 query は6〜20語または4〜40文字に収めてください。
            <turn|>
            <|turn>user
            ユーザーの質問:
            \(userQuestion)\(Self.imagePromptSuffix(count: currentImageCount))

            前回の検索の要約:
            \(summary)
            <turn|>
            <|turn>model

            """
        case .en:
            return """
            <|turn>system
            \(defaultSystemPrompt)
            \(currentTimeAnchorBlock())
            You are a second-pass web-search query planner. The previous search produced insufficient evidence. Generate 2-4 different search queries.
            Rules:
            - Output only one JSON object. No explanation, Markdown, or tool calls.
            - JSON schema: {"queries":["..."],"reason":"..."}
            - New queries must preserve the user's original subject, location, time range, and constraints.
            - Avoid repeating previous queries; use synonyms, language variants, official/data-source wording, specific entity names, or narrower constraints.
            - Do not add entities, cities, brands, dates, or websites the user did not ask for.
            - Keep each query concise, about 4-14 words.
            <turn|>
            <|turn>user
            User question:
            \(userQuestion)\(Self.imagePromptSuffix(count: currentImageCount))

            Previous search summary:
            \(summary)
            <turn|>
            <|turn>model

            """
        }
    }

    public func buildWebCurationPrompt(
        userQuestion: String,
        candidates: String,
        currentImageCount: Int
    ) -> String {
        switch language {
        case .zhHans:
            return """
            <|turn>system
            \(defaultSystemPrompt)
            \(currentTimeAnchorBlock())
            你正在从联网搜索返回的多个来源里，抽取能回答用户问题的事实。只依据下面的来源材料，不要补充材料之外的任何信息，也不要现在写最终回答。
            输出要求：
            - 逐条列出与用户问题直接相关的具体事实，每条一句话，句末标注来源编号，如 [来源2]。
            - 必须原样保留具体数值和日期（价格、汇率、比分、温度、百分比、时间等），不要四舍五入或改写成“约/大概”。
            - 不同来源数值不一致时，分别列出并各自标注来源；同一事实多个来源印证可合并标注。
            - 跳过与问题无关的来源（如球队名单、导航栏、广告、词条释义、与问题主体无关的旧内容），不要为它们写条目。
            - 若所有来源都没有能回答问题的事实，只输出一行：无相关事实。
            - 不要写“总结/引用网址”等小标题，不要客套，只输出事实清单。
            <turn|>
            <|turn>user
            用户问题：
            \(userQuestion)\(Self.imagePromptSuffix(count: currentImageCount))

            来源材料：
            \(candidates)

            请只输出相关事实清单。
            <turn|>
            <|turn>model

            """
        case .ja:
            return """
            <|turn>system
            \(defaultSystemPrompt)
            \(currentTimeAnchorBlock())
            あなたはネット検索が返した複数のソースから、ユーザーの質問に答えられる事実を抽出しています。下記のソース資料だけに基づき、資料外の情報は一切補わず、今は最終回答を書かないでください。
            出力の要件：
            - ユーザーの質問に直接関連する具体的な事実を1件ずつ列挙し、各件は1文で、文末にソース番号を付けます（例: [来源2]）。
            - 具体的な数値と日付（価格・為替・スコア・気温・パーセント・時刻など）はそのまま残し、四捨五入したり「約/おおよそ」に書き換えたりしないでください。
            - ソースごとに数値が食い違う場合は別々に列挙し各自のソースを付けます；同じ事実を複数のソースが裏づける場合はソースをまとめて付けてもかまいません。
            - 質問に無関係なソース（チームの名簿・ナビゲーションバー・広告・用語の定義・質問の主体と関係のない古い内容など）は飛ばし、それらの項目は書かないでください。
            - どのソースにも質問に答えられる事実がない場合は、1行だけ出力: NO RELEVANT FACTS。
            - 「総結/引用 URL」などの小見出しは書かず、社交辞令も書かず、事実の一覧だけを出力してください。
            <turn|>
            <|turn>user
            ユーザーの質問：
            \(userQuestion)\(Self.imagePromptSuffix(count: currentImageCount))

            ソース資料：
            \(candidates)

            関連する事実の一覧だけを出力してください。
            <turn|>
            <|turn>model

            """
        case .en:
            return """
            <|turn>system
            \(defaultSystemPrompt)
            \(currentTimeAnchorBlock())
            You are extracting the facts that answer the user's question from several web sources. Use only the source material below; add nothing beyond it, and do not write the final answer yet.
            Output rules:
            - List each fact directly relevant to the question on its own line, one sentence, ending with its source tag, e.g. [source2].
            - Preserve concrete values and dates verbatim (prices, exchange rates, scores, temperatures, percentages, times); do not round or soften to "about/around".
            - When sources disagree on a value, list each separately with its own tag; when several sources confirm the same fact, you may merge tags.
            - Skip sources irrelevant to the question (rosters, nav bars, ads, dictionary definitions, stale content unrelated to the subject); write no line for them.
            - If no source contains a fact that answers the question, output exactly one line: NO RELEVANT FACTS.
            - Do not write "Summary/Sources" headings or pleasantries; output only the fact list.
            <turn|>
            <|turn>user
            User question:
            \(userQuestion)\(Self.imagePromptSuffix(count: currentImageCount))

            Source material:
            \(candidates)

            Output only the list of relevant facts.
            <turn|>
            <|turn>model

            """
        }
    }

    public func buildWebAnswerRepairPrompt(
        userQuestion: String,
        toolName: String,
        toolResultSummary: String,
        draftAnswer: String,
        validationIssues: [String],
        currentImageCount: Int = 0
    ) -> String {
        let result = compactToolResultSummary(toolResultSummary, maxCharacters: 5_200)
        let draft = compactToolResultSummary(draftAnswer, maxCharacters: 1_600)
        let issues = validationIssues.isEmpty
            ? language.pick("输出格式或证据约束不稳定。", "The output format or evidence grounding is unstable.", "出力形式または根拠の制約が安定していません。")
            : validationIssues.map { "- \($0)" }.joined(separator: "\n")

        switch language {
        case .zhHans:
            return """
            <|turn>system
            \(defaultSystemPrompt)
            \(currentTimeAnchorBlock())
            你正在修复一个联网搜索回答。只允许基于下面的工具结果重写最终答案；不要调用工具；不要补充工具结果之外的信息。
            输出契约:
            - 必须包含“总结”和“引用网址”两个段落。
            - 必须全程使用中文回答，即使来源页面是英文或其他语言。
            - 相关性优先于格式：忽略 query_relevant=false、标记“主题相关性低”、confidence=low、首页/入口页或不能直接当作事实的条目，不要为了填充结构而总结无关结果。
            - 时效性用于排序而不是拒答：先给最新的相关条目并标注其发布时间，从新到旧组织。
            - “总结”必须是可扫描的结构化 Markdown，不要写成单段长文；只写结论、关键数值、主题化要点和必要的不确定性；不要放 URL、host、来源括号、搜索时间或内部流程。
            - 简单事实问题先给直接答案；新闻、趋势、对比、清单类问题用 3-6 条带短标签的要点；只有排行、对比、价格、参数或时间线明显适合时才用表格。
            - “引用网址”只列相关来源的 Markdown 链接，例如: 1. [站点名](https://example.com)。
            - 如果没有严格满足时间窗口的结果，就如实说明“没有找到更新的，以下是检索到的最新内容”，仍然给出最新的相关条目并标注日期；只有完全没有相关结果时才说证据不足。不要编造，也不要把旧内容谎称成当天。
            <turn|>
            <|turn>user
            用户问题：
            \(userQuestion)\(Self.imagePromptSuffix(count: currentImageCount))

            工具 \(toolName) 返回：
            \(result)

            待修复回答：
            \(draft)

            需要修复的问题：
            \(issues)

            请只输出修复后的最终答案。
            <turn|>
            <|turn>model

            """
        case .ja:
            return """
            <|turn>system
            \(defaultSystemPrompt)
            \(currentTimeAnchorBlock())
            あなたはネット検索に基づく回答を修復しています。下記のツール結果だけに基づいて最終回答を書き直してください；ツールを呼び出さず；ツール結果外の情報を補わないでください。
            出力の契約:
            - 「総結」と「引用 URL」の2つの段落を必ず含めてください。
            - たとえソースが英語や他言語でも、回答は全編にわたり日本語で書いてください。
            - 関連性は形式に優先します：query_relevant=false・「主題相关性低」の表示・confidence=low・トップ/入口ページ・事実として直接使えない項目は無視し、構造を埋めるために無関係な結果を要約しないでください。
            - 時効性は並べ替えに使い、拒否には使いません：最新の関連項目を先に出してその発布時間を明記し、新しい順に整理します。
            - 「総結」はスキャンしやすい構造化された Markdown にし、1段落の長文にしないでください；結論・重要な数値・テーマ別の要点・必要な不確実性だけを書き；URL・host・ソースのかっこ書き・検索時刻・内部の流れは置かないでください。
            - 単純な事実の質問はまず直接の答えを出します；ニュース・トレンド・比較・リスト類の質問は短いラベル付きの要点を3〜6件使います；順位・比較・価格・仕様・時系列が明らかに適している場合のみ表を使います。
            - 「引用 URL」には関連するソースの Markdown リンクだけを並べます、例: 1. [サイト名](https://example.com)。
            - 時間条件を厳密に満たす結果がなければ、「より新しいものは見つかりませんでした、以下は検索できた最新の内容です」と正直に述べ、それでも最新の関連項目を日付付きで示します；関連する結果が全くない場合のみ根拠不足と述べます。捏造せず、古い内容を当日のものと偽らないでください。
            <turn|>
            <|turn>user
            ユーザーの質問：
            \(userQuestion)\(Self.imagePromptSuffix(count: currentImageCount))

            ツール \(toolName) の返答：
            \(result)

            修復対象の回答：
            \(draft)

            修復が必要な問題：
            \(issues)

            修復後の最終回答だけを出力してください。
            <turn|>
            <|turn>model

            """
        case .en:
            return """
            <|turn>system
            \(defaultSystemPrompt)
            \(currentTimeAnchorBlock())
            You are repairing a web-grounded answer. Rewrite the final answer using only the tool result below; do not call tools; do not add facts beyond the tool result.
            Output contract:
            - Include exactly two visible sections: “Summary” and “Sources.”
            - Write the entire answer in English, even if some sources are Chinese or another language.
            - Relevance comes before format: ignore entries with query_relevant=false, low query relevance, confidence=low, homepage/index, or entries that cannot be used directly as facts; do not summarize unrelated results just to fill structure.
            - Recency orders, it does not refuse: lead with the freshest relevant items and state each item's publish date, organizing newest-first.
            - “Summary” must be scannable structured Markdown, not one long paragraph; include only the conclusion, key values, themed bullets, and necessary uncertainty; no URLs, hosts, inline source parentheses, search timestamps, or internal process.
            - For simple factual questions, give the direct answer first. For news, trends, comparisons, or lists, use 3-6 short labeled bullets. Use a table only when ranking, comparison, pricing, specifications, or timeline data clearly benefits from it.
            - “Sources” contains relevant-source Markdown links only, for example: 1. [site](https://example.com).
            - If nothing strictly within the time window was found, say plainly “nothing more recent was found; here is the latest available” and still give the freshest relevant items with their dates; only say evidence is insufficient when there is no relevant result at all. Do not invent, and never claim stale items are same-day.
            <turn|>
            <|turn>user
            User question:
            \(userQuestion)\(Self.imagePromptSuffix(count: currentImageCount))

            Tool \(toolName) returned:
            \(result)

            Draft answer:
            \(draft)

            Issues to fix:
            \(issues)

            Output only the repaired final answer.
            <turn|>
            <|turn>model

            """
        }
    }

}
