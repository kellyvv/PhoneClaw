import Foundation

extension PromptCoreRenderer {
    public func buildLoadedSkillPrompt(
        originalPrompt: String,
        userQuestion: String,
        skillInstructions: String,
        availableTools: [String],
        includeTimeAnchor: Bool = false,
        currentImageCount: Int = 0,
        forceResponse: Bool = false
    ) -> String {
        let isZh = language.isChinese
        let toolBlock: String
        if availableTools.isEmpty {
            toolBlock = isZh
            ? """
            当前 Skill **没有任何可调用的工具**。
            按 Skill 指令直接给最终答案正文文本, 禁止输出 <tool_call>。
            """
            : """
            This Skill **has no callable tools**.
            Follow the Skill instructions and give the final answer directly. Do not emit <tool_call>.
            """
        } else {
            let listText = availableTools.map { "- `\($0)`" }.joined(separator: "\n")
            toolBlock = isZh
            ? """
            当前 Skill 可调用的工具 (只允许这些名字):
            \(listText)
            如果需要操作, 输出 <tool_call>{"name": "<上面列表中的名字>", "arguments": {...}}</tool_call>。
            其他名字一律视为非法, 不要凭空编造。
            如果不需要工具, 直接给最终答案正文文本。
            """
            : """
            Callable tools for this Skill (only these names are allowed):
            \(listText)
            If action is needed, emit <tool_call>{"name": "<a name from the list above>", "arguments": {...}}</tool_call>.
            Any other name is illegal; do not fabricate.
            If no tools are needed, give the final answer directly.
            """
        }

        let systemBlock = extractSystemBlock(from: originalPrompt, includeTimeAnchor: includeTimeAnchor)
        let extraInstructions: String = isZh
            ? """
            对于当前这一个用户问题, 你已经加载了所需的 Skill 指令。不要再次调用 `load_skill`。

            已加载的 Skill 指令:
            \(skillInstructions)

            \(toolBlock)
            """
            : """
            For this user question, the required Skill instructions have been loaded. Do not call `load_skill` again.

            Loaded Skill instructions:
            \(skillInstructions)

            \(toolBlock)
            """
        let systemInstructions = injectIntoSystemBlock(systemBlock, extraInstructions: extraInstructions)

        var prompt = systemInstructions
        prompt += extractHistoryBlock(from: originalPrompt)
        if isZh {
            prompt += """
            <|turn>user
            用户问题:
            \(userQuestion)\(Self.imagePromptSuffix(count: currentImageCount))

            按上面的 Skill 指令处理这个请求。
            - 不要再次调用 load_skill。
            - 不要让用户去"打开 skill"或"使用某个能力"。
            - 不要输出中间思考/状态更新/字段名/JSON 模板/代码块/规划草稿。
            \(forceResponse
              ? "你必须输出非空内容: 要么是合法的 <tool_call>...</tool_call>, 要么是最终答案正文。"
              : "如果不需要工具就直接给最终答案正文; 如果需要工具按上面规定的工具名调用。")
            <turn|>
            <|turn>model

            """
        } else {
            prompt += """
            <|turn>user
            User question:
            \(userQuestion)\(Self.imagePromptSuffix(count: currentImageCount))

            Handle this request per the Skill instructions above.
            - Do not call load_skill again.
            - Do not tell the user to "open a skill" or "use a capability".
            - Do not output intermediate thoughts, status updates, field names, JSON templates, code blocks, or planning drafts.
            \(forceResponse
              ? "You must output non-empty content: either a valid <tool_call>...</tool_call>, or the final answer."
              : "If no tools are needed, give the final answer directly; if tools are needed, invoke by one of the tool names listed above.")
            <turn|>
            <|turn>model

            """
        }
        return prompt
    }

    public func appendToolResult(
        toR1Prompt r1Prompt: String,
        r1Output: String,
        toolName: String,
        toolResultSummary: String
    ) -> String {
        let guardInstructions = toolFollowUpGuardInstructions(toolName: toolName)
        return r1Prompt + r1Output + """
        <turn|>
        <|turn>user
        \(toolResultSummary)
        \(guardInstructions)
        <turn|>
        <|turn>model

        """
    }

