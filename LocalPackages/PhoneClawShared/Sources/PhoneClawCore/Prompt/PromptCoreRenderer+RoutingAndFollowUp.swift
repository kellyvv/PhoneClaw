import Foundation

extension PromptCoreRenderer {
    public func buildImageFollowUpDecisionPrompt(
        assistantSummary: String,
        userQuestion: String
    ) -> String {
        let normalizedSummary = assistantSummary.trimmingCharacters(in: .whitespacesAndNewlines)
        let clippedSummary = normalizedSummary.count > 240
            ? String(normalizedSummary.prefix(240))
            : normalizedSummary

        let systemBody: String
        let userHeader: String
        let questionLabel: String
        switch language {
        case .zhHans:
            systemBody = """
            你只做一个三分类判断。
            如果用户的新问题和上一张图片无关，输出 NORMAL_TEXT。
            如果用户的新问题是在追问上一张图片，但仅凭已有文字回答就能继续回答，输出 IMAGE_TEXT。
            如果用户的新问题必须重新查看上一张图片的视觉细节才能可靠回答，输出 RE_MULTIMODAL。
            只输出这三个标签中的一个，不要输出任何别的字。
            """
            userHeader = "最近一轮与图片相关的助手回答："
            questionLabel = "用户新问题："
        case .ja:
            systemBody = """
            あなたは3分類の判定だけを行います。
            ユーザーの新しい質問が前の画像と無関係なら、NORMAL_TEXT を出力します。
            ユーザーの新しい質問が前の画像への追加質問だが、既存のテキスト回答だけで答えられるなら、IMAGE_TEXT を出力します。
            ユーザーの新しい質問に確実に答えるには前の画像の視覚的な細部を見直す必要があるなら、RE_MULTIMODAL を出力します。
            この3つのラベルのうち1つだけを出力し、それ以外は一切出力しないでください。
            """
            userHeader = "画像に関連する直近のアシスタントの回答："
            questionLabel = "ユーザーの新しい質問："
        case .en:
            systemBody = """
            You do one 3-way classification only.
            If the user's new question is unrelated to the previous image, output NORMAL_TEXT.
            If the user's new question is a follow-up on the previous image but can be answered using only the existing text answer, output IMAGE_TEXT.
            If the user's new question requires re-examining the visual details of the previous image to answer reliably, output RE_MULTIMODAL.
            Output only one of these three labels, nothing else.
            """
            userHeader = "Most recent assistant answer related to the image:"
            questionLabel = "User's new question:"
        }

        return """
        <|turn>system
        \(systemBody)
        <turn|>
        <|turn>user
        \(userHeader)
        \(clippedSummary)

        \(questionLabel)
        \(userQuestion)
        <turn|>
        <|turn>model
        """
    }

