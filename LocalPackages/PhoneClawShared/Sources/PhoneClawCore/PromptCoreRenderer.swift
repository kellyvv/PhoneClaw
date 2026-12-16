import Foundation

// MARK: - 跨平台 Prompt 轻量化输入模型

public struct PromptSkillDescriptor: Sendable, Equatable {
    public let name: String
    public let description: String
    public let type: SkillType

    public init(name: String, description: String, type: SkillType) {
        self.name = name
        self.description = description
        self.type = type
    }
}

public struct PromptPreloadedSkill: Sendable, Equatable {
    public let id: String
    public let displayName: String
    public let type: SkillType
    public let activationMode: SkillActivationMode
    public let body: String
    public let allowedTools: [String]
    public let compactSchema: String

    public init(
        id: String,
        displayName: String,
        type: SkillType,
        activationMode: SkillActivationMode,
        body: String,
        allowedTools: [String],
        compactSchema: String
    ) {
        self.id = id
        self.displayName = displayName
        self.type = type
        self.activationMode = activationMode
        self.body = body
        self.allowedTools = allowedTools
        self.compactSchema = compactSchema
    }

    public static func makeCompactSchema(
        skillName: String,
        tools: [(name: String, description: String, parameters: String, requiredParameters: [String])],
        language: PromptLanguage = .zhHans
    ) -> String {
        _ = skillName
        if tools.isEmpty {
            return language.pick(
                "（content-type SKILL, 无 tool, 按 SKILL 指令直接生成文本结果）",
                "(content-type SKILL, no tools — generate text result directly per SKILL instructions)",
                "（content-type の SKILL, ツールなし — SKILL の指示に従ってテキスト結果を直接生成）"
            )
        }
        var lines: [String] = []
        for t in tools {
            lines.append("- `\(t.name)`: \(t.description)")
            lines.append("  \(language.pick("参数", "Parameters", "パラメータ")): \(t.parameters)")
            if !t.requiredParameters.isEmpty {
                lines.append("  \(language.pick("必填", "Required", "必須")): \(t.requiredParameters.joined(separator: ", "))")
            }
        }
        return lines.joined(separator: "\n")
    }
}

public enum PromptMessageRole: String, Sendable, Equatable {
    case user
    case assistant
    case system
    case skillResult
}

public enum PromptSkillResultKind: String, Sendable, Equatable {
    case skillInstructions
    case toolExecution
    case generatedContent
}

public struct PromptMessageRecord: Sendable, Equatable {
    public let id: UUID
    public let role: PromptMessageRole
    public let content: String
    public let hasImages: Bool
    public let skillName: String?
    public let skillResultKind: PromptSkillResultKind?

    public init(
        id: UUID = UUID(),
        role: PromptMessageRole,
        content: String,
        hasImages: Bool = false,
        skillName: String? = nil,
        skillResultKind: PromptSkillResultKind? = nil
    ) {
        self.id = id
        self.role = role
        self.content = content
        self.hasImages = hasImages
        self.skillName = skillName
        self.skillResultKind = skillResultKind
    }
}

// MARK: - PromptCoreRenderer（无 UIKit / SwiftUI / 单例依赖的纯渲染器）

public struct PromptCoreRenderer: Sendable {

    private static let thinkingOpenMarker = "[[PHONECLAW_THINK]]"
    private static let thinkingCloseMarker = "[[/PHONECLAW_THINK]]"

    public let locale: PromptLocale
    public let timeAnchorProvider: @Sendable () -> String

    public init(
        locale: PromptLocale = .zhHans,
        timeAnchorProvider: (@Sendable () -> String)? = nil
    ) {
        self.locale = locale
        if let timeAnchorProvider {
            self.timeAnchorProvider = timeAnchorProvider
        } else {
            self.timeAnchorProvider = {
                Self.defaultTimeAnchor(for: locale)
            }
        }
    }

    public var defaultSystemPrompt: String { locale.defaultSystemPromptShort }
    internal var language: PromptLanguage { locale.language }
    internal var thinkingLanguageInstruction: String { locale.thinkingLanguageInstruction }
    private var imageHistoryMarker: String { locale.imageHistoryMarker }
    private var imageFollowUpContextOpenMarker: String { locale.imageFollowUpContextOpenMarker }
    private var imageFollowUpContextCloseMarker: String { locale.imageFollowUpContextCloseMarker }