    public func buildCompactToolAnswerPrompt(
        userQuestion: String,
        toolName: String,
        toolResultSummary: String,
        currentImageCount: Int = 0,
        enableThinking: Bool = false
    ) -> String {
        let result = compactToolResultSummary(
            toolResultSummary,
            maxCharacters: toolName == "web-search" ? 5_200 : 3_200
        )
        let toolSpecificInstructions = compactToolAnswerInstructions(toolName: toolName)
            + toolFollowUpGuardInstructions(toolName: toolName)
        let allowsFollowUpFetch = toolName == "web-search"
        switch language {
        case .zhHans:
            let thinkingPrefix = enableThinking ? "<|think|>" : ""
            let thinkingInstruction = enableThinking ? "\n\n\(thinkingLanguageInstruction)" : ""
            let answerOnlyRule: String
            let finalInstruction: String
            if allowsFollowUpFetch {
                answerOnlyRule = "你正在根据已经执行完成的 web-search 结果继续完成用户问题。如果结果已经足够，最终回答只输出答案；如果搜索结果明确提示需要读取原文且一个网页可以补全证据，只允许调用一次 web-fetch，不要再次调用 web-search 或其他工具。"
                finalInstruction = """
                如果需要读取原文, 只输出:
                <tool_call>{"name":"web-fetch","arguments":{"url":"https://example.com","max_characters":6000}}</tool_call>
                其中 url 必须替换为上方最相关的一条真实来源 URL。
                如果不需要继续读取, 请基于工具返回内容直接回答用户。
                直接回答时不要输出 JSON、字段名、模板、代码块或中间步骤。不要提到内部工具调用流程。
                """
            } else {
                answerOnlyRule = enableThinking
                    ? "你正在根据一个已经执行完成的工具结果回答用户。最终回答部分只输出答案，不要再次调用工具。"
                    : "你正在根据一个已经执行完成的工具结果回答用户。只输出最终答案，不要再次调用工具。"
                finalInstruction = """
                请基于工具返回内容直接回答用户。
                不要输出 JSON、字段名、模板、代码块或中间步骤。不要提到内部工具调用流程。
                """
            }
            return """
            <|turn>system
            \(thinkingPrefix)\(defaultSystemPrompt)
            \(currentTimeAnchorBlock())
            \(answerOnlyRule)
            回答必须简洁且可扫描：不要写成单段长文。简单事实问题先给直接答案，再补 1-2 条依据或限制；新闻、清单类问题逐条列出 3-6 个不同的事件/进展，每条一句话概括一个具体事件并尽量带日期，不要把多条新闻压成一条笼统结论；趋势、对比类才按主题归并；每条以短标签开头；只有在排行、对比、价格、参数、时间线明显适合时才用表格。
            如果是联网工具结果，证据相关性优先：只使用与用户问题直接相关的证据，忽略标记为“主题相关性低 / low query relevance”、confidence=low、首页/入口页或工具提示不能直接当作事实的条目。时效性用来排序而不是用来拒答：先给最新的相关条目并标注其发布时间（结果里已注明“发布时间”），从新到旧组织；如果没有严格落在用户时间窗口内的结果，如实说明“没有找到更新的，以下是检索到的最新内容”，仍然作答，不要拒答，也不要把旧内容谎称成当天。正文只写结论、关键事实和必要的不确定性，来源链接统一放到单独的“引用网址”段；不要把 URL/host 混在正文要点里。不要编造工具结果之外的信息。
            \(toolSpecificInstructions)\(thinkingInstruction)
            <turn|>
            <|turn>user
            用户问题：
            \(userQuestion)\(Self.imagePromptSuffix(count: currentImageCount))

            工具 \(toolName) 返回：
            \(result)

            \(finalInstruction)
            <turn|>
            <|turn>model

            """
        case .ja:
            let thinkingPrefix = enableThinking ? "<|think|>" : ""
            let thinkingInstruction = enableThinking ? "\n\n\(thinkingLanguageInstruction)" : ""
            let answerOnlyRule: String
            let finalInstruction: String
            if allowsFollowUpFetch {
                answerOnlyRule = "あなたは実行が完了した web-search の結果を使ってユーザーの質問を続けて仕上げています。結果がすでに十分なら、最終回答は答えだけを出力します；検索結果が原文の読み取りを明確に必要とし、1つのウェブページで根拠を補える場合のみ、web-fetch を1回だけ呼び出してよく、web-search やその他のツールを再度呼び出さないでください。"
                finalInstruction = """
                原文の読み取りが必要なら、次だけを出力:
                <tool_call>{"name":"web-fetch","arguments":{"url":"https://example.com","max_characters":6000}}</tool_call>
                ここで url は上記で最も関連する実在のソース URL に置き換えてください。
                これ以上読み取る必要がなければ、ツールが返した内容に基づいてユーザーに直接答えてください。
                直接答えるときは JSON・フィールド名・テンプレート・コードブロック・中間ステップを出力しないでください。内部のツール呼び出しの流れに言及しないでください。
                """
            } else {
                answerOnlyRule = enableThinking
                    ? "あなたは実行が完了したツール結果に基づいてユーザーに答えています。最終回答の部分では答えだけを出力し、ツールを再度呼び出さないでください。"
                    : "あなたは実行が完了したツール結果に基づいてユーザーに答えています。最終的な答えだけを出力し、ツールを再度呼び出さないでください。"
                finalInstruction = """
                ツールが返した内容に基づいてユーザーに直接答えてください。
                JSON・フィールド名・テンプレート・コードブロック・中間ステップを出力しないでください。内部のツール呼び出しの流れに言及しないでください。
                """
            }
            return """
            <|turn>system
            \(thinkingPrefix)\(defaultSystemPrompt)
            \(currentTimeAnchorBlock())
            \(answerOnlyRule)
            回答は必ず簡潔でスキャンしやすく：1段落の長文にしないでください。単純な事実の質問はまず直接の答えを出し、次に根拠や制限を1〜2点補います；ニュースやリスト類の質問は3〜6件の異なる出来事/進展を1件ずつ列挙し、各件は具体的な出来事を1文で要約しできるだけ日付を付け、複数のニュースを1つの漠然とした結論にまとめないでください；トレンド・比較類のみテーマでまとめ、各件は短いラベルで始めます；順位・比較・価格・仕様・時系列が明らかに適している場合のみ表を使います。
            ネット系ツールの結果の場合、根拠の関連性を優先します：ユーザーの質問に直接関連する根拠だけを使い、「主題相关性低 / low query relevance」と付いた項目・confidence=low・トップ/入口ページ・ツールが事実として直接扱えないと示す項目は無視します。時効性は並べ替えに使い、拒否には使いません：最新の関連項目を先に出してその発布時間を明記し（結果には既に「発布時間」が注記されています）、新しい順に整理します；ユーザーの期間に厳密に収まる結果がなければ、「より新しいものは見つかりませんでした、以下は検索できた最新の内容です」と正直に述べ、それでも答え、拒否せず、古い内容を当日のものと偽らないでください。本文には結論・重要な事実・必要な不確実性だけを書き、ソースのリンクは別立ての「引用 URL」段にまとめます；URL/host を本文の要点に混ぜないでください。ツール結果にない情報を捏造しないでください。
            \(toolSpecificInstructions)\(thinkingInstruction)
            <turn|>
            <|turn>user
            ユーザーの質問：
            \(userQuestion)\(Self.imagePromptSuffix(count: currentImageCount))

            ツール \(toolName) の返答：
            \(result)

            \(finalInstruction)
            <turn|>
            <|turn>model

            """
        case .en:
            let thinkingPrefix = enableThinking ? "<|think|>" : ""
            let thinkingInstruction = enableThinking ? "\n\n\(thinkingLanguageInstruction)" : ""
            let answerOnlyRule: String
            let finalInstruction: String
            if allowsFollowUpFetch {
                answerOnlyRule = "You are continuing from a completed web-search result. If the result is sufficient, output only the final answer. If the search result explicitly needs page text and one webpage can complete the evidence, you may call web-fetch once; do not call web-search or any other tool again."
                finalInstruction = """
                If you need to read the page, output only:
                <tool_call>{"name":"web-fetch","arguments":{"url":"https://example.com","max_characters":6000}}</tool_call>
                Replace url with the most relevant real source URL from the results above.
                If no further fetch is needed, answer the user directly from the tool result.
                In direct answers, do not output JSON, field names, templates, code blocks, or intermediate steps. Do not mention internal tool-calling flow.
                """
            } else {
                answerOnlyRule = enableThinking
                    ? "You are answering from a completed tool result. In the final answer section, output only the answer; do not call tools again."
                    : "You are answering from a completed tool result. Output only the final answer; do not call tools again."
                finalInstruction = """
                Answer the user directly based on the tool result.
                Do not output JSON, field names, templates, code blocks, or intermediate steps. Do not mention internal tool-calling flow.
                """
            }
            return """
            <|turn>system
            \(thinkingPrefix)\(defaultSystemPrompt)
            \(currentTimeAnchorBlock())
            \(answerOnlyRule)
            Keep the answer concise and scannable; do not write one long paragraph. For a simple factual question, give the direct answer first, then 1-2 supporting or caveat bullets. For news or list-style questions, enumerate 3-6 distinct events/items, each a one-line summary of a specific event with its date where available — do not collapse multiple news items into one vague conclusion. Group by theme only for trend or comparison questions. Start each bullet with a short label. Use a table only when ranking, comparison, pricing, specifications, or timeline data clearly benefits from it.
            For web tool results, relevance gates and recency orders: use only evidence directly relevant to the user's question, ignoring items marked “low query relevance”, confidence=low, homepage/index, or otherwise not directly usable as facts. Use recency to order, not to refuse: lead with the freshest relevant items and state each item's publish date (results already annotate “Published”), organizing newest-first; if nothing strictly inside the requested window was found, say plainly “nothing more recent was found; here is the latest available,” still answer, and never claim stale items are same-day. Keep the body focused on the conclusion, key facts, and necessary uncertainty, and put source links in a separate “Sources” section; do not mix URLs/hosts into the body bullets. Do not invent facts beyond the tool result.
            \(toolSpecificInstructions)\(thinkingInstruction)
            <turn|>
            <|turn>user
            User question:
            \(userQuestion)\(Self.imagePromptSuffix(count: currentImageCount))

            Tool \(toolName) returned:
            \(result)

            \(finalInstruction)
            <turn|>
            <|turn>model

            """
        }
    }

