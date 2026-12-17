import Foundation

// MARK: - 联网搜索概念切分与相关性覆盖打分

public enum WebQueryConcepts {

    private static let stopPhrases: [String] = [
        "联网搜索", "上网搜索", "网页搜索", "搜索网页", "网上查", "网上搜", "上网查", "联网", "上网", "网上",
        "帮我", "请问", "查一下", "搜一下", "搜索", "查询", "一下",
        "今天", "今日", "现在", "当前", "最近", "最新", "多少", "如何", "怎么样", "怎样",
        "的是", "的吗", "是吗", "是", "吗", "呢", "么",
        "search the web", "search the internet", "search online", "online search", "web search",
        "the", "and", "for", "with", "to", "from", "what", "whats", "what's", "today", "current", "latest",
        "search", "look", "lookup", "find", "are", "is", "was", "were", "about", "please"
    ]

    public static func significantConcepts(for query: String) -> [[String]] {
        var normalized = query.lowercased()
        for phrase in stopPhrases {
            normalized = normalized.replacingOccurrences(of: phrase, with: " ")
        }

        var concepts: [[String]] = []
        if let regex = try? NSRegularExpression(pattern: #"[\p{Han}]{2,}"#) {
            let nsRange = NSRange(normalized.startIndex..., in: normalized)
            for match in regex.matches(in: normalized, range: nsRange) {
                guard let range = Range(match.range, in: normalized) else { continue }
                let chunk = String(normalized[range])
                var alternatives = [chunk]
                let chars = Array(chunk)
                if chars.count > 2 {
                    alternatives.append(String(chars.prefix(2)))
                    alternatives.append(String(chars.suffix(2)))
                    for index in 0..<(chars.count - 1) {
                        alternatives.append(String(chars[index...(index + 1)]))
                    }
                }
                concepts.append(uniqueTerms(alternatives))
            }
        }

        let latinTokens = normalized
            .split { !$0.isLetter && !$0.isNumber }
            .map(String.init)
            .filter { $0.count >= 2 }
            .filter { !isAllHan($0) }
        concepts.append(contentsOf: latinTokens.map { [$0] })

        var seen = Set<String>()
        return concepts.compactMap { alternatives in
            let cleaned = uniqueTerms(alternatives).filter { $0.count >= 2 }
            guard !cleaned.isEmpty else { return nil }
            let key = cleaned.joined(separator: "|")
            guard !seen.contains(key) else { return nil }
            seen.insert(key)
            return cleaned
        }
    }

    public static func relevanceCoverage(_ content: String, concepts: [[String]]) -> Int {
        let lowercased = content.lowercased()
        return concepts.reduce(into: 0) { count, alternatives in
            if alternatives.contains(where: { lowercased.contains($0.lowercased()) }) {
                count += 1
            }
        }
    }

    public static func contentMatchesConcepts(_ content: String, concepts: [[String]]) -> Bool {
        guard !concepts.isEmpty else { return true }
        let haystack = content.lowercased()
        var totalOccurrences = 0
        let matchCount = concepts.reduce(into: 0) { count, alternatives in
            var conceptOccurrences = 0
            for term in alternatives {
                let needle = term.lowercased()
                conceptOccurrences += haystack.components(separatedBy: needle).count - 1
            }
            if conceptOccurrences > 0 {
                count += 1
                totalOccurrences += conceptOccurrences
            }
        }
        let requiredMatches = concepts.count >= 2 ? 2 : 1
        return matchCount >= requiredMatches && totalOccurrences >= requiredMatches + 1
    }

    public static func uniqueTerms(_ terms: [String]) -> [String] {
        var seen = Set<String>()
        return terms.filter { term in
            guard !seen.contains(term) else { return false }
            seen.insert(term)
            return true
        }
    }

    private static func isAllHan(_ text: String) -> Bool {
        text.range(of: #"^[\p{Han}]+$"#, options: .regularExpression) != nil
    }
}