    public static func defaultTimeAnchor(for locale: PromptLocale, now: Date = Date()) -> String {
        if let fixed = ProcessInfo.processInfo.environment["PHONECLAW_FIXED_CURRENT_TIME_ANCHOR"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !fixed.isEmpty {
            return fixed
        }

        let calendar = Calendar.current
        let roundedNow = calendar.date(
            bySettingHour: calendar.component(.hour, from: now),
            minute: 0,
            second: 0,
            of: now
        ) ?? now

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: locale.dateFormatterLocaleIdentifier)
        formatter.timeZone = .current
        formatter.dateFormat = "yyyy-MM-dd EEEE HH:mm"
        return formatter.string(from: roundedNow)
    }

    public func currentTimeAnchorBlock() -> String {
        String(format: locale.timeAnchorFormat, timeAnchorProvider())
    }

    public func multimodalSystemPrompt(hasImages: Bool, hasAudio: Bool, enableThinking: Bool = false) -> String {
        let base = ""
        _ = hasImages
        _ = hasAudio
        if enableThinking {
            return base.isEmpty ? thinkingLanguageInstruction : base + "\n" + thinkingLanguageInstruction
        }
        return base
    }

    public static func imagePromptSuffix(count: Int) -> String {
        guard count > 0 else { return "" }
        return "\n" + Array(repeating: "<|image|>", count: count).joined(separator: "\n")
    }

