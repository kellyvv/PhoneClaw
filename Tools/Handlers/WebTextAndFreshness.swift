import Foundation
import PhoneClawCore

extension WebTools {
    static func stripHTML(_ html: String) -> String {
        let noTags = html.replacingOccurrences(of: #"(?is)<[^>]+>"#, with: " ", options: .regularExpression)
        return normalizeWhitespace(htmlDecode(noTags))
    }


    static func queryNeedsFreshness(_ query: String) -> Bool {
        let lower = query.lowercased()
        let markers = [
            "今天", "今日", "现在", "当前", "实时", "最近", "最新", "刚刚", "本周", "本月",
            "today", "now", "current", "latest", "recent", "this week", "this month"
        ]
        return markers.contains { lower.contains($0) }
    }

    static func htmlDecode(_ text: String) -> String {
        var decoded = text
        if let regex = try? NSRegularExpression(pattern: #"&#(x?[0-9A-Fa-f]+);"#) {
            let matches = regex.matches(in: decoded, range: NSRange(decoded.startIndex..., in: decoded))
            for match in matches.reversed() {
                guard let fullRange = Range(match.range(at: 0), in: decoded),
                      let valueRange = Range(match.range(at: 1), in: decoded) else {
                    continue
                }
                let raw = String(decoded[valueRange])
                let radix = raw.lowercased().hasPrefix("x") ? 16 : 10
                let numberText = radix == 16 ? String(raw.dropFirst()) : raw
                guard let value = UInt32(numberText, radix: radix),
                      let scalar = UnicodeScalar(value) else {
                    continue
                }
                decoded.replaceSubrange(fullRange, with: String(Character(scalar)))
            }
        }

        // Decode non-&amp; entities before &amp; in deterministic order so escaped
        // entities like "&amp;lt;" or "&amp;#65;" are never double-decoded.
        let named: [(entity: String, value: String)] = [
            ("&lt;", "<"),
            ("&gt;", ">"),
            ("&quot;", "\""),
            ("&apos;", "'"),
            ("&nbsp;", " "),
            ("&amp;", "&")
        ]
        for (entity, value) in named {
            decoded = decoded.replacingOccurrences(of: entity, with: value)
        }
        return decoded
    }


    /// Human-readable date + relative age, e.g. "2026-06-06 (今天)" / "2026-06-05 (1天前)".
    /// Lets the model state when each item was published instead of guessing.
    static func freshnessAnnotation(_ date: Date, now: Date) -> String {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        formatter.dateFormat = "yyyy-MM-dd"
        let iso = formatter.string(from: date)
        let days = Int((now.timeIntervalSince(date) / 86_400).rounded())
        let rel: String
        if days <= 0 {
            rel = tr("今天", "today", "今日")
        } else if days == 1 {
            rel = tr("1天前", "1 day ago", "1日前")
        } else {
            rel = tr("\(days)天前", "\(days) days ago", "\(days)日前")
        }
        return "\(iso) (\(rel))"
    }

    /// Retrieval-side guidance about recency. It tells the model to lead with the
    /// freshest evidence and — crucially — to be honest (not refuse) when nothing
    /// strictly inside the requested window was found. Empty for non-temporal queries.
    static func freshnessGuidanceText(window: WebFreshness.Window, freshestAgeDays: Int?) -> String {
        guard window != .none else { return "" }
        if let days = freshestAgeDays, days <= toleranceDays(for: window) {
            return tr(
                "这是时效性问题。回答时先给最新的相关条目，并标注其发布时间，按时间从新到旧组织。",
                "This is a time-sensitive question. Lead with the freshest relevant items, state each item's publish date, and organize newest-first.",
                "これは時効性のある質問です。まず最新の関連項目から提示し、それぞれの公開日時を明記して新しい順に整理してください。"
            )
        }
        return tr(
            "这是时效性问题，但没有检索到严格落在时间窗口内的结果。请如实说明“没有找到更新的，以下是检索到的最新内容（注明发布时间）”，然后照常给出最新的相关条目并标注日期——不要拒答，也不要谎称是当天内容。",
            "This is a time-sensitive question, but nothing strictly inside the requested window was found. Say plainly \"nothing more recent was found; here is the latest available (with its publish date)\", then still give the freshest relevant items with their dates — do not refuse, and do not claim stale items are same-day.",
            "これは時効性のある質問ですが、指定された期間内に厳密に収まる結果は見つかりませんでした。「より新しい情報は見つかりませんでした。以下は取得できた最新の内容です（公開日時を明記）」と正直に伝えた上で、最も新しい関連項目を日付付きで提示してください。回答を拒否したり、古い情報を当日の内容と偽ったりしないでください。"
        )
    }

    /// Soft window tolerance (days) used only to decide answer *wording*
    /// (lead-with-freshest vs honest-hedge). It never gates whether we answer.
    static func toleranceDays(for window: WebFreshness.Window) -> Int {
        switch window {
        case .day: return 2
        case .week: return 9
        case .month: return 40
        case .none: return Int.max
        }
    }


    // MARK: - Utilities

    static func stringArgument(_ value: Any?) -> String {
        (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    static func stringArrayArgument(_ value: Any?) -> [String] {
        if let array = value as? [String] {
            return array.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        }
        if let array = value as? [Any] {
            return array.compactMap { $0 as? String }
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        }
        if let string = value as? String {
            let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return [] }
            if let data = trimmed.data(using: .utf8),
               let array = try? JSONSerialization.jsonObject(with: data) as? [String] {
                return array.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
            }
            return trimmed
                .components(separatedBy: "\n")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        }
        return []
    }

    static func clampedInt(_ value: Any?, defaultValue: Int, minValue: Int, maxValue: Int) -> Int {
        if value is Bool {
            return min(max(defaultValue, minValue), maxValue)
        }
        if let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() {
            return min(max(defaultValue, minValue), maxValue)
        }
        let raw: Int
        if let intValue = value as? Int {
            raw = intValue
        } else if let doubleValue = value as? Double {
            if doubleValue.isNaN {
                raw = defaultValue
            } else if doubleValue <= Double(minValue) {
                raw = minValue
            } else if doubleValue >= Double(maxValue) {
                raw = maxValue
            } else {
                raw = Int(doubleValue)
            }
        } else if let stringValue = value as? String, let intValue = Int(stringValue.trimmingCharacters(in: .whitespacesAndNewlines)) {
            raw = intValue
        } else {
            raw = defaultValue
        }
        return min(max(raw, minValue), maxValue)
    }

    static func normalizeSearchResultURL(_ rawHref: String) -> String? {
        var href = htmlDecode(rawHref).trimmingCharacters(in: .whitespacesAndNewlines)
        if href.hasPrefix("//") {
            href = "https:" + href
        } else if href.hasPrefix("/") {
            href = "https://duckduckgo.com" + href
        }

        guard let url = URL(string: href) else { return nil }
        let host = (url.host ?? "").lowercased()
        if (host == "duckduckgo.com" || host.hasSuffix(".duckduckgo.com")),
           let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
           let unwrapped = components.queryItems?.first(where: { $0.name == "uddg" })?.value?.trimmingCharacters(in: .whitespacesAndNewlines),
           !unwrapped.isEmpty {
            guard let unwrappedURL = URL(string: unwrapped),
                  ["http", "https"].contains((unwrappedURL.scheme ?? "").lowercased()) else {
                return nil
            }
            return unwrappedURL.absoluteString
        }

        guard ["http", "https"].contains((url.scheme ?? "").lowercased()) else { return nil }
        return url.absoluteString
    }

    static func httpsUpgradedURLIfNeeded(_ url: URL) -> URL {
        guard (url.scheme ?? "").lowercased() == "http",
              var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return url
        }
        components.scheme = "https"
        return components.url ?? url
    }

    static func hostName(from rawURL: String) -> String {
        guard let url = URL(string: rawURL),
              let host = url.host else {
            return ""
        }
        return host
    }

    static func isHomepageLikeURL(_ rawURL: String) -> Bool {
        guard let url = URL(string: rawURL) else { return false }
        let components = url.path
            .split(separator: "/")
            .filter { !$0.isEmpty }
        return components.count <= 1
    }

    static func hasConcreteDataSignal(_ text: String) -> Bool {
        let patterns = [
            #"(?i)\d+(?:\.\d+)?\s?(?:℃|°c|°f|%|元|美元|人民币|港元|克|公斤|千克|盎司|g\b|kg\b|oz\b|usd\b|cny\b|hkd\b|km\b|公里|m/s\b|mm\b|hpa\b|kwh\b)"#,
            #"[$¥]\s?\d+(?:\.\d+)?"#,
            #"\d{1,4}\s?[/~-]\s?\d{1,4}\s?(?:℃|°c|°f|元|美元|usd|cny|hkd)"#,
            #"\d{4}[-/年]\d{1,2}[-/月]\d{1,2}日?"#,
            #"\d{1,2}月\d{1,2}日"#,
            #"(?i)\b(?:jan|feb|mar|apr|may|jun|jul|aug|sep|oct|nov|dec)[a-z]*\.?\s+\d{1,2},?\s+\d{4}\b"#
        ]
        return patterns.contains { pattern in
            text.range(of: pattern, options: .regularExpression) != nil
        }
    }

    static func looksLikeBoilerplatePage(_ text: String) -> Bool {
        let lower = text.lowercased()
        let markers = [
            "please try another search",
            "popular searches",
            "get 50% off",
            "free sign up",
            "sign in free sign up",
            "open in app",
            "enable javascript",
            "please enable javascript",
            "access denied",
            "captcha",
            "temporarily unavailable",
            "oops, something went wrong",
            "something went wrong",
            "advertisement advertisement advertisement",
            "loading score",
            "載入比分中",
            "加载比分中",
            "載入中",
            "加载中",
            "著作權所有",
            "服務條款",
            "服务条款",
            "會員中心",
            "会员中心"
        ]
        if markers.contains(where: { lower.contains($0) }) {
            return true
        }

        let words = lower
            .split { !$0.isLetter && !$0.isNumber }
            .map(String.init)
        guard words.count >= 80 else { return false }
        let uniqueRatio = Double(Set(words).count) / Double(words.count)
        let navigationSeparators = text.filter { $0 == "|" || $0 == "｜" }.count
        return uniqueRatio < 0.18 || navigationSeparators >= 18
    }


    static func searchResultRecencyBoost(
        _ result: SearchResult,
        window: WebFreshness.Window,
        now: Date = Date()
    ) -> Double {
        WebFreshness.recencyBoost(
            publishedAt: result.publishedAt ?? "\(result.title)\n\(result.snippet)",
            now: now,
            window: window,
            maxBoost: 100
        )
    }

    static func freshnessFilteredSearchResults(
        _ results: [SearchResult],
        window: WebFreshness.Window,
        now: Date
    ) -> [SearchResult] {
        guard window != .none else { return results }
        return results.filter { searchResultFreshEnough($0, window: window, now: now) }
    }

    static func hasEnoughFreshResults(
        _ results: [SearchResult],
        maxResults: Int,
        window: WebFreshness.Window,
        now: Date = Date()
    ) -> Bool {
        let unique = uniqueResults(results)
        let fresh = freshnessFilteredSearchResults(unique, window: window, now: now)
        return fresh.count >= maxResults
    }

    static func searchResultFreshEnough(
        _ result: SearchResult,
        window: WebFreshness.Window,
        now: Date
    ) -> Bool {
        guard window != .none else { return true }
        // Do not discard undated snippets here: DuckDuckGo's day-filtered HTML
        // often omits dates even when the result is fresh. Dated stale results
        // are the dangerous case we can prove. Check both the provider timestamp
        // and source-visible dates from URL/title/snippet: RSS feeds can surface
        // old news with a fresh feed pubDate, while the article URL still carries
        // the real publication date.
        let providerDate = WebFreshness.parsePublishedDate(result.publishedAt, now: now)
        guard WebFreshness.isWithinWindow(date: providerDate, window: window, now: now) else {
            return false
        }
        let sourceDate = searchResultSourceDate(result, now: now)
        guard WebFreshness.isWithinWindow(date: sourceDate, window: window, now: now) else {
            return false
        }
        return true
    }

    static func searchResultSourceDate(_ result: SearchResult, now: Date) -> Date? {
        WebFreshness.parsePublishedDate("\(result.url)\n\(result.title)\n\(result.snippet)", now: now)
    }


    static func normalizeWhitespace(_ text: String) -> String {
        text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .replacingOccurrences(of: #"[ \t\f\x0B]+"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"\n\s*\n\s*\n+"#, with: "\n\n", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func clippedText(_ text: String, maxCharacters: Int) -> (text: String, truncated: Bool) {
        guard maxCharacters > 0 else {
            return ("", !text.isEmpty)
        }
        guard text.count > maxCharacters else {
            return (text, false)
        }
        let end = text.index(text.startIndex, offsetBy: maxCharacters)
        return (String(text[..<end]).trimmingCharacters(in: .whitespacesAndNewlines), true)
    }

    static func acceptLanguageHeader() -> String {
        if LanguageService.shared.current.isJapanese {
            return "ja-JP,ja;q=0.9,en;q=0.8"
        }
        return LanguageService.shared.current.isChinese
            ? "zh-CN,zh;q=0.9,en;q=0.8"
            : "en-US,en;q=0.9"
    }

    static func normalizedSearchQuery(_ query: String) -> String {
        var value = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let commandPatterns = [
            #"(?i)\bsearch\s+the\s+(web|internet)\s*(?:for\s*:?|:\s*)?\s*"#,
            #"(?i)\bsearch\s+(?:online\s+)?(?:for\s*:?|:\s*)\s*"#,
            #"(?i)\blook\s+up\s+"#,
            #"(?i)\bfind\s+(online\s+)?"#
        ]
        for pattern in commandPatterns {
            value = value.replacingOccurrences(of: pattern, with: "", options: .regularExpression)
        }

        value = normalizeWhitespace(value)
        return value.isEmpty ? query : value
    }

    static func regexMatches(
        pattern: String,
        in text: String,
        options: NSRegularExpression.Options = []
    ) -> [NSTextCheckingResult] {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: options) else {
            return []
        }
        return regex.matches(in: text, range: NSRange(text.startIndex..., in: text))
    }

    static func firstCapture(pattern: String, in text: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators]),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              match.numberOfRanges > 1 else {
            return nil
        }
        return capture(1, from: match, in: text)
    }

    static func capture(_ index: Int, from match: NSTextCheckingResult, in text: String) -> String? {
        guard match.numberOfRanges > index,
              let range = Range(match.range(at: index), in: text) else {
            return nil
        }
        return String(text[range])
    }

    static func substring(_ text: String, nsRange: NSRange) -> String {
        guard nsRange.location >= 0,
              nsRange.length >= 0,
              NSMaxRange(nsRange) <= text.utf16.count,
              let range = Range(nsRange, in: text) else {
            return ""
        }
        return String(text[range])
    }
}
