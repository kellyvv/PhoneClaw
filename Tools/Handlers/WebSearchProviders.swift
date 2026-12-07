import Foundation
import PhoneClawCore

extension WebTools {
    // MARK: - Search Providers

    static func searchDuckDuckGo(query: String, maxResults: Int, window: WebFreshness.Window) async throws -> [SearchResult] {
        guard var components = URLComponents(string: "https://html.duckduckgo.com/html/") else {
            throw WebToolError.invalidURL
        }
        var items = [URLQueryItem(name: "q", value: query)]
        // Region/locale lock. Without kl, html.duckduckgo.com geolocates by exit IP
        // and returns region-mismatched, foreign-language pages (observed: Indonesian
        // / Vietnamese results for a 中文 "今天的 AI 新闻" query), and differently per
        // request — the main cause of "搜到的根本不是想要的内容" + run-to-run variance.
        // Derived from the conversation language, not IP.
        items.append(URLQueryItem(name: "kl", value: LanguageService.shared.current.duckDuckGoRegion))
        // Native recency filter: df=d/w/m restricts to the past day/week/month.
        // This asks the engine for fresh pages instead of trying (and failing) to
        // detect freshness after the fact with literal date-string matching.
        if let df = window.duckDuckGoFilter {
            items.append(URLQueryItem(name: "df", value: df))
        }
        components.queryItems = items
        guard let url = components.url else { throw WebToolError.invalidURL }

        let html = try await fetchText(url: url, accept: "text/html", timeout: 4)
        if html.contains("anomaly-modal") || html.contains("Unfortunately, bots use DuckDuckGo too") {
            throw WebToolError.blocked("DuckDuckGo")
        }

        var results = parseDuckDuckGoResultAnchors(html, maxResults: maxResults)
        if results.isEmpty {
            results = parseDuckDuckGoLiteAnchors(html, maxResults: maxResults)
        }
        return results
    }

    static func searchBingRSS(query: String, maxResults: Int, window: WebFreshness.Window) async throws -> [SearchResult] {
        guard var components = URLComponents(string: "https://www.bing.com/search") else {
            throw WebToolError.invalidURL
        }
        components.queryItems = [
            URLQueryItem(name: "format", value: "rss"),
            URLQueryItem(name: "setlang", value: LanguageService.shared.current.isJapanese ? "ja-JP" : (LanguageService.shared.current.isChinese ? "zh-CN" : "en-US")),
            URLQueryItem(name: "cc", value: LanguageService.shared.current.isJapanese ? "JP" : (LanguageService.shared.current.isChinese ? "CN" : "US")),
            URLQueryItem(name: "q", value: query)
        ]
        guard let url = components.url else { throw WebToolError.invalidURL }

        let data = try await fetchData(url: url, accept: "application/rss+xml, application/xml, text/xml")
        let parser = BingRSSParser(source: "bing-rss")
        let results = parser.parse(data: data)
        return Array(results.prefix(maxResults))
    }

    static func searchBingNewsRSS(query: String, maxResults: Int, window: WebFreshness.Window) async throws -> [SearchResult] {
        guard var components = URLComponents(string: "https://www.bing.com/news/search") else {
            throw WebToolError.invalidURL
        }
        components.queryItems = [
            URLQueryItem(name: "format", value: "rss"),
            URLQueryItem(name: "setlang", value: LanguageService.shared.current.isJapanese ? "ja-JP" : (LanguageService.shared.current.isChinese ? "zh-CN" : "en-US")),
            URLQueryItem(name: "cc", value: LanguageService.shared.current.isJapanese ? "JP" : (LanguageService.shared.current.isChinese ? "CN" : "US")),
            URLQueryItem(name: "q", value: query)
        ]
        guard let url = components.url else { throw WebToolError.invalidURL }

        let data = try await fetchData(url: url, accept: "application/rss+xml, application/xml, text/xml")
        let parser = BingRSSParser(source: "bing-news-rss")
        let results = parser.parse(data: data)
        return Array(results.prefix(maxResults))
    }

    // MARK: - Fetch

    static func fetchReadablePage(
        url: URL,
        maxCharacters: Int
    ) async throws -> (title: String, finalURL: String, content: String, truncated: Bool, publishedAt: String?) {
        let data = try await fetchData(url: url, accept: "text/html, text/plain, application/xhtml+xml")
        let limitedData = data.count > 2_000_000 ? Data(data.prefix(2_000_000)) : data
        let html = String(decoding: limitedData, as: UTF8.self)
        let title = extractTitle(from: html)
        let publishedAt = extractPublishedAt(from: html)
        let body = readableText(from: html)
        guard !body.isEmpty else { throw WebToolError.emptyResponse }

        let clipped = clippedText(body, maxCharacters: maxCharacters)
        return (
            title: title.isEmpty ? url.host ?? url.absoluteString : title,
            finalURL: url.absoluteString,
            content: clipped.text,
            truncated: clipped.truncated || data.count > limitedData.count,
            publishedAt: publishedAt
        )
    }