    private func compactToolAnswerInstructions(toolName: String) -> String {
        switch toolName {
        case "web-search":
            return language.pick(
                "对 web-search：优先查看 evidence_pack，并看每条结果的“发布时间 / published_at / age_days”。若 evidence_pack.sufficiency=sufficient 或 answerability=direct，基于 evidence_pack.chunks / 可直接使用的搜索条目回答。可直接使用的条目需满足：query_relevant 不是 false、confidence 不是 low、不是首页/入口页、没有标记“主题相关性低 / low query relevance”。时效性用于排序而不是拒答：按发布时间从新到旧组织，先给最新的相关条目并标注其发布时间；如果最新的也比用户要求的时间窗口旧，如实说明“没有找到严格满足时间约束的，以下是检索到的最新内容”，仍然照常作答，不要拒答，也不要把旧内容谎称成当天。只有在确实没有任何相关结果时，才说明这次搜索没有返回可用结果。直接回答必须分成两段：先写“总结”，再写“引用网址”。必须全程使用当前会话语言回答，即使来源页面是其他语言。“总结”段必须是可扫描的结构化 Markdown，不要写成单段长文；只写结论、关键数值、主题化要点和必要的不确定性，不要夹 URL、host、来源括号或搜索时间；新闻/快讯类要逐条列出 3-6 个不同的事件，每条一句话概括一个具体事件并带上日期，不要把多条新闻压成一条笼统结论；趋势/对比类才按主题归并，优先用 `- 标签：事实/影响` 形式；简单事实问题第一句先给直接答案。“引用网址”段列出 1-5 条支撑结论的 Markdown 链接，优先使用 evidence_pack.chunks 里的真实 URL，同源去重，较新的来源排前面。若用户问具体数值、价格、汇率、比分或“多少”，总结第一句先给证据里的具体数值。若 answerability=needs_fetch 且 evidence_pack 为空或偏薄，才选择最相关 URL 调用一次 web-fetch。不要把首页、频道页、站点简介、低置信或低相关条目当作事实。",
                "For web-search: inspect evidence_pack first, and check each result's “Published / published_at / age_days.” If evidence_pack.sufficiency=sufficient or answerability=direct, answer from evidence_pack.chunks / directly usable search entries. A directly usable entry must have query_relevant not false, confidence not low, not be homepage/index, and not be marked “low query relevance.” Use recency to order, not to refuse: organize newest-first, lead with the freshest relevant items and state each item's publish date; if even the freshest is older than the user's requested window, say plainly “nothing strictly within the time constraint was found; here is the latest available,” still answer as usual, do not refuse, and never claim stale items are same-day. Only when there is genuinely no relevant result at all, say the search returned no usable results. Direct answers must use two sections: “Summary” first, then “Sources.” Write the entire answer in the current conversation language, even if sources use another language. The Summary section must be scannable structured Markdown, not one long paragraph; include only the conclusion, key values, themed bullets, and necessary uncertainty, with no URLs, hosts, inline source parentheticals, or search timestamps. For news, enumerate 3-6 distinct events, each a one-line summary of a specific event with its date, without collapsing them into one vague conclusion; group by theme only for trends/comparisons, preferring `- Label: fact/implication` bullets. For a simple factual question, put the direct answer first. The Sources section must list 1-5 supporting Markdown links, preferring real URLs from evidence_pack.chunks, deduplicating by source, with fresher sources first. If the user asks for a concrete value, price, exchange rate, score, or “how much/how many,” the first Summary sentence must give the concrete value from evidence. If answerability=needs_fetch and the evidence_pack is empty or thin, choose the most relevant URL and call web-fetch once. Do not treat homepages, category pages, site descriptions, low-confidence, or low-relevance entries as facts.",
                "web-search について：まず evidence_pack を確認し、各結果の「発布時間 / published_at / age_days」を見ます。evidence_pack.sufficiency=sufficient または answerability=direct なら、evidence_pack.chunks／そのまま使える検索項目に基づいて答えます。そのまま使える項目の条件：query_relevant が false でない、confidence が low でない、トップ/入口ページでない、「主題相关性低 / low query relevance」と付いていないこと。時効性は並べ替えに使い、拒否には使いません：発布時間の新しい順に整理し、最新の関連項目を先に出してその発布時間を明記します；最新のものでもユーザーが求めた期間より古い場合は、「時間条件を厳密に満たすものは見つかりませんでした、以下は検索できた最新の内容です」と正直に述べ、通常どおり答え、拒否せず、古い内容を当日のものと偽らないでください。本当に関連する結果が一つもない場合のみ、今回の検索では使える結果が返らなかったと述べます。直接回答する場合は必ず2つの段落に分けます：先に「総結」、次に「引用 URL」。たとえソースのページが他言語でも、回答は全編にわたり現在の会話の言語で書いてください。「総結」段はスキャンしやすい構造化された Markdown にし、1段落の長文にしないでください；結論・重要な数値・テーマ別の要点・必要な不確実性だけを書き、URL・host・ソースのかっこ書き・検索時刻は混ぜないでください；ニュース/速報類は3〜6件の異なる出来事を1件ずつ列挙し、各件は具体的な出来事を1文で要約し日付を付け、複数のニュースを1つの漠然とした結論にまとめないでください；トレンド/比較類のみテーマでまとめ、`- ラベル：事実/影響` の形式を優先します；単純な事実の質問は最初の1文でまず直接の答えを出します。「引用 URL」段は結論を裏づける Markdown リンクを1〜5件挙げ、evidence_pack.chunks 内の実在する URL を優先し、同一ソースは重複排除し、新しいソースを前に並べます。ユーザーが具体的な数値・価格・為替・スコア・「いくつ/いくら」を尋ねた場合、総結の最初の1文で根拠にある具体的な数値をまず出します。answerability=needs_fetch かつ evidence_pack が空または薄い場合のみ、最も関連する URL を選んで web-fetch を1回だけ呼び出します。トップページ・チャンネルページ・サイト紹介・低 confidence・低関連の項目を事実として扱わないでください。"
            )
        case "web-fetch":
            return language.pick(
                "对 web-fetch：只使用已读取网页正文回答。必须全程使用当前会话语言回答，即使网页正文是其他语言。若正文包含按时间、排行或列表排列的数据，选最相关/最新的一条直接给结论；不要因为页面没有写“绝对最新”就空泛拒答。直接回答同样分成“总结”和“引用网址”，“总结”必须可扫描、结构化，不要写成单段长文；来源只放在“引用网址”段。只有正文确实没有覆盖用户问题时，才明确说明页面中没有找到对应信息。",
                "For web-fetch: answer only from the fetched page text. Write the entire answer in the current conversation language, even if the page text uses another language. If the text contains dated, ranked, or listed data, choose the most relevant/latest entry and give the conclusion; do not refuse just because the page does not explicitly label it as “absolute latest.” Direct answers should also use “Summary” and “Sources”; the Summary must be scannable and structured, not one long paragraph, with source links only in Sources. Only say the requested information was not found when the page text truly does not cover the user question.",
                "web-fetch について：読み取ったページ本文だけに基づいて答えます。たとえページ本文が他言語でも、回答は全編にわたり現在の会話の言語で書いてください。本文に時間・順位・リスト順に並んだデータが含まれる場合は、最も関連する/最新の1件を選んで結論を出します；ページに「絶対的な最新」と書いていないという理由で漠然と拒否しないでください。直接回答も同様に「総結」と「引用 URL」に分け、「総結」はスキャンしやすく構造化し、1段落の長文にしないでください；ソースは「引用 URL」段にのみ置きます。本文が本当にユーザーの質問をカバーしていない場合のみ、ページ内に該当する情報が見つからなかったとはっきり述べてください。"
            )
        default:
            return ""
        }
    }

