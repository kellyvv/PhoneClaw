import Foundation

// MARK: - 联网回答双段结构与证据一致性校验器（纯跨平台逻辑）

public struct WebAnswerValidationResult: Sendable, Equatable {
    public let issues: [String]
    public let shouldTryAlternativeFetch: Bool

    public var shouldRepair: Bool {
        !issues.isEmpty
    }

    public init(issues: [String], shouldTryAlternativeFetch: Bool) {
        self.issues = issues
        self.shouldTryAlternativeFetch = shouldTryAlternativeFetch
    }
}

public enum WebAnswerValidator {

    public static func summarySectionHeading(for language: PromptLanguage) -> String {
        language.pick("总结", "Summary", "まとめ")
    }

    public static func ensureLeadingSummaryHeading(
        _ text: String,
        language: PromptLanguage = .zhHans
    ) -> String {
        var lines = text.components(separatedBy: "\n")
        while let first = lines.first,
              first.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            lines.removeFirst()
        }
        guard let first = lines.first else {
            return ""
        }
        let body = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty else {
            return ""
        }
        if isSummarySectionHeading(first.trimmingCharacters(in: .whitespacesAndNewlines)) {
            return body
        }
        return summarySectionHeading(for: language) + "\n" + body
    }

    private static let summaryHeadingPrefixRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"^[\s#*_`]*[【\[\(「『]?\s*(?:总结|総結|要約|まとめ|summary)\s*[】\]\)」』]?[\s*_`]*(?:[:：][\s*_`]*)?"#,
        options: [.caseInsensitive]
    )

    private static func normalizedSectionHeading(_ text: String) -> String {
        text.lowercased()
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: #"[#*_`\[\]【】「」『』]"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public static func isSummarySectionHeading(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let normalized = normalizedSectionHeading(trimmed)
        if normalized == "总结"
            || normalized == "総結"
            || normalized == "要約"
            || normalized == "まとめ"
            || normalized == "summary"
            || normalized.hasPrefix("总结：")
            || normalized.hasPrefix("总结:")
            || normalized.hasPrefix("総結：")
            || normalized.hasPrefix("総結:")
            || normalized.hasPrefix("要約：")
            || normalized.hasPrefix("要約:")
            || normalized.hasPrefix("まとめ：")
            || normalized.hasPrefix("まとめ:")
            || normalized.hasPrefix("summary:") {
            return true
        }
        // 识别行首带全角/半角方括号的同行总结标签，如 "【まとめ】今天..." / "[Summary] ..."
        let bracketedPattern = #"^[\s#*_`]*[【\[]\s*(?:总结|総結|要約|まとめ|summary)\s*[】\]]"#
        return trimmed.range(of: bracketedPattern, options: [.regularExpression, .caseInsensitive]) != nil
    }

    public static func isSourceSectionHeading(_ text: String) -> Bool {
        let normalized = normalizedSectionHeading(text)
        return normalized == "引用网址"
            || normalized == "引用"
            || normalized == "引用链接"
            || normalized == "参考来源"
            || normalized == "参考链接"
            || normalized == "出典"
            || normalized == "参照元"
            || normalized == "参考リンク"
            || normalized == "sources"
            || normalized == "references"
            || normalized.hasPrefix("引用网址：")
            || normalized.hasPrefix("引用网址:")
            || normalized.hasPrefix("引用：")
            || normalized.hasPrefix("引用:")
            || normalized.hasPrefix("引用链接：")
            || normalized.hasPrefix("引用链接:")
            || normalized.hasPrefix("参考来源：")
            || normalized.hasPrefix("参考来源:")
            || normalized.hasPrefix("参考链接：")
            || normalized.hasPrefix("参考链接:")
            || normalized.hasPrefix("出典：")
            || normalized.hasPrefix("出典:")
            || normalized.hasPrefix("参照元：")
            || normalized.hasPrefix("参照元:")
            || normalized.hasPrefix("参考リンク：")
            || normalized.hasPrefix("参考リンク:")
            || normalized.hasPrefix("sources:")
            || normalized.hasPrefix("references:")
    }

    public static func splitWebAnswerSections(_ answer: String) -> (body: String, sources: String?) {
        var body: [String] = []
        var sources: [String] = []
        var inSources = false
        for line in answer.components(separatedBy: "\n") {
            if isSourceSectionHeading(line.trimmingCharacters(in: .whitespacesAndNewlines)) {
                inSources = true
            }
            if inSources {
                sources.append(line)
            } else {
                body.append(line)
            }
        }
        let sourceText = sources.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return (
            body.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines),
            sourceText.isEmpty ? nil : sourceText
        )
    }

    public static func removeExistingSourceSection(_ answer: String) -> String {
        var output: [String] = []
        for line in answer.components(separatedBy: "\n") {
            if isSourceSectionHeading(line.trimmingCharacters(in: .whitespacesAndNewlines)) {
                break
            }
            output.append(line)
        }
        return output.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public static func removeInlineSourceParentheticals(_ answer: String) -> String {
        var result = answer
        let inlineLabelGroup = "(?:来源|來源|Source|Sources|出典|参照元|ソース|情報源)"
        let patterns = [
            #"（\s*"# + inlineLabelGroup + #"\s*[:：][^）]{0,260}）"#,
            #"\(\s*"# + inlineLabelGroup + #"\s*[:：][^)]{0,260}\)"#,
            #"【\s*"# + inlineLabelGroup + #"\s*[:：][^】]{0,260}】"#,
            #"\s*"# + inlineLabelGroup + #"\s*[:：]\s*(?:https?://|www\.)[A-Za-z0-9._~:/?#\[\]@!$&'()*+,;=%-]+"#,
            #"\s*"# + inlineLabelGroup + #"\s*[:：]\s*[A-Za-z0-9.-]+\.[A-Za-z]{2,}(?:/[^\s）)】),，。；;、]*)?"#
        ]
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(
                pattern: pattern,
                options: [.caseInsensitive]
            ) else {
                continue
            }
            let range = NSRange(location: 0, length: (result as NSString).length)
            result = regex.stringByReplacingMatches(
                in: result,
                range: range,
                withTemplate: ""
            )
        }
        result = result.replacingOccurrences(of: #" +([，。；：、,.!?])"#, with: "$1", options: .regularExpression)
        result = result.replacingOccurrences(of: #"\s+([）)】])"#, with: "$1", options: .regularExpression)
        result = result.replacingOccurrences(of: #"[（(【]\s*[）)】]"#, with: "", options: .regularExpression)
        result = result.replacingOccurrences(of: #"[ \t]{2,}"#, with: " ", options: .regularExpression)
        result = result.replacingOccurrences(of: #"\n{3,}"#, with: "\n\n", options: .regularExpression)
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public static func removeInlineWebLinks(_ answer: String) -> String {
        var result = answer
        result = result.replacingOccurrences(
            of: #"\[([^\]\n]{1,120})\]\(https?://[^\s)]+\)"#,
            with: "$1",
            options: .regularExpression
        )
        result = result.replacingOccurrences(
            of: #"https?://[^\s\]\)）>，。；;、]+"#,
            with: "",
            options: .regularExpression
        )
        result = result.replacingOccurrences(
            of: #"(?<![@/:])\bwww\.[A-Za-z0-9.-]+\.[A-Za-z]{2,}(?:/[^\s\]\)）>，。；;、]*)?"#,
            with: "",
            options: .regularExpression
        )
        result = result.replacingOccurrences(of: #"[ \t]{2,}"#, with: " ", options: .regularExpression)
        result = result.replacingOccurrences(of: #" +([，。；：,.!?])"#, with: "$1", options: .regularExpression)
        result = result.replacingOccurrences(of: #"\n{3,}"#, with: "\n\n", options: .regularExpression)
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public static func sourceSection(
        for urls: [String],
        language: PromptLanguage = .zhHans
    ) -> String {
        let filteredURLs = urls.filter { !WebSourceFilter.isLowValueSourceURL($0) }
        guard !filteredURLs.isEmpty else { return "" }
        let lines = filteredURLs.prefix(5).enumerated().map { index, url in
            "\(index + 1). [\(sourceLabel(for: url))](\(url))"
        }.joined(separator: "\n")
        return language.pick("引用网址\n\(lines)", "Sources\n\(lines)", "出典\n\(lines)")
    }

    public static func emptySourceSection(language: PromptLanguage = .zhHans) -> String {
        language.pick("引用网址\n无可用来源", "Sources\nNo usable sources.", "出典\n利用できるソースはありません。")
    }

    public static func sourceLabel(for rawURL: String) -> String {
        guard let url = URL(string: rawURL),
              let host = url.host,
              !host.isEmpty else {
            return rawURL.replacingOccurrences(of: "]", with: "")
        }
        let label = host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
        return label.replacingOccurrences(of: "]", with: "")
    }

    public static func appendSourceCitation(
        to answer: String,
        toolResultDetail: String,
        language: PromptLanguage = .zhHans,
        now: Date = Date()
    ) -> String {
        let detailURLs = WebSourceFilter.sourceURLs(fromToolResultDetail: toolResultDetail, now: now)
        let detailSourceKeys = Set(detailURLs.map { WebSourceFilter.normalizedSourceKey($0) })
        let answerURLs = detailSourceKeys.isEmpty
            ? []
            : WebSourceFilter.sourceURLs(fromAnswerText: answer).filter { url in
                detailSourceKeys.contains(WebSourceFilter.normalizedSourceKey(url))
            }
        let urls = detailURLs + answerURLs
        let cleanedAnswer = removeInlineSourceParentheticals(answer)
        let bodyAnswer = ensureLeadingSummaryHeading(
            removeInlineWebLinks(removeExistingSourceSection(cleanedAnswer)),
            language: language
        )
        guard !urls.isEmpty else {
            let sources = emptySourceSection(language: language)
            return bodyAnswer.isEmpty ? sources : bodyAnswer + "\n\n" + sources
        }

        let uniqueURLs = WebSourceFilter.uniqueSourceURLs(urls)
        let sources = sourceSection(for: uniqueURLs, language: language)
        guard !sources.isEmpty else { return bodyAnswer }
        return bodyAnswer.isEmpty ? sources : bodyAnswer + "\n\n" + sources
    }

    public static func validateGroundedWebAnswer(
        _ answer: String,
        toolName: String,
        toolResultDetail: String,
        language: PromptLanguage = .zhHans,
        now: Date = Date()
    ) -> WebAnswerValidationResult {
        let sections = splitWebAnswerSections(answer)
        let body = sections.body
        let sources = sections.sources ?? ""
        let expectedURLs = WebSourceFilter.sourceURLs(fromToolResultDetail: toolResultDetail, now: now)
            .filter { !WebSourceFilter.isLowValueSourceURL($0) }
        var issues: [String] = []
        let bodyLines = body
            .components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        if bodyLines.first.map(isSummarySectionHeading) != true {
            issues.append(language.pick("缺少独立的“总结”段。", "Missing separate Summary section.", "独立した「まとめ」セクションがありません。"))
        }
        let bodyWithoutHeading = strippingLeadingSummaryHeading(body)
        if bodyWithoutHeading.trimmingCharacters(in: .whitespacesAndNewlines).count < 10 {
            issues.append(language.pick("总结正文为空或过短。", "Summary body is empty or too short.", "要約本文が空か、短すぎます。"))
        }
        if webAnswerLooksUnstructured(body) {
            issues.append(language.pick("总结正文是单段长文，缺少可扫描结构。", "Summary body is one long paragraph and lacks scannable structure.", "要約本文が一段落の長文で、ざっと読める構造がありません。"))
        }
        if webAnswerContainsPlaceholder(answer) {
            issues.append(language.pick("回答包含占位符或模板文本。", "Answer contains placeholder or template text.", "回答にプレースホルダーやテンプレートのテキストが含まれています。"))
        }
        if groundedAnswerLanguageMismatch(body, language: language) {
            issues.append(language.pick(
                "回答语言与当前会话语言不一致。",
                "Answer language does not match the current conversation language.",
                "回答の言語が現在の会話の言語と一致していません。"
            ))
        }
        if !expectedURLs.isEmpty {
            if sections.sources == nil {
                issues.append(language.pick("缺少独立的“引用网址”段。", "Missing separate Sources section.", "独立した「出典」セクションがありません。"))
            } else if markdownLinkCount(in: sources) == 0 {
                issues.append(language.pick("引用网址段没有 Markdown 可点击链接。", "Sources section has no clickable Markdown links.", "出典セクションにクリックできる Markdown リンクがありません。"))
            }
        }
        if !WebSourceFilter.sourceURLs(fromAnswerText: body).isEmpty {
            issues.append(language.pick("总结正文仍混入 URL 或来源链接。", "Summary body still contains URLs or source links.", "要約本文にまだ URL や出典リンクが混ざっています。"))
        }
        if bodyContainsInlineSourceMarker(body) {
            issues.append(language.pick("总结正文仍混入来源括号或来源标记。", "Summary body still contains inline source markers.", "要約本文にまだ出典の括弧や出典の表記が混ざっています。"))
        }
        if webAnswerUsesLowRelevanceEvidence(body, toolResultDetail: toolResultDetail, now: now) {
            issues.append(language.pick("总结正文使用了低相关搜索结果。", "Summary body uses low-relevance search results.", "要約本文で関連性の低い検索結果を使っています。"))
        }

        let hasUsableEvidence = webToolDetailHasUsableEvidence(toolResultDetail)
        let insufficientAnswer = webAnswerLooksInsufficient(body)
        if hasUsableEvidence && insufficientAnswer {
            issues.append(language.pick("工具结果已有可用证据，但回答仍说证据不足。", "Tool result has usable evidence, but the answer still claims insufficient evidence.", "ツールの結果には利用できる根拠があるのに、回答ではまだ根拠が不十分だと述べています。"))
        }

        return WebAnswerValidationResult(
            issues: issues,
            shouldTryAlternativeFetch: toolName == "web-fetch" && insufficientAnswer
        )
    }

    public static func webAnswerLooksUnstructured(_ body: String) -> Bool {
        let stripped = strippingLeadingSummaryHeading(body)
        let lines = stripped
            .components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard lines.count == 1, let onlyLine = lines.first else {
            return false
        }
        guard !onlyLine.hasPrefix("- "),
              !onlyLine.hasPrefix("* "),
              !onlyLine.hasPrefix("1."),
              !onlyLine.contains("|") else {
            return false
        }
        let sentenceCount = regexMatchCount(pattern: #"[。！？.!?]"#, in: onlyLine)
        return onlyLine.count > 120 || sentenceCount >= 3
    }

    /// 剥离回答正文首行（及连续重复首行）自动注入或模型自带的“总结 / Summary / まとめ”标题（含加粗/括号与同行冒号前缀），
    /// 防止标题自身的字符（如日文平假名 `"まとめ"` / `"**まとめ**："` / `"【まとめ】"`）污染正文字数或目标语言一致性校验。
    public static func strippingLeadingSummaryHeading(_ body: String) -> String {
        var lines = body.components(separatedBy: "\n")
        while true {
            while let first = lines.first,
                  first.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                lines.removeFirst()
            }
            guard let first = lines.first else {
                return ""
            }
            let trimmedFirst = first.trimmingCharacters(in: .whitespacesAndNewlines)
            guard isSummarySectionHeading(trimmedFirst) else {
                break
            }

            lines.removeFirst()
            if let regex = summaryHeadingPrefixRegex {
                let nsFirst = trimmedFirst as NSString
                let fullRange = NSRange(location: 0, length: nsFirst.length)
                if let match = regex.firstMatch(in: trimmedFirst, range: fullRange),
                   match.range.length > 0 {
                    let remainder = nsFirst.substring(from: match.range.upperBound)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if !remainder.isEmpty, remainder.count < trimmedFirst.count {
                        lines.insert(remainder, at: 0)
                    }
                }
            }
        }
        return lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public static func groundedAnswerLanguageMismatch(
        _ body: String,
        language: PromptLanguage
    ) -> Bool {
        let strippedBody = strippingLeadingSummaryHeading(body)
        let cleaned = strippedBody
            .replacingOccurrences(of: #"https?://\S+"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"`[^`]+`"#, with: " ", options: .regularExpression)
        let cjkCount = cleaned.unicodeScalars.filter { scalar in
            (0x4E00...0x9FFF).contains(Int(scalar.value))
        }.count
        let kanaCount = cleaned.unicodeScalars.filter { scalar in
            let v = Int(scalar.value)
            return (0x3040...0x309F).contains(v) || (0x30A0...0x30FF).contains(v) || (0xFF66...0xFF9F).contains(v)
        }.count

        if language.isChinese {
            return cjkCount < 6
        }

        if language.isJapanese {
            if kanaCount < 2 || (kanaCount + cjkCount) < 6 {
                return true
            }
            if cjkCount >= 20 && kanaCount * 10 < cjkCount {
                return true
            }
            return false
        }

        let latinWords = regexMatchCount(pattern: #"\b[A-Za-z][A-Za-z'-]{2,}\b"#, in: cleaned)
        let cjkLimit = max(12, cleaned.count / 20)
        return latinWords < 5 || (cjkCount + kanaCount) > cjkLimit
    }

    public static func webAnswerContainsPlaceholder(_ answer: String) -> Bool {
        let lower = answer.lowercased()
        let fragments = [
            "[此处",
            "应根据工具返回",
            "待补充",
            "占位",
            "placeholder",
            "todo",
            "to be filled",
            "[ここに",
            "［ここに",
            "ツールの結果に基づ",
            "ツールが返した",
            "追記予定",
            "後で追加",
            "未記入",
            "要記入",
            "プレースホルダー",
            "プレースホルダ",
            "ダミーテキスト"
        ]
        return fragments.contains { lower.contains($0.lowercased()) }
    }

    public static func bodyContainsInlineSourceMarker(_ body: String) -> Bool {
        body.range(
            of: #"(来源|來源|Source|Sources|出典|参照元|ソース|情報源)\s*[:：]"#,
            options: [.regularExpression, .caseInsensitive]
        ) != nil
    }

    public static func markdownLinkCount(in text: String) -> Int {
        regexMatchCount(pattern: #"\[[^\]\n]{1,160}\]\(https?://[^\s)]+\)"#, in: text)
    }

    public static func webToolDetailHasUsableEvidence(_ detail: String) -> Bool {
        guard let data = detail.data(using: .utf8),
              let payload = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return false
        }
        if payload["answerability"] as? String == "direct" {
            return true
        }
        if payload["direct_evidence_sufficient"] as? Bool == true {
            return true
        }
        if let evidencePack = payload["evidence_pack"] as? [String: Any] {
            if evidencePack["sufficiency"] as? String == "sufficient" {
                return true
            }
            if let count = evidencePack["chunk_count"] as? Int, count >= 2 {
                return true
            }
            if let chunks = evidencePack["chunks"] as? [[String: Any]], chunks.count >= 2 {
                return true
            }
        }
        if payload["success"] as? Bool == true,
           payload["has_concrete_data"] as? Bool == true {
            let content = ((payload["content"] as? String) ?? (payload["result"] as? String) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return content.count >= 80
        }
        return false
    }

    public static func webAnswerLooksInsufficient(_ answer: String) -> Bool {
        let fragments = [
            "无法直接回答", "不能直接回答", "无法提供", "不能提供",
            "无法获取", "不能获取", "无法确定", "无法给出", "无法得出",
            "没有足够可", "没有提供", "没有包含", "没有找到",
            "没有返回明确", "没有返回足够", "页面中没有", "网页中没有",
            "不包含", "未包含", "未找到",
            "not enough", "insufficient", "not found",
            "cannot directly answer", "can't directly answer",
            "unable to provide", "cannot provide", "unable to get",
            "unable to find", "could not determine",
            "does not provide", "doesn't provide",
            "does not specify", "doesn't specify",
            "does not contain", "doesn't contain",
            "webpage fetch failed", "resource could not be loaded",
            "直接回答できません", "回答できません", "提供できません",
            "確認できません", "特定できません", "判断できません", "取得できません",
            "見つかりませんでした", "見当たりません", "含まれていません", "記載されていません",
            "十分な情報がありませ", "根拠が不十分", "情報が不足"
        ]
        let normalized = answer.lowercased()
        return fragments.contains { normalized.contains($0.lowercased()) }
    }

    public static func webAnswerUsesLowRelevanceEvidence(
        _ body: String,
        toolResultDetail: String,
        now: Date = Date()
    ) -> Bool {
        let normalizedBody = normalizedEvidenceMatchText(body)
        guard !normalizedBody.isEmpty,
              let data = toolResultDetail.data(using: .utf8),
              let payload = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let results = payload["results"] as? [[String: Any]] else {
            return false
        }

        let recencyWindow = WebFreshness.window(named: payload["recency_window"] as? String)
        for result in results where !WebSourceFilter.isUsableSourceResult(result, window: recencyWindow, now: now) {
            for fragment in lowRelevanceEvidenceFragments(result) {
                if normalizedBody.contains(fragment) {
                    return true
                }
            }
        }
        return false
    }

    private static func lowRelevanceEvidenceFragments(_ result: [String: Any]) -> [String] {
        var fragments: [String] = []

        let fields = [
            result["title"] as? String,
            result["host"] as? String
        ].compactMap { $0 }
        for field in fields {
            let normalized = normalizedEvidenceMatchText(field)
            if normalized.count >= 4 {
                fragments.append(normalized)
            }
        }

        let snippet = (result["snippet"] as? String) ?? ""
        let segments = snippet.components(separatedBy: CharacterSet(charactersIn: "。！？；;，,、\n\r\t -"))
        for segment in segments {
            let normalized = normalizedEvidenceMatchText(segment)
            guard normalized.count >= 8 else { continue }
            let maxLength = min(24, normalized.count)
            let end = normalized.index(normalized.startIndex, offsetBy: maxLength)
            fragments.append(String(normalized[..<end]))
        }

        var seen = Set<String>()
        return fragments.filter { seen.insert($0).inserted }
    }

    private static func normalizedEvidenceMatchText(_ text: String) -> String {
        text
            .lowercased()
            .replacingOccurrences(of: #"https?://\S+"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"\s+"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func regexMatchCount(pattern: String, in text: String) -> Int {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return 0
        }
        return regex.numberOfMatches(
            in: text,
            range: NSRange(location: 0, length: (text as NSString).length)
        )
    }
}