    /// Best-effort publish timestamp from page metadata: Open Graph article time,
    /// common `<meta name=date>` variants, schema.org `datePublished` (meta or
    /// JSON-LD), and `<time datetime>`. Returns the raw string for WebFreshness to
    /// parse; nil when the page exposes no machine-readable date.
    static func extractPublishedAt(from html: String) -> String? {
        let patterns = [
            #"<meta[^>]+(?:property|name|itemprop)=["'](?:article:published_time|article:modified_time|datePublished|date|pubdate|publishdate|publish-date|DC\.date\.issued|sailthru\.date)["'][^>]+content=["']([^"']+)["']"#,
            #"<meta[^>]+content=["']([^"']+)["'][^>]+(?:property|name|itemprop)=["'](?:article:published_time|datePublished|date|pubdate)["']"#,
            #"["']datePublished["']\s*:\s*["']([^"']+)["']"#,
            #"<time[^>]+datetime=["']([^"']+)["']"#
        ]
        for pattern in patterns {
            if let raw = firstCapture(pattern: pattern, in: html) {
                let value = htmlDecode(raw).trimmingCharacters(in: .whitespacesAndNewlines)
                if !value.isEmpty { return value }
            }
        }
        return nil
    }

    static func fetchData(url: URL, accept: String, timeout: TimeInterval = 10) async throws -> Data {
        var request = URLRequest(url: url)
        request.timeoutInterval = timeout
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue(accept, forHTTPHeaderField: "Accept")
        request.setValue(acceptLanguageHeader(), forHTTPHeaderField: "Accept-Language")
        request.setValue(
            "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1",
            forHTTPHeaderField: "User-Agent"
        )

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { return data }
        guard (200...299).contains(http.statusCode) else {
            throw WebToolError.httpStatus(http.statusCode)
        }
        return data
    }

    static func fetchText(url: URL, accept: String, timeout: TimeInterval = 10) async throws -> String {
        let data = try await fetchData(url: url, accept: accept, timeout: timeout)
        return String(decoding: data, as: UTF8.self)
    }

    // MARK: - Parsing

    static func parseDuckDuckGoResultAnchors(_ html: String, maxResults: Int) -> [SearchResult] {
        let matches = regexMatches(
            pattern: #"<a[^>]+class=["'][^"']*result__a[^"']*["'][^>]+href=["']([^"']+)["'][^>]*>(.*?)</a>"#,
            in: html,
            options: [.caseInsensitive, .dotMatchesLineSeparators]
        )
        return parseAnchorMatches(matches, html: html, source: "duckduckgo", maxResults: maxResults)
    }

    static func parseDuckDuckGoLiteAnchors(_ html: String, maxResults: Int) -> [SearchResult] {
        let matches = regexMatches(
            pattern: #"<a[^>]+href=["']([^"']+)["'][^>]*>(.*?)</a>"#,
            in: html,
            options: [.caseInsensitive, .dotMatchesLineSeparators]
        ).filter { match in
            guard let href = capture(1, from: match, in: html) else { return false }
            return href.contains("duckduckgo.com/l/?") || href.contains("/l/?uddg=")
        }
        return parseAnchorMatches(matches, html: html, source: "duckduckgo", maxResults: maxResults)
    }

    static func parseAnchorMatches(
        _ matches: [NSTextCheckingResult],
        html: String,
        source: String,
        maxResults: Int
    ) -> [SearchResult] {
        var results: [SearchResult] = []

        for (index, match) in matches.enumerated() {
            guard let rawHref = capture(1, from: match, in: html),
                  let titleHTML = capture(2, from: match, in: html),
                  let url = normalizeSearchResultURL(rawHref) else {
                continue
            }

            let title = stripHTML(titleHTML)
            guard !title.isEmpty else { continue }

            let matchEnd = NSMaxRange(match.range)
            let nextStart = index + 1 < matches.count
                ? matches[index + 1].range.location
                : min(html.utf16.count, match.range.location + 3000)
            let snippetHTML = substring(
                html,
                nsRange: NSRange(
                    location: matchEnd,
                    length: max(0, nextStart - matchEnd)
                )
            )
            let snippet = extractSnippet(from: snippetHTML)

            results.append(SearchResult(
                title: title,
                url: url,
                snippet: snippet,
                source: source,
                publishedAt: nil
            ))

            if results.count >= maxResults { break }
        }

        return uniqueResults(results)
    }