    public func buildSkillIntentRoutingPrompt(
        userQuestion: String,
        availableSkillsSummary: String
    ) -> String {
        let trimmedQuestion = userQuestion.trimmingCharacters(in: .whitespacesAndNewlines)
        let clippedQuestion = trimmedQuestion.count > 500
            ? String(trimmedQuestion.prefix(500))
            : trimmedQuestion

        let systemBody: String
        let skillsLabel: String
        let questionLabel: String
        switch language {
        case .zhHans:
            systemBody = """
            你只做路由分类, 不回答用户问题。
            判断用户这个问题是否需要调用下面某个 skill。skill 可能是本机能力、内容转换、设备数据、联系人、日历、提醒或联网能力。
            不要依赖用户是否说出 skill 名或工具名；根据任务意图、对象和所需数据/系统能力判断。
            如果只是闲聊、普通知识问答、或不需要上述任何 skill，输出 none。
            只输出一个 skill id 或 none, 不要解释, 不要输出 JSON 或 `<tool_call>`。
            """
            skillsLabel = "可用的 skills:"
            questionLabel = "用户问题:"
        case .ja:
            systemBody = """
            あなたはルーティング分類だけを行い, ユーザーの質問には答えません。
            このユーザーの質問が下記のいずれかの skill を必要とするか判断してください。skill には端末機能、内容変換、端末データ、連絡先、カレンダー、リマインダー、ネットワーク機能が含まれます。
            ユーザーが skill 名や tool 名を言ったかどうかに依存せず、タスクの意図、対象、必要なデータ/システム機能から判断してください。
            雑談、一般的な説明、または listed skill が不要な質問なら none を出力してください。
            skill id を1つ, または none だけを出力し, 説明も JSON も `<tool_call>` も出力しないでください。
            """
            skillsLabel = "利用可能な skills:"
            questionLabel = "ユーザーの質問:"
        case .en:
            systemBody = """
            You only classify routing; do not answer the user.
            Decide whether this user message needs one of the skills below. Skills may cover on-device capabilities, content transformation, device data, contacts, calendar, reminders, or network access.
            Do not rely on whether the user names a skill or tool. Decide from the task intent, target entity, and data/system capability needed.
            If the message is chit-chat, general explanation, or does not need any listed skill, output none.
            Output exactly one skill id or none. Do not explain, do not output JSON, and do not emit `<tool_call>`.
            """
            skillsLabel = "Available skills:"
            questionLabel = "User message:"
        }

        return """
        <|turn>system
        \(systemBody)

        \(skillsLabel)
        \(availableSkillsSummary)
        <turn|>
        <|turn>user
        \(questionLabel)
        \(clippedQuestion)
        <turn|>
        <|turn>model
        """
    }

