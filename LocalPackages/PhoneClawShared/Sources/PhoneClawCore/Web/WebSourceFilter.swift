import Foundation

// MARK: - 联网搜索来源过滤与 URL 提取（纯跨平台逻辑）

public enum WebSourceFilter {

    public static func isUsableSourceResult(
        _ result: [String: Any],
        window: WebFreshness.Window,
        now: Date = Date()
    ) -> Bool {
        if result["query_relevant"] as? Bool == false { return false }
        if result["confidence"] as? String == "low" { return false }
        if result["is_homepage_like"] as? Bool == true { return false }
        if !sourceItemFreshEnough(result, window: window, now: now) { return false }
        return true
    }

    public static func sourceItemFreshEnough(
        _ item: [String: Any],
        window: WebFreshness.Window,
        now: Date = Date()
    ) -> Bool {
        guard window != .none else { return true }
        if let maxAgeDays = window.maxAcceptableAgeDays,
           let ageDays = item["age_days"] as? Int {
            return ageDays <= maxAgeDays
        }

        let rawDate = item["published_at"] as? String
        let sourceText = [
            item["title"] as? String,
            item["snippet"] as? String,
            item["text"] as? String,
            item["url"] as? String
        ]
        .compactMap { $0 }
        .joined(separator: "\n")
        let providerDate = WebFreshness.parsePublishedDate(rawDate, now: now)
        guard WebFreshness.isWithinWindow(date: providerDate, window: window, now: now) else {
            return false
        }
        let sourceDate = WebFreshness.parsePublishedDate(sourceText, now: now)
        guard WebFreshness.isWithinWindow(date: sourceDate, window: window, now: now) else {
            return false
        }
        return true
    }

    public static func sourcePriority(_ result: [String: Any]) -> Int {
        if result["query_relevant"] as? Bool == false { return 10 }
        if result["directly_usable"] as? Bool == true { return 0 }
        if result["needs_fetch"] as? Bool == false { return 1 }
        if result["confidence"] as? String == "low" { return 3 }
        return 2
    }

    public static func sourceURLs(
        fromToolResultDetail detail: String,
        now: Date = Date()
    ) -> [String] {
        guard let data = detail.data(using: .utf8),
              let payload = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return []
        }

        var urls: [String] = []
        if let url = payload["url"] as? String, !url.isEmpty {
            urls.append(url)
        }

        let answerability = payload["answerability"] as? String
        let recencyWindow = WebFreshness.window(named: payload["recency_window"] as? String)
        if let evidencePack = payload["evidence_pack"] as? [String: Any],
           let chunks = evidencePack["chunks"] as? [[String: Any]] {
            let sortedChunks = chunks.sorted { lhs, rhs in
                let lhsScore = lhs["score"] as? Double ?? 0
                let rhsScore = rhs["score"] as? Double ?? 0
                if lhsScore != rhsScore { return lhsScore > rhsScore }
                return ((lhs["source_rank"] as? Int) ?? Int.max) < ((rhs["source_rank"] as? Int) ?? Int.max)
            }
            for chunk in sortedChunks {
                guard sourceItemFreshEnough(chunk, window: recencyWindow, now: now) else { continue }
                if let url = chunk["url"] as? String, !url.isEmpty {
                    urls.append(url)
                }
            }
        }

        guard answerability != "insufficient" else {
            return uniqueSourceURLs(urls)
        }

        if let results = payload["results"] as? [[String: Any]] {
            let sortedResults = results.sorted { lhs, rhs in
                let lhsRank = sourcePriority(lhs)
                let rhsRank = sourcePriority(rhs)
                if lhsRank != rhsRank { return lhsRank < rhsRank }
                return ((lhs["rank"] as? Int) ?? Int.max) < ((rhs["rank"] as? Int) ?? Int.max)
            }
            for result in sortedResults {
                guard isUsableSourceResult(result, window: recencyWindow, now: now) else { continue }
                if let url = result["url"] as? String, !url.isEmpty {
                    urls.append(url)
                }
            }
        }

        return uniqueSourceURLs(urls)
    }

    public static func sourceURLs(fromAnswerText answer: String) -> [String] {
        let sourcePatterns = [
            #"\]\((https?://[^\s)]+)\)"#,
            #"(https?://[^\s\]\)）>，。；;、]+)"#,
            #"(?:来源|Source)\s*[:：]\s*((?:https?://|www\.)[A-Za-z0-9._~:/?#\[\]@!$&'()*+,;=%-]+)"#,
            #"(?:来源|Source)\s*[:：]\s*([A-Za-z0-9.-]+\.[A-Za-z]{2,}(?:/[^\s）),，。；;]*)?)"#,
            #"(?<![@/:])\b((?:www\.)[A-Za-z0-9.-]+\.[A-Za-z]{2,}(?:/[^\s\]\)）>，。；;、]*)?)"#
        ]
        var urls: [String] = []
        let nsAnswer = answer as NSString
        for pattern in sourcePatterns {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
                continue
            }
            let matches = regex.matches(
                in: answer,
                range: NSRange(location: 0, length: nsAnswer.length)
            )
            for match in matches where match.numberOfRanges >= 2 {
                let raw = nsAnswer.substring(with: match.range(at: 1))
                urls.append(normalizedSourceURL(raw))
            }
        }
        return uniqueSourceURLs(urls)
    }

    public static func uniqueSourceURLs(_ urls: [String]) -> [String] {
        var seen = Set<String>()
        return urls.filter { rawURL in
            let url = normalizedSourceURL(rawURL)
            guard !url.isEmpty else { return false }
            let key = normalizedSourceKey(url)
            guard !seen.contains(key) else { return false }
            seen.insert(key)
            return true
        }.map(normalizedSourceURL)
    }

    public static func normalizedSourceURL(_ rawURL: String) -> String {
        var url = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let trailing = CharacterSet(charactersIn: "）).,，。；;、")
        url = url.trimmingCharacters(in: trailing)
        guard !url.isEmpty else { return "" }
        if url.hasPrefix("http://") || url.hasPrefix("https://") {
            return url
        }
        return "https://\(url)"
    }

    public static func normalizedSourceKey(_ rawURL: String) -> String {
        guard var components = URLComponents(string: rawURL.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            return rawURL.lowercased()
        }
        components.scheme = "https"
        components.query = nil
        components.fragment = nil
        return (components.url?.absoluteString ?? rawURL).lowercased()
    }

    public static func isLowValueSourceURL(_ rawURL: String) -> Bool {
        let normalized = normalizedSourceURL(rawURL).lowercased()
        return normalized == "https://example.com" || normalized == "http://example.com"
    }
}