    private func toolFollowUpGuardInstructions(toolName: String) -> String {
        switch toolName {
        case "contacts-search":
            return language.pick(
                "\n\n对 contacts-search: 这是只读搜索结果, 没有创建、更新或删除任何联系人。即使用户想删除联系人, 也绝不能说“已删除”。如果结果里有多个候选, 请让用户提供电话、邮箱、编号或 identifier 来精确到单个联系人。",
                "\n\nFor contacts-search: this is a read-only search result. It did not create, update, or delete any contact. Even if the user wanted deletion, never say a contact was deleted. If multiple candidates are present, ask for a phone number, email, index, or identifier to narrow to one contact.",
                "\n\ncontacts-search について: これは読み取り専用の検索結果です。連絡先の作成・更新・削除は行っていません。ユーザーが削除を望んでいても、「削除しました」とは絶対に言わないでください。候補が複数ある場合は、電話番号・メールアドレス・番号・identifier で1件に絞るよう促してください。"
            )
        default:
            return ""
        }
    }


    internal func compactToolResultSummary(
        _ summary: String,
        maxCharacters: Int = 3200
    ) -> String {
        let normalized = summary
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard normalized.count > maxCharacters else {
            return normalized
        }

        let clipped = String(normalized.prefix(maxCharacters))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return language.isChinese
            ? "\(clipped)\n\n（工具结果较长，以上为截断后的可用部分。）"
            : "\(clipped)\n\n(Tool result was long; the usable portion above was truncated.)"
    }