    public func buildDialogueActPrompt(
        userQuestion: String,
        previousContextKind: String = "tool_result",
        previousSourceName: String,
        previousToolName: String?,
        previousResultSummary: String
    ) -> String {
        let clippedQuestion = compactToolResultSummary(userQuestion, maxCharacters: 500)
        let clippedSummary = compactToolResultSummary(previousResultSummary, maxCharacters: 1_200)
        let previousTool = previousToolName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let toolLineZh: String
        let toolLineEn: String
        let toolLineJa: String
        if let previousTool, !previousTool.isEmpty {
            toolLineZh = "上一轮工具: \(previousTool)\n"
            toolLineEn = "Previous tool: \(previousTool)\n"
            toolLineJa = "前のターンのツール: \(previousTool)\n"
        } else {
            toolLineZh = ""
            toolLineEn = ""
            toolLineJa = ""
        }
        switch language {
        case .zhHans:
            return """
            <|turn>system
            你只做对话行为分类, 不回答用户问题, 不调用工具。
            判断当前用户消息和上一轮上下文产物之间的关系。输出必须是一个 JSON object。

            可选 act:
            - new_task: 用户提出了新的独立任务或新问题
            - continue_task: 用户要继续上一任务的下一步
            - correct_parameters: 用户在纠正上一轮参数、范围、对象或条件
            - refresh_result: 用户明确要求重新获取、刷新、再查一次
            - verify_last_result: 用户在核对上一轮结果是否可信、是否确定
            - explain_last_result: 用户要解释上一轮结果为什么这样、含义是什么
            - clarify_last_result: 用户要澄清上一轮结果中的某个细节
            - elaborate_last_result: 用户要展开、补充、举例或继续说明上一轮内容
            - transform_last_result: 用户要对上一轮内容做结构化、总结、改写、翻译、转格式、列要点、列清单、转表格或类似二次加工
            - cancel_or_reject: 用户取消、否定或拒绝继续
            - chitchat: 闲聊或不需要工具的自然回复

            决策原则:
            - “上一轮上下文产物”可以是上一轮助手回答、工具结果、图片回答或生成内容; 当前消息可能是在继续、核对或加工这个产物。
            - 最高优先级: 如果当前消息指出上一轮的范围、对象、时间、数量、地点、实体、条件不对, 并给出替代值或新约束, act 必须是 correct_parameters, target 必须是 previous_result, should_execute_tool 必须是 true。
            - 如果当前消息是省略式追问, 只给出新的时间、范围、对象、地点、实体或条件片段, 并且需要沿用上一轮能力才能回答, act 必须是 correct_parameters 或 continue_task, target 必须是 previous_result, should_execute_tool 必须是 true。
            - 如果最近工具能力本身是查询、读取、搜索、查看或列出信息, 且当前消息用“那/再/换/then/what about”等承接词给出新对象或新范围, 应复用最近工具能力执行。
            - 如果当前消息只是核对、质疑、解释、澄清、展开或加工上一轮产物, 不要重新执行工具。
            - 如果当前消息要求“总结/结构化/整理/改写/翻译/列要点/转表格/转 Markdown/转 JSON”等, 且没有提供新的待处理正文, act 必须是 transform_last_result, target 必须是 previous_result, should_execute_tool 必须是 false。
            - 如果当前消息自己提供了新的待处理正文、链接、图片、文件或明确新主题, act 必须是 new_task, target 必须是 new_task。
            - 如果当前消息改了范围/对象/条件, 或明确要求重新获取, 才允许继续执行工具。
            - 不要根据某个具体业务词做判断; 只根据对话行为和上一轮结果的关系判断。
            - 占位示例: “不是 <旧值>, 是 <新值>”/“改成 <新值>”/“use <new value> instead” 属于 correct_parameters, 不是 verify_last_result。
            - 占位示例: “那查 <新时间/新范围/新对象> 的”/“换成 <新条件>”/“what about <new scope>?” 属于 correct_parameters 或 continue_task, should_execute_tool=true。
            - 占位示例: “确定吗?”/“是真的吗?”/“why so low?” 属于 verify_last_result 或 explain_last_result, should_execute_tool=false。
            - 占位示例: “帮我结构化”/“总结三点”/“make it a table” 属于 transform_last_result, should_execute_tool=false。

            JSON schema:
            {"act":"...", "target":"previous_result|new_task|none", "should_execute_tool":true|false, "confidence":0.0}
            只输出 JSON, 不要 Markdown、解释、代码块或 `<tool_call>`。
            <turn|>
            <|turn>user
            上一轮产物类型: \(previousContextKind)
            上一轮来源: \(previousSourceName)
            \(toolLineZh)上一轮产物摘要:
            \(clippedSummary)

            当前用户消息:
            \(clippedQuestion)
            <turn|>
            <|turn>model

            """
        case .ja:
            return """
            <|turn>system
            あなたは対話行為の分類だけを行い, ユーザーの質問には答えず, ツールも呼び出しません。
            現在のユーザーメッセージと前のターンの文脈成果物との関係を判断してください。出力は必ず1つの JSON object にしてください。

            選択できる act:
            - new_task: ユーザーが新しい独立したタスクや質問を出した
            - continue_task: ユーザーが前のタスクの次のステップを進めたい
            - correct_parameters: ユーザーが前のターンのパラメータ・範囲・対象・条件を訂正している
            - refresh_result: ユーザーが取得し直す・更新する・もう一度調べるよう明示的に求めている
            - verify_last_result: ユーザーが前のターンの結果が信頼できるか・確かかを確認している
            - explain_last_result: ユーザーが前のターンの結果がなぜそうなのか・何を意味するのかを尋ねている
            - clarify_last_result: ユーザーが前のターンの結果のある細部の明確化を求めている
            - elaborate_last_result: ユーザーが前のターンの内容の展開・補足・例示・続きを求めている
            - transform_last_result: ユーザーが前のターンの内容を構造化・要約・書き換え・翻訳・形式変換・箇条書き・チェックリスト・表など二次加工することを求めている
            - cancel_or_reject: ユーザーが取り消し・否定・続行の拒否をしている
            - chitchat: 雑談, またはツールを必要としない自然な返答

            判断の原則:
            - 「前のターンの文脈成果物」は, 前のターンのアシスタント回答・ツール結果・画像への回答・生成された内容のいずれでもあり得ます; 現在のメッセージはそれを継続・確認・加工しているかもしれません。
            - 最優先: 現在のメッセージが前のターンの範囲・対象・時間・数量・場所・実体・条件が誤っていると指摘し, 代わりの値や新しい制約を示している場合, act は必ず correct_parameters, target は必ず previous_result, should_execute_tool は必ず true にしてください。
            - 現在のメッセージが省略的な追加質問で, 新しい時間・範囲・対象・場所・実体・条件の断片だけを示し, 前のターンの能力を流用しないと答えられない場合, act は必ず correct_parameters または continue_task, target は必ず previous_result, should_execute_tool は必ず true にしてください。
            - 直近のツール能力自体が情報の検索・読み取り・調査・確認・一覧化であり, 現在のメッセージが「それ/また/変えて/then/what about」などの受け継ぎ表現で新しい対象や範囲を示している場合は, 直近のツール能力を流用して実行してください。
            - 現在のメッセージが前のターンの成果物を確認・疑問・説明・明確化・展開・加工しているだけなら, ツールを再実行しないでください。
            - 現在のメッセージが「要約/構造化/整理/書き換え/翻訳/箇条書き/表に/Markdown に/JSON に」などを求めており, 新しく処理すべき本文を提供していない場合, act は必ず transform_last_result, target は必ず previous_result, should_execute_tool は必ず false にしてください。
            - 現在のメッセージ自体が新しい処理対象の本文・リンク・画像・ファイル, または明らかに新しいトピックを提供している場合, act は必ず new_task, target は必ず new_task にしてください。
            - 現在のメッセージが範囲/対象/条件を変えた場合, または取得し直すよう明示的に求めた場合のみ, ツールの続行実行を許可します。
            - 特定の業務語そのもので判断しないでください; 対話行為と前のターンの結果との関係だけで判断してください。
            - 例: 「<旧値> ではなく <新値>」/「<新値> に変えて」/「use <new value> instead」は correct_parameters であり, verify_last_result ではありません。
            - 例: 「では <新しい時間/新しい範囲/新しい対象> を調べて」/「<新しい条件> に変えて」/「what about <new scope>?」は correct_parameters または continue_task で, should_execute_tool=true です。
            - 例: 「確かですか?」/「本当ですか?」/「why so low?」は verify_last_result または explain_last_result で, should_execute_tool=false です。
            - 例: 「構造化して」/「3点に要約して」/「make it a table」は transform_last_result で, should_execute_tool=false です。

            JSON schema:
            {"act":"...", "target":"previous_result|new_task|none", "should_execute_tool":true|false, "confidence":0.0}
            JSON だけを出力し, Markdown・説明・コードブロック・`<tool_call>` は出力しないでください。
            <turn|>
            <|turn>user
            前のターンの成果物タイプ: \(previousContextKind)
            前のターンの出所: \(previousSourceName)
            \(toolLineJa)前のターンの成果物の要約:
            \(clippedSummary)

            現在のユーザーメッセージ:
            \(clippedQuestion)
            <turn|>
            <|turn>model

            """
        case .en:
            return """
            <|turn>system
            You only classify the dialogue act. Do not answer the user and do not call tools.
            Decide how the current user message relates to the previous context artifact. Output exactly one JSON object.

            Allowed act values:
            - new_task: the user asks a new independent task or question
            - continue_task: the user wants the next step of the previous task
            - correct_parameters: the user corrects the previous range, entity, object, or condition
            - refresh_result: the user explicitly asks to fetch, refresh, rerun, or check again
            - verify_last_result: the user is checking whether the previous result is reliable or certain
            - explain_last_result: the user asks why the previous result is that way or what it means
            - clarify_last_result: the user asks for a detail about the previous result
            - elaborate_last_result: the user wants the previous result expanded, continued, supplemented, or illustrated with an example
            - transform_last_result: the user wants the previous result summarized, structured, rewritten, translated, converted to another format, turned into bullets, a checklist, a table, Markdown, JSON, or similar
            - cancel_or_reject: the user cancels, rejects, or refuses to continue
            - chitchat: casual conversation or a reply that needs no tool

            Decision principles:
            - "Previous context artifact" may be the previous assistant answer, tool result, image answer, or generated content. The current message may continue, verify, explain, clarify, expand, or transform it.
            - Highest priority: if the current message says the previous scope, object, time, count, location, entity, or condition was wrong and provides a replacement value or new constraint, act must be correct_parameters, target must be previous_result, and should_execute_tool must be true.
            - If the current message is an elliptical follow-up that only supplies a new time, range, object, location, entity, or condition fragment, and answering requires reusing the previous capability, act must be correct_parameters or continue_task, target must be previous_result, and should_execute_tool must be true.
            - If the recent capability was itself querying, reading, searching, checking, or listing information, and the current message uses a continuation like "then", "again", "switch to", or "what about" plus a new object or scope, reuse the recent capability and execute the tool.
            - If the message only verifies, challenges, explains, clarifies, expands, or transforms the previous artifact, do not execute a tool again.
            - If the message asks to "summarize / structure / rewrite / translate / list key points / make a table / convert to Markdown or JSON" and does not provide new content to process, act must be transform_last_result, target must be previous_result, and should_execute_tool must be false.
            - If the message itself provides new content, a link, image, file, or a clearly new topic, act must be new_task, target must be new_task.
            - If the message changes scope/entity/conditions, or explicitly asks to fetch again, allow tool execution.
            - Do not rely on domain-specific keyword lists; judge the dialogue act and relation to the previous result.
            - Placeholder example: “not <old value>, <new value>” / “change it to <new value>” / “use <new value> instead” is correct_parameters, not verify_last_result.
            - Placeholder example: “then check <new time/range/object>” / “switch to <new condition>” / “what about <new scope>?” is correct_parameters or continue_task, should_execute_tool=true.
            - Placeholder example: “are you sure?” / “really?” / “why so low?” is verify_last_result or explain_last_result, should_execute_tool=false.
            - Placeholder example: “structure this” / “summarize in three points” / “make it a table” is transform_last_result, should_execute_tool=false.

            JSON schema:
            {"act":"...", "target":"previous_result|new_task|none", "should_execute_tool":true|false, "confidence":0.0}
            Output only JSON. No Markdown, explanations, code blocks, or `<tool_call>`.
            <turn|>
            <|turn>user
            Previous artifact type: \(previousContextKind)
            Previous source: \(previousSourceName)
            \(toolLineEn)Previous artifact summary:
            \(clippedSummary)

            Current user message:
            \(clippedQuestion)
            <turn|>
            <|turn>model

            """
        }
    }