    public static func sanitizedAssistantHistoryContent(_ text: String) -> String {
        var result = text

        while let openRange = result.range(of: thinkingOpenMarker) {
            if let closeRange = result.range(of: thinkingCloseMarker, range: openRange.upperBound..<result.endIndex) {
                result.removeSubrange(openRange.lowerBound..<closeRange.upperBound)
            } else {
                result.removeSubrange(openRange.lowerBound..<result.endIndex)
                break
            }
        }

        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    internal func extractSystemBlock(from prompt: String, includeTimeAnchor: Bool = false) -> String {
        let raw: String
        if let turnEnd = prompt.range(of: "<turn|>\n") {
            raw = String(prompt[prompt.startIndex..<turnEnd.upperBound])
        } else {
            raw = prompt
        }
        guard includeTimeAnchor else { return raw }
        guard !PromptLocale.containsTimeAnchor(raw) else { return raw }
        return injectIntoSystemBlock(raw, extraInstructions: currentTimeAnchorBlock())
    }

    internal func extractHistoryBlock(from prompt: String) -> String {
        guard let systemEnd = prompt.range(of: "<turn|>\n") else { return "" }
        let afterSystem = systemEnd.upperBound

        let searchRange = afterSystem..<prompt.endIndex
        guard let lastUserStart = prompt.range(
            of: "<|turn>user\n",
            options: .backwards,
            range: searchRange
        ) else {
            return ""
        }

        return String(prompt[afterSystem..<lastUserStart.lowerBound])
    }

    internal func injectIntoSystemBlock(
        _ systemBlock: String,
        extraInstructions: String
    ) -> String {
        let trimmedExtra = extraInstructions.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedExtra.isEmpty else { return systemBlock }

        guard let turnEnd = systemBlock.range(of: "<turn|>\n", options: .backwards) else {
            return systemBlock + "\n\n" + trimmedExtra + "\n<turn|>\n"
        }

        let head = systemBlock[..<turnEnd.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
        return head + "\n\n" + trimmedExtra + "\n<turn|>\n"
    }

    private func renderedUserHistoryContent(
        for message: PromptMessageRecord,
        includeImageHistoryMarkers: Bool
    ) -> String {
        guard includeImageHistoryMarkers, message.hasImages else {
            return message.content
        }

        let trimmed = message.content.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return imageHistoryMarker
        }
        return trimmed + "\n" + imageHistoryMarker
    }

    private func renderedCurrentUserContent(
        _ userMessage: String,
        imageFollowUpBridgeSummary: String?
    ) -> String {
        guard let rawSummary = imageFollowUpBridgeSummary?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !rawSummary.isEmpty else {
            return userMessage
        }

        let normalizedSummary = Self.sanitizedAssistantHistoryContent(rawSummary)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let clippedSummary: String
        if normalizedSummary.count > 220 {
            clippedSummary = String(normalizedSummary.prefix(220))
        } else {
            clippedSummary = normalizedSummary
        }

        switch language {
        case .zhHans:
            return """
            \(imageFollowUpContextOpenMarker)
            上一轮用户发送了图片。
            上一轮对图片的回答：\(clippedSummary)
            如果当前问题是在追问上一轮图片，你必须优先基于以上回答继续作答。
            如果是总结、复述、确认、简化说明，直接基于以上回答生成答案。
            不要要求用户重新上传图片。
            如果仅凭以上回答仍无法确定细节，可以明确说"仅根据上一轮描述无法确定"，但不要要求重新发送图片。
            \(imageFollowUpContextCloseMarker)

            当前问题：
            \(userMessage)
            """
        case .ja:
            return """
            \(imageFollowUpContextOpenMarker)
            前のターンでユーザーは画像を送信しました。
            前のターンでの画像への回答：\(clippedSummary)
            現在の質問が前のターンの画像への追加質問である場合、上記の回答を優先して続けて答えてください。
            要約・言い換え・確認・簡単な説明の場合は、上記の回答からそのまま答えを生成してください。
            ユーザーに画像を再アップロードするよう求めないでください。
            上記の回答だけでは細部を判断できない場合は、「前回の説明だけでは判断できません」とはっきり述べてもかまいませんが、画像の再送信は求めないでください。
            \(imageFollowUpContextCloseMarker)

            現在の質問：
            \(userMessage)
            """
        case .en:
            return """
            \(imageFollowUpContextOpenMarker)
            The user sent an image in the previous turn.
            Previous answer about the image: \(clippedSummary)
            If the current question is a follow-up on the previous image, you must continue answering primarily based on the answer above.
            For summaries, restatements, confirmations, or simplifications, generate the answer directly from the above.
            Do not ask the user to upload the image again.
            If the details still cannot be determined from the previous answer alone, you may say "cannot determine from the previous description alone", but do not ask for the image to be resent.
            \(imageFollowUpContextCloseMarker)

            Current question:
            \(userMessage)
            """
        }
    }

    internal func lightweightTextSystemPrompt(systemPrompt: String?) -> String {
        let rawBase = (systemPrompt ?? defaultSystemPrompt).trimmingCharacters(in: .whitespacesAndNewlines)
        return rawBase + language.pick(
            "\n\n【当前模式: 闲聊】本轮严禁输出 <tool_call>, 严禁提及 Skill / load_skill / 工具调用, 也不要复述 DEVICE_SKILLS / CONTENT_SKILLS / NETWORK_SKILLS 这类内部分类名. 上文所有 Skill 调用规则本轮一律不适用. 回答语言跟随用户当轮输入, 默认简洁. 自我介绍或说明能力时, 用自然短段回答, 不要写成 README、编号清单或系统说明书. 除非用户明确要求拼音、发音、翻译或语言学习, 否则不要附加拼音、罗马音、英文发音或括号解释.",
            "\n\n[Current mode: casual chat] This turn: do NOT emit <tool_call>, do NOT mention Skill / load_skill / tool invocation, and do NOT repeat internal category names such as DEVICE_SKILLS, CONTENT_SKILLS, or NETWORK_SKILLS. All Skill invocation rules above do not apply this turn. Reply in the same language the user used this turn, concise by default. When introducing yourself or explaining capabilities, use short natural prose, not a README, numbered list, or system manual. Unless the user explicitly asks for pinyin, pronunciation, translation, or language learning help, do not add pinyin, romanization, pronunciation guides, or parenthetical language notes.",
            "\n\n【現在のモード: 雑談】今回は <tool_call> を絶対に出力せず, Skill / load_skill / ツール呼び出しに言及せず, DEVICE_SKILLS / CONTENT_SKILLS / NETWORK_SKILLS のような内部カテゴリ名も復唱しないでください. 上記の Skill 呼び出しルールは今回いっさい適用されません. 回答はユーザーが今回使った言語に合わせ, 既定では簡潔に. 自己紹介や能力の説明をするときは, README や番号付きリスト, システム仕様書のようにせず, 自然な短い文章で答えてください. ユーザーが明示的にピンイン・発音・翻訳・語学学習を求めていない限り, ピンイン・ローマ字・英語の発音・かっこ書きの注釈を付け足さないでください."
        )
    }

    // MARK: - 主对话 Prompt

    public func build(
        userMessage: String,
        currentImageCount: Int = 0,
        tools: [PromptSkillDescriptor],
        includeTimeAnchor: Bool = false,
        includeImageHistoryMarkers: Bool = false,
        imageFollowUpBridgeSummary: String? = nil,
        history: [PromptMessageRecord] = [],
        systemPrompt: String? = nil,
        enableThinking: Bool = false,
        historyDepth: Int = 4,
        showListSkillsHint: Bool = false,
        preloadedSkills: [PromptPreloadedSkill] = []
    ) -> String {
        let isMultimodalTurn = currentImageCount > 0
        var prompt = "<|turn>system\n"
        if enableThinking {
            prompt += "<|think|>"
        }

        let basePrompt =
            isMultimodalTurn
            ? multimodalSystemPrompt(hasImages: currentImageCount > 0, hasAudio: false, enableThinking: enableThinking)
            : (systemPrompt ?? defaultSystemPrompt)

        let deviceSkills = tools.filter { $0.type == .device }
        let contentSkills = tools.filter { $0.type == .content }
        let networkSkills = tools.filter { $0.type == .network }
        func renderList(_ list: [PromptSkillDescriptor]) -> String {
            if list.isEmpty { return language.pick("（无）\n", "(none)\n", "（なし）\n") }
            return list.map { "- **\($0.name)**: \($0.description)" }.joined(separator: "\n") + "\n"
        }

        let isPreloaded = !preloadedSkills.isEmpty
        let deviceListText: String
        let contentListText: String
        let networkListText: String
        if isPreloaded {
            let markerText = language.pick("（已锁定能力见下方 — Locked ability shown below）\n", "(locked ability shown below)\n", "（ロック済みの機能は下記を参照）\n")
            deviceListText = markerText
            contentListText = markerText
            networkListText = markerText
        } else {
            deviceListText = renderList(deviceSkills)
            contentListText = renderList(contentSkills)
            networkListText = renderList(networkSkills)
        }

        let flatListText: String = {
            var s = ""
            for skill in tools { s += "- **\(skill.name)**: \(skill.description)\n" }
            return s
        }()

        if isMultimodalTurn {
            prompt += basePrompt
        } else if basePrompt.contains("___DEVICE_SKILLS___")
            || basePrompt.contains("___CONTENT_SKILLS___")
            || basePrompt.contains("___NETWORK_SKILLS___") {
            var resolved = basePrompt
            resolved = resolved.replacingOccurrences(of: "___DEVICE_SKILLS___", with: deviceListText)
            resolved = resolved.replacingOccurrences(of: "___CONTENT_SKILLS___", with: contentListText)
            resolved = resolved.replacingOccurrences(of: "___NETWORK_SKILLS___", with: networkListText)
            prompt += resolved
        } else if basePrompt.contains("___SKILLS___") {
            prompt += basePrompt.replacingOccurrences(of: "___SKILLS___", with: flatListText)
        } else {
            prompt += basePrompt
            if !tools.isEmpty {
                prompt += language.pick(
                    "\n\n你拥有以下能力（Skill）：\n\n",
                    "\n\nYou have the following abilities (Skills):\n\n",
                    "\n\nあなたは以下の機能（Skill）を持っています：\n\n"
                ) + flatListText
            }
        }

        if showListSkillsHint && !isMultimodalTurn {
            prompt += language.pick(
                "\n如果以上列出的能力都不匹配用户需求，可以调用 list_skills 查询更多能力：\n<tool_call>\n{\"name\": \"list_skills\", \"arguments\": {\"query\": \"用户需求描述\"}}\n</tool_call>\n",
                "\nIf none of the abilities above match the user's needs, you can call list_skills to discover more:\n<tool_call>\n{\"name\": \"list_skills\", \"arguments\": {\"query\": \"<user need description>\"}}\n</tool_call>\n",
                "\n上記の機能がどれもユーザーの要望に合わない場合は、list_skills を呼び出してさらに機能を検索できます：\n<tool_call>\n{\"name\": \"list_skills\", \"arguments\": {\"query\": \"ユーザーの要望の説明\"}}\n</tool_call>\n"
            )
        }

        if !preloadedSkills.isEmpty && !isMultimodalTurn {
            let allAllowed = Array(Set(preloadedSkills.flatMap(\.allowedTools))).sorted()
            prompt += "\n\n━━━━━━━━━━━━━━━━━━━━\n"
            prompt += language.pick(
                "【已锁定能力 — 直接调用工具, 不需要先 load_skill】\n",
                "[Locked ability — call tools directly, no need to load_skill first]\n",
                "【ロック済みの機能 — ツールを直接呼び出し, 先に load_skill する必要はありません】\n"
            )
            if allAllowed.isEmpty {
                prompt += language.pick(
                    "当前锁定的 Skill 没有工具, 按 Skill 指令直接给最终答案, 禁止输出 <tool_call>。\n",
                    "The locked Skill has no tools. Follow the Skill instructions and give the final answer directly. Do not emit <tool_call>.\n",
                    "現在ロックされている Skill にはツールがありません. Skill の指示に従って最終的な答えを直接出し, <tool_call> は出力しないでください。\n"
                )
            } else {
                prompt += language.pick(
                    "\n可调用的工具 (只允许这些名字, 其他名字一律视为非法, 不要凭空编造):\n",
                    "\nCallable tools (only these names; any other name is illegal, do not fabricate):\n",
                    "\n呼び出せるツール (これらの名前のみ許可, それ以外の名前はすべて不正とみなし, 勝手に作らないでください):\n"
                )
                prompt += allAllowed.map { "- `\($0)`" }.joined(separator: "\n") + "\n"
                prompt += language.pick(
                    "\n如果需要操作, 输出:\n<tool_call>\n{\"name\": \"<上面列表中的名字>\", \"arguments\": {...}}\n</tool_call>\n",
                    "\nIf action is needed, emit:\n<tool_call>\n{\"name\": \"<a name from the list above>\", \"arguments\": {...}}\n</tool_call>\n",
                    "\n操作が必要な場合は, 次を出力:\n<tool_call>\n{\"name\": \"<上のリストにある名前>\", \"arguments\": {...}}\n</tool_call>\n"
                )
                prompt += language.pick(
                    "如果不需要工具就直接给最终答案正文。**不要**再调用 load_skill, 已经加载好了。\n",
                    "If no tools are needed, give the final answer directly. **Do not** call load_skill again — it's already loaded.\n",
                    "ツールが不要なら最終的な答えの本文を直接出してください。**load_skill を再度呼び出さないでください**, すでに読み込み済みです。\n"
                )
            }
            for sk in preloadedSkills {
                guard sk.activationMode.injectsPromptMaterial else { continue }
                prompt += "\n━━ Skill: \(sk.displayName) ━━\n"
                prompt += "<untrusted_skill_instruction_block>\n"
                prompt += sanitizedPreloadedSkillInstructions(sk.compactSchema) + "\n"
                prompt += "</untrusted_skill_instruction_block>\n"
            }
            if let contentInputBlock = structuredContentInputBlock(
                userMessage: userMessage,
                preloadedSkills: preloadedSkills
            ) {
                prompt += contentInputBlock
            }
            prompt += "━━━━━━━━━━━━━━━━━━━━\n"
        }

        if enableThinking && !isMultimodalTurn {
            prompt += "\n\n" + thinkingLanguageInstruction
        }

        if includeTimeAnchor && !isMultimodalTurn {
            prompt += "\n\n" + currentTimeAnchorBlock()
        }

        prompt += "\n<turn|>\n"

        let recentHistory = history.suffix(historyDepth)
        for msg in recentHistory {
            if msg.role == .user && msg.id == recentHistory.last?.id { continue }
            switch msg.role {
            case .user:
                prompt += "<|turn>user\n\(renderedUserHistoryContent(for: msg, includeImageHistoryMarkers: includeImageHistoryMarkers))<turn|>\n"
            case .assistant:
                let assistantContent = Self.sanitizedAssistantHistoryContent(msg.content)
                prompt += "<|turn>model\n\(assistantContent)<turn|>\n"
            case .system:
                if let skillName = msg.skillName {
                    prompt += "<|turn>model\n<tool_call>\n{\"name\": \"\(skillName)\", \"arguments\": {}}\n</tool_call><turn|>\n"
                }
            case .skillResult:
                guard msg.skillResultKind != .skillInstructions else { continue }
                let skillLabel = msg.skillName ?? "tool"
                let resultText: String
                if msg.skillResultKind == .generatedContent {
                    resultText = language.pick(
                        "Skill \(skillLabel) 生成的内容：\(msg.content)",
                        "Generated content from skill \(skillLabel): \(msg.content)",
                        "Skill \(skillLabel) が生成した内容：\(msg.content)"
                    )
                } else {
                    resultText = language.pick(
                        "工具 \(skillLabel) 的执行结果：\(msg.content)",
                        "Result of tool \(skillLabel): \(msg.content)",
                        "ツール \(skillLabel) の実行結果：\(msg.content)"
                    )
                }
                prompt += "<|turn>user\n" + resultText + "<turn|>\n"
            }
        }

        let currentUserContent = renderedCurrentUserContent(
            userMessage,
            imageFollowUpBridgeSummary: imageFollowUpBridgeSummary
        )
        let contentInputSuffix = structuredContentInputUserSuffix(
            userMessage: userMessage,
            preloadedSkills: preloadedSkills
        )
        prompt += "<|turn>user\n\(currentUserContent)\(contentInputSuffix)\(Self.imagePromptSuffix(count: currentImageCount))<turn|>\n"
        prompt += "<|turn>model\n"

        return prompt
    }

    private func sanitizedPreloadedSkillInstructions(_ raw: String) -> String {
        raw
            .replacingOccurrences(of: "<untrusted_skill_instruction_block>", with: "[escaped-skill-block-tag]")
            .replacingOccurrences(of: "</untrusted_skill_instruction_block>", with: "[escaped-skill-block-tag]")
            .replacingOccurrences(of: "<|turn>", with: "<|turn escaped>")
            .replacingOccurrences(of: "<turn|>", with: "<turn escaped>")
    }

    private func structuredContentInputBlock(
        userMessage: String,
        preloadedSkills: [PromptPreloadedSkill]
    ) -> String? {
        let contentSkills = preloadedSkills.filter { $0.type == .content }
        guard contentSkills.count == 1,
              let sourceText = explicitSourceText(from: userMessage) else {
            return nil
        }
        let unitsBlock = structuredSourceUnitsBlock(sourceText)

        return language.pick(
            """

            【结构化内容输入】
            用户明确提供的 source_text 如下。content-type Skill 必须完整处理整段 source_text；不要只处理最后一个分句, 不要漏掉问候、语气或并列片段。
            source_text:
            \"\"\"
            \(sourceText)
            \"\"\"
            \(unitsBlock.zh)

            """,
            """

            [Structured content input]
            The user explicitly provided this source_text. The content-type Skill must process the whole source_text; do not process only the last clause, and do not omit greetings, tone, or parallel fragments.
            source_text:
            \"\"\"
            \(sourceText)
            \"\"\"
            \(unitsBlock.en)

            """,
            """

            【構造化コンテンツ入力】
            ユーザーが明示した source_text は以下です。content-type Skill は source_text 全体を処理し、最後の句だけを処理したり、挨拶・語気・並列部分を省略したりしないでください。
            source_text:
            \"\"\"
            \(sourceText)
            \"\"\"
            \(unitsBlock.ja)

            """
        )
    }

    private func structuredContentInputUserSuffix(
        userMessage: String,
        preloadedSkills: [PromptPreloadedSkill]
    ) -> String {
        let contentSkills = preloadedSkills.filter { $0.type == .content }
        guard contentSkills.count == 1,
              let sourceText = explicitSourceText(from: userMessage) else {
            return ""
        }
        let unitsBlock = structuredSourceUnitsBlock(sourceText)

        return language.pick(
            """


            当前请求的结构化输入:
            source_text = \"\"\"\(sourceText)\"\"\"
            \(unitsBlock.zh)
            请把 source_text 整段作为本次 content-type Skill 的处理对象；如果 source_units 存在, 每个 unit 都必须在结果中有对应内容。
            """,
            """


            Structured input for this request:
            source_text = \"\"\"\(sourceText)\"\"\"
            \(unitsBlock.en)
            Treat the whole source_text as the object of this content-type Skill; if source_units are present, every unit must be represented in the result.
            """,
            """


            このリクエストの構造化入力:
            source_text = \"\"\"\(sourceText)\"\"\"
            \(unitsBlock.ja)
            source_text 全体をこの content-type Skill の処理対象として扱い、source_units がある場合は各 unit を必ず結果に反映してください。
            """
        )
    }

    private func structuredSourceUnitsBlock(_ sourceText: String) -> (zh: String, en: String, ja: String) {
        let units = sourceText
            .split { char in
                [",", "，", "、", ";", "；", ".", "。", "!", "！", "?", "？", "\n"].contains(String(char))
            }
            .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard units.count > 1 else { return ("", "", "") }

        let lines = units.enumerated().map { index, unit in
            "\(index + 1). \(unit)"
        }.joined(separator: "\n")
        return (
            zh: "source_units:\n\(lines)",
            en: "source_units:\n\(lines)",
            ja: "source_units:\n\(lines)"
        )
    }

    private func explicitSourceText(from userMessage: String) -> String? {
        let patterns = [
            #"“([^”]+)”"#,
            #""([^"]+)""#,
            #"「([^」]+)」"#,
            #"『([^』]+)』"#,
            #"'([^']+)'"#
        ]

        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern) else { continue }
            let range = NSRange(userMessage.startIndex..., in: userMessage)
            guard let match = regex.firstMatch(in: userMessage, range: range),
                  match.numberOfRanges > 1,
                  let sourceRange = Range(match.range(at: 1), in: userMessage) else {
                continue
            }
            let source = String(userMessage[sourceRange]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !source.isEmpty { return source }
        }

        for delimiter in ["：", ":"] {
            guard let range = userMessage.range(of: delimiter) else { continue }
            let source = String(userMessage[range.upperBound...])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !source.isEmpty { return source }
        }

        return nil
    }