    public func buildToolAnswerPrompt(
        originalPrompt: String,
        toolName: String,
        toolResultSummary: String,
        userQuestion: String,
        currentImageCount: Int = 0
    ) -> String {
        let leanSystemBlock: String
        let userBlock: String
        switch language {
        case .zhHans:
            leanSystemBlock = """
            <|turn>system
            \(defaultSystemPrompt) 回答跟随用户输入的语言, 简洁实用.
            <turn|>

            """
            userBlock = """
            <|turn>user
            用户原始问题：
            \(userQuestion)\(Self.imagePromptSuffix(count: currentImageCount))

            工具 \(toolName) 已执行完成。
            可直接给用户的结果：
            \(toolResultSummary)

            请基于以上结果直接回答用户。
            如果上面的内容已经是完整答案，你可以只做最少整理，但不要遗漏关键信息。
            不要重复调用工具，不要反问，不要提到工具名、Skill、status、result、arguments 等字段。
            不要输出 Markdown 代码块，也不要输出 JSON、键名、模板或中间步骤。
            不能输出空白。
            <turn|>
            <|turn>model

            """
        case .ja:
            leanSystemBlock = """
            <|turn>system
            \(defaultSystemPrompt) 回答はユーザーが入力した言語に合わせ、簡潔で実用的に.
            <turn|>

            """
            userBlock = """
            <|turn>user
            ユーザーの元の質問：
            \(userQuestion)\(Self.imagePromptSuffix(count: currentImageCount))

            ツール \(toolName) は実行が完了しました。
            ユーザーにそのまま渡せる結果：
            \(toolResultSummary)

            以上の結果に基づいてユーザーに直接答えてください。
            上記の内容がすでに完全な答えなら、最小限の整理だけにとどめてよいですが、重要な情報を漏らさないでください。
            ツールを再度呼び出さず、聞き返さず、ツール名・Skill・status・result・arguments などのフィールドに言及しないでください。
            Markdown のコードブロックも、JSON・キー名・テンプレート・中間ステップも出力しないでください。
            空白を出力しないでください。
            <turn|>
            <|turn>model

            """
        case .en:
            leanSystemBlock = """
            <|turn>system
            \(defaultSystemPrompt) Reply in the same language the user used, concise and practical.
            <turn|>

            """
            userBlock = """
            <|turn>user
            Original user question:
            \(userQuestion)\(Self.imagePromptSuffix(count: currentImageCount))

            Tool \(toolName) has finished executing.
            Result you can give to the user directly:
            \(toolResultSummary)

            Answer the user directly based on the result above.
            If the content above is already a complete answer, you may do minimal tidying, but do not drop key information.
            Do not call tools again, do not ask clarifying questions, do not mention tool names, Skill, status, result, arguments, or any other internal field.
            Do not output Markdown code blocks, JSON, key names, templates, or intermediate steps.
            Do not output empty content.
            <turn|>
            <|turn>model

            """
        }

        return leanSystemBlock + extractHistoryBlock(from: originalPrompt) + userBlock
    }