    public func buildPreviousContextArtifactReplyPrompt(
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
        let visibleAnswer = compactToolResultSummary(previousVisibleAnswer ?? "", maxCharacters: 2_400)
        let summary = compactToolResultSummary(previousResultSummary, maxCharacters: 1_800)
        let detail = compactToolResultSummary(previousResultDetail, maxCharacters: 3_200)
        let previousTool = previousToolName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let toolLineZh: String
        let toolLineEn: String
        let toolLineJa: String
        if let previousTool, !previousTool.isEmpty {
            toolLineZh = "\n上一轮工具:\n\(previousTool)\n"
            toolLineEn = "\nPrevious tool:\n\(previousTool)\n"
            toolLineJa = "\n前のターンのツール:\n\(previousTool)\n"
        } else {
            toolLineZh = ""
            toolLineEn = ""
            toolLineJa = ""
        }
        let visibleBlockZh = visibleAnswer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "" : """

            上一轮展示给用户的回答:
            \(visibleAnswer)
            """
        let visibleBlockEn = visibleAnswer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "" : """

            Previous answer shown to the user:
            \(visibleAnswer)
            """
        let visibleBlockJa = visibleAnswer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "" : """

            前のターンでユーザーに表示した回答:
            \(visibleAnswer)
            """
        let thinkingPrefix = enableThinking ? "<|think|>" : ""
        let thinkingInstruction = enableThinking ? "\n\n\(thinkingLanguageInstruction)" : ""
        switch language {
        case .zhHans:
            return """
            <|turn>system
            \(thinkingPrefix)\(defaultSystemPrompt)
            你正在回答一个针对上一轮上下文产物的追问。
            不要调用工具, 不要输出 `<tool_call>`, 不要声称已经重新读取、重新搜索、刷新或重新查看数据。
            只基于下面给出的上一轮上下文产物回答。
            如果对话行为是 transform_last_result, 直接按用户当前要求对上一轮内容做结构化、总结、改写、翻译、转格式、列要点或制表。
            如果对话行为是 elaborate_last_result, 直接展开、补充或举例说明上一轮内容。
            如果用户在核对可信度, 说明这是基于上一轮返回/展示的内容, 并给出必要限制。
            如果上一轮内容里已有来源链接或引用网址, 整理时保留相关来源；不要编造新来源。
            只要下面提供了上一轮内容, 就不要回答“请提供文本/信息”。
            回答要简洁, 不要复读内部字段名。
            \(thinkingInstruction)
            <turn|>
            <|turn>user
            当前用户追问:
            \(userQuestion)

            对话行为:
            \(dialogueAct)

            上一轮产物类型:
            \(contextKind)

            上一轮来源:
            \(previousSourceName)\(toolLineZh)\(visibleBlockZh)

            上一轮产物摘要:
            \(summary)

            上一轮产物原始/补充内容:
            \(detail)
            <turn|>
            <|turn>model

            """
        case .ja:
            return """
            <|turn>system
            \(thinkingPrefix)\(defaultSystemPrompt)
            あなたは前のターンの文脈成果物に対する追加質問に答えています。
            ツールを呼び出さず, `<tool_call>` を出力せず, データを読み直した・検索し直した・更新した・見直したと主張しないでください。
            下記に示す前のターンの文脈成果物だけに基づいて答えてください。
            対話行為が transform_last_result の場合は, ユーザーの今の要求どおり前のターンの内容を構造化・要約・書き換え・翻訳・形式変換・箇条書き・表にしてください。
            対話行為が elaborate_last_result の場合は, 前のターンの内容を展開・補足・例示してください。
            ユーザーが信頼性を確認している場合は, それが前のターンで返された/表示された内容に基づくものだと述べ, 必要な制限も示してください。
            前のターンの内容にすでにソースのリンクや引用 URL があれば, 整理する際に関連するソースを残してください; 新しいソースを捏造しないでください。
            下記に前のターンの内容が提供されている限り, 「テキスト/情報を提供してください」とは答えないでください。
            回答は簡潔にし, 内部のフィールド名を復唱しないでください。
            \(thinkingInstruction)
            <turn|>
            <|turn>user
            現在のユーザーの追加質問:
            \(userQuestion)

            対話行為:
            \(dialogueAct)

            前のターンの成果物タイプ:
            \(contextKind)

            前のターンの出所:
            \(previousSourceName)\(toolLineJa)\(visibleBlockJa)

            前のターンの成果物の要約:
            \(summary)

            前のターンの成果物の元データ/補足内容:
            \(detail)
            <turn|>
            <|turn>model

            """
        case .en:
            return """
            <|turn>system
            \(thinkingPrefix)\(defaultSystemPrompt)
            You are answering a follow-up about the previous context artifact.
            Do not call tools, do not emit `<tool_call>`, and do not claim that you re-read, re-searched, refreshed, reran, or re-viewed anything.
            Answer only from the previous context artifact below.
            If the dialogue act is transform_last_result, directly transform the previous content as requested: structure, summarize, rewrite, translate, convert format, list key points, or make a table.
            If the dialogue act is elaborate_last_result, directly expand, continue, supplement, or give examples from the previous content.
            If the user is verifying reliability, say it is based on the previous returned/shown content and mention necessary limitations.
            If the previous content already has source links, preserve relevant sources while reorganizing; do not invent new sources.
            As long as previous content is provided below, do not ask the user to provide text or information.
            Keep the answer concise and do not repeat internal field names.
            \(thinkingInstruction)
            <turn|>
            <|turn>user
            Current follow-up:
            \(userQuestion)

            Dialogue act:
            \(dialogueAct)

            Previous artifact type:
            \(contextKind)

            Previous source:
            \(previousSourceName)\(toolLineEn)\(visibleBlockEn)

            Previous artifact summary:
            \(summary)

            Previous raw/additional content:
            \(detail)
            <turn|>
            <|turn>model

            """
        }
    }