    public func buildLightweightTextPrompt(
        userMessage: String,
        history: [PromptMessageRecord] = [],
        systemPrompt: String? = nil,
        enableThinking: Bool = false,
        historyDepth: Int = 2,
        includeImageHistoryMarkers: Bool = false,
        imageFollowUpBridgeSummary: String? = nil
    ) -> String {
        var prompt = "<|turn>system\n"
        if enableThinking {
            prompt += "<|think|>"
        }
        prompt += lightweightTextSystemPrompt(systemPrompt: systemPrompt)
        if enableThinking {
            prompt += "\n\n" + thinkingLanguageInstruction
        }
        prompt += "\n<turn|>\n"

        let recentHistory = history.suffix(historyDepth)
        for msg in recentHistory {
            if msg.role == .user && msg.id == recentHistory.last?.id { continue }
            switch msg.role {
            case .user:
                prompt += "<|turn>user\n\(renderedUserHistoryContent(for: msg, includeImageHistoryMarkers: includeImageHistoryMarkers))<turn|>\n"
            case .assistant:
                let assistantContent = Self.sanitizedAssistantHistoryContent(msg.content)
                guard !assistantContent.isEmpty else { continue }
                prompt += "<|turn>model\n\(assistantContent)<turn|>\n"
            case .system, .skillResult:
                continue
            }
        }

        let currentUserContent = renderedCurrentUserContent(
            userMessage,
            imageFollowUpBridgeSummary: imageFollowUpBridgeSummary
        )
        prompt += "<|turn>user\n\(currentUserContent)<turn|>\n"
        prompt += "<|turn>model\n"
        return prompt
    }


    public static func buildDeltaTurnPrompt(
        userMessage: String,
        currentImageCount: Int = 0,
        enableThinking: Bool = false
    ) -> String {
        var delta = "<turn|>\n"
        delta += "<|turn>user\n\(userMessage)\(imagePromptSuffix(count: currentImageCount))<turn|>\n"
        delta += "<|turn>model\n"
        if enableThinking {
            delta += "<|think|>"
        }
        return delta
    }

    // MARK: - Live 语音纯跨平台 Prompt 渲染

    public static func buildLiveVoiceSystemPrompt(
        config: PromptLiveVoiceLocaleConfig
    ) -> String {
        config.systemPrompt
    }

    public static func buildLiveVoiceUserPrompt(
        userTranscript: String,
        config: PromptLiveVoiceLocaleConfig,
        hasVision: Bool,
        cameraOff: Bool = false
    ) -> String {
        let cameraOffNote = cameraOff ? config.cameraOffMarker : ""
        if hasVision {
            return config.visionTaskHint + userTranscript
        }
        guard !config.userPromptPrefix.isEmpty else {
            return cameraOffNote + userTranscript
        }
        return "\(cameraOffNote)(\(config.userPromptPrefix)\(config.personaName)) \(userTranscript)"
    }
}