    public func buildSingleToolArgumentsPrompt(
        originalPrompt: String,
        userQuestion: String,
        skillInstructions: String,
        toolName: String,
        toolParameters: String,
        includeTimeAnchor: Bool = false,
        currentImageCount: Int = 0
    ) -> String {
        let isZh = language.isChinese
        let systemBlock = extractSystemBlock(from: originalPrompt, includeTimeAnchor: includeTimeAnchor)
        let extraInstructions: String = isZh
            ? """
            对于当前这一个用户问题，你已经加载了所需的 Skill 指令。
            不要再次调用 `load_skill`。

            已加载的 Skill 指令：
            \(skillInstructions)
            """
            : """
            For this user question, the required Skill instructions have been loaded.
            Do not call `load_skill` again.

            Loaded Skill instructions:
            \(skillInstructions)
            """
        let systemInstructions = injectIntoSystemBlock(systemBlock, extraInstructions: extraInstructions)

        let userBlock: String = isZh
            ? """
            <|turn>user
            用户问题：
            \(userQuestion)\(Self.imagePromptSuffix(count: currentImageCount))

            你现在只负责为工具 `\(toolName)` 提取 arguments。
            工具参数说明：
            \(toolParameters)

            严格遵守以下要求：
            1. 不要调用工具，不要输出 `<tool_call>`。
            2. 只输出一个 JSON object，内容就是 arguments 本身。
            3. 不要输出 Markdown、代码块、解释、字段草稿或多余文字。
            4. 可选字段如果没有，就直接省略。tool 参数说明里标"可选"的字段不算必填.
            5. 时间字段必须转换成 ISO 8601，例如 `2026-04-07T20:00:00`。
            6. 只有用户原话完全没说某个必填参数, 才输出 _needs_clarification 字段+一句具体追问.
               绝大多数情况应该直接给 arguments, 不要轻易追问. 可选字段缺失绝不追问.
            <turn|>
            <|turn>model

            """
            : """
            <|turn>user
            User question:
            \(userQuestion)\(Self.imagePromptSuffix(count: currentImageCount))

            Your only job is to extract arguments for tool `\(toolName)`.
            Parameter spec:
            \(toolParameters)

            Strictly follow these rules:
            1. Do not invoke tools; do not emit `<tool_call>`.
            2. Output ONE JSON object, the arguments themselves.
            3. Do not output Markdown, code blocks, explanations, field drafts, or extra text.
            4. Omit optional fields if not present. Fields marked "optional" in the spec are not required.
            5. Time fields must be converted to ISO 8601, e.g. `2026-04-07T20:00:00`.
            6. Only if the user's literal words did not provide a required parameter, output a `_needs_clarification` field with one specific follow-up question.
               In most cases, give the arguments directly; do not ask clarifying questions. Never ask about missing optional fields.
            <turn|>
            <|turn>model

            """

        return systemInstructions + extractHistoryBlock(from: originalPrompt) + userBlock
    }

}