    public func buildPreviousToolObservationReplyPrompt(
        userQuestion: String,
        dialogueAct: String,
        previousSkillName: String,
        previousToolName: String,
        previousResultSummary: String,
        previousResultDetail: String,
        enableThinking: Bool = false
    ) -> String {
        buildPreviousContextArtifactReplyPrompt(
            userQuestion: userQuestion,
            dialogueAct: dialogueAct,
            contextKind: "tool_result",
            previousSourceName: previousSkillName,
            previousToolName: previousToolName,
            previousVisibleAnswer: nil,
            previousResultSummary: previousResultSummary,
            previousResultDetail: previousResultDetail,
            enableThinking: enableThinking
        )
    }

    public func buildImageFollowUpTextPrompt(
        userMessage: String,
        assistantSummary: String,
        systemPrompt: String? = nil,
        enableThinking: Bool = false
    ) -> String {
        let normalizedSummary = Self.sanitizedAssistantHistoryContent(assistantSummary)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let clippedSummary = normalizedSummary.count > 280
            ? String(normalizedSummary.prefix(280))
            : normalizedSummary

        var prompt = "<|turn>system\n"
        if enableThinking {
            prompt += "<|think|>"
        }
        let basePrompt = (systemPrompt ?? defaultSystemPrompt).trimmingCharacters(in: .whitespacesAndNewlines)
        prompt += basePrompt
        switch language {
        case .zhHans:
            prompt += "\n\n你正在继续回答同一张图片相关的追问。"
            prompt += "\n你只能基于下面给出的上一轮图片回答继续作答，不要假装重新看到了图片。"
            prompt += "\n不要要求用户重新上传图片。"
            prompt += "\n如果用户要求总结、概括、复述或确认，直接基于上一轮图片回答给出整理后的答案。"
            prompt += "\n如果仅根据上一轮图片回答无法确定，就明确说\"仅根据上一轮描述无法确定\"。"
            prompt += "\n直接回答问题，不要复述规则。"
            prompt += "\n输出 1 到 2 句完整的简体中文句子，必须自然收尾并以中文句号结束，不要只输出半句。"
        case .ja:
            prompt += "\n\nあなたは同じ画像に関する追加質問への回答を続けています。"
            prompt += "\n下記に示す前のターンの画像への回答だけに基づいて続けて答え、画像を見直したふりをしないでください。"
            prompt += "\nユーザーに画像を再アップロードするよう求めないでください。"
            prompt += "\nユーザーが要約・概括・言い換え・確認を求めた場合は、前のターンの画像への回答からそのまま整理した答えを出してください。"
            prompt += "\n前のターンの画像への回答だけでは判断できない場合は、「前回の説明だけでは判断できません」とはっきり述べてください。"
            prompt += "\n質問に直接答え、ルールを復唱しないでください。"
            prompt += "\n完結した自然な日本語の文を1〜2文出力し、必ず自然に締めくくって句点で終え、文の途中で止めないでください。"
        case .en:
            prompt += "\n\nYou are continuing to answer a follow-up question about the same image."
            prompt += "\nYou can only continue based on the previous image answer below; do not pretend to see the image again."
            prompt += "\nDo not ask the user to re-upload the image."
            prompt += "\nIf the user asks for a summary, paraphrase, restate, or confirmation, directly produce a tidy answer from the previous image response."
            prompt += "\nIf the previous image answer alone cannot determine the detail, explicitly say \"cannot determine from the previous description alone\"."
            prompt += "\nAnswer the question directly; do not repeat the rules."
            prompt += "\nOutput 1 to 2 complete English sentences, ending naturally with a period. Do not output only a partial sentence."
        }
        if enableThinking {
            prompt += "\n\n" + thinkingLanguageInstruction
        }
        prompt += "\n<turn|>\n"
        switch language {
        case .zhHans:
            prompt += """
            <|turn>user
            上一轮对图片的回答：
            \(clippedSummary)

            当前追问：
            \(userMessage)
            <turn|>
            <|turn>model
            """
        case .ja:
            prompt += """
            <|turn>user
            前のターンでの画像への回答：
            \(clippedSummary)

            現在の追加質問：
            \(userMessage)
            <turn|>
            <|turn>model
            """
        case .en:
            prompt += """
            <|turn>user
            Previous image answer:
            \(clippedSummary)

            Current follow-up:
            \(userMessage)
            <turn|>
            <|turn>model
            """
        }
        return prompt
    }