    static func extractSnippet(from html: String) -> String {
        let patterns = [
            #"<a[^>]+class=["'][^"']*result__snippet[^"']*["'][^>]*>(.*?)</a>"#,
            #"<div[^>]+class=["'][^"']*result__snippet[^"']*["'][^>]*>(.*?)</div>"#,
            #"<td[^>]+class=["'][^"']*result-snippet[^"']*["'][^>]*>(.*?)</td>"#,
            #"<span[^>]+class=["'][^"']*result__snippet[^"']*["'][^>]*>(.*?)</span>"#
        ]
        for pattern in patterns {
            if let raw = firstCapture(pattern: pattern, in: html) {
                let value = stripHTML(raw)
                if !value.isEmpty { return value }
            }
        }
        return ""
    }

    static func readableText(from html: String) -> String {
        var text = html
        let removalPatterns = [
            #"(?is)<script\b[^>]*>.*?</script>"#,
            #"(?is)<style\b[^>]*>.*?</style>"#,
            #"(?is)<svg\b[^>]*>.*?</svg>"#,
            #"(?is)<noscript\b[^>]*>.*?</noscript>"#,
            #"(?is)<head\b[^>]*>.*?</head>"#,
            #"(?is)<!--.*?-->"#
        ]
        for pattern in removalPatterns {
            text = text.replacingOccurrences(of: pattern, with: " ", options: .regularExpression)
        }
        text = text.replacingOccurrences(of: #"(?i)<br\s*/?>"#, with: "\n", options: .regularExpression)
        text = text.replacingOccurrences(of: #"(?i)</(p|div|li|h[1-6]|section|article|tr)>"#, with: "\n", options: .regularExpression)
        return stripHTML(text)
    }

    static func parseBingRSS(_ data: Data, source: String) -> [SearchResult] {
        let parser = BingRSSParser(source: source)
        return parser.parse(data: data)
    }

    static func extractTitle(from html: String) -> String {
        guard let title = firstCapture(
            pattern: #"(?is)<title[^>]*>(.*?)</title>"#,
            in: html
        ) else {
            return ""
        }
        return stripHTML(title)
    }

}

private final class BingRSSParser: NSObject, XMLParserDelegate {
    private struct Item {
        var title = ""
        var link = ""
        var description = ""
        var pubDate = ""
    }

    private let source: String
    private var results: [WebTools.SearchResult] = []
    private var currentItem: Item?
    private var itemElementDepth = 0
    private var currentElement = ""
    private var buffer = ""

    init(source: String) {
        self.source = source
        super.init()
    }

    func parse(data: Data) -> [WebTools.SearchResult] {
        results = []
        currentItem = nil
        itemElementDepth = 0
        currentElement = ""
        buffer = ""

        let parser = XMLParser(data: data)
        parser.delegate = self
        _ = parser.parse()
        return results
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        let element = elementName.lowercased()
        if currentItem == nil {
            if element == "item" {
                currentItem = Item()
                itemElementDepth = 0
                currentElement = "item"
                buffer = ""
            }
            return
        }
        itemElementDepth += 1
        if itemElementDepth == 1 {
            currentElement = element
            buffer = ""
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        guard currentItem != nil, itemElementDepth == 1 else { return }
        buffer += string
    }

    func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
        guard currentItem != nil, itemElementDepth == 1 else { return }
        buffer += String(decoding: CDATABlock, as: UTF8.self)
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        guard var item = currentItem else { return }
        let element = elementName.lowercased()

        if itemElementDepth == 0 {
            if element == "item" {
                if !item.title.isEmpty, !item.link.isEmpty {
                    results.append(WebTools.SearchResult(
                        title: item.title,
                        url: item.link,
                        snippet: item.description,
                        source: source,
                        publishedAt: item.pubDate.isEmpty ? nil : item.pubDate
                    ))
                }
                currentItem = nil
                currentElement = ""
                buffer = ""
            }
            return
        }

        if itemElementDepth == 1 {
            let value = WebTools.stripHTML(buffer)
            switch element {
            case "title":
                item.title = value
            case "link":
                item.link = value
            case "description":
                item.description = value
            case "pubdate":
                item.pubDate = value
            default:
                break
            }
            currentItem = item
            buffer = ""
            currentElement = ""
        }
        itemElementDepth -= 1
    }
}
