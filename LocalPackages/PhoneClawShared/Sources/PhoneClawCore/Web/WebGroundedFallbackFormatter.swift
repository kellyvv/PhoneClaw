import Foundation

// MARK: - 联网兜底结构化回复生成器（纯跨平台逻辑）

public enum WebGroundedFallbackFormatter {

    public static func format(
        toolResultSummary: String,
        toolResultDetail: String,
        language: PromptLanguage = .zhHans,
        now: Date = Date()
    ) -> String {
        let summaryText = bestEvidenceSnippet(fromToolResultDetail: toolResultDetail)
            ?? WebAnswerValidator.removeInlineWebLinks(
                WebAnswerValidator.removeExistingSourceSection(toolResultSummary)
            ).trimmingCharacters(in: .whitespacesAndNewlines)
        let clippedSummary = clippedPlainText(summaryText, maxCharacters: 420)
        let body: String
        if clippedSummary.isEmpty {
            body = language.pick(
                "- 结果：这次工具返回了可检查的来源，但没有稳定生成自然语言结论。\n- 建议：请优先打开下方来源核对最新信息。",
                "- Result: The tool returned checkable sources, but a natural-language conclusion was not generated reliably.\n- Recommendation: Verify the latest information from the sources below.",
                "- 結果: 今回のツールは確認可能なソースを返しましたが、自然な文章での結論を安定して生成できませんでした。\n- 推奨: まず下記のソースを開いて最新情報を確認してください。"
            )
        } else {
            switch language {
            case .zhHans:
                body = "- 结论：我找到了可用的搜索证据。\n- 关键证据：\(clippedSummary)"
            case .ja:
                body = "- 結論: 利用できる検索の根拠が見つかりました。\n- 主な根拠: \(clippedSummary)"
            case .en:
                body = "- Conclusion: I found usable search evidence.\n- Key evidence: \(clippedSummary)"
            }
        }

        return WebAnswerValidator.appendSourceCitation(
            to: body,
            toolResultDetail: toolResultDetail,
            language: language,
            now: now
        )
    }

    public static func bestEvidenceSnippet(fromToolResultDetail detail: String) -> String? {
        guard let data = detail.data(using: .utf8),
              let payload = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let evidencePack = payload["evidence_pack"] as? [String: Any],
              let chunks = evidencePack["chunks"] as? [[String: Any]] else {
            return nil
        }

        let sortedChunks = chunks.sorted { lhs, rhs in
            let lhsScore = lhs["score"] as? Double ?? 0
            let rhsScore = rhs["score"] as? Double ?? 0
            if lhsScore != rhsScore { return lhsScore > rhsScore }
            return ((lhs["source_rank"] as? Int) ?? Int.max) < ((rhs["source_rank"] as? Int) ?? Int.max)
        }
        return sortedChunks
            .compactMap { $0["text"] as? String }
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty }
    }

    public static func clippedPlainText(_ text: String, maxCharacters: Int) -> String {
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard normalized.count > maxCharacters else { return normalized }
        let end = normalized.index(normalized.startIndex, offsetBy: maxCharacters)
        return String(normalized[..<end]).trimmingCharacters(in: .whitespacesAndNewlines) + "..."
    }
}
