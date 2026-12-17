import Darwin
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

    static let defaultMaxFetchBytes = 2_000_000
    static let maxAllowedRedirects = 5

    /// Testing hooks (never enabled in production).
    private static let testHookLock = NSLock()
    private static var _fetchSessionConfigurationProvider: (() -> URLSessionConfiguration)?
    private static var _hostIPResolverOverride: ((String) -> [String]?)?
    private static var _allowLoopbackForTesting = false
    private static var _circuitBreakerNowProvider: (@Sendable () -> Date)?

    static var fetchSessionConfigurationProvider: (() -> URLSessionConfiguration)? {
        get { testHookLock.withLock { _fetchSessionConfigurationProvider } }
        set { testHookLock.withLock { _fetchSessionConfigurationProvider = newValue } }
    }

    static var hostIPResolverOverride: ((String) -> [String]?)? {
        get { testHookLock.withLock { _hostIPResolverOverride } }
        set { testHookLock.withLock { _hostIPResolverOverride = newValue } }
    }

    static var allowLoopbackForTesting: Bool {
        get { testHookLock.withLock { _allowLoopbackForTesting } }
        set { testHookLock.withLock { _allowLoopbackForTesting = newValue } }
    }

    static var circuitBreakerNowProvider: (@Sendable () -> Date)? {
        get { testHookLock.withLock { _circuitBreakerNowProvider } }
        set { testHookLock.withLock { _circuitBreakerNowProvider = newValue } }
    }

    static func isAllowedExternalWebURL(_ url: URL) -> Bool {
        (try? validateExternalWebURL(url, resolveDNS: false)) != nil
    }

    static func validateExternalWebURLAsync(_ url: URL) async throws {
        // Fast syntactic/IP check without blocking
        try validateExternalWebURL(url, resolveDNS: false)
        // Run blocking getaddrinfo off Swift's cooperative thread pool
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    try validateExternalWebURL(url, resolveDNS: true)
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    static func validateExternalWebURL(_ url: URL, resolveDNS: Bool = true) throws {
        guard let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            throw WebToolError.unsupportedURLScheme
        }

        // Reject embedded credentials / userinfo (prevents parser differentials such as `http://127.0.0.1\@public.com/`
        // and avoids leaking credentials in URLs).
        if url.user != nil || url.password != nil {
            throw WebToolError.invalidURL
        }
        if let components = URLComponents(url: url, resolvingAgainstBaseURL: true),
           components.user != nil || components.password != nil {
            throw WebToolError.invalidURL
        }

        guard let rawHost = url.host?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawHost.isEmpty else {
            throw WebToolError.invalidURL
        }

        let normalizedHost = rawHost
            .trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
            .lowercased()
            .trimmingCharacters(in: CharacterSet(charactersIn: "."))
        guard !normalizedHost.isEmpty else {
            throw WebToolError.invalidURL
        }

        if allowLoopbackForTesting,
           normalizedHost == "127.0.0.1" || normalizedHost == "::1" || normalizedHost == "localhost" {
            return
        }

        // Any percent-encoding or IPv6 scope/zone identifier (`%`) in a host targets a local interface or is malformed.
        if normalizedHost.contains("%") {
            throw WebToolError.blockedPrivateAddress(rawHost)
        }

        let forbiddenHosts: Set<String> = [
            "localhost",
            "localhost.localdomain",
            "ip6-localhost",
            "ip6-loopback",
            "metadata.google.internal",
            "metadata.goog"
        ]
        if forbiddenHosts.contains(normalizedHost) {
            throw WebToolError.blockedPrivateAddress(rawHost)
        }

        let forbiddenSuffixes = [".local", ".localhost", ".internal", ".home.arpa"]
        if forbiddenSuffixes.contains(where: { normalizedHost.hasSuffix($0) }) {
            throw WebToolError.blockedPrivateAddress(rawHost)
        }

        // Reject IPv6 literals in private/loopback/link-local/multicast/IPv4-mapped ranges
        if let ipv6Blocked = isBlockedIPv6Literal(normalizedHost) {
            if ipv6Blocked {
                throw WebToolError.blockedPrivateAddress(rawHost)
            }
            return
        }

        // Reject IPv4 literals (including decimal/hex/octal shorthand via inet_aton) in non-public ranges
        if let ipv4Blocked = isBlockedIPv4Literal(normalizedHost) {
            if ipv4Blocked {
                throw WebToolError.blockedPrivateAddress(rawHost)
            }
            return
        }

        // Single-label hostnames (e.g. "router", "nas", "printer") cannot be public Internet hosts.
        guard normalizedHost.contains(".") else {
            throw WebToolError.blockedPrivateAddress(rawHost)
        }

        if resolveDNS {
            let resolvedIPs = resolveHostIPAddresses(normalizedHost)
            for ip in resolvedIPs {
                if isBlockedIPv6Literal(ip) == true || isBlockedIPv4Literal(ip) == true {
                    throw WebToolError.blockedPrivateAddress("\(rawHost) (\(ip))")
                }
            }
        }
    }

    private static func isBlockedIPv4Address(_ hostOrderIP: UInt32) -> Bool {
        let octet0 = (hostOrderIP >> 24) & 0xFF
        let octet1 = (hostOrderIP >> 16) & 0xFF
        let octet2 = (hostOrderIP >> 8) & 0xFF

        if octet0 == 0 { return true }                              // 0.0.0.0/8 (unspecified / this network)
        if octet0 == 10 { return true }                             // 10.0.0.0/8 (RFC 1918)
        if octet0 == 100 && (octet1 & 0xC0) == 64 { return true }   // 100.64.0.0/10 (RFC 6598 CGNAT)
        if octet0 == 127 { return true }                            // 127.0.0.0/8 (loopback)
        if octet0 == 169 && octet1 == 254 { return true }           // 169.254.0.0/16 (link-local / cloud metadata)
        if octet0 == 172 && (16...31).contains(octet1) { return true } // 172.16.0.0/12 (RFC 1918)
        if octet0 == 192 && octet1 == 0 && octet2 == 0 { return true } // 192.0.0.0/24 (IETF protocol)
        if octet0 == 192 && octet1 == 0 && octet2 == 2 { return true } // 192.0.2.0/24 (TEST-NET-1)
        if octet0 == 192 && octet1 == 168 { return true }           // 192.168.0.0/16 (RFC 1918)
        if octet0 == 198 && (octet1 == 18 || octet1 == 19) { return true } // 198.18.0.0/15 (benchmark)
        if octet0 == 198 && octet1 == 51 && octet2 == 100 { return true } // 198.51.100.0/24 (TEST-NET-2)
        if octet0 == 203 && octet1 == 0 && octet2 == 113 { return true } // 203.0.113.0/24 (TEST-NET-3)
        if octet0 >= 224 { return true }                            // 224.0.0.0/4 multicast + 240.0.0.0/4 reserved/broadcast
        return false
    }

    /// Returns `nil` if `host` is not an IPv4 literal, otherwise `true` if blocked (private/loopback/reserved).
    private static func isBlockedIPv4Literal(_ host: String) -> Bool? {
        var ptonAddr = in_addr()
        let ptonOK = inet_pton(AF_INET, host, &ptonAddr) == 1

        var atonAddr = in_addr()
        let ipv4Chars = CharacterSet(charactersIn: "0123456789.xXaAbBcCdDeEfF")
        let atonOK = !host.isEmpty
            && host.unicodeScalars.allSatisfy({ ipv4Chars.contains($0) })
            && inet_aton(host, &atonAddr) != 0

        if !ptonOK && !atonOK {
            return nil
        }

        // Guard against Darwin parser differentials (e.g. "0177.0.0.1": inet_pton parses "0177"
        // as decimal 177.0.0.1 while CFNetwork/inet_aton parses it as octal 127.0.0.1).
        if atonOK {
            let atonIP = UInt32(bigEndian: atonAddr.s_addr)
            if isBlockedIPv4Address(atonIP) {
                return true
            }
            if ptonOK {
                let ptonIP = UInt32(bigEndian: ptonAddr.s_addr)
                if isBlockedIPv4Address(ptonIP) || atonIP != ptonIP {
                    return true
                }
            }
            return false
        }

        return isBlockedIPv4Address(UInt32(bigEndian: ptonAddr.s_addr))
    }

    /// Returns `nil` if `host` is not an IPv6 literal, otherwise `true` if blocked (or malformed IPv6 containing `:`).
    private static func isBlockedIPv6Literal(_ host: String) -> Bool? {
        guard host.contains(":") else { return nil }
        if host.contains("%") {
            return true
        }
        // Guard against Darwin `inet_pton(AF_INET6)` parsing leading-zero IPv4-embedded suffixes as decimal
        // (e.g. `::ffff:0177.0.0.1` -> 177.0.0.1 instead of octal 127.0.0.1).
        if host.contains("."), let lastColon = host.lastIndex(of: ":") {
            let ipv4Suffix = String(host[host.index(after: lastColon)...])
            if isBlockedIPv4Literal(ipv4Suffix) != false {
                return true
            }
        }
        var addr6 = in6_addr()
        guard inet_pton(AF_INET6, host, &addr6) == 1 else {
            // A valid DNS hostname can never contain ':'; reject malformed/obfuscated IPv6 literals.
            return true
        }
        let bytes = withUnsafeBytes(of: &addr6) { Array($0) }
        guard bytes.count == 16 else { return true }

        // :: (unspecified) and ::1 (loopback)
        let first15Zero = bytes[0..<15].allSatisfy { $0 == 0 }
        if first15Zero && (bytes[15] == 0 || bytes[15] == 1) {
            return true
        }
        // ::/96 (deprecated IPv4-compatible IPv6, e.g. ::127.0.0.1)
        if bytes[0..<12].allSatisfy({ $0 == 0 }) {
            let ipv4 = (UInt32(bytes[12]) << 24) | (UInt32(bytes[13]) << 16) | (UInt32(bytes[14]) << 8) | UInt32(bytes[15])
            return isBlockedIPv4Address(ipv4)
        }
        // ::ffff:0:0/96 (IPv4-mapped IPv6)
        let isIPv4Mapped = bytes[0..<10].allSatisfy { $0 == 0 } && bytes[10] == 0xFF && bytes[11] == 0xFF
        if isIPv4Mapped {
            let ipv4 = (UInt32(bytes[12]) << 24) | (UInt32(bytes[13]) << 16) | (UInt32(bytes[14]) << 8) | UInt32(bytes[15])
            return isBlockedIPv4Address(ipv4)
        }
        // ::ffff:0:0:0/96 (RFC 2765 IPv4-translated IPv6)
        let isIPv4Translated = bytes[0..<8].allSatisfy { $0 == 0 }
            && bytes[8] == 0xFF && bytes[9] == 0xFF && bytes[10] == 0 && bytes[11] == 0
        if isIPv4Translated {
            let ipv4 = (UInt32(bytes[12]) << 24) | (UInt32(bytes[13]) << 16) | (UInt32(bytes[14]) << 8) | UInt32(bytes[15])
            return isBlockedIPv4Address(ipv4)
        }
        // 64:ff9b::/96 (NAT64 well-known prefix embedding IPv4)
        let isNAT64 = bytes[0] == 0x00 && bytes[1] == 0x64 && bytes[2] == 0xFF && bytes[3] == 0x9B
            && bytes[4..<12].allSatisfy { $0 == 0 }
        if isNAT64 {
            let ipv4 = (UInt32(bytes[12]) << 24) | (UInt32(bytes[13]) << 16) | (UInt32(bytes[14]) << 8) | UInt32(bytes[15])
            return isBlockedIPv4Address(ipv4)
        }
        // 64:ff9b:1::/48 (RFC 8215 local-use NAT64 prefix)
        if bytes[0] == 0x00 && bytes[1] == 0x64 && bytes[2] == 0xFF && bytes[3] == 0x9B
            && bytes[4] == 0x00 && bytes[5] == 0x01 {
            return true
        }
        // 2002::/16 (6to4 embedding IPv4 in bytes[2..<6])
        if bytes[0] == 0x20 && bytes[1] == 0x02 {
            let ipv4 = (UInt32(bytes[2]) << 24) | (UInt32(bytes[3]) << 16) | (UInt32(bytes[4]) << 8) | UInt32(bytes[5])
            if isBlockedIPv4Address(ipv4) {
                return true
            }
        }
        // 2001:db8::/32 (documentation) & 2001:10::/28 (ORCHID)
        if bytes[0] == 0x20 && bytes[1] == 0x01 {
            if bytes[2] == 0x0D && bytes[3] == 0xB8 { return true }
            if bytes[2] == 0x00 && (bytes[3] & 0xF0) == 0x10 { return true }
        }
        // fc00::/7 (Unique Local Address / ULA)
        if (bytes[0] & 0xFE) == 0xFC { return true }
        // fe80::/10 (Link-Local) & fec0::/10 (Site-Local)
        if bytes[0] == 0xFE && ((bytes[1] & 0xC0) == 0x80 || (bytes[1] & 0xC0) == 0xC0) { return true }
        // ff00::/8 (Multicast)
        if bytes[0] == 0xFF { return true }
        // 100::/64 (Discard-only)
        if bytes[0] == 0x01 && bytes[1] == 0x00 && bytes[2..<8].allSatisfy({ $0 == 0 }) { return true }

        return false
    }

    private static func resolveHostIPAddresses(_ host: String) -> [String] {
        if let override = hostIPResolverOverride, let mocked = override(host) {
            return mocked
        }
        var hints = addrinfo(
            ai_flags: 0,
            ai_family: AF_UNSPEC,
            ai_socktype: SOCK_STREAM,
            ai_protocol: 0,
            ai_addrlen: 0,
            ai_canonname: nil,
            ai_addr: nil,
            ai_next: nil
        )
        var result: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &result) == 0, let head = result else {
            return []
        }
        defer { freeaddrinfo(head) }

        var addresses: [String] = []
        var cursor: UnsafeMutablePointer<addrinfo>? = head
        while let current = cursor {
            let family = current.pointee.ai_family
            if let sa = current.pointee.ai_addr {
                if family == AF_INET {
                    var sin = sockaddr_in()
                    memcpy(&sin, sa, MemoryLayout<sockaddr_in>.size)
                    var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                    var addr = sin.sin_addr
                    if inet_ntop(AF_INET, &addr, &buf, socklen_t(INET_ADDRSTRLEN)) != nil {
                        addresses.append(String(cString: buf))
                    }
                } else if family == AF_INET6 {
                    var sin6 = sockaddr_in6()
                    memcpy(&sin6, sa, MemoryLayout<sockaddr_in6>.size)
                    var buf = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
                    var addr6 = sin6.sin6_addr
                    if inet_ntop(AF_INET6, &addr6, &buf, socklen_t(INET6_ADDRSTRLEN)) != nil {
                        addresses.append(String(cString: buf))
                    }
                }
            }
            cursor = current.pointee.ai_next
        }
        return addresses
    }

    static func fetchReadablePage(
        url: URL,
        maxCharacters: Int
    ) async throws -> (title: String, finalURL: String, content: String, truncated: Bool, publishedAt: String?) {
        let fetched = try await fetchDataWithMetadata(
            url: url,
            accept: "text/html, text/plain, application/xhtml+xml",
            maxBytes: defaultMaxFetchBytes
        )
        let html = String(decoding: fetched.data, as: UTF8.self)
        let title = extractTitle(from: html)
        let publishedAt = extractPublishedAt(from: html)
        let body = readableText(from: html)
        guard !body.isEmpty else { throw WebToolError.emptyResponse }

        let clipped = clippedText(body, maxCharacters: maxCharacters)
        return (
            title: title.isEmpty ? fetched.finalURL.host ?? fetched.finalURL.absoluteString : title,
            finalURL: fetched.finalURL.absoluteString,
            content: clipped.text,
            truncated: clipped.truncated || fetched.truncated,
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

    static func fetchData(
        url: URL,
        accept: String,
        timeout: TimeInterval = 10,
        maxBytes: Int = defaultMaxFetchBytes
    ) async throws -> Data {
        try await fetchDataWithMetadata(url: url, accept: accept, timeout: timeout, maxBytes: maxBytes).data
    }

    static func fetchDataWithMetadata(
        url: URL,
        accept: String,
        timeout: TimeInterval = 10,
        maxBytes: Int = defaultMaxFetchBytes
    ) async throws -> (data: Data, finalURL: URL, truncated: Bool) {
        try Task.checkCancellation()
        try await validateExternalWebURLAsync(url)
        try Task.checkCancellation()

        var request = URLRequest(url: url)
        request.timeoutInterval = timeout
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue(accept, forHTTPHeaderField: "Accept")
        request.setValue(acceptLanguageHeader(), forHTTPHeaderField: "Accept-Language")
        request.setValue(
            "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1",
            forHTTPHeaderField: "User-Agent"
        )

        let config = fetchSessionConfigurationProvider?() ?? URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = max(timeout * 2, 15)
        config.httpCookieStorage = nil
        config.urlCache = nil

        let delegate = SafeStreamingFetchDelegate(initialURL: url, maxBytes: max(1, maxBytes))
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        let dataTask = session.dataTask(with: request)

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                delegate.start(task: dataTask, session: session, continuation: continuation)
            }
        } onCancel: {
            delegate.cancel(task: dataTask, session: session)
        }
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
                  let url = normalizeSearchResultURL(rawHref),
                  let parsedURL = URL(string: url),
                  isAllowedExternalWebURL(parsedURL) else {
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
                if !item.title.isEmpty,
                   !item.link.isEmpty,
                   let linkURL = URL(string: item.link),
                   WebTools.isAllowedExternalWebURL(linkURL) {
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

/// Streaming URLSession delegate that enforces:
/// 1) External HTTP(S)-only & anti-SSRF validation on every redirect hop and final response URL
/// 2) Strict `HTTPURLResponse` check (blocks `file://`, `data:`, and non-HTTP LFI responses)
/// 3) Bounded RAM accumulation capped at `maxBytes` (cancels task mid-stream to prevent Jetsam OOM)
private final class SafeStreamingFetchDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private let maxBytes: Int
    private var finalURL: URL
    private var redirectCount = 0
    private var buffer = Data()
    private var didTruncate = false
    private var terminalError: Error?
    private var cancelled = false
    private var resumed = false
    private var continuation: CheckedContinuation<(data: Data, finalURL: URL, truncated: Bool), Error>?
    private var ownedSession: URLSession?
    private var ownedTask: URLSessionDataTask?

    init(initialURL: URL, maxBytes: Int) {
        self.finalURL = initialURL
        self.maxBytes = maxBytes
    }

    func start(
        task: URLSessionDataTask,
        session: URLSession,
        continuation: CheckedContinuation<(data: Data, finalURL: URL, truncated: Bool), Error>
    ) {
        lock.lock()
        if cancelled || resumed {
            resumed = true
            lock.unlock()
            task.cancel()
            session.invalidateAndCancel()
            continuation.resume(throwing: CancellationError())
            return
        }
        self.continuation = continuation
        self.ownedSession = session
        self.ownedTask = task
        lock.unlock()
        task.resume()
    }

    func cancel(task: URLSessionDataTask, session: URLSession) {
        lock.lock()
        cancelled = true
        let activeTask = ownedTask ?? task
        let activeSession = ownedSession ?? session
        lock.unlock()

        activeTask.cancel()
        activeSession.invalidateAndCancel()
        completeOnce(with: .failure(CancellationError()))
    }

    private func completeOnce(with result: Result<(data: Data, finalURL: URL, truncated: Bool), Error>) {
        lock.lock()
        guard !resumed else {
            lock.unlock()
            return
        }
        resumed = true
        let cont = continuation
        continuation = nil
        let session = ownedSession
        ownedSession = nil
        ownedTask = nil
        lock.unlock()

        session?.invalidateAndCancel()
        cont?.resume(with: result)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        lock.lock()
        redirectCount += 1
        let hops = redirectCount
        lock.unlock()

        guard hops <= WebTools.maxAllowedRedirects else {
            let err = WebTools.WebToolError.tooManyRedirects
            lock.lock()
            if terminalError == nil { terminalError = err }
            lock.unlock()
            completionHandler(nil)
            task.cancel()
            completeOnce(with: .failure(err))
            return
        }

        guard let targetURL = request.url else {
            let err = WebTools.WebToolError.invalidURL
            lock.lock()
            if terminalError == nil { terminalError = err }
            lock.unlock()
            completionHandler(nil)
            task.cancel()
            completeOnce(with: .failure(err))
            return
        }

        do {
            try WebTools.validateExternalWebURL(targetURL)
            lock.lock()
            finalURL = targetURL
            lock.unlock()
            completionHandler(request)
        } catch {
            lock.lock()
            if terminalError == nil { terminalError = error }
            lock.unlock()
            completionHandler(nil)
            task.cancel()
            completeOnce(with: .failure(error))
        }
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard let http = response as? HTTPURLResponse else {
            lock.lock()
            if terminalError == nil { terminalError = WebTools.WebToolError.invalidResponse }
            lock.unlock()
            completionHandler(.cancel)
            return
        }

        if let responseURL = http.url {
            do {
                try WebTools.validateExternalWebURL(responseURL)
                lock.lock()
                finalURL = responseURL
                lock.unlock()
            } catch {
                lock.lock()
                if terminalError == nil { terminalError = error }
                lock.unlock()
                completionHandler(.cancel)
                return
            }
        }

        guard (200...299).contains(http.statusCode) else {
            lock.lock()
            if terminalError == nil { terminalError = WebTools.WebToolError.httpStatus(http.statusCode) }
            lock.unlock()
            completionHandler(.cancel)
            return
        }

        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        var shouldCancel = false
        lock.lock()
        if !didTruncate {
            let remaining = maxBytes - buffer.count
            if data.count > remaining {
                if remaining > 0 {
                    buffer.append(data.prefix(remaining))
                }
                didTruncate = true
                shouldCancel = true
            } else {
                buffer.append(data)
            }
        }
        lock.unlock()

        if shouldCancel {
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let truncated = didTruncate
        let capturedError = terminalError
        let capturedData = buffer
        let capturedURL = finalURL
        lock.unlock()

        if truncated {
            completeOnce(with: .success((data: capturedData, finalURL: capturedURL, truncated: true)))
            return
        }
        if let capturedError {
            completeOnce(with: .failure(capturedError))
            return
        }
        if let error {
            if let urlError = error as? URLError, urlError.code == .cancelled {
                completeOnce(with: .failure(CancellationError()))
            } else {
                completeOnce(with: .failure(error))
            }
            return
        }
        completeOnce(with: .success((data: capturedData, finalURL: capturedURL, truncated: false)))
    }
}