    public func buildImageFollowUpRepairPrompt(
        userMessage: String,
        assistantSummary: String,
        partialAnswer: String,
        systemPrompt: String? = nil,
        enableThinking: Bool = false
    ) -> String {
        let normalizedSummary = Self.sanitizedAssistantHistoryContent(assistantSummary)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let clippedSummary = normalizedSummary.count > 280
            ? String(normalizedSummary.prefix(280))
            : normalizedSummary

        let normalizedPartial = Self.sanitizedAssistantHistoryContent(partialAnswer)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        var prompt = "<|turn>system\n"
        if enableThinking {
            prompt += "<|think|>"
        }
        let basePrompt = (systemPrompt ?? defaultSystemPrompt).trimmingCharacters(in: .whitespacesAndNewlines)
        prompt += basePrompt
        switch language {
        case .zhHans:
            prompt += "\n\n你只负责把一段未说完的图片追问回答，改写成 1 到 2 句完整、自然、简洁的简体中文。"
            prompt += "\n只能基于给出的上一轮图片回答补全，不要假装重新看到了图片。"
            prompt += "\n不要要求用户重新上传图片，不要解释规则，不要输出半句。"
            prompt += "\n严禁输出 <tool_call>、load_skill、JSON 或任何工具调用内容。"
            prompt += "\n如果信息仍然不足，就明确说\"仅根据上一轮图片回答无法确定\"。"
            prompt += "\n最终答案必须自然收尾并以中文句号结束。"
        case .ja:
            prompt += "\n\nあなたは言いかけで終わった画像追加質問への回答を、完結した自然で簡潔な日本語1〜2文に書き換えるだけを担当します。"
            prompt += "\n与えられた前のターンの画像への回答だけに基づいて補完し、画像を見直したふりをしないでください。"
            prompt += "\nユーザーに画像を再アップロードするよう求めず、ルールを説明せず、文の途中で止めないでください。"
            prompt += "\n<tool_call>、load_skill、JSON、その他いかなるツール呼び出しの内容も絶対に出力しないでください。"
            prompt += "\n情報がまだ不足している場合は、「前のターンの画像への回答だけでは判断できません」とはっきり述べてください。"
            prompt += "\n最終的な答えは必ず自然に締めくくり、句点で終えてください。"
        case .en:
            prompt += "\n\nYou only rewrite an incomplete image follow-up answer into 1 to 2 complete, natural, concise English sentences."
            prompt += "\nComplete the answer based only on the previous image answer provided; do not pretend to see the image again."
            prompt += "\nDo not ask the user to re-upload the image, do not explain rules, do not output a partial sentence."
            prompt += "\nStrictly do not emit <tool_call>, load_skill, JSON, or any tool invocation content."
            prompt += "\nIf information is still insufficient, explicitly say \"cannot determine from the previous image answer alone\"."
            prompt += "\nThe final answer must end naturally with a period."
        }
        if enableThinking {
            prompt += "\n\n" + thinkingLanguageInstruction
        }
        prompt += "\n<turn|>\n"
        switch language {
        case .zhHans:
            prompt += """
            <|turn>user
            上一轮对图片的回答：
            \(clippedSummary)

            当前追问：
            \(userMessage)

            回答草稿（可能未完成）：
            \(normalizedPartial)
            <turn|>
            <|turn>model
            """
        case .ja:
            prompt += """
            <|turn>user
            前のターンでの画像への回答：
            \(clippedSummary)

            現在の追加質問：
            \(userMessage)

            回答の下書き（未完成の可能性あり）：
            \(normalizedPartial)
            <turn|>
            <|turn>model
            """
        case .en:
            prompt += """
            <|turn>user
            Previous image answer:
            \(clippedSummary)

            Current follow-up:
            \(userMessage)

            Answer draft (possibly incomplete):
            \(normalizedPartial)
            <turn|>
            <|turn>model
            """
        }
        return prompt
    }

}
