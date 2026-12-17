import Contacts
import Foundation
import HealthKit
import PhoneClawCore
import PhoneClawRemoteProtocol
import XCTest
@testable import PhoneClaw

// MARK: - Deterministic Network Stub for Real WebTools / WebPageRAG White-Box Tests

private final class RealWebSkillMockURLProtocol: URLProtocol {
    struct RecordedRequest: Sendable {
        let url: URL
        let host: String
        let path: String
        let queryItems: [String: String]
        let acceptHeader: String?
        let acceptLanguageHeader: String?
    }

    enum Action: Sendable {
        case response(status: Int, contentType: String, body: String)
        case rawData(status: Int, contentType: String, data: Data)
        case chunkedStream(status: Int, contentType: String, prefixUTF8: String, padByte: UInt8, chunkSize: Int, totalChunks: Int)
        case redirect(status: Int, location: String)
        case stalling(onStart: @Sendable () -> Void)
        case error(URLError.Code)
    }

    private static let lock = NSLock()
    private static var _handler: (@Sendable (RecordedRequest) -> Action)?
    private static var _recordedRequests: [RecordedRequest] = []
    private static var _streamedBytesTotal: Int = 0
    private var stopped = false

    static func install(handler: @escaping @Sendable (RecordedRequest) -> Action) {
        lock.withLock {
            _recordedRequests.removeAll()
            _streamedBytesTotal = 0
            _handler = handler
        }
    }

    static func reset() {
        lock.withLock {
            _handler = nil
            _recordedRequests.removeAll()
            _streamedBytesTotal = 0
        }
    }

    static func snapshotRequests() -> [RecordedRequest] {
        lock.withLock { _recordedRequests }
    }

    static func snapshotStreamedBytes() -> Int {
        lock.withLock { _streamedBytesTotal }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let client, let url = request.url else { return }
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        var queryMap: [String: String] = [:]
        for item in components?.queryItems ?? [] {
            queryMap[item.name] = item.value ?? ""
        }
        let recorded = RecordedRequest(
            url: url,
            host: url.host?.lowercased() ?? "",
            path: url.path,
            queryItems: queryMap,
            acceptHeader: request.value(forHTTPHeaderField: "Accept"),
            acceptLanguageHeader: request.value(forHTTPHeaderField: "Accept-Language")
        )
        let action: Action? = Self.lock.withLock {
            Self._recordedRequests.append(recorded)
            return Self._handler?(recorded)
        }
        guard let action else {
            client.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
            return
        }

        switch action {
        case .error(let code):
            client.urlProtocol(self, didFailWithError: URLError(code))

        case .stalling(let onStart):
            onStart()
            // Intentionally keep the request open until cancelled via stopLoading().

        case .redirect(let status, let location):
            let response = HTTPURLResponse(
                url: url,
                statusCode: status,
                httpVersion: "HTTP/1.1",
                headerFields: ["Location": location]
            )!
            let targetURL = URL(string: location, relativeTo: url)!.absoluteURL
            client.urlProtocol(self, wasRedirectedTo: URLRequest(url: targetURL), redirectResponse: response)

        case .response(let status, let contentType, let body):
            let data = Data(body.utf8)
            let response = HTTPURLResponse(
                url: url,
                statusCode: status,
                httpVersion: "HTTP/1.1",
                headerFields: [
                    "Content-Type": contentType,
                    "Content-Length": "\(data.count)"
                ]
            )!
            client.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            if !data.isEmpty {
                client.urlProtocol(self, didLoad: data)
            }
            client.urlProtocolDidFinishLoading(self)

        case .rawData(let status, let contentType, let data):
            let response = HTTPURLResponse(
                url: url,
                statusCode: status,
                httpVersion: "HTTP/1.1",
                headerFields: [
                    "Content-Type": contentType,
                    "Content-Length": "\(data.count)"
                ]
            )!
            client.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            if !data.isEmpty {
                client.urlProtocol(self, didLoad: data)
            }
            client.urlProtocolDidFinishLoading(self)

        case .chunkedStream(let status, let contentType, let prefixUTF8, let padByte, let chunkSize, let totalChunks):
            let response = HTTPURLResponse(
                url: url,
                statusCode: status,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": contentType]
            )!
            client.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            let prefixData = Data(prefixUTF8.utf8)
            let padChunk = Data(repeating: padByte, count: max(1, chunkSize))
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                guard let self, !self.stopped else { return }
                if !prefixData.isEmpty {
                    Self.lock.withLock { Self._streamedBytesTotal += prefixData.count }
                    client.urlProtocol(self, didLoad: prefixData)
                }
                for _ in 0..<totalChunks {
                    guard !self.stopped else { return }
                    Self.lock.withLock { Self._streamedBytesTotal += padChunk.count }
                    client.urlProtocol(self, didLoad: padChunk)
                    usleep(2_000)
                }
                guard !self.stopped else { return }
                client.urlProtocolDidFinishLoading(self)
            }
        }
    }

    override func stopLoading() {
        stopped = true
    }
}

// MARK: - In-Memory Contacts Store (Real CNContact / CNMutableContact Backing)

private final class InMemoryCNContactBacking: @unchecked Sendable {
    private let lock = NSLock()
    private var records: [String: CNContact] = [:]
    private(set) var addCount = 0
    private(set) var updateCount = 0
    private(set) var deleteCount = 0
    private(set) var searchPhoneQueries: [String] = []

    func seed(_ contacts: [CNMutableContact]) {
        lock.withLock {
            records.removeAll()
            for c in contacts {
                let copy = c.copy() as! CNContact
                records[copy.identifier] = copy
            }
        }
    }

    func snapshot() -> [CNContact] {
        lock.withLock { Array(records.values) }
    }

    func stats() -> (adds: Int, updates: Int, deletes: Int, phoneQueries: [String]) {
        lock.withLock { (addCount, updateCount, deleteCount, searchPhoneQueries) }
    }

    func makeStoreOverride() -> ContactsTools.StoreOverride {
        ContactsTools.StoreOverride(
            contactsByPhone: { [weak self] phone in
                guard let self else { return [] }
                return self.lock.withLock {
                    self.searchPhoneQueries.append(phone)
                    return self.records.values.filter { contact in
                        contact.phoneNumbers.contains {
                            ContactsTools.phoneMatches($0.value.stringValue, query: phone)
                        }
                    }
                }
            },
            contactsByIdentifier: { [weak self] identifier in
                guard let self else { return [] }
                return self.lock.withLock {
                    self.records[identifier].map { [$0] } ?? []
                }
            },
            allContacts: { [weak self] in
                guard let self else { return [] }
                return self.lock.withLock { Array(self.records.values) }
            },
            addContact: { [weak self] mutable in
                guard let self else { return }
                let copy = mutable.copy() as! CNContact
                self.lock.withLock {
                    self.records[copy.identifier] = copy
                    self.addCount += 1
                }
            },
            updateContact: { [weak self] mutable in
                guard let self else { return }
                let copy = mutable.copy() as! CNContact
                self.lock.withLock {
                    self.records[copy.identifier] = copy
                    self.updateCount += 1
                }
            },
            deleteContact: { [weak self] contact in
                guard let self else { return }
                self.lock.withLock {
                    self.records.removeValue(forKey: contact.identifier)
                    self.deleteCount += 1
                }
            }
        )
    }
}

// MARK: - Process Telemetry Recorder

private final class SkillProcessRecorder: @unchecked Sendable {
    struct TracedToolCall: @unchecked Sendable {
        let name: String
        let arguments: [String: Any]
    }

    private let lock = NSLock()
    private var _activities: [AgentActivityEvent] = []
    private var _toolCalls: [TracedToolCall] = []

    var activities: [AgentActivityEvent] { lock.withLock { _activities } }
    var toolCalls: [TracedToolCall] { lock.withLock { _toolCalls } }

    func reset() {
        lock.withLock {
            _activities.removeAll()
            _toolCalls.removeAll()
        }
    }

    @MainActor
    func attach(to engine: AgentEngine) {
        engine.activityEventSink = { [weak self] event in
            self?.lock.withLock { self?._activities.append(event) }
        }
        engine.toolCallTraceSink = { [weak self] call in
            self?.lock.withLock {
                self?._toolCalls.append(TracedToolCall(name: call.name, arguments: call.arguments))
            }
        }
    }
}

// MARK: - 7 Built-In Skills Dual-Assertion ("Process + Result") Real-Handler White-Box Test Suite

/// 全 7 个内置 Skill（web-search / calendar / reminders / contacts / health / clipboard / translate）
/// 的“过程 + 结果”双断言真实白盒测试套件：
/// - 绝不通过 `registerTemporaryTool` 或 `BlackBoxSeedWorld` 替换生产工具实现；
///   所有工具均经由 `ToolRegistry.shared` 走真实生产 handler（`WebTools` / `CalendarTools` /
///   `RemindersTools` / `ContactsTools` / `HealthTools` / `ClipboardTools`）与真实 `AgentEngine` 编排链路。
/// - 仅在操作系统 I/O 边界（`URLProtocol`、薄 Store/Query Override、`permissionRequestOverride`）做确定性隔离，
///   同时对内部执行过程（路由、Prompt、Activity Phase、Tool Call Trace、网络请求/熔断、Store 读写）与最终结果做双断言。
@MainActor
final class BuiltInSkillsRealWhiteBoxTests: XCTestCase {

    private var tempDirs: [URL] = []
    private var isolatedSuites: [String] = []
    private var savedLanguage: AppLanguage = .auto
    private var savedEnableThinking: Any?
    private var savedSelectedModel: String?

    override func setUp() async throws {
        try await super.setUp()
        savedLanguage = LanguageService.shared.current.raw
        savedEnableThinking = UserDefaults.standard.object(forKey: ModelConfig.enableThinkingDefaultsKey)
        savedSelectedModel = UserDefaults.standard.string(forKey: ModelConfig.selectedModelDefaultsKey)
        LanguageService.shared.setTemporaryLanguageForCurrentProcess(.zhHans)

        await resetAllToolHooks()
    }

    override func tearDown() async throws {
        await resetAllToolHooks()

        for dir in tempDirs {
            try? FileManager.default.removeItem(at: dir)
        }
        tempDirs.removeAll()
        for suite in isolatedSuites {
            UserDefaults.standard.removePersistentDomain(forName: suite)
        }
        isolatedSuites.removeAll()

        if let savedEnableThinking {
            UserDefaults.standard.set(savedEnableThinking, forKey: ModelConfig.enableThinkingDefaultsKey)
        } else {
            UserDefaults.standard.removeObject(forKey: ModelConfig.enableThinkingDefaultsKey)
        }
        if let savedSelectedModel {
            UserDefaults.standard.set(savedSelectedModel, forKey: ModelConfig.selectedModelDefaultsKey)
        } else {
            UserDefaults.standard.removeObject(forKey: ModelConfig.selectedModelDefaultsKey)
        }
        LanguageService.shared.setTemporaryLanguageForCurrentProcess(savedLanguage)
        try await super.tearDown()
    }

    private func resetAllToolHooks() async {
        RealWebSkillMockURLProtocol.reset()
        WebTools.fetchSessionConfigurationProvider = nil
        WebTools.hostIPResolverOverride = nil
        WebTools.allowLoopbackForTesting = false
        WebTools.circuitBreakerNowProvider = nil
        await WebTools.providerCircuitBreaker.reset()

        ToolRegistry.shared.permissionRequestOverride = nil
        CalendarTools.storeOverride = nil
        RemindersTools.storeOverride = nil
        ContactsTools.storeOverride = nil
        HealthTools.readAuthorizationOverride = nil
        HealthTools.queryOverride = nil
        ClipboardTools.readSnapshotOverride = nil
        ClipboardTools.writeStringOverride = nil
    }

    // MARK: - Shared Harness Helpers

    private func makeIsolatedDefaults() -> UserDefaults {
        let suite = "ai.phoneclaw.tests.realskills.\(UUID().uuidString)"
        isolatedSuites.append(suite)
        return UserDefaults(suiteName: suite)!
    }

    private func makeReadyEngine() async throws -> (
        engine: AgentEngine,
        inference: ScriptedInferenceService,
        probe: SkillProcessRecorder
    ) {
        let dir = try TestTempDirectory.make(prefix: "RealSkillWhiteBox")
        tempDirs.append(dir)

        let inference = ScriptedInferenceService()
        let catalog = InMemoryModelCatalog(localModels: [.gemma4E2B])
        _ = catalog.select(modelID: ModelDescriptor.gemma4E2B.id)
        let installer = InMemoryModelInstaller()
        installer.setInstalled(modelID: ModelDescriptor.gemma4E2B.id)

        let lan = LANConnectionManager(
            bindings: BindingStore(defaults: makeIsolatedDefaults(), credentialStore: InMemoryCredentialStore()),
            session: StubURLProtocol.makeSession()
        )
        let sessionStore = ChatSessionStore(sessionsDirectory: dir, defaults: makeIsolatedDefaults())
        let engine = AgentEngine(
            inference: inference,
            catalog: catalog,
            installer: installer,
            lan: lan,
            sessionStore: sessionStore
        )
        engine.setSessionPersistenceEnabled(false)
        engine.config.selectedModelID = ModelDescriptor.gemma4E2B.id
        engine.config.preferredBackend = "cpu"
        engine.config.enableThinking = false
        try await engine.coordinator.load(modelID: ModelDescriptor.gemma4E2B.id, backend: "cpu")

        let probe = SkillProcessRecorder()
        probe.attach(to: engine)
        return (engine, inference, probe)
    }

    private func waitUntilIdle(_ engine: AgentEngine, timeoutSeconds: TimeInterval = 6.0) async {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            if !engine.isProcessing
                && !engine.isModelGenerating
                && engine.activeTurnTask == nil
                && !engine.hasActiveTransaction {
                engine.flushPendingStreamingMessageContentUpdates()
                return
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        engine.flushPendingStreamingMessageContentUpdates()
    }

    private func installWebProtocol(
        reboundHosts: Set<String> = [],
        handler: @escaping @Sendable (RealWebSkillMockURLProtocol.RecordedRequest) -> RealWebSkillMockURLProtocol.Action
    ) {
        RealWebSkillMockURLProtocol.install(handler: handler)
        WebTools.hostIPResolverOverride = { host in
            reboundHosts.contains(host.lowercased()) ? ["10.0.0.5"] : ["93.184.216.34"]
        }
        WebTools.fetchSessionConfigurationProvider = {
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [RealWebSkillMockURLProtocol.self]
            return config
        }
    }

    nonisolated private static func decodeJSON(_ raw: String, file: StaticString = #filePath, line: UInt = #line) throws -> [String: Any] {
        let data = try XCTUnwrap(raw.data(using: .utf8), "Invalid UTF-8 JSON", file: file, line: line)
        let object = try JSONSerialization.jsonObject(with: data)
        return try XCTUnwrap(object as? [String: Any], "Expected JSON dictionary", file: file, line: line)
    }

    private func latestAssistantReply(in engine: AgentEngine) -> String {
        engine.messages
            .last(where: { $0.role == .assistant })?
            .content
            .replacingOccurrences(of: "▍", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    private func assertNoMalformedTurnBoundary(in prompts: [String], file: StaticString = #filePath, line: UInt = #line) {
        for (idx, prompt) in prompts.enumerated() {
            XCTAssertFalse(
                prompt.contains("<<|turn>"),
                "Prompt #\(idx) contained malformed P0-1 boundary '<<|turn>'",
                file: file,
                line: line
            )
        }
    }

    nonisolated private static func rfc822DateString(hoursAgo: Double) -> String {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        return formatter.string(from: Date().addingTimeInterval(-hoursAgo * 3600))
    }

    nonisolated private static func chineseDateString(from date: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        formatter.dateFormat = "yyyy'年'M'月'd'日'"
        return formatter.string(from: date)
    }

    nonisolated private static func englishDateString(from date: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        formatter.dateFormat = "MMM d, yyyy"
        return formatter.string(from: date)
    }

    nonisolated private static func isoDayString(from date: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }

    nonisolated private static func rssXML(items: [(title: String, link: String, description: String, pubDate: String?, cdata: Bool)]) -> String {
        let renderedItems = items.map { item -> String in
            let titleNode = item.cdata ? "<![CDATA[\(item.title)]]>" : item.title
            let linkNode = item.cdata ? "<![CDATA[\(item.link)]]>" : item.link
            let descNode = item.cdata ? "<![CDATA[\(item.description)]]>" : item.description
            let pubNode = item.pubDate.map { "<pubDate>\($0)</pubDate>" } ?? ""
            return """
            <item>
              <title>\(titleNode)</title>
              <link>\(linkNode)</link>
              <description>\(descNode)</description>
              \(pubNode)
            </item>
            """
        }.joined(separator: "\n")
        return """
        <?xml version="1.0" encoding="UTF-8"?>
        <rss version="2.0"><channel><title>Mock Search RSS</title>\(renderedItems)</channel></rss>
        """
    }

    nonisolated private static func articleHTML(
        title: String,
        publishedISO: String?,
        paragraphs: [String]
    ) -> String {
        let meta = publishedISO.map { #"<meta property="article:published_time" content="\#($0)">"# } ?? ""
        let body = paragraphs.map { "<p>\($0)</p>" }.joined(separator: "\n")
        return """
        <!DOCTYPE html>
        <html>
          <head><title>\(title)</title>\(meta)<script>console.log("ignore_me");</script></head>
          <body>
            <article>
              <h1>\(title)</h1>
              \(body)
            </article>
          </body>
        </html>
        """
    }

    // MARK: - ====================================================================
    // MARK: - SKILL 1: web-search（真实 searchCanonical + 熔断 + RAG + 重搜 + 校验）
    // MARK: - ====================================================================

    /// 1A. 真实 `WebTools.searchCanonical` 多引擎回退 + 超时熔断器跳闸/冷却跳过/恢复 +
    ///     `WebPageRAG.fetchDocuments` 并发抓取/HTTP 升级/302 重定向/模板噪音过滤 +
    ///     RSS 充足时跳过 DuckDuckGo + `clampedInt` CFBoolean 回归。
    func testWebSearch_RealSearchCanonical_MultiEngineFallbackCircuitBreakerAndCooldownRecovery() async throws {
        let virtualNow = LockedBox<Date>(Date(timeIntervalSince1970: 1_800_000_000))
        WebTools.circuitBreakerNowProvider = { virtualNow.value }

        let freshPubDate = Self.rfc822DateString(hoursAgo: 2)
        let freshISO = iso8601String(from: Date().addingTimeInterval(-3600))
        let todayZh = Self.chineseDateString()
        let todayEn = Self.englishDateString()
        let todayISODay = Self.isoDayString()

        let bingRSSCalls = LockedBox<Int>(0)
        let bingNewsCalls = LockedBox<Int>(0)
        let ddgCalls = LockedBox<Int>(0)
        let phase = LockedBox<Int>(1)

        let swiftDocHTML = Self.articleHTML(
            title: "Swift 6.2 Official Release Notes",
            publishedISO: freshISO,
            paragraphs: [
                "Swift 6.2 正式发布，引入更直观的默认并发隔离与端侧低内存编译优化，实测增量构建速度提升 35%，并发诊断误报率下降 42%，大幅降低大型 iOS 项目迁移到严格并发检查的工程门槛。",
                "本次更新还增强了 Embedded Swift、InlineArray 与 Span 零拷贝内存视图支持，适用于 iOS 26.5 端侧推理引擎的高频张量调度场景，整体运行时内存峰值降低 180 MB，长时间推理更加稳定。",
                "官方发布说明同时包含完整的 Xcode 26 工具链升级步骤、并发迁移自动化修复脚本以及跨平台 Linux 与 macOS 基准测试数据，帮助团队快速完成 Swift 6.2 并发改造。"
            ]
        )
        let canonicalAppleHTML = Self.articleHTML(
            title: "Apple Developer Swift 6.2 Concurrency Deep Dive",
            publishedISO: freshISO,
            paragraphs: [
                "Apple 工程团队发布 Swift 6.2 并发迁移实测报告：在 \(todayZh) 生产基准测试中，actor 切换延迟下降 28%，吞吐量提升 1.6 倍，主线程 UI 帧率抖动减少一半以上。",
                "文章同时对比了 Swift 6.0 与 Swift 6.2 在多核移动端芯片上的任务调度开销，提供了完整的代码迁移清单、非 Sendable 类型安全传递模式以及实机能耗分析图表。",
                "开发者可以直接在项目构建配置中启用 Approachable Concurrency 选项，逐步验证异步模块的数据竞争隔离边界，无需一次性重构全部遗留回调代码。"
            ]
        )
        let boilerplateHTML = """
        <html><head><title>Blocked Portal</title></head>
        <body><p>Please enable JavaScript to continue reading. Sign in free sign up to view popular searches.</p></body></html>
        """

        installWebProtocol { req in
            // 1) Bing Web RSS
            if req.host == "www.bing.com" && req.path == "/search" {
                let count = bingRSSCalls.withValue { val -> Int in val += 1; return val }
                if phase.value == 1 {
                    // Phase 1: 前两次超时 -> 第 2 次后触发 300s 熔断；第 3 条 planned_query 绝不能再命中此分支！
                    return .error(.timedOut)
                }
                // Phase 3 (冷却恢复后): 直接返回 5 条新鲜结果，使 DuckDuckGo 被跳过
                let fiveItems = (1...5).map { idx in
                    (
                        title: "Swift 6.2 并发更新第 \(idx) 条 — 实测性能提升 \(20 + idx)%",
                        link: "https://swift-news-\(idx).example.com/posts/swift-6-2-perf-\(idx)",
                        description: "Swift 6.2 并发模型第 \(idx) 篇深度报告，在 \(todayZh) 基准中提升 \(20 + idx)% 吞吐量并降低内存开销。",
                        pubDate: freshPubDate as String?,
                        cdata: false
                    )
                }
                _ = count
                return .response(status: 200, contentType: "application/rss+xml; charset=utf-8", body: Self.rssXML(items: fiveItems))
            }

            // 2) Bing News RSS
            if req.host == "www.bing.com" && req.path == "/news/search" {
                let count = bingNewsCalls.withValue { val -> Int in val += 1; return val }
                if count == 1 {
                    return .response(status: 503, contentType: "text/plain", body: "Service Unavailable")
                }
                if count == 2 {
                    return .response(status: 200, contentType: "application/rss+xml", body: Self.rssXML(items: []))
                }
                let xml = Self.rssXML(items: [
                    (
                        title: "Swift 6.2 正式发布 &amp; 并发优化",
                        link: "http://developer.apple.com/news/swift-6-2-old",
                        description: "Swift 6.2 并发隔离升级，端侧性能提升 28%，\(todayZh)发布官方迁移指南。",
                        pubDate: freshPubDate,
                        cdata: true
                    )
                ])
                return .response(status: 200, contentType: "application/rss+xml; charset=utf-8", body: xml)
            }

            // 3) DuckDuckGo HTML
            if req.host == "html.duckduckgo.com" {
                let count = ddgCalls.withValue { val -> Int in val += 1; return val }
                if count == 1 {
                    // 模拟反爬封禁（非超时错误，不得触发超时熔断）
                    return .response(status: 200, contentType: "text/html", body: "<html><body><div class='anomaly-modal'>Unfortunately, bots use DuckDuckGo too</div></body></html>")
                }
                if count == 2 {
                    let html = """
                    <html><body>
                      <div class="result">
                        <a class="result__a" href="https://duckduckgo.com/l/?uddg=https%3A%2F%2Fswift.org%2Fblog%2Fswift-6-2-release">Swift 6.2 Release Announcement</a>
                        <a class="result__snippet">Swift 6.2 introduces default actor isolation improvements with 35% faster builds on \(todayEn).</a>
                      </div>
                      <div class="result">
                        <a class="result__a" href="https://duckduckgo.com/l/?uddg=https%3A%2F%2Fportal.example.org%2Farticles%2Fjs-wall">Swift 6.2 Boilerplate Portal</a>
                        <a class="result__snippet">Swift 6.2 concurrency discussion thread and release portal overview with 12% benchmark gain.</a>
                      </div>
                    </body></html>
                    """
                    return .response(status: 200, contentType: "text/html; charset=utf-8", body: html)
                }
                // 第 3 次使用 Lite HTML 结构 + 404 文章链接
                let liteHTML = """
                <table><tr><td>
                  <a href="/l/?uddg=https%3A%2F%2Fbroken.example.net%2Fposts%2Fswift-6-2-missing">Swift 6.2 Missing Post</a>
                </td></tr><tr><td class="result-snippet">Swift 6.2 concurrency notes published \(todayEn).</td></tr></table>
                """
                return .response(status: 200, contentType: "text/html; charset=utf-8", body: liteHTML)
            }

            // 4) WebPageRAG.fetchDocuments 并发文章抓取
            if req.host == "swift.org" && req.path == "/blog/swift-6-2-release" {
                return .response(status: 200, contentType: "text/html; charset=utf-8", body: swiftDocHTML)
            }
            if req.host == "developer.apple.com" && req.path == "/news/swift-6-2-old" {
                // 确认 http:// 已被 httpsUpgradedURLIfNeeded 升级为 https://，且 302 跳转记录最终 canonical URL
                return .redirect(status: 302, location: "https://developer.apple.com/news/swift-6-2-canonical")
            }
            if req.host == "developer.apple.com" && req.path == "/news/swift-6-2-canonical" {
                return .response(status: 200, contentType: "text/html; charset=utf-8", body: canonicalAppleHTML)
            }
            if req.host == "portal.example.org" {
                return .response(status: 200, contentType: "text/html; charset=utf-8", body: boilerplateHTML)
            }
            if req.host == "broken.example.net" {
                return .response(status: 404, contentType: "text/plain", body: "Not Found")
            }
            if req.host.hasPrefix("swift-news-") {
                return .response(status: 200, contentType: "text/html; charset=utf-8", body: swiftDocHTML)
            }

            return .response(status: 404, contentType: "text/plain", body: "Unexpected URL: \(req.url.absoluteString)")
        }

        // === Phase 1: 3 条 planned_queries（含被剥离的注入日期 + CFBoolean max_results 回归）===
        let result1 = await WebTools.searchCanonical([
            "query": "Swift 6.2 并发",
            "question": "今天最新的 Swift 6.2 并发特性",
            "planned_queries": [
                "Swift 6.2 并发 \(todayISODay)",
                "Swift 6.2 concurrency",
                "Swift 6.2 release"
            ],
            "max_results": NSNumber(value: true) // CFBoolean 必须回退默认值 5，绝不能被桥接成 1！
        ])

        // 过程断言 1：熔断器严格生效，bing-rss 仅发出 2 次网络请求，第 3 次被跳过
        XCTAssertEqual(bingRSSCalls.value, 2, "bing-rss must trip after 2 timeouts and skip query #3 without network I/O")
        XCTAssertEqual(bingNewsCalls.value, 3, "bing-news-rss should be tried across all 3 planned queries")
        XCTAssertEqual(ddgCalls.value, 3, "DuckDuckGo blocked error must NOT trip timeout circuit breaker")

        let requests1 = RealWebSkillMockURLProtocol.snapshotRequests()
        let ddgRequests = requests1.filter { $0.host == "html.duckduckgo.com" }
        XCTAssertEqual(ddgRequests.count, 3)
        XCTAssertTrue(ddgRequests.allSatisfy { $0.queryItems["kl"] == "cn-zh" && $0.queryItems["df"] == "d" },
                      "DuckDuckGo requests must carry zh-CN region lock kl=cn-zh and day filter df=d")

        let bingRequests = requests1.filter { $0.host == "www.bing.com" }
        XCTAssertTrue(bingRequests.allSatisfy { $0.queryItems["format"] == "rss" && $0.queryItems["setlang"] == "zh-CN" && $0.queryItems["cc"] == "CN" })

        // 过程断言 2：WebPageRAG.fetchDocuments 把 http:// 升级为 https:// 并跟随 302 跳转
        let appleReq = try XCTUnwrap(requests1.first(where: { $0.host == "developer.apple.com" && $0.path == "/news/swift-6-2-old" }))
        XCTAssertEqual(appleReq.url.scheme, "https", "WebPageRAG.fetchDocuments must upgrade http:// to https://")
        XCTAssertTrue(requests1.contains(where: { $0.host == "developer.apple.com" && $0.path == "/news/swift-6-2-canonical" }))

        // 结果断言 1：JSON 结构、去日期查询规划、provider_errors 审计、RAG evidence_pack 完整性
        XCTAssertTrue(result1.success)
        let json1 = try Self.decodeJSON(result1.detail)
        let queryPlan1 = try XCTUnwrap(json1["query_plan"] as? [String: Any])
        let planQueries1 = try XCTUnwrap(queryPlan1["queries"] as? [String])
        XCTAssertEqual(planQueries1, ["Swift 6.2 并发", "Swift 6.2 concurrency", "Swift 6.2 release"])
        XCTAssertEqual(queryPlan1["planner"] as? String, "agent_model")

        let providerErrors1 = try XCTUnwrap(json1["provider_errors"] as? [String])
        XCTAssertTrue(providerErrors1.contains(where: { $0.contains("provider-circuit: disabled bing-rss") }),
                      "provider_errors must record circuit breaker trip: \(providerErrors1)")
        XCTAssertTrue(providerErrors1.contains(where: { $0.contains("bing-rss [Swift 6.2 release]: skipped: provider cooling down") }),
                      "provider_errors must record cooldown skip for query #3: \(providerErrors1)")
        XCTAssertTrue(providerErrors1.contains(where: { $0.contains("DuckDuckGo") }),
                      "provider_errors must record DuckDuckGo block error: \(providerErrors1)")

        let results1 = try XCTUnwrap(json1["results"] as? [[String: Any]])
        XCTAssertGreaterThanOrEqual(results1.count, 3, "CFBoolean max_results=true must fall back to default 5, not clamp to 1")

        let pack1 = try XCTUnwrap(json1["evidence_pack"] as? [String: Any])
        XCTAssertEqual(pack1["sufficiency"] as? String, "sufficient")
        XCTAssertEqual(pack1["fetched_document_count"] as? Int, 2, "Only swift.org & canonical apple.com are valid readable docs")
        XCTAssertEqual(pack1["failed_fetch_count"] as? Int, 2, "Boilerplate portal & 404 post must be counted in failed_fetch_count")
        XCTAssertEqual(json1["answerability"] as? String, "direct")

        let chunks1 = try XCTUnwrap(pack1["chunks"] as? [[String: Any]])
        XCTAssertTrue(chunks1.contains(where: { ($0["url"] as? String) == "https://developer.apple.com/news/swift-6-2-canonical" }),
                      "RAG document chunk must preserve final redirected canonical URL")
        XCTAssertTrue(chunks1.contains(where: { ($0["text"] as? String)?.contains("35%") == true }))
        XCTAssertFalse(chunks1.contains(where: { ($0["text"] as? String)?.contains("ignore_me") == true }),
                       "Script tag contents must be stripped from fetched HTML")

        // === Phase 2: 冷却期内（+60s）再次调用 searchCanonical，bing-rss 仍被熔断跳过 ===
        virtualNow.value = virtualNow.value.addingTimeInterval(60)
        let result2 = await WebTools.searchCanonical([
            "query": "Swift 6.2 并发",
            "planned_queries": ["Swift 6.2 concurrency"]
        ])
        XCTAssertTrue(result2.success)
        XCTAssertEqual(bingRSSCalls.value, 2, "During 300s cooldown, bing-rss must remain skipped (0 new HTTP hits)")
        let json2 = try Self.decodeJSON(result2.detail)
        let errors2 = try XCTUnwrap(json2["provider_errors"] as? [String])
        XCTAssertTrue(errors2.contains(where: { $0.contains("provider cooling down") }))

        // === Phase 3: 跨越 300s 冷却期后恢复探测 bing-rss，且 RSS 满 5 条新鲜结果后跳过 DuckDuckGo ===
        phase.value = 3
        virtualNow.value = virtualNow.value.addingTimeInterval(250) // total +310s > 300s
        let ddgCountBeforePhase3 = ddgCalls.value
        let result3 = await WebTools.searchCanonical([
            "query": "Swift 6.2 并发",
            "question": "今天最新的 Swift 6.2 并发",
            "planned_queries": ["Swift 6.2 并发"],
            "max_results": 5
        ])
        XCTAssertTrue(result3.success)
        XCTAssertEqual(bingRSSCalls.value, 3, "After cooldown expiry, bing-rss must resume probing and succeed")
        XCTAssertEqual(ddgCalls.value, ddgCountBeforePhase3, "When RSS already returned >= maxResults fresh items, DuckDuckGo must be skipped")
        let json3 = try Self.decodeJSON(result3.detail)
        let errors3 = try XCTUnwrap(json3["provider_errors"] as? [String])
        XCTAssertTrue(errors3.contains(where: { $0.contains("duckduckgo-html") && $0.contains("skipped: enough results from RSS providers") }))
    }

    /// 1B. 真实 `WebTools.searchCanonical` 时效性过滤（混合陈旧/伪造 pubDate 剔除 + 全陈旧诚实失败）
    ///     + P1-23 `WebTools.searchResultSort` Strict Weak Ordering 全三元组数学回归证明。
    func testWebSearch_RealSearchCanonical_FreshnessFilterStaleRejectionAndSWOSortInvariants() async throws {
        let freshPubDate = Self.rfc822DateString(hoursAgo: 3)
        let freshISO = iso8601String(from: Date().addingTimeInterval(-3600))
        let todayZh = Self.chineseDateString()
        let staleMode = LockedBox<Bool>(false)

        installWebProtocol { req in
            if req.host == "www.bing.com" && req.path == "/search" {
                if staleMode.value {
                    let xml = Self.rssXML(items: [
                        (
                            title: "2022 芯片发布会回顾",
                            link: "https://archive.example.com/2022/03/10/chip-event",
                            description: "2022 年春季芯片发布会参数总结。",
                            pubDate: "Thu, 10 Mar 2022 08:00:00 GMT",
                            cdata: false
                        ),
                        (
                            title: "2023 芯片架构解析",
                            link: "https://archive.example.com/2023/09/15/chip-arch",
                            description: "2023 年秋季芯片能耗测试报告。",
                            pubDate: "Fri, 15 Sep 2023 08:00:00 GMT",
                            cdata: false
                        )
                    ])
                    return .response(status: 200, contentType: "application/rss+xml; charset=utf-8", body: xml)
                }
                let xml = Self.rssXML(items: [
                    // 1) 真正新鲜条目
                    (
                        title: "今日芯片发布会正式推出 M6 处理器",
                        link: "https://fresh.example.com/news/m6-chip-launch",
                        description: "今日芯片发布会公布 M6 采用 2nm 工艺，能效比提升 32%，\(todayZh)开售。",
                        pubDate: freshPubDate,
                        cdata: false
                    ),
                    // 2) 陈旧 pubDate 条目 -> 必须被 freshness-filter 丢弃
                    (
                        title: "旧闻芯片发布会 2022",
                        link: "https://old.example.com/news/old-chip-event",
                        description: "2022 年芯片发布会回顾报道。",
                        pubDate: "Mon, 10 Jan 2022 08:00:00 GMT",
                        cdata: false
                    ),
                    // 3) 伪装成今天 pubDate 但 URL 携带 2021 年旧日期 -> 必须被 sourceDate 检出并丢弃
                    (
                        title: "芯片发布会旧文重发",
                        link: "https://spoof.example.com/2021/05/01/chip-repost",
                        description: "旧文章被 RSS 重推的伪装条目。",
                        pubDate: freshPubDate,
                        cdata: false
                    )
                ])
                return .response(status: 200, contentType: "application/rss+xml; charset=utf-8", body: xml)
            }
            if req.host == "www.bing.com" && req.path == "/news/search" {
                return .response(status: 200, contentType: "application/rss+xml", body: Self.rssXML(items: []))
            }
            if req.host == "html.duckduckgo.com" {
                return .response(status: 200, contentType: "text/html", body: "<html><body></body></html>")
            }
            if req.host == "fresh.example.com" {
                let html = Self.articleHTML(
                    title: "今日芯片发布会正式推出 M6 处理器",
                    publishedISO: freshISO,
                    paragraphs: [
                        "在今天举办的芯片发布会上，官方正式揭晓 M6 旗舰处理器，基于 2nm 先进制程工艺，多核综合性能提升 32%，端侧 NPU 算力达到 68 TOPS，显存带宽同步提升至 256 GB/s。",
                        "发布会现场演示了端侧 4B 多模态模型实时运行效果，首字延迟控制在 180ms 以内，持续负载功耗较上一代下降 25%，适合在便携移动设备上离线运行复杂多轮智能体任务。",
                        "官方同时公布了芯片发布会后的开发者评测套件供货时间表，首批硬件将于 \(todayZh) 起开放预订，配套 SDK 已支持统一内存零拷贝调度。"
                    ]
                )
                return .response(status: 200, contentType: "text/html; charset=utf-8", body: html)
            }
            return .response(status: 404, contentType: "text/plain", body: "404")
        }

        // Case 1: 混合新鲜 + 陈旧 + 伪造 pubDate
        let mixed = await WebTools.searchCanonical([
            "query": "芯片发布会",
            "question": "今天最新的芯片发布会",
            "planned_queries": ["芯片发布会"]
        ])
        XCTAssertTrue(mixed.success)
        let mixedJSON = try Self.decodeJSON(mixed.detail)
        let mixedResults = try XCTUnwrap(mixedJSON["results"] as? [[String: Any]])
        XCTAssertEqual(mixedResults.map { $0["url"] as? String }, ["https://fresh.example.com/news/m6-chip-launch"])
        let mixedErrors = try XCTUnwrap(mixedJSON["provider_errors"] as? [String])
        XCTAssertTrue(mixedErrors.contains(where: { $0.contains("freshness-filter: dropped 2 stale dated result(s)") }))

        // Case 2: 全部结果均陈旧 -> 诚实失败并给出 stale_result_count
        staleMode.value = true
        let staleOnly = await WebTools.searchCanonical([
            "query": "芯片发布会",
            "question": "今天最新的芯片发布会",
            "planned_queries": ["芯片发布会"]
        ])
        XCTAssertFalse(staleOnly.success)
        XCTAssertEqual(staleOnly.errorCode, "WEB_SEARCH_FAILED")
        XCTAssertTrue(staleOnly.summary.contains("没有找到满足当前时间要求的实时搜索结果"))
        let staleJSON = try Self.decodeJSON(staleOnly.detail)
        XCTAssertEqual(staleJSON["stale_result_count"] as? Int, 2)

        // Case 2B: 空 query -> WEB_SEARCH_QUERY_MISSING，零网络请求
        let reqCountBeforeEmptyQuery = RealWebSkillMockURLProtocol.snapshotRequests().count
        let emptyQueryRes = await WebTools.searchCanonical(["query": "   "])
        XCTAssertFalse(emptyQueryRes.success)
        XCTAssertEqual(emptyQueryRes.errorCode, "WEB_SEARCH_QUERY_MISSING")
        XCTAssertEqual(RealWebSkillMockURLProtocol.snapshotRequests().count, reqCountBeforeEmptyQuery,
                       "Empty query must fail fast with 0 network requests")

        // Case 3: P1-23 Strict Weak Ordering 数学验证（精确构造旧实现产生 A < C < B < A 环路的反例样本）
        let fixedNow = Date(timeIntervalSince1970: 1_800_000_000)
        func isoAt(hoursAgo: Double) -> String {
            iso8601String(from: fixedNow.addingTimeInterval(-hoursAgo * 3600))
        }
        // 在 .day 窗口（halfLife=18h）下，约每 0.1 小时 recency 差 ~0.4 分，刻意构造连续细微时间阶梯 + 反转优先级
        let samples: [WebTools.SearchResult] = [
            WebTools.SearchResult(title: "AI 芯片 A", url: "https://a.example.com", snippet: "", source: "rss", publishedAt: isoAt(hoursAgo: 1.00)),
            WebTools.SearchResult(title: "AI 芯片 B", url: "https://b.example.com/news/2", snippet: "AI 芯片详述", source: "rss", publishedAt: isoAt(hoursAgo: 1.12)),
            WebTools.SearchResult(title: "AI 芯片 C", url: "https://c.example.com/news/3", snippet: "AI 芯片实测提升 35%，\(Self.chineseDateString(from: fixedNow))发布完整数据说明，覆盖全部测试场景。", source: "rss", publishedAt: isoAt(hoursAgo: 1.24)),
            WebTools.SearchResult(title: "AI 芯片 D", url: "https://d.example.com/news/4", snippet: "AI 芯片评测 25%", source: "rss", publishedAt: isoAt(hoursAgo: 1.36)),
            WebTools.SearchResult(title: "AI 芯片 E", url: "https://e.example.com", snippet: "首页入口", source: "rss", publishedAt: isoAt(hoursAgo: 1.48)),
            WebTools.SearchResult(title: "AI 芯片 F", url: "https://f.example.com/a/b", snippet: "无具体数字描述", source: "rss", publishedAt: nil),
            WebTools.SearchResult(title: "AI 芯片 F", url: "https://f2.example.com/a/b", snippet: "无具体数字描述", source: "rss", publishedAt: nil),
            WebTools.SearchResult(title: "完全无关红烧肉", url: "https://food.example.com/a/b", snippet: "五花肉 500g 慢炖", source: "rss", publishedAt: isoAt(hoursAgo: 0.1))
        ]
        let query = "今天最新 AI 芯片"
        let cmp: (WebTools.SearchResult, WebTools.SearchResult) -> Bool = { a, b in
            WebTools.searchResultSort(a, b, query: query, now: fixedNow)
        }
        for i in samples.indices {
            // 1) 反自反性: !(a < a)
            XCTAssertFalse(cmp(samples[i], samples[i]), "SWO irreflexivity violated at index \(i)")
            for j in samples.indices {
                let ij = cmp(samples[i], samples[j])
                let ji = cmp(samples[j], samples[i])
                // 2) 非对称性: (a < b) => !(b < a)
                if ij {
                    XCTAssertFalse(ji, "SWO antisymmetry violated for (\(i), \(j))")
                }
                for k in samples.indices {
                    let jk = cmp(samples[j], samples[k])
                    let ik = cmp(samples[i], samples[k])
                    // 3) 严格传递性: (a < b && b < c) => (a < c)
                    if ij && jk {
                        XCTAssertTrue(ik, "SWO transitivity violated for (\(i), \(j), \(k))")
                    }
                    // 4) 等价传递性: (a ~ b && b ~ c) => (a ~ c)
                    let kj = cmp(samples[k], samples[j])
                    let ki = cmp(samples[k], samples[i])
                    if !ij && !ji && !jk && !kj {
                        XCTAssertFalse(ik || ki, "SWO equivalence transitivity violated for (\(i), \(j), \(k))")
                    }
                }
            }
        }
        let sortedForward = samples.sorted(by: cmp)
        let sortedReversed = Array(samples.reversed()).sorted(by: cmp)
        XCTAssertEqual(sortedForward.map(\.url), sortedReversed.map(\.url), "Strict weak order must yield identical deterministic order regardless of input permutation")
        XCTAssertEqual(sortedForward.last?.url, "https://food.example.com/a/b", "Irrelevant item must rank last")
    }

    /// 1C. 端到端真实 AgentEngine + `web-search` 全链路：
    ///     路由预载 → R1 `<tool_call>` → 模型 Query Plan → 真实 `WebTools.searchCanonical` →
    ///     真实 `WebPageRAG.fetchDocuments` → 证据策展 `curateWebEvidence` → 故意输出违规草稿 →
    ///     真实 `WebGroundedAnswerValidator` 检出缺陷并触发修复重写 → 最终规范两段式双断言。
    func testWebSearch_E2E_AgentEngine_QueryPlan_RealSearch_RAG_Curation_And_ValidatorRepair() async throws {
        let freshPubDate = Self.rfc822DateString(hoursAgo: 1)
        let freshISO = iso8601String(from: Date().addingTimeInterval(-1800))
        let todayZh = Self.chineseDateString()

        installWebProtocol { req in
            if req.host == "www.bing.com" && req.path == "/search" {
                let xml = Self.rssXML(items: [
                    (
                        title: "Swift 6.2 发布亮点与端侧并发性能报告",
                        link: "https://swift.org/blog/swift-6-2",
                        description: "Swift 6.2 带来更安全的默认并发隔离与 40% 编译加速，\(todayZh)正式发布。",
                        pubDate: freshPubDate,
                        cdata: false
                    ),
                    (
                        title: "Apple 开发者文档：Swift 6.2 迁移与 Span 零拷贝指南",
                        link: "https://developer.apple.com/news/swift-6-2",
                        description: "Swift 6.2 新增 Span 安全内存视图，端侧推理内存开销下降 22%。",
                        pubDate: freshPubDate,
                        cdata: false
                    )
                ])
                return .response(status: 200, contentType: "application/rss+xml; charset=utf-8", body: xml)
            }
            if req.host == "www.bing.com" && req.path == "/news/search" {
                return .response(status: 200, contentType: "application/rss+xml", body: Self.rssXML(items: []))
            }
            if req.host == "html.duckduckgo.com" {
                return .response(status: 200, contentType: "text/html", body: "<html><body></body></html>")
            }
            if req.host == "swift.org" {
                return .response(
                    status: 200,
                    contentType: "text/html; charset=utf-8",
                    body: Self.articleHTML(
                        title: "Swift 6.2 发布亮点",
                        publishedISO: freshISO,
                        paragraphs: [
                            "Swift 6.2 正式发布，默认并发隔离规则大幅简化了 MainActor 与后台任务切换，官方基准显示增量编译提速 40%，复杂工程的并发错误诊断清晰度显著改善。",
                            "针对移动端与端侧 AI 引擎，Swift 6.2 提供新的 InlineArray 与 Span 原语，避免多余堆分配并降低 150 MB 运行时峰值内存，在端侧多模态场景下能保持更稳定的可用内存余量。",
                            "本次 Swift 6.2 发布亮点还涵盖更高效的异步任务调度器、标准库 UTF-8 切片零拷贝访问以及跨平台构建缓存优化，开发者可直接通过 Xcode 26 体验全部新特性。"
                        ]
                    )
                )
            }
            if req.host == "developer.apple.com" {
                return .response(
                    status: 200,
                    contentType: "text/html; charset=utf-8",
                    body: Self.articleHTML(
                        title: "Apple Developer Swift 6.2 指南",
                        publishedISO: freshISO,
                        paragraphs: [
                            "Apple 开发者文档同步上线 Swift 6.2 迁移工具链，支持一键启用 Approachable Concurrency 编译标志，端侧推理内存开销下降 22%，并显著减少跨 Actor 边界的样板标注。",
                            "测试团队在 iOS 26.5 环境下验证了并发数据竞争零告警，完整 API 变更说明、Span 零拷贝缓冲区示例与性能对比图表均已在官方开发者门户开放下载。",
                            "针对已有 Swift 6.0 代码库，官方指南建议分模块开启新隔离模式，配合编译器自动 Fix-It 与运行时并发消毒器，可在不中断发版节奏的前提下完成平滑升级。"
                        ]
                    )
                )
            }
            return .response(status: 404, contentType: "text/plain", body: "Not Found")
        }

        let (engine, inference, probe) = try await makeReadyEngine()
        let stageTrace = LockedBox<[String]>([])

        inference.generateHandler = { prompt in
            let output: String
            if prompt.contains("你是联网搜索查询规划器") {
                stageTrace.withValue { $0.append("query_plan") }
                output = #"{"queries":["Swift 6.2 发布亮点","Swift 6.2 concurrency Span"],"freshness":"current"}"#
            } else if prompt.contains("你正在从联网搜索返回的多个来源里，抽取能回答用户问题的事实") {
                stageTrace.withValue { $0.append("curation") }
                // 过程断言：策展 prompt 必须已注入真实抓取的文章正文
                XCTAssertTrue(prompt.contains("40%"), "Curation prompt must contain real fetched article text")
                XCTAssertTrue(prompt.contains("22%"), "Curation prompt must contain second fetched article text")
                output = """
                - Swift 6.2 简化了默认并发隔离，官方基准增量编译提速 40%，提供 InlineArray 与 Span 降低 150 MB 峰值内存 [来源1]。
                - Apple 开发者文档上线 Approachable Concurrency 迁移工具链，端侧推理内存开销下降 22% [来源2]。
                """
            } else if prompt.contains("你正在修复一个联网搜索回答") {
                stageTrace.withValue { $0.append("repair") }
                // 过程断言：修复 prompt 必须带上校验器检出的真实问题清单
                XCTAssertTrue(prompt.contains("占位符") || prompt.contains("语言") || prompt.contains("单段长文"),
                              "Repair prompt must explain validation issues: \(prompt)")
                output = """
                总结
                - 并发与编译：Swift 6.2 简化默认并发隔离，官方基准增量编译提速 40%（来源：https://swift.org/blog/swift-6-2）。
                - 内存优化：引入 InlineArray 与 Span 安全内存视图，端侧推理内存开销下降 22%，峰值内存降低 150 MB。
                - 工具链支持：Apple 开发者文档已上线 Approachable Concurrency 迁移工具链，支持 iOS 26.5 环境零数据竞争告警。
                """
            } else if prompt.contains("工具 web-search") || prompt.contains("增量编译提速 40%") {
                stageTrace.withValue { $0.append("synthesis_flawed_draft") }
                // 故意输出严重违反契约的草稿：英文单段长文 + 占位符 + 内联 URL，逼迫真实 WebGroundedAnswerValidator 拦截并触发修复！
                output = "Swift 6.2 introduces approachable concurrency with 40 percent faster builds and 22 percent lower memory overhead in iOS 26.5 production workloads across mobile neural accelerators. See https://swift.org/blog/swift-6-2 for details. [此处待补充更多对比数据] This single paragraph intentionally exceeds length limits and uses the wrong language."
            } else {
                stageTrace.withValue { $0.append("r1_tool_call") }
                output = #"<tool_call>{"name":"web-search","arguments":{"query":"Swift 6.2 发布亮点"}}</tool_call>"#
            }
            return AsyncThrowingStream { c in
                c.yield(output)
                c.finish()
            }
        }

        await engine.processInput("联网搜索今天最新的 Swift 6.2 发布亮点")
        await waitUntilIdle(engine)

        // === 过程双断言 ===
        XCTAssertEqual(engine.lastTurnMatchedSkillIds, ["web-search"])
        XCTAssertEqual(stageTrace.value, ["r1_tool_call", "query_plan", "curation", "synthesis_flawed_draft", "repair"],
                       "Full web-search pipeline must run R1 -> QueryPlan -> Curation -> Synthesis -> Validator Repair")
        assertNoMalformedTurnBoundary(in: inference.recordedPrompts)

        // Activity phase 完整时间线
        let phases = probe.activities.map(\.phase)
        XCTAssertEqual(phases, [.accepted, .executing, .summarizing])
        XCTAssertEqual(probe.activities[1].skillID, "web-search")
        XCTAssertEqual(probe.activities[1].toolName, "web-search")
        XCTAssertEqual(probe.activities[1].detail, "正在查询网页")

        // ToolCall Trace 校验 query plan 注入
        XCTAssertEqual(probe.toolCalls.count, 1)
        XCTAssertEqual(probe.toolCalls[0].name, "web-search")
        XCTAssertEqual(probe.toolCalls[0].arguments["question"] as? String, "联网搜索今天最新的 Swift 6.2 发布亮点")
        XCTAssertEqual(probe.toolCalls[0].arguments["planned_queries"] as? [String], ["Swift 6.2 发布亮点", "Swift 6.2 concurrency Span"])

        // 真实 HTTP 线迹校验：搜索引擎 + 2 篇原文 HTML 抓取
        let wire = RealWebSkillMockURLProtocol.snapshotRequests()
        XCTAssertTrue(wire.contains(where: { $0.host == "www.bing.com" && $0.path == "/search" }))
        XCTAssertTrue(wire.contains(where: { $0.host == "swift.org" && $0.path == "/blog/swift-6-2" }))
        XCTAssertTrue(wire.contains(where: { $0.host == "developer.apple.com" && $0.path == "/news/swift-6-2" }))

        // 消息历史中真实 .skillResult 证据包校验
        let webSkillResult = try XCTUnwrap(engine.messages.first(where: {
            $0.role == .skillResult && $0.skillResultKind == .toolExecution && $0.skillName == "web-search"
        }))
        let detailJSON = try Self.decodeJSON(webSkillResult.content)
        let pack = try XCTUnwrap(detailJSON["evidence_pack"] as? [String: Any])
        XCTAssertEqual(pack["sufficiency"] as? String, "sufficient")
        XCTAssertEqual(pack["fetched_document_count"] as? Int, 2)
        XCTAssertEqual(detailJSON["answerability"] as? String, "direct")
        XCTAssertTrue(engine.messages.contains(where: { $0.role == .system && $0.content == "done" }))

        // === 结果双断言 ===
        let finalReply = latestAssistantReply(in: engine)
        XCTAssertTrue(finalReply.hasPrefix("总结\n"), "Final reply must begin with 总结 section: \(finalReply)")
        XCTAssertTrue(finalReply.contains("40%"))
        XCTAssertTrue(finalReply.contains("22%"))
        XCTAssertFalse(finalReply.contains("[此处待补充]"), "Repaired reply must eliminate placeholder")

        let sections = WebAnswerValidator.splitWebAnswerSections(finalReply)
        XCTAssertNotNil(sections.sources, "Final reply must include deterministic 引用网址 section")
        XCTAssertFalse(sections.body.contains("https://"), "Summary body must have all inline URLs stripped")
        XCTAssertFalse(WebAnswerValidator.bodyContainsInlineSourceMarker(sections.body),
                       "Summary body must have inline '(来源：...)' parentheticals stripped")
        XCTAssertTrue(sections.sources?.contains("[swift.org](https://swift.org/blog/swift-6-2)") == true)
        XCTAssertTrue(sections.sources?.contains("[developer.apple.com](https://developer.apple.com/news/swift-6-2)") == true)

        let postValidation = WebAnswerValidator.validateGroundedWebAnswer(
            finalReply,
            toolName: "web-search",
            toolResultDetail: webSkillResult.content,
            language: .zhHans
        )
        XCTAssertTrue(postValidation.issues.isEmpty, "Final reply must satisfy all validator contracts, got issues: \(postValidation.issues)")
        XCTAssertEqual(engine.coordinator.sessionState, .ready(modelID: ModelDescriptor.gemma4E2B.id, backend: "cpu"))
    }

    /// 1D. 端到端 `web-search` 弱结果（needs_fetch）→ 自动 `web-fetch` 失败 → `WebResearchCoordinator` 二次重搜去重 →
    ///     二轮真实 `WebTools.searchCanonical` + `WebPageRAG.fetchDocuments` 成功 → 策展 + 校验输出。
    func testWebSearch_E2E_AgentEngine_NeedsFetch_AutoFetchFailure_ReplanSecondPass_And_RAGSuccess() async throws {
        let freshPubDate = Self.rfc822DateString(hoursAgo: 2)
        let freshISO = iso8601String(from: Date().addingTimeInterval(-3600))
        let todayZh = Self.chineseDateString()

        installWebProtocol { req in
            if req.host == "www.bing.com" && req.path == "/search" {
                let q = req.queryItems["q"] ?? ""
                if q.contains("benchmark") || q.contains("watts") {
                    // 第二轮重搜返回深度评测原文
                    let xml = Self.rssXML(items: [
                        (
                            title: "PhoneClaw NPU 2026 benchmark review: 28.5 tokens/s @ 2.4 watts",
                            link: "https://benchmarks.example.com/2026/phoneclaw-npu-review",
                            description: "PhoneClaw NPU 2026 benchmark 实测达到 28.5 tokens/s，满载功耗仅 2.4 watts (2.4W)，\(todayZh)发布。",
                            pubDate: freshPubDate,
                            cdata: false
                        )
                    ])
                    return .response(status: 200, contentType: "application/rss+xml; charset=utf-8", body: xml)
                }
                // 第一轮搜索返回浅层入口页 + 一条非首页短摘要 news.example.com（HTTP 403）：
                // 让 WebPageRAG.fetchDocuments 与 ToolChain.automaticWebFetchFromSearchResult 均真实命中 news.example.com 后再落入二次重搜！
                let xml = Self.rssXML(items: [
                    (
                        title: "PhoneClaw NPU 频道首页",
                        link: "https://portal.example.com/npu",
                        description: "查看频道动态。",
                        pubDate: freshPubDate,
                        cdata: false
                    ),
                    (
                        title: "芯片资讯导航页",
                        link: "https://index.example.org/chips",
                        description: "进入导航。",
                        pubDate: freshPubDate,
                        cdata: false
                    ),
                    (
                        title: "PhoneClaw NPU 基准预告",
                        link: "https://news.example.com/2026/phoneclaw-npu-brief",
                        description: "PhoneClaw NPU 基准测试初步预告，详细测试成绩见正文。",
                        pubDate: freshPubDate,
                        cdata: false
                    )
                ])
                return .response(status: 200, contentType: "application/rss+xml; charset=utf-8", body: xml)
            }
            if req.host == "www.bing.com" && req.path == "/news/search" {
                return .response(status: 200, contentType: "application/rss+xml", body: Self.rssXML(items: []))
            }
            if req.host == "html.duckduckgo.com" {
                return .response(status: 200, contentType: "text/html", body: "<html><body></body></html>")
            }
            if req.host == "portal.example.com" || req.host == "news.example.com" {
                return .response(status: 403, contentType: "text/plain", body: "Forbidden")
            }
            if req.host == "index.example.org" {
                return .response(status: 200, contentType: "text/html", body: "<html><body><p>Please enable JavaScript to continue</p></body></html>")
            }
            if req.host == "benchmarks.example.com" {
                return .response(
                    status: 200,
                    contentType: "text/html; charset=utf-8",
                    body: Self.articleHTML(
                        title: "PhoneClaw NPU 2026 Benchmark Review",
                        publishedISO: freshISO,
                        paragraphs: [
                            "2026 年 PhoneClaw NPU 能效 benchmark 实测结果于 \(todayZh) 正式公布：在 4-bit 量化模式下平均解码速度达到 28.5 tokens/s，持续满载功耗仅为 2.4 watts (2.4W)，每瓦吞吐表现领跑同代移动端加速器。",
                            "与上一代移动端推理方案相比，PhoneClaw NPU 在长上下文预填充阶段能耗降低 38%，连续运行三十分钟基准负载后机身温控稳定在 39.2℃ 以下，未出现明显降频波动。",
                            "完整 benchmark 报告同时对比了 2B 与 4B 端侧模型在不同量化精度下的延迟与 watts 功耗曲线，证实 PhoneClaw NPU 在低功耗离线智能体场景中具备显著优势。"
                        ]
                    )
                )
            }
            return .response(status: 404, contentType: "text/plain", body: "Not Found")
        }

        let (engine, inference, _) = try await makeReadyEngine()
        let stageTrace = LockedBox<[String]>([])

        inference.generateHandler = { prompt in
            let output: String
            if prompt.contains("你是联网搜索查询规划器") {
                stageTrace.withValue { $0.append("initial_plan") }
                output = #"{"queries":["PhoneClaw NPU 基准"],"freshness":"current"}"#
            } else if prompt.contains("你是联网搜索二次查询规划器") {
                stageTrace.withValue { $0.append("replan") }
                // 故意重复旧词 "PhoneClaw NPU 基准"，验证 WebResearchCoordinator 自动去重只保留新词！
                output = #"{"queries":["PhoneClaw NPU 基准","PhoneClaw NPU benchmark 2026 watts"],"reason":"首轮均为入口页且抓取失败"}"#
            } else if prompt.contains("你正在从联网搜索返回的多个来源里，抽取能回答用户问题的事实") {
                stageTrace.withValue { $0.append("curation") }
                output = "- 2026 年 PhoneClaw NPU 在 4-bit 量化模式下解码速度 28.5 tokens/s，持续满载功耗 2.4W，能耗降低 38% [来源1]。"
            } else if prompt.contains("28.5 tokens/s") || prompt.contains("工具 web-search") {
                stageTrace.withValue { $0.append("synthesis") }
                output = """
                总结
                - 吞吐与功耗：2026 年 PhoneClaw NPU 在 4-bit 量化下实测解码速度 28.5 tokens/s，持续满载功耗 2.4W。
                - 能效表现：长上下文预填充能耗较上代降低 38%，机身温控稳定在 39.2℃ 以下。
                """
            } else {
                stageTrace.withValue { $0.append("r1_tool_call") }
                output = #"<tool_call>{"name":"web-search","arguments":{"query":"PhoneClaw NPU 基准"}}</tool_call>"#
            }
            return AsyncThrowingStream { c in
                c.yield(output)
                c.finish()
            }
        }

        await engine.processInput("联网搜索 2026 年 PhoneClaw NPU 能效基准成绩")
        await waitUntilIdle(engine)

        // === 过程断言 ===
        XCTAssertEqual(stageTrace.value, ["r1_tool_call", "initial_plan", "replan", "curation", "synthesis"],
                       "Expected full replan flow after Pass 1 needs_fetch + failed auto-fetch")
        assertNoMalformedTurnBoundary(in: inference.recordedPrompts)

        let searchResults = engine.messages.filter {
            $0.role == .skillResult && $0.skillResultKind == .toolExecution && $0.skillName == "web-search"
        }
        XCTAssertEqual(searchResults.count, 2, "Messages must record both Pass 1 weak web-search and Pass 2 replanned web-search")

        let pass1JSON = try Self.decodeJSON(searchResults[0].content)
        XCTAssertEqual(pass1JSON["answerability"] as? String, "needs_fetch")
        XCTAssertEqual((pass1JSON["evidence_pack"] as? [String: Any])?["fetched_document_count"] as? Int, 0)

        let pass2JSON = try Self.decodeJSON(searchResults[1].content)
        XCTAssertEqual(pass2JSON["answerability"] as? String, "direct")
        let pass2Plan = try XCTUnwrap(pass2JSON["query_plan"] as? [String: Any])
        XCTAssertEqual(pass2Plan["queries"] as? [String], ["PhoneClaw NPU benchmark 2026 watts"],
                       "Second-pass search must deduplicate previous query 'PhoneClaw NPU 基准'")
        XCTAssertEqual((pass2JSON["evidence_pack"] as? [String: Any])?["fetched_document_count"] as? Int, 1)

        // 验证网络线迹中旧词只发了 1 次 Bing RSS，news.example.com 被 RAG 抓取与 automaticWebFetch 各命中 1 次（共 2 次），新词发了 1 次并成功抓到评测页
        let wire = RealWebSkillMockURLProtocol.snapshotRequests()
        let bingPass1Hits = wire.filter { $0.host == "www.bing.com" && $0.path == "/search" && $0.queryItems["q"] == "PhoneClaw NPU 基准" }
        let bingPass2Hits = wire.filter { $0.host == "www.bing.com" && $0.path == "/search" && $0.queryItems["q"] == "PhoneClaw NPU benchmark 2026 watts" }
        XCTAssertEqual(bingPass1Hits.count, 1)
        XCTAssertEqual(bingPass2Hits.count, 1)
        XCTAssertEqual(wire.filter { $0.host == "news.example.com" }.count, 2,
                       "Non-homepage weak result must be attempted once by WebPageRAG.fetchDocuments and once by automaticWebFetchFromSearchResult before replan")
        XCTAssertTrue(wire.contains(where: { $0.host == "benchmarks.example.com" && $0.path == "/2026/phoneclaw-npu-review" }))

        // === 结果断言 ===
        let reply = latestAssistantReply(in: engine)
        XCTAssertTrue(reply.contains("28.5 tokens/s"))
        XCTAssertTrue(reply.contains("2.4W"))
        XCTAssertTrue(reply.contains("[benchmarks.example.com](https://benchmarks.example.com/2026/phoneclaw-npu-review)"))
    }

    /// 1E. 100% 真实 `AgentEngine.processInput` 端到端：`web-search` (`needs_fetch`) →
    ///     `automaticWebFetchFromSearchResult` 成功抓取 `site-a` → 首答不足 →
    ///     `retryWebAnswerWithFallbackSourceIfNeeded` 排除 `site-a` 并走真实 `WebTools.fetchCanonical` 抓取 `site-b` 重答 →
    ///     `finalizeWebAnswer` 规范输出；以及 302 SSRF / 302 LFI 重定向精确错误码与 DNS Rebinding 零出网阻断。
    func testWebSearch_E2E_AgentEngine_FallbackWebFetchRetry_And_DirectFetchSSRFRedirectBlock() async throws {
        let freshPubDate = Self.rfc822DateString(hoursAgo: 1)
        let slightlyOlderPubDate = Self.rfc822DateString(hoursAgo: 4)
        let freshISO = iso8601String(from: Date().addingTimeInterval(-1800))
        let todayZh = Self.chineseDateString()
        let siteAHits = LockedBox<Int>(0)
        let siteBHits = LockedBox<Int>(0)

        installWebProtocol(reboundHosts: ["rebind.example.com"]) { req in
            if req.host == "www.bing.com" && req.path == "/search" {
                // 返回两条短摘要、无具体数据的非首页候选，使 searchCanonical 首轮返回 answerability=needs_fetch；
                // site-a 发布时间更新（1h ago vs 4h ago）使其按真实 searchResultSort 排第 1 位，
                // 从而驱动真实 ToolChain -> automaticWebFetchFromSearchResult(site-a) -> retryWebAnswerWithFallbackSourceIfNeeded(site-b) 全链路！
                let xml = Self.rssXML(items: [
                    (
                        title: "A. 旗舰耳机评测",
                        link: "https://site-a.example.com/audio/review",
                        description: "旗舰耳机佩戴评测",
                        pubDate: freshPubDate,
                        cdata: false
                    ),
                    (
                        title: "B. 旗舰耳机官方价格",
                        link: "https://site-b.example.com/audio/pricing",
                        description: "旗舰耳机官方价格公布",
                        pubDate: slightlyOlderPubDate,
                        cdata: false
                    )
                ])
                return .response(status: 200, contentType: "application/rss+xml; charset=utf-8", body: xml)
            }
            if req.host == "www.bing.com" && req.path == "/news/search" {
                return .response(status: 200, contentType: "application/rss+xml", body: Self.rssXML(items: []))
            }
            if req.host == "html.duckduckgo.com" {
                return .response(status: 200, contentType: "text/html", body: "<html><body></body></html>")
            }
            if req.host == "site-a.example.com" {
                let hit = siteAHits.withValue { val -> Int in val += 1; return val }
                if hit == 1 {
                    // 第 1 次命中来自 WebPageRAG.fetchDocuments，模拟短暂 503 限流让 searchCanonical 返回 needs_fetch
                    return .response(status: 503, contentType: "text/plain", body: "Temporary Rate Limit")
                }
                // 第 2 次命中来自 ToolChain.automaticWebFetchFromSearchResult：通过正文质量门槛，但正文缺少具体售价
                return .response(
                    status: 200,
                    contentType: "text/html; charset=utf-8",
                    body: Self.articleHTML(
                        title: "旗舰耳机评测摘要与佩戴体验报告",
                        publishedISO: freshISO,
                        paragraphs: [
                            "本次深度评测重点介绍了这款旗舰耳机的佩戴舒适度与主动降噪模式切换体验。整机重量控制在 248g，单次充电连续播放续航时间长达 30 小时，在 \(todayZh) 的实测通勤地铁与长途飞行场景中，头梁夹持力均匀且耳罩透气性出色。",
                            "在声学调校与连接体验方面，旗舰耳机中高频人声解析清晰，低频下潜克制自然，支持空间音频动态头部追踪与多设备低延迟无缝切换功能。附带便携收纳盒与防缠绕线材，做工细节维持旗舰水准。",
                            "不过需要说明的是，本文属于早期工程样机上手评测，虽然不少读者非常关注旗舰耳机官方价格与最终国行零售定价方案，但厂商在发稿前尚未向评测媒体披露官方价格明细，具体发售档位需以官方价格公告页面为准。"
                        ]
                    )
                )
            }
            if req.host == "site-b.example.com" {
                let hit = siteBHits.withValue { val -> Int in val += 1; return val }
                if hit == 1 {
                    // 第 1 次命中来自 WebPageRAG.fetchDocuments，同样短暂 503，保证首轮 searchCanonical 落入 needs_fetch
                    return .response(status: 503, contentType: "text/plain", body: "Temporary Rate Limit")
                }
                // 第 2 次命中来自 retryWebAnswerWithFallbackSourceIfNeeded -> 真实 WebTools.fetchCanonical
                return .response(
                    status: 200,
                    contentType: "text/html; charset=utf-8",
                    body: Self.articleHTML(
                        title: "旗舰耳机官方发售价格与完整参数公告",
                        publishedISO: freshISO,
                        paragraphs: [
                            "旗舰耳机官方价格正式公布：国行标准版官方价格定价 ¥2499，Pro 钛金属限量版官方价格定价 ¥3199，两款配置均于 \(todayZh) 上午 10 点在官网与授权门店同步开启现货预售。",
                            "硬件配置方面，旗舰耳机搭载新一代双核主动降噪芯片，最大宽频降噪深度达到 52dB，整机重量 248g，单次开启降噪续航可达 30 小时，并支持 USB-C 无损数字音频输入与蓝牙 5.4 低延迟传输协议。",
                            "包装清单包含旗舰耳机本体、磁吸航空转换插头、编织双 Type-C 音频充电线与硬质旅行收纳盒，官方同时提供 12 期免息分期以及两年质保延保服务，方便用户按预算选择对应版本。"
                        ]
                    )
                )
            }
            if req.host == "jump.example.com" && req.path == "/to-metadata" {
                return .redirect(status: 302, location: "http://169.254.169.254/latest/meta-data/")
            }
            if req.host == "jump.example.com" && req.path == "/to-file" {
                return .redirect(status: 302, location: "file:///etc/hosts")
            }
            return .response(status: 404, contentType: "text/plain", body: "Not Found")
        }

        // === 5A: 100% 真实 processInput -> searchCanonical -> automaticWebFetch(site-a) -> fallback retry(site-b) ===
        let (engine, inference, probe) = try await makeReadyEngine()
        let stageTrace = LockedBox<[String]>([])
        inference.generateHandler = { prompt in
            let output: String
            if prompt.contains("你是联网搜索查询规划器") {
                stageTrace.withValue { $0.append("query_plan") }
                output = #"{"queries":["旗舰耳机官方价格"],"freshness":"current"}"#
            } else if prompt.contains("你正在从联网搜索返回的多个来源里") {
                stageTrace.withValue { $0.append("curation") }
                output = "无相关事实"
            } else if prompt.contains("¥2499") {
                stageTrace.withValue { $0.append("fallback_reanswer") }
                output = """
                总结
                - 国行价格：旗舰耳机标准版官方定价 ¥2499，Pro 钛金属限量版定价 ¥3199。
                - 发售与规格：\(todayZh)开启预售，主动降噪深度 52dB，续航 30 小时。
                """
            } else if prompt.contains("248g") || prompt.contains("工具 web-fetch") {
                stageTrace.withValue { $0.append("first_fetch_insufficient") }
                output = "总结\n- 抱歉，页面中没有提供旗舰耳机的具体官方价格。"
            } else {
                stageTrace.withValue { $0.append("r1_search") }
                output = #"<tool_call>{"name":"web-search","arguments":{"query":"旗舰耳机官方价格"}}</tool_call>"#
            }
            return AsyncThrowingStream { c in
                c.yield(output)
                c.finish()
            }
        }

        await engine.processInput("联网搜索今天最新的旗舰耳机官方价格是多少")
        await waitUntilIdle(engine)

        // 过程断言：完整走通真实 searchCanonical -> automaticWebFetchFromSearchResult(site-a) -> first_fetch_insufficient -> fallback(site-b)
        XCTAssertEqual(engine.lastTurnMatchedSkillIds, ["web-search"])
        XCTAssertEqual(probe.toolCalls.map(\.name), ["web-search"])
        XCTAssertEqual(
            stageTrace.value,
            ["r1_search", "query_plan", "first_fetch_insufficient", "fallback_reanswer"],
            "Must execute full real processInput -> search -> auto-fetch(site-a) -> insufficient synthesis -> fallback(site-b)"
        )
        assertNoMalformedTurnBoundary(in: inference.recordedPrompts)

        // 消息历史必须同时记录 web-search(needs_fetch) + auto-fetch(site-a) + fallback web-fetch(site-b)
        let searchSkillResults = engine.messages.filter { $0.role == .skillResult && $0.skillName == "web-search" }
        let fetchSkillResults = engine.messages.filter { $0.role == .skillResult && $0.skillName == "web-fetch" }
        XCTAssertEqual(searchSkillResults.count, 1)
        if let firstSearch = searchSkillResults.first {
            XCTAssertEqual(try Self.decodeJSON(firstSearch.content)["answerability"] as? String, "needs_fetch")
        }
        XCTAssertEqual(fetchSkillResults.count, 2, "Must record both automatic web-fetch (site-a) and fallback web-fetch (site-b)")
        if fetchSkillResults.count >= 2 {
            XCTAssertEqual(try Self.decodeJSON(fetchSkillResults[0].content)["url"] as? String, "https://site-a.example.com/audio/review")
            XCTAssertEqual(try Self.decodeJSON(fetchSkillResults[1].content)["url"] as? String, "https://site-b.example.com/audio/pricing")
        }

        // 网络线迹：site-a 与 site-b 各 2 次（1 次 RAG 503 + 1 次真实 web-fetch 200），site-a 绝不在 fallback 中被重抓
        XCTAssertEqual(siteAHits.value, 2, "site-a: 1 RAG 503 + 1 automaticWebFetch 200; must NOT be fetched again in fallback")
        XCTAssertEqual(siteBHits.value, 2, "site-b: 1 RAG 503 + 1 retryWebAnswerWithFallbackSourceIfNeeded 200")

        // 结果断言：最终回复包含 site-b 真实价格并引用 site-b
        let reply5A = latestAssistantReply(in: engine)
        XCTAssertTrue(reply5A.contains("¥2499"))
        XCTAssertTrue(reply5A.contains("¥3199"))
        XCTAssertTrue(reply5A.contains("[site-b.example.com](https://site-b.example.com/audio/pricing)"))
        XCTAssertEqual(engine.coordinator.sessionState, .ready(modelID: ModelDescriptor.gemma4E2B.id, backend: "cpu"))

        // === 5B: 直接 web-fetch 302 SSRF 跳转 & 302 LFI 跳转精确错误码拦截 + DNS Rebinding 零出网阻断 ===
        let (engineSSRF, inferenceSSRF, probeSSRF) = try await makeReadyEngine()
        probe.reset()
        inferenceSSRF.generateHandler = { _ in
            AsyncThrowingStream { c in
                c.yield(#"<tool_call>{"name":"web-fetch","arguments":{"url":"https://jump.example.com/to-metadata"}}</tool_call>"#)
                c.finish()
            }
        }
        await engineSSRF.processInput("读取这个网页 https://jump.example.com/to-metadata")
        await waitUntilIdle(engineSSRF)

        XCTAssertEqual(engineSSRF.lastTurnMatchedSkillIds, ["web-search"])
        XCTAssertEqual(probeSSRF.toolCalls.map(\.name), ["web-fetch"])
        let ssrfResult = try XCTUnwrap(engineSSRF.messages.last(where: { $0.role == .skillResult && $0.skillName == "web-fetch" }))
        let ssrfJSON = try Self.decodeJSON(ssrfResult.content)
        XCTAssertEqual(ssrfJSON["success"] as? Bool, false)
        XCTAssertEqual(ssrfJSON["error_code"] as? String, "WEB_FETCH_BLOCKED_URL",
                       "302 redirect to private IP must classify as WEB_FETCH_BLOCKED_URL, matching direct SSRF rejection")
        XCTAssertFalse(
            RealWebSkillMockURLProtocol.snapshotRequests().contains(where: { $0.host == "169.254.169.254" }),
            "Redirected private metadata IP must NEVER be contacted"
        )
        let ssrfReply = latestAssistantReply(in: engineSSRF)
        XCTAssertTrue(ssrfReply.contains("不能读取本机或局域网地址") || ssrfReply.contains("禁止访问本机或局域网地址"))

        // 302 -> file:// LFI 重定向精确返回 WEB_FETCH_UNSUPPORTED_SCHEME
        let lfiRedirectRes = await WebTools.fetchCanonical(["url": "https://jump.example.com/to-file"])
        XCTAssertFalse(lfiRedirectRes.success)
        XCTAssertEqual(lfiRedirectRes.errorCode, "WEB_FETCH_UNSUPPORTED_SCHEME")

        // DNS Rebinding 直接调用 fetchCanonical：零出网阻断
        let reqCountBeforeRebind = RealWebSkillMockURLProtocol.snapshotRequests().count
        let rebindRes = await WebTools.fetchCanonical(["url": "https://rebind.example.com/internal"])
        XCTAssertFalse(rebindRes.success)
        XCTAssertEqual(rebindRes.errorCode, "WEB_FETCH_BLOCKED_URL")
        XCTAssertEqual(RealWebSkillMockURLProtocol.snapshotRequests().count, reqCountBeforeRebind,
                       "DNS-rebound private IP must be blocked before opening any HTTP request")
    }

    /// 1F. 真实 `WebTools.searchCanonical` / `WebPageRAG.fetchDocuments` / `WebResearchCoordinator` 极端边界：
    ///     畸形/非 UTF-8 RSS 容错降级 + 重定向死循环 (>5 跳) 阻断 + RAG 流式 2 MB 内存封顶防 OOM +
    ///     任务取消立即终止检索/抓取循环（零尾部出网）。
    func testWebSearch_RealSearchCanonical_MalformedRSS_RedirectLoop_RAGStreamingByteCap_And_Cancellation() async throws {
        let freshPubDate = Self.rfc822DateString(hoursAgo: 1)
        let freshISO = iso8601String(from: Date().addingTimeInterval(-1800))
        let todayZh = Self.chineseDateString()
        let stallEntered = XCTestExpectation(description: "First stalling network call started")
        let stallMode = LockedBox<Bool>(false)
        let autoFetchStallEntered = XCTestExpectation(description: "First auto-fetch stalling call started")

        let hugePrefixHTML = """
        <!DOCTYPE html><html><head><title>Large Stream Benchmark Article</title>
        <meta property="article:published_time" content="\(freshISO)"></head><body><article>
        <p>PhoneClaw 流式防 OOM 实测：SafeStreamingFetchDelegate 在 2 MB 上限处精确截断超大网页响应，峰值内存保持在安全阈值内，端侧吞吐维持 32 tokens/s，\(todayZh)通过全部稳定性验证。</p>
        <p>在真实网络环境中，部分站点会返回数兆甚至数十兆的无界响应体；通过逐块流式计数与及时取消 URLSessionDataTask，PhoneClaw 能够在保留前部可读正文的同时杜绝 Jetsam 强杀。</p>
        <p>
        """

        installWebProtocol { req in
            if stallMode.value {
                if req.host == "www.bing.com" && req.path == "/search" {
                    return .stalling { stallEntered.fulfill() }
                }
                if req.host == "slow-1.example.com" {
                    return .stalling { autoFetchStallEntered.fulfill() }
                }
                return .response(status: 200, contentType: "text/html", body: "<html><body>Should never be reached after cancel</body></html>")
            }

            // 1) Bing Web RSS 返回非法 UTF-8 + 截断畸形 XML -> 必须静默降级为 0 条并回退到 Bing News RSS
            if req.host == "www.bing.com" && req.path == "/search" {
                let corruptedBytes = Data([0xFF, 0xFE, 0x3C, 0x72, 0x73, 0x73, 0x3E, 0x3C, 0x69, 0x74, 0x65, 0x6D, 0x3E, 0x80, 0x81])
                return .rawData(status: 200, contentType: "application/rss+xml", data: corruptedBytes)
            }
            // 2) Bing News RSS 返回两条候选：一条 4 MB 超大流式页面 + 一条重定向死循环页
            if req.host == "www.bing.com" && req.path == "/news/search" {
                let xml = Self.rssXML(items: [
                    (
                        title: "PhoneClaw 流式防 OOM 2MB 截断实测",
                        link: "https://huge.example.com/posts/streaming-cap",
                        description: "SafeStreamingFetchDelegate 在 2 MB 处截断超大响应并保留前部正文，\(todayZh)发布。",
                        pubDate: freshPubDate,
                        cdata: false
                    ),
                    (
                        title: "PhoneClaw 重定向死循环测试页",
                        link: "https://loop.example.com/hop/1",
                        description: "PhoneClaw 重定向循环测试条目，\(todayZh)发布。",
                        pubDate: freshPubDate,
                        cdata: false
                    )
                ])
                return .response(status: 200, contentType: "application/rss+xml; charset=utf-8", body: xml)
            }
            if req.host == "html.duckduckgo.com" {
                return .response(status: 200, contentType: "text/html", body: "<html><body></body></html>")
            }
            // 3) 4 MB 超大流（32 × 128 KB），验证 SafeStreamingFetchDelegate 在 2 MB 上限处取消传输
            if req.host == "huge.example.com" {
                return .chunkedStream(
                    status: 200,
                    contentType: "text/html; charset=utf-8",
                    prefixUTF8: hugePrefixHTML,
                    padByte: 0x20, // ASCII space, trimmed cleanly by readableText
                    chunkSize: 128 * 1024,
                    totalChunks: 32 // 4 MB total if uncancelled
                )
            }
            // 4) 重定向死循环 (> maxAllowedRedirects = 5)
            if req.host == "loop.example.com" {
                let hop = Int(req.path.split(separator: "/").last ?? "1") ?? 1
                return .redirect(status: 302, location: "https://loop.example.com/hop/\(hop + 1)")
            }
            return .response(status: 404, contentType: "text/plain", body: "Not Found")
        }

        // Case A: 畸形/非 UTF-8 RSS 容错 + 4 MB RAG 流式 2 MB 封顶 + 重定向死循环阻断
        let edgeResult = await WebTools.searchCanonical([
            "query": "PhoneClaw 流式",
            "question": "今天最新的 PhoneClaw 流式测试",
            "planned_queries": ["PhoneClaw 流式"]
        ])
        XCTAssertTrue(edgeResult.success)
        let edgeJSON = try Self.decodeJSON(edgeResult.detail)
        let edgeErrors = try XCTUnwrap(edgeJSON["provider_errors"] as? [String])
        XCTAssertTrue(edgeErrors.contains(where: { $0.contains("bing-rss") && $0.contains(": empty") }),
                      "Corrupted/non-UTF-8 Bing RSS XML must degrade gracefully to empty and fall back")

        let edgePack = try XCTUnwrap(edgeJSON["evidence_pack"] as? [String: Any])
        XCTAssertEqual(edgePack["fetched_document_count"] as? Int, 1,
                       "Huge stream doc must succeed via prefix truncation while redirect-loop doc must fail")
        XCTAssertEqual(edgePack["failed_fetch_count"] as? Int, 1,
                       "Redirect-loop URL (>5 hops) must fail and increment failed_fetch_count")
        let edgeChunks = try XCTUnwrap(edgePack["chunks"] as? [[String: Any]])
        XCTAssertTrue(edgeChunks.contains(where: { ($0["text"] as? String)?.contains("SafeStreamingFetchDelegate") == true }),
                      "Truncated 2 MB stream must still preserve readable prefix article chunks")

        // 流式字节上限过程断言：绝不拉完整个 4 MB 流
        let streamedBytes = RealWebSkillMockURLProtocol.snapshotStreamedBytes()
        XCTAssertGreaterThanOrEqual(streamedBytes, WebTools.defaultMaxFetchBytes)
        XCTAssertLessThan(streamedBytes, 3_200_000, "SafeStreamingFetchDelegate must cancel task promptly after 2 MB cap instead of buffering all 4 MB")

        // 重定向循环过程断言：不超过 initial + 5 hops，直接调用 fetchCanonical 返回 WEB_FETCH_FAILED + 重定向错误描述
        let loopHits = RealWebSkillMockURLProtocol.snapshotRequests().filter { $0.host == "loop.example.com" }
        XCTAssertLessThanOrEqual(loopHits.count, WebTools.maxAllowedRedirects + 1,
                                 "Redirect loop must halt at maxAllowedRedirects (5 hops)")
        let loopFetch = await WebTools.fetchCanonical(["url": "https://loop.example.com/hop/1"])
        XCTAssertFalse(loopFetch.success)
        XCTAssertEqual(loopFetch.errorCode, "WEB_FETCH_FAILED")
        XCTAssertTrue(loopFetch.detail.contains("重定向次数过多") || loopFetch.detail.contains("Too many webpage redirects"))

        // Case B: 任务取消 — WebTools.searchCanonical 立即中止（零后续 planned_query / provider / RAG 请求）
        stallMode.value = true
        let reqCountBeforeSearchCancel = RealWebSkillMockURLProtocol.snapshotRequests().count
        let searchTask = Task {
            await WebTools.searchCanonical([
                "query": "cancel test",
                "planned_queries": ["cancel q1", "cancel q2", "cancel q3"]
            ])
        }
        await fulfillment(of: [stallEntered], timeout: 2.0)
        searchTask.cancel()
        let cancelledSearch = await searchTask.value
        XCTAssertFalse(cancelledSearch.success)
        XCTAssertEqual(cancelledSearch.errorCode, "WEB_SEARCH_CANCELLED",
                       "Cancelled searchCanonical must return WEB_SEARCH_CANCELLED immediately")
        let searchCancelWire = Array(RealWebSkillMockURLProtocol.snapshotRequests().dropFirst(reqCountBeforeSearchCancel))
        XCTAssertEqual(searchCancelWire.count, 1,
                       "Cancelled searchCanonical must NOT spin through remaining providers or planned queries: \(searchCancelWire.map(\.url))")

        // Case C: 任务取消 — WebResearchCoordinator.automaticWebFetchFromSearchResult 立即中止（零后续候选 URL 请求）
        let (cancelEngine, _, _) = try await makeReadyEngine()
        let multiURLSearchDetail = successPayload(
            result: "needs fetch",
            extras: [
                "answerability": "needs_fetch",
                "results": [
                    ["rank": 1, "title": "Slow 1", "url": "https://slow-1.example.com/a/1", "host": "slow-1.example.com", "snippet": "brief", "confidence": "medium", "query_relevant": true, "is_homepage_like": false],
                    ["rank": 2, "title": "Slow 2", "url": "https://slow-2.example.com/a/2", "host": "slow-2.example.com", "snippet": "brief", "confidence": "medium", "query_relevant": true, "is_homepage_like": false],
                    ["rank": 3, "title": "Slow 3", "url": "https://slow-3.example.com/a/3", "host": "slow-3.example.com", "snippet": "brief", "confidence": "medium", "query_relevant": true, "is_homepage_like": false]
                ]
            ]
        )
        let reqCountBeforeAutoFetchCancel = RealWebSkillMockURLProtocol.snapshotRequests().count
        let autoFetchTask = Task { @MainActor in
            await cancelEngine.automaticWebFetchFromSearchResult(multiURLSearchDetail, userQuestion: "测试取消")
        }
        await fulfillment(of: [autoFetchStallEntered], timeout: 2.0)
        autoFetchTask.cancel()
        let autoFetchOutcome = await autoFetchTask.value
        XCTAssertNil(autoFetchOutcome, "Cancelled automaticWebFetchFromSearchResult must return nil")
        let autoFetchWire = Array(RealWebSkillMockURLProtocol.snapshotRequests().dropFirst(reqCountBeforeAutoFetchCancel))
        XCTAssertEqual(autoFetchWire.map(\.host), ["slow-1.example.com"],
                       "Cancelled automaticWebFetchFromSearchResult must NOT continue looping to slow-2 / slow-3")
    }

    /// 1G. 端到端 `web-search` 极端恢复路径：
    ///     全三引擎同时失败（真实 AgentEngine 优雅收尾、零后续推理、事务提交）+
    ///     QueryPlan 畸形 JSON 回退 `tool_default` + 合成空回复触发 `WebGroundedFallbackFormatter` 兜底输出。
    func testWebSearch_E2E_AgentEngine_AllProvidersFailed_ToolDefaultPlan_And_EmptySynthesisFallback() async throws {
        let freshPubDate = Self.rfc822DateString(hoursAgo: 1)
        let freshISO = iso8601String(from: Date().addingTimeInterval(-1800))
        let todayZh = Self.chineseDateString()
        let failAllMode = LockedBox<Bool>(true)

        installWebProtocol { req in
            if failAllMode.value {
                if req.host == "www.bing.com" && req.path == "/search" {
                    return .error(.timedOut)
                }
                if req.host == "www.bing.com" && req.path == "/news/search" {
                    return .response(status: 503, contentType: "text/plain", body: "Service Unavailable")
                }
                if req.host == "html.duckduckgo.com" {
                    return .response(status: 200, contentType: "text/html", body: "<html><body>anomaly-modal</body></html>")
                }
                return .response(status: 404, contentType: "text/plain", body: "Unexpected")
            }

            // Phase 2: tool_default + empty synthesis fallback
            if req.host == "www.bing.com" && req.path == "/search" {
                let xml = Self.rssXML(items: [
                    (
                        title: "Swift 6.2 端侧并发实测报告",
                        link: "https://fallback-doc.example.com/posts/swift-6-2",
                        description: "Swift 6.2 实测编译提速 38%，端侧峰值内存下降 140 MB，\(todayZh)发布。",
                        pubDate: freshPubDate,
                        cdata: false
                    )
                ])
                return .response(status: 200, contentType: "application/rss+xml; charset=utf-8", body: xml)
            }
            if req.host == "www.bing.com" && req.path == "/news/search" {
                return .response(status: 200, contentType: "application/rss+xml", body: Self.rssXML(items: []))
            }
            if req.host == "html.duckduckgo.com" {
                return .response(status: 200, contentType: "text/html", body: "<html><body></body></html>")
            }
            if req.host == "fallback-doc.example.com" {
                return .response(
                    status: 200,
                    contentType: "text/html; charset=utf-8",
                    body: Self.articleHTML(
                        title: "Swift 6.2 端侧并发实测报告",
                        publishedISO: freshISO,
                        paragraphs: [
                            "Swift 6.2 端侧并发实测报告显示，增量编译速度提升 38%，运行时峰值内存下降 140 MB，适用于 iOS 26.5 多模态端侧推理管线。",
                            "完整报告提供了 Xcode 26 工程迁移指南、并发隔离诊断规则与不同芯片档位的吞吐对比数据，帮助开发团队平滑过渡。"
                        ]
                    )
                )
            }
            return .response(status: 404, contentType: "text/plain", body: "Not Found")
        }

        // === Phase 1: 全三引擎同时失败 ===
        let (failEngine, failInference, failProbe) = try await makeReadyEngine()
        let failStages = LockedBox<[String]>([])
        failInference.generateHandler = { prompt in
            let output: String
            if prompt.contains("你是联网搜索查询规划器") {
                failStages.withValue { $0.append("query_plan") }
                output = #"{"queries":["今天国际科技动态"],"freshness":"current"}"#
            } else {
                failStages.withValue { $0.append("r1_search") }
                output = #"<tool_call>{"name":"web-search","arguments":{"query":"今天国际科技动态"}}</tool_call>"#
            }
            return AsyncThrowingStream { c in c.yield(output); c.finish() }
        }

        await failEngine.processInput("联网搜索今天国际科技动态")
        await waitUntilIdle(failEngine)

        // 过程断言：3 个引擎全部真实出网，0 RAG 抓页，失败后立即收敛（绝不进入 curation/synthesis）
        XCTAssertEqual(failStages.value, ["r1_search", "query_plan"])
        XCTAssertEqual(failProbe.toolCalls.map(\.name), ["web-search"])
        let wireFail = RealWebSkillMockURLProtocol.snapshotRequests()
        XCTAssertTrue(wireFail.contains(where: { $0.host == "www.bing.com" && $0.path == "/search" }))
        XCTAssertTrue(wireFail.contains(where: { $0.host == "www.bing.com" && $0.path == "/news/search" }))
        XCTAssertTrue(wireFail.contains(where: { $0.host == "html.duckduckgo.com" }))

        let failSkillResult = try XCTUnwrap(failEngine.messages.first(where: { $0.role == .skillResult && $0.skillName == "web-search" }))
        let failJSON = try Self.decodeJSON(failSkillResult.content)
        XCTAssertEqual(failJSON["success"] as? Bool, false)
        XCTAssertEqual(failJSON["error_code"] as? String, "WEB_SEARCH_FAILED")
        let allErrors = try XCTUnwrap(failJSON["provider_errors"] as? [String])
        XCTAssertGreaterThanOrEqual(allErrors.count, 3)

        // 结果断言：用户收到诚实失败提示，且状态机/事务完全归零
        XCTAssertTrue(latestAssistantReply(in: failEngine).contains("实时搜索失败"))
        XCTAssertFalse(failEngine.isProcessing)
        XCTAssertFalse(failEngine.hasActiveTransaction)
        XCTAssertEqual(failEngine.coordinator.sessionState, .ready(modelID: ModelDescriptor.gemma4E2B.id, backend: "cpu"))

        // === Phase 2: QueryPlan 畸形 JSON -> tool_default 回退 + 合成空回复 -> WebGroundedFallbackFormatter 兜底 ===
        await WebTools.providerCircuitBreaker.reset()
        failAllMode.value = false
        let (fbEngine, fbInference, _) = try await makeReadyEngine()
        fbInference.generateHandler = { prompt in
            let output: String
            if prompt.contains("你是联网搜索查询规划器") {
                output = "NOT VALID JSON AT ALL"
            } else if prompt.contains("你正在从联网搜索返回的多个来源里") {
                output = "无相关事实"
            } else if prompt.contains("工具 web-search") || prompt.contains("38%") {
                output = "   " // 刻意返回空白，验证 WebGroundedFallbackFormatter 兜底格式化！
            } else {
                output = #"<tool_call>{"name":"web-search","arguments":{"query":"Swift 6.2 端侧并发"}}</tool_call>"#
            }
            return AsyncThrowingStream { c in c.yield(output); c.finish() }
        }

        await fbEngine.processInput("联网搜索今天最新的 Swift 6.2 端侧并发")
        await waitUntilIdle(fbEngine)

        let fbResultMsg = try XCTUnwrap(fbEngine.messages.first(where: { $0.role == .skillResult && $0.skillName == "web-search" }))
        let fbJSON = try Self.decodeJSON(fbResultMsg.content)
        XCTAssertEqual((fbJSON["query_plan"] as? [String: Any])?["planner"] as? String, "tool_default",
                       "Malformed model query plan JSON must fall back cleanly to tool_default")

        let fbReply = latestAssistantReply(in: fbEngine)
        XCTAssertTrue(fbReply.hasPrefix("总结\n"), "Empty synthesis must fall back to structured 总结 section: \(fbReply)")
        XCTAssertTrue(fbReply.contains("38%") || fbReply.contains("140 MB"),
                      "WebGroundedFallbackFormatter must surface best RAG evidence chunk: \(fbReply)")
        XCTAssertTrue(fbReply.contains("[fallback-doc.example.com](https://fallback-doc.example.com/posts/swift-6-2)"))
    }

    /// 1H. 多语言端到端 `web-search`（English `.en` + Japanese `.ja`）：
    ///     验证真实 HTTP 请求的区域/语言锁（`kl` / `setlang` / `cc` / `Accept-Language`）与
    ///     `WebGroundedAnswerValidator` 非中文语言冲突检出修复及 `Summary`/`Sources`、`まとめ`/`出典` 两段契约。
    func testWebSearch_E2E_AgentEngine_EnglishAndJapaneseLocales_ProviderParamsAndValidatorRepair() async throws {
        let freshPubDate = Self.rfc822DateString(hoursAgo: 1)
        let freshISO = iso8601String(from: Date().addingTimeInterval(-1800))
        let todayEn = Self.englishDateString()

        installWebProtocol { req in
            if req.host == "www.bing.com" && req.path == "/search" {
                let xml = Self.rssXML(items: [
                    (
                        title: "Swift 6.2 Concurrency Official Benchmarks",
                        link: "https://swift-intl.example.org/blog/swift-6-2-benchmarks",
                        description: "Swift 6.2 cuts incremental build times by 40% and lowers runtime peak RAM by 150 MB on \(todayEn).",
                        pubDate: freshPubDate,
                        cdata: false
                    )
                ])
                return .response(status: 200, contentType: "application/rss+xml; charset=utf-8", body: xml)
            }
            if req.host == "www.bing.com" && req.path == "/news/search" {
                return .response(status: 200, contentType: "application/rss+xml", body: Self.rssXML(items: []))
            }
            if req.host == "html.duckduckgo.com" {
                return .response(status: 200, contentType: "text/html", body: "<html><body></body></html>")
            }
            if req.host == "swift-intl.example.org" {
                return .response(
                    status: 200,
                    contentType: "text/html; charset=utf-8",
                    body: Self.articleHTML(
                        title: "Swift 6.2 Concurrency Official Benchmarks",
                        publishedISO: freshISO,
                        paragraphs: [
                            "Swift 6.2 introduces approachable concurrency defaults and reduces incremental build latency by 40% across large iOS workspaces tested on \(todayEn).",
                            "New InlineArray and Span zero-copy memory primitives trim runtime peak memory usage by 150 MB for on-device multimodal inference engines."
                        ]
                    )
                )
            }
            return .response(status: 404, contentType: "text/plain", body: "Not Found")
        }

        // === 1H-EN: English locale ===
        LanguageService.shared.setTemporaryLanguageForCurrentProcess(.en)
        let (enEngine, enInference, _) = try await makeReadyEngine()
        let enStages = LockedBox<[String]>([])
        enInference.generateHandler = { prompt in
            let output: String
            if prompt.contains("query planner") {
                enStages.withValue { $0.append("query_plan") }
                output = #"{"queries":["Swift 6.2 concurrency benchmarks"],"freshness":"current"}"#
            } else if prompt.contains("You are extracting the facts") {
                enStages.withValue { $0.append("curation") }
                output = "- Swift 6.2 reduces incremental build latency by 40% and lowers peak memory usage by 150 MB [source1]."
            } else if prompt.contains("You are repairing a web-grounded answer") || prompt.contains("Answer language does not match") {
                enStages.withValue { $0.append("repair") }
                output = """
                Summary
                - Build performance: Swift 6.2 reduces incremental build latency by 40% across large iOS workspaces.
                - Memory savings: InlineArray and Span primitives lower peak runtime memory by 150 MB.
                """
            } else if prompt.contains("web-search") && prompt.contains("40%") {
                enStages.withValue { $0.append("synthesis_wrong_lang") }
                // 刻意输出纯中文草稿 -> 触发 English validator 语言冲突修复！
                output = "这是一段中文草稿，故意违反英文会话语言契约，触发英文修复器重写为规范双段结构。"
            } else {
                enStages.withValue { $0.append("r1_search") }
                output = #"<tool_call>{"name":"web-search","arguments":{"query":"Swift 6.2 concurrency benchmarks"}}</tool_call>"#
            }
            return AsyncThrowingStream { c in c.yield(output); c.finish() }
        }

        await enEngine.processInput("Search online for today's latest Swift 6.2 concurrency benchmarks")
        await waitUntilIdle(enEngine)

        let enWire = RealWebSkillMockURLProtocol.snapshotRequests()
        let enBing = try XCTUnwrap(enWire.first(where: { $0.host == "www.bing.com" && $0.path == "/search" }))
        XCTAssertEqual(enBing.queryItems["setlang"], "en-US")
        XCTAssertEqual(enBing.queryItems["cc"], "US")
        XCTAssertTrue(enBing.acceptLanguageHeader?.hasPrefix("en-US") == true)
        let enDDG = try XCTUnwrap(enWire.first(where: { $0.host == "html.duckduckgo.com" }))
        XCTAssertEqual(enDDG.queryItems["kl"], "us-en")
        XCTAssertEqual(enDDG.queryItems["df"], "d")

        XCTAssertTrue(enStages.value.contains("repair"), "English validator must repair Chinese draft, stages=\(enStages.value)")
        let enReply = latestAssistantReply(in: enEngine)
        XCTAssertTrue(enReply.hasPrefix("Summary\n"), "English reply must start with Summary heading: \(enReply)")
        XCTAssertTrue(enReply.contains("Sources\n"), "English reply must include Sources section: \(enReply)")
        XCTAssertTrue(enReply.contains("[swift-intl.example.org](https://swift-intl.example.org/blog/swift-6-2-benchmarks)"))
        let enResultMsg = try XCTUnwrap(enEngine.messages.first(where: { $0.role == .skillResult && $0.skillName == "web-search" }))
        let enCheck = WebAnswerValidator.validateGroundedWebAnswer(enReply, toolName: "web-search", toolResultDetail: enResultMsg.content, language: .en)
        XCTAssertTrue(enCheck.issues.isEmpty, "Repaired English reply must have 0 validator issues, got: \(enCheck.issues)")

        // === 1H-JA: Japanese locale ===
        let reqCountBeforeJa = RealWebSkillMockURLProtocol.snapshotRequests().count
        LanguageService.shared.setTemporaryLanguageForCurrentProcess(.ja)
        let (jaEngine, jaInference, _) = try await makeReadyEngine()
        let jaStages = LockedBox<[String]>([])
        jaInference.generateHandler = { prompt in
            let output: String
            if prompt.contains("ネット検索クエリのプランナー") {
                jaStages.withValue { $0.append("query_plan") }
                output = #"{"queries":["Swift 6.2 concurrency benchmarks"],"freshness":"current"}"#
            } else if prompt.contains("複数のソースから") {
                jaStages.withValue { $0.append("curation") }
                output = "- Swift 6.2 はインクリメンタルビルドを 40% 高速化し、ピークメモリを 150 MB 削減します [ソース1]。"
            } else if prompt.contains("回答を修復しています") || prompt.contains("回答の言語が現在の会話の言語と一致していません") {
                jaStages.withValue { $0.append("repair") }
                output = """
                まとめ
                - ビルド高速化：Swift 6.2 は大規模 iOS プロジェクトのインクリメンタルビルドを 40% 高速化します。
                - メモリ最適化：InlineArray と Span により、オンデバイス推論時のピークメモリ使用量を 150 MB 削減します。
                """
            } else if prompt.contains("web-search") && prompt.contains("40%") {
                jaStages.withValue { $0.append("synthesis_wrong_lang") }
                // 刻意输出英文草稿 -> 触发 Japanese validator 语言冲突修复！
                output = "Swift 6.2 speeds up incremental builds by 40 percent and trims peak memory usage by 150 MB in on-device workloads."
            } else {
                jaStages.withValue { $0.append("r1_search") }
                output = #"<tool_call>{"name":"web-search","arguments":{"query":"Swift 6.2 concurrency benchmarks"}}</tool_call>"#
            }
            return AsyncThrowingStream { c in c.yield(output); c.finish() }
        }

        await jaEngine.processInput("最新の Swift 6.2 ニュースをウェブ検索して")
        await waitUntilIdle(jaEngine)

        let jaWire = Array(RealWebSkillMockURLProtocol.snapshotRequests().dropFirst(reqCountBeforeJa))
        let jaBing = try XCTUnwrap(jaWire.first(where: { $0.host == "www.bing.com" && $0.path == "/search" }))
        XCTAssertEqual(jaBing.queryItems["setlang"], "ja-JP")
        XCTAssertEqual(jaBing.queryItems["cc"], "JP")
        XCTAssertTrue(jaBing.acceptLanguageHeader?.hasPrefix("ja-JP") == true)
        let jaDDG = try XCTUnwrap(jaWire.first(where: { $0.host == "html.duckduckgo.com" }))
        XCTAssertEqual(jaDDG.queryItems["kl"], "jp-jp")

        XCTAssertTrue(jaStages.value.contains("repair"), "Japanese validator must repair English draft, stages=\(jaStages.value)")
        let jaReply = latestAssistantReply(in: jaEngine)
        XCTAssertTrue(jaReply.hasPrefix("まとめ\n"), "Japanese reply must start with まとめ heading: \(jaReply)")
        XCTAssertTrue(jaReply.contains("出典\n"), "Japanese reply must include 出典 section: \(jaReply)")
        XCTAssertTrue(jaReply.contains("[swift-intl.example.org](https://swift-intl.example.org/blog/swift-6-2-benchmarks)"))
        let jaResultMsg = try XCTUnwrap(jaEngine.messages.first(where: { $0.role == .skillResult && $0.skillName == "web-search" }))
        let jaCheck = WebAnswerValidator.validateGroundedWebAnswer(jaReply, toolName: "web-search", toolResultDetail: jaResultMsg.content, language: .ja)
        XCTAssertTrue(jaCheck.issues.isEmpty, "Repaired Japanese reply must have 0 validator issues, got: \(jaCheck.issues)")
    }

    // MARK: - ====================================================================
    // MARK: - SKILL 2: calendar（真实 CalendarTools + P1-20 空日历过滤零泄露回归）
    // MARK: - ====================================================================

    func testCalendar_RealHandler_CreateQueryFilterNoLeakBusyStatsAndGateBlocks() async throws {
        var cal = Foundation.Calendar.current
        cal.timeZone = .current
        let todayStart = cal.startOfDay(for: Date())
        func todayAt(_ hour: Int, _ minute: Int = 0) -> Date {
            cal.date(bySettingHour: hour, minute: minute, second: 0, of: todayStart)!
        }

        let storedEvents = LockedBox<[CalendarTools.CalendarEventSnapshot]>([
            CalendarTools.CalendarEventSnapshot(
                id: "ev-work-1",
                title: "架构评审",
                start: todayAt(10, 0),
                end: todayAt(11, 0),
                isAllDay: false,
                location: "A1 会议室",
                notes: "机密架构备注：预算 200 万",
                calendarTitle: "工作",
                availability: "busy"
            ),
            CalendarTools.CalendarEventSnapshot(
                id: "ev-work-2",
                title: "重叠同步",
                start: todayAt(10, 30),
                end: todayAt(11, 30),
                isAllDay: false,
                location: nil,
                notes: nil,
                calendarTitle: "工作",
                availability: "busy"
            ),
            CalendarTools.CalendarEventSnapshot(
                id: "ev-work-free",
                title: "可选分享会",
                start: todayAt(14, 0),
                end: todayAt(15, 0),
                isAllDay: false,
                location: nil,
                notes: nil,
                calendarTitle: "工作",
                availability: "free"
            ),
            CalendarTools.CalendarEventSnapshot(
                id: "ev-personal-1",
                title: "牙医复诊",
                start: todayAt(16, 0),
                end: todayAt(17, 0),
                isAllDay: false,
                location: "口腔诊所",
                notes: "私人诊所记录",
                calendarTitle: "个人",
                availability: "busy"
            )
        ])

        let requestedPermissions = LockedBox<[AppPermissionKind]>([])
        let fetchCalendarCalls = LockedBox<[[String]?]>([])
        let hasWritable = LockedBox<Bool>(true)

        ToolRegistry.shared.permissionRequestOverride = { kind in
            requestedPermissions.withValue { $0.append(kind) }
            return true
        }
        CalendarTools.storeOverride = CalendarTools.StoreOverride(
            availableCalendarTitles: { ["工作", "个人"] },
            hasWritableCalendar: { hasWritable.value },
            saveEvent: { title, start, end, location, notes in
                let id = "real-cal-\(UUID().uuidString.prefix(8))"
                storedEvents.withValue {
                    $0.append(CalendarTools.CalendarEventSnapshot(
                        id: id,
                        title: title,
                        start: start,
                        end: end,
                        isAllDay: false,
                        location: location,
                        notes: notes,
                        calendarTitle: "工作",
                        availability: "busy"
                    ))
                }
                return id
            },
            fetchEvents: { start, end, matchedCalendars in
                fetchCalendarCalls.withValue { $0.append(matchedCalendars) }
                return storedEvents.value.filter { event in
                    guard event.start < end && event.end > start else { return false }
                    if let matchedCalendars {
                        return matchedCalendars.contains(event.calendarTitle)
                    }
                    return true
                }
            }
        )

        // === 2A: 端到端创建日程（避开今天所在日号防止 29 号 15:30 前与 2B 当日查询相撞 + 中文省略月份重锚定 + 真实写入 store）===
        let targetCreateDay = cal.component(.day, from: Date()) == 29 ? 28 : 29
        let (engine, inference, probe) = try await makeReadyEngine()
        let createReplies = LockedBox<[String]>([
            #"<tool_call>{"name":"calendar-create-event","arguments":{"title":"产品架构评审","start":"2026-01-\#(targetCreateDay) 15:30","location":"三楼大会议室"}}</tool_call>"#,
            "已为您创建日程：产品架构评审，\(targetCreateDay)号下午3点30分，地点三楼大会议室。"
        ])
        inference.generateHandler = { _ in
            let next = createReplies.withValue { $0.isEmpty ? "完成" : $0.removeFirst() }
            return AsyncThrowingStream { c in c.yield(next); c.finish() }
        }

        await engine.processInput("帮我创建\(targetCreateDay)号下午3点30分的产品架构评审，地点在三楼大会议室")
        await waitUntilIdle(engine)

        // 过程断言：路由、时间重锚定、权限、Activity Phase、真实落库
        XCTAssertEqual(engine.lastTurnMatchedSkillIds, ["calendar"])
        XCTAssertEqual(probe.activities.map(\.phase), [.accepted, .executing, .summarizing])
        XCTAssertEqual(probe.activities[1].detail, "正在处理日历")
        XCTAssertEqual(probe.toolCalls.count, 1)
        XCTAssertEqual(probe.toolCalls[0].name, "calendar-create-event")
        XCTAssertEqual(probe.toolCalls[0].arguments["start"] as? String, "\(targetCreateDay)号下午3点30分",
                       "ToolSideEffectGate must reground omitted-month Chinese temporal expression from user text")
        XCTAssertEqual(requestedPermissions.value, [.calendar])

        // 结果断言：真实 CalendarTools 写入了精确时间与地点
        let created = try XCTUnwrap(storedEvents.value.first(where: { $0.title == "产品架构评审" }))
        XCTAssertEqual(cal.component(.day, from: created.start), targetCreateDay)
        XCTAssertEqual(cal.component(.hour, from: created.start), 15)
        XCTAssertEqual(cal.component(.minute, from: created.start), 30)
        XCTAssertEqual(Int(created.end.timeIntervalSince(created.start)), 3600)
        XCTAssertEqual(created.location, "三楼大会议室")

        let createResultMsg = try XCTUnwrap(engine.messages.first(where: { $0.role == .skillResult && $0.skillName == "calendar-create-event" }))
        let createJSON = try Self.decodeJSON(createResultMsg.content)
        XCTAssertEqual(createJSON["success"] as? Bool, true)
        XCTAssertTrue((createJSON["eventId"] as? String)?.hasPrefix("real-cal-") == true)

        // === 2B: 端到端真实 AgentEngine 查询日历 + 过滤"工作" + 隐藏 notes + 合并重叠忙闲统计与空闲窗口 ===
        let (queryEngine, queryInference, queryProbe) = try await makeReadyEngine()
        let queryReplies = LockedBox<[String]>([
            #"<tool_call>{"name":"calendar-query-events","arguments":{"period":"today","calendar":"工作","include_notes":false}}</tool_call>"#,
            "您今天在工作日历有 3 个日程，忙碌约 1 小时 30 分钟，上午 10:00 至 11:30 连续有会。"
        ])
        queryInference.generateHandler = { _ in
            let next = queryReplies.withValue { $0.isEmpty ? "完成" : $0.removeFirst() }
            return AsyncThrowingStream { c in c.yield(next); c.finish() }
        }
        await queryEngine.processInput("帮我查一下今天工作日历的日程，忙不忙")
        await waitUntilIdle(queryEngine)

        XCTAssertEqual(queryEngine.lastTurnMatchedSkillIds, ["calendar"])
        XCTAssertEqual(queryProbe.activities.map(\.phase), [.accepted, .executing, .summarizing])
        XCTAssertEqual(queryProbe.toolCalls.map(\.name), ["calendar-query-events"])
        XCTAssertEqual(fetchCalendarCalls.value.last ?? nil, ["工作"])
        XCTAssertTrue(requestedPermissions.value.contains(.calendarRead))

        let queryResultMsg = try XCTUnwrap(queryEngine.messages.first(where: { $0.role == .skillResult && $0.skillName == "calendar-query-events" }))
        let workJSON = try Self.decodeJSON(queryResultMsg.content)
        XCTAssertEqual(workJSON["event_count"] as? Int, 3)
        // [10:00-11:00] U [10:30-11:30] = 90 分钟；[14:00-15:00] availability="free" 不计入忙碌时长
        XCTAssertEqual(workJSON["busy_minutes"] as? Int, 90)
        let freeWindows = try XCTUnwrap(workJSON["free_windows"] as? [[String: Any]])
        XCTAssertFalse(freeWindows.isEmpty, "Today query must compute free_windows around busy intervals")
        let workEvents = try XCTUnwrap(workJSON["events"] as? [[String: Any]])
        XCTAssertFalse(workEvents.contains(where: { ($0["calendar"] as? String) == "个人" }))
        XCTAssertFalse(queryResultMsg.content.contains("机密架构备注"), "include_notes=false must redact private notes")
        XCTAssertTrue(latestAssistantReply(in: queryEngine).contains("1 小时 30 分钟"))

        // 直接校验 resolveCalendarFilter 全部 3 种状态
        XCTAssertEqual(CalendarTools.resolveCalendarFilter(nil, availableTitles: ["工作", "个人"]), .allCalendars)
        XCTAssertEqual(CalendarTools.resolveCalendarFilter("  ", availableTitles: ["工作", "个人"]), .allCalendars)
        XCTAssertEqual(CalendarTools.resolveCalendarFilter("工作", availableTitles: ["工作", "个人"]), .matched(["工作"]))
        XCTAssertEqual(CalendarTools.resolveCalendarFilter("不存在", availableTitles: ["工作", "个人"]), .noMatchingCalendar)

        // include_notes=true 时允许读取备注
        let workWithNotes = try await ToolRegistry.shared.executeCanonical(
            name: "calendar-query-events",
            args: ["period": "today", "calendar": "工作", "include_notes": true]
        )
        XCTAssertTrue(workWithNotes.detail.contains("机密架构备注"))

        // === 2C: P1-20 回归 — 指定不存在的日历名绝不能退化为 nil 泄露全部日历事件 ===
        let fetchCountBeforeMissing = fetchCalendarCalls.value.count
        let missingCalRes = try await ToolRegistry.shared.executeCanonical(
            name: "calendar-query-events",
            args: ["period": "today", "calendar": "不存在的秘密日历"]
        )
        XCTAssertTrue(missingCalRes.success)
        XCTAssertEqual(fetchCalendarCalls.value.count, fetchCountBeforeMissing,
                       "Unmatched calendar filter MUST short-circuit without calling store fetch(calendars: nil)")
        let missingJSON = try Self.decodeJSON(missingCalRes.detail)
        XCTAssertEqual(missingJSON["event_count"] as? Int, 0)
        XCTAssertEqual((missingJSON["events"] as? [[String: Any]])?.count, 0)
        XCTAssertFalse(missingCalRes.detail.contains("牙医复诊"))
        XCTAssertFalse(missingCalRes.detail.contains("架构评审"))

        // === 2D: 泛化标题门控拦截（零权限请求、零落库）+ 无可写日历错误分支 ===
        let permCountBeforeGate = requestedPermissions.value.count
        let eventCountBeforeGate = storedEvents.value.count
        let (gateEngine, gateInference, _) = try await makeReadyEngine()
        gateInference.generateHandler = { _ in
            AsyncThrowingStream { c in
                c.yield(#"<tool_call>{"name":"calendar-create-event","arguments":{"title":"安排个会","start":"明天下午三点"}}</tool_call>"#)
                c.finish()
            }
        }
        await gateEngine.processInput("明天下午三点安排个会")
        await waitUntilIdle(gateEngine)
        XCTAssertEqual(requestedPermissions.value.count, permCountBeforeGate, "Blocked generic title must not request permission")
        XCTAssertEqual(storedEvents.value.count, eventCountBeforeGate, "Blocked generic title must not write event")
        XCTAssertTrue(latestAssistantReply(in: gateEngine).contains("主题"))

        hasWritable.value = false
        let noWritableRes = try await ToolRegistry.shared.executeCanonical(
            name: "calendar-create-event",
            args: ["title": "技术复盘", "start": "明天下午三点"]
        )
        XCTAssertFalse(noWritableRes.success)
        XCTAssertEqual(noWritableRes.errorCode, "CALENDAR_NO_WRITABLE")

        // 不可解析时间 & 权限拒绝分支：零落库
        hasWritable.value = true
        let badTimeRes = try await ToolRegistry.shared.executeCanonical(
            name: "calendar-create-event",
            args: ["title": "技术复盘", "start": "完全不是时间"]
        )
        XCTAssertFalse(badTimeRes.success)
        XCTAssertEqual(badTimeRes.errorCode, "TIME_UNPARSEABLE")

        ToolRegistry.shared.permissionRequestOverride = { _ in false }
        let deniedCreate = try await ToolRegistry.shared.executeCanonical(
            name: "calendar-create-event",
            args: ["title": "技术复盘", "start": "明天下午三点"]
        )
        XCTAssertFalse(deniedCreate.success)
        XCTAssertEqual(deniedCreate.errorCode, "CALENDAR_PERMISSION_DENIED")
        let deniedQuery = try await ToolRegistry.shared.executeCanonical(
            name: "calendar-query-events",
            args: ["period": "today"]
        )
        XCTAssertFalse(deniedQuery.success)
        XCTAssertEqual(deniedQuery.errorCode, "CALENDAR_READ_PERMISSION_DENIED")
        XCTAssertEqual(storedEvents.value.count, eventCountBeforeGate)
    }

    // MARK: - ====================================================================
    // MARK: - SKILL 3: reminders（真实 RemindersTools 全流程 + 门控 + 无列表/权限错误）
    // MARK: - ====================================================================

    func testReminders_RealHandler_CreateDateComponentsRegroundingGateAndNoWritableList() async throws {
        struct SavedReminder {
            let id: String
            let title: String
            let due: Date
            let components: DateComponents
            let notes: String?
        }

        let saved = LockedBox<[SavedReminder]>([])
        let requestedPerms = LockedBox<[AppPermissionKind]>([])
        let grantPerm = LockedBox<Bool>(true)
        let hasList = LockedBox<Bool>(true)

        ToolRegistry.shared.permissionRequestOverride = { kind in
            requestedPerms.withValue { $0.append(kind) }
            return grantPerm.value
        }
        RemindersTools.storeOverride = RemindersTools.StoreOverride(
            hasWritableList: { hasList.value },
            saveReminder: { title, due, components, notes in
                let id = "real-rem-\(UUID().uuidString.prefix(8))"
                saved.withValue {
                    $0.append(SavedReminder(id: id, title: title, due: due, components: components, notes: notes))
                }
                return id
            }
        )

        // === 3A: 完整端到端创建提醒（经 AgentEngine -> ToolSideEffectGate -> 真实 RemindersTools）===
        let (engine, inference, probe) = try await makeReadyEngine()
        let outputs = LockedBox<[String]>([
            #"<tool_call>{"name":"reminders-create","arguments":{"title":"出发去医院","due":"2026-01-29 07:30","notes":"带上医保卡"}}</tool_call>"#,
            "已设置提醒：二十九号上午七点三十分出发去医院（备注：带上医保卡）。"
        ])
        inference.generateHandler = { _ in
            let next = outputs.withValue { $0.isEmpty ? "完成" : $0.removeFirst() }
            return AsyncThrowingStream { c in c.yield(next); c.finish() }
        }

        await engine.processInput("提醒我二十九号上午七点三十分出发去医院，备注带上医保卡")
        await waitUntilIdle(engine)

        // 过程断言
        XCTAssertEqual(engine.lastTurnMatchedSkillIds, ["reminders"])
        XCTAssertEqual(probe.activities.map(\.phase), [.accepted, .executing, .summarizing])
        XCTAssertEqual(probe.activities[1].detail, "正在处理提醒事项")
        XCTAssertEqual(probe.toolCalls.count, 1)
        XCTAssertEqual(probe.toolCalls[0].name, "reminders-create")
        XCTAssertEqual(probe.toolCalls[0].arguments["due"] as? String, "二十九号上午七点三十分")
        XCTAssertEqual(requestedPerms.value, [.reminders])

        // 结果断言：真实 RemindersTools.reminderDateComponents 拆解的年月日时分精确落库
        XCTAssertEqual(saved.value.count, 1)
        XCTAssertEqual(saved.value[0].title, "出发去医院")
        XCTAssertEqual(saved.value[0].components.day, 29)
        XCTAssertEqual(saved.value[0].components.hour, 7)
        XCTAssertEqual(saved.value[0].components.minute, 30)
        XCTAssertEqual(saved.value[0].notes, "带上医保卡")

        let remResultMsg = try XCTUnwrap(engine.messages.first(where: { $0.role == .skillResult && $0.skillName == "reminders-create" }))
        let remJSON = try Self.decodeJSON(remResultMsg.content)
        XCTAssertEqual(remJSON["success"] as? Bool, true)
        XCTAssertEqual(remJSON["calendarItemId"] as? String, saved.value[0].id)
        XCTAssertTrue(latestAssistantReply(in: engine).contains("出发去医院"))

        // === 3B: 仅日期无时刻 -> 门控拦截，零权限/零写入 ===
        let (dateOnlyEngine, dateOnlyInference, _) = try await makeReadyEngine()
        dateOnlyInference.generateHandler = { _ in
            AsyncThrowingStream { c in
                c.yield(#"<tool_call>{"name":"reminders-create","arguments":{"title":"出发去医院","due":"二十九号"}}</tool_call>"#)
                c.finish()
            }
        }
        await dateOnlyEngine.processInput("提醒我二十九号出发去医院")
        await waitUntilIdle(dateOnlyEngine)
        XCTAssertEqual(saved.value.count, 1, "Date-only reminder must NOT be written")
        XCTAssertEqual(requestedPerms.value.count, 1, "Date-only reminder blocked at gate before permission request")
        XCTAssertTrue(latestAssistantReply(in: dateOnlyEngine).contains("几点"))

        // === 3C: 无可写列表 & 权限拒绝分支 ===
        hasList.value = false
        let noListRes = try await ToolRegistry.shared.executeCanonical(
            name: "reminders-create",
            args: ["title": "买牛奶", "due": "今晚八点"]
        )
        XCTAssertFalse(noListRes.success)
        XCTAssertEqual(noListRes.errorCode, "REMINDERS_NO_WRITABLE_LIST")
        XCTAssertEqual(saved.value.count, 1)

        hasList.value = true
        grantPerm.value = false
        let deniedRes = try await ToolRegistry.shared.executeCanonical(
            name: "reminders-create",
            args: ["title": "买牛奶", "due": "今晚八点"]
        )
        XCTAssertFalse(deniedRes.success)
        XCTAssertEqual(deniedRes.errorCode, "REMINDERS_PERMISSION_DENIED")
    }

    // MARK: - ====================================================================
    // MARK: - SKILL 4: contacts（真实 ContactsTools + 完整破坏性确认闭环）
    // MARK: - ====================================================================

    func testContacts_RealHandler_SearchUpsertPhoneDedupeAndDestructiveConfirmationLifecycle() async throws {
        func makeContact(
            family: String,
            given: String,
            phone: String,
            company: String = "",
            email: String = ""
        ) -> CNMutableContact {
            let c = CNMutableContact()
            c.familyName = family
            c.givenName = given
            c.organizationName = company
            if !phone.isEmpty {
                c.phoneNumbers = [CNLabeledValue(label: CNLabelPhoneNumberMobile, value: CNPhoneNumber(stringValue: phone))]
            }
            if !email.isEmpty {
                c.emailAddresses = [CNLabeledValue(label: CNLabelWork, value: email as NSString)]
            }
            return c
        }

        let backing = InMemoryCNContactBacking()
        backing.seed([
            makeContact(family: "张", given: "总", phone: "13800138000", company: "星海科技"),
            makeContact(family: "张", given: "总", phone: "15212345678", company: "云图资本"),
            makeContact(family: "张", given: "小明", phone: "13911112222", company: "晨光设计"),
            makeContact(family: "", given: "Alice US", phone: "+1 (415) 555-0199", company: "Acme")
        ])

        let requestedPerms = LockedBox<[AppPermissionKind]>([])
        ToolRegistry.shared.permissionRequestOverride = { kind in
            requestedPerms.withValue { $0.append(kind) }
            return true
        }
        ContactsTools.storeOverride = backing.makeStoreOverride()

        // === 4A: 真实 contacts-search（验证中国 11 位 3-4-4 格式与非 +86 国际号保留）===
        let (engine, inference, probe) = try await makeReadyEngine()
        let searchOutputs = LockedBox<[String]>([
            #"<tool_call>{"name":"contacts-search","arguments":{"name":"张总"}}</tool_call>"#,
            "通讯录里有两位张总：星海科技 138-0013-8000，云图资本 152-1234-5678。"
        ])
        inference.generateHandler = { _ in
            let next = searchOutputs.withValue { $0.isEmpty ? "完成" : $0.removeFirst() }
            return AsyncThrowingStream { c in c.yield(next); c.finish() }
        }

        await engine.processInput("从通讯录里查一下张总的电话")
        await waitUntilIdle(engine)

        XCTAssertEqual(engine.lastTurnMatchedSkillIds, ["contacts"])
        XCTAssertEqual(probe.activities.map(\.phase), [.accepted, .executing, .summarizing])
        XCTAssertEqual(probe.activities[1].detail, "正在处理联系人")
        XCTAssertEqual(requestedPerms.value, [.contacts])

        let searchResultMsg = try XCTUnwrap(engine.messages.first(where: { $0.role == .skillResult && $0.skillName == "contacts-search" }))
        let searchJSON = try Self.decodeJSON(searchResultMsg.content)
        XCTAssertEqual(searchJSON["count"] as? Int, 2)
        XCTAssertTrue(searchResultMsg.content.contains("138-0013-8000"))
        XCTAssertTrue(searchResultMsg.content.contains("152-1234-5678"))
        XCTAssertFalse(searchResultMsg.content.contains("1-380-013-8000"))

        let intlSearch = try await ToolRegistry.shared.executeCanonical(name: "contacts-search", args: ["query": "Alice"])
        XCTAssertTrue(intlSearch.success)
        XCTAssertTrue(intlSearch.summary.contains("+1 (415) 555-0199"))

        // === 4B: 端到端真实 AgentEngine contacts-upsert 新建 + 按手机号查重更新且保留 familyName ===
        let (upsertEngine, upsertInference, upsertProbe) = try await makeReadyEngine()
        let upsertCreateReplies = LockedBox<[String]>([
            #"<tool_call>{"name":"contacts-upsert","arguments":{"name":"赵敏","phone":"13699998888","company":"星辰科技"}}</tool_call>"#,
            "已保存联系人赵敏（136-9999-8888，星辰科技）。"
        ])
        upsertInference.generateHandler = { _ in
            let next = upsertCreateReplies.withValue { $0.isEmpty ? "完成" : $0.removeFirst() }
            return AsyncThrowingStream { c in c.yield(next); c.finish() }
        }
        await upsertEngine.processInput("把赵敏电话 13699998888 公司星辰科技添加到联系人")
        await waitUntilIdle(upsertEngine)

        XCTAssertEqual(upsertEngine.lastTurnMatchedSkillIds, ["contacts"])
        XCTAssertEqual(upsertProbe.toolCalls.map(\.name), ["contacts-upsert"])
        let upsertCreateMsg = try XCTUnwrap(upsertEngine.messages.first(where: { $0.role == .skillResult && $0.skillName == "contacts-upsert" }))
        XCTAssertEqual(try Self.decodeJSON(upsertCreateMsg.content)["action"] as? String, "created")
        XCTAssertEqual(backing.snapshot().count, 5)
        XCTAssertEqual(backing.stats().adds, 1)

        let updateRes = try await ToolRegistry.shared.executeCanonical(
            name: "contacts-upsert",
            args: ["name": "张大明", "phone": "13911112222", "email": "dm@example.com"]
        )
        XCTAssertTrue(updateRes.success)
        XCTAssertEqual(try Self.decodeJSON(updateRes.detail)["action"] as? String, "updated")
        XCTAssertEqual(backing.snapshot().count, 5, "Phone-deduped update must NOT create duplicate contact")
        XCTAssertEqual(backing.stats().updates, 1)
        let updatedZhang = try XCTUnwrap(backing.snapshot().first(where: { $0.phoneNumbers.first?.value.stringValue == "13911112222" }))
        XCTAssertEqual(updatedZhang.familyName, "张", "applyUpdatedContactName must preserve familyName on same-surname rename")
        XCTAssertEqual(updatedZhang.givenName, "大明")
        XCTAssertEqual(updatedZhang.phoneNumbers.count, 1, "Existing phone must not be duplicated")
        XCTAssertEqual(updatedZhang.emailAddresses.first?.value as String?, "dm@example.com")

        // 按 identifier 与 email 检索验证
        let byIDSearch = try await ToolRegistry.shared.executeCanonical(name: "contacts-search", args: ["identifier": updatedZhang.identifier])
        XCTAssertEqual(try Self.decodeJSON(byIDSearch.detail)["count"] as? Int, 1)
        let byEmailSearch = try await ToolRegistry.shared.executeCanonical(name: "contacts-search", args: ["email": "dm@example.com"])
        XCTAssertEqual(try Self.decodeJSON(byEmailSearch.detail)["count"] as? Int, 1)

        // === 4C: 真实 contacts-delete 完整生命周期（歧义拦 -> 批量拦 -> 挂起确认 -> 取消 -> 再次挂起 -> 确认真删 -> 重放不二次删）===
        let (delEngine, delInference, delProbe) = try await makeReadyEngine()

        // Step 1: 歧义删除“删除联系人张总” -> 门控阻断，0 删除
        delInference.generateHandler = { _ in
            AsyncThrowingStream { c in
                c.yield(#"<tool_call>{"name":"contacts-delete","arguments":{"name":"张总"}}</tool_call>"#)
                c.finish()
            }
        }
        await delEngine.processInput("删除联系人张总")
        await waitUntilIdle(delEngine)
        XCTAssertNil(delEngine.pendingDestructiveConfirmation)
        XCTAssertEqual(backing.stats().deletes, 0)

        // Step 1B: 批量删除意图“删除所有联系人” -> 门控阻断，绝不挂起待确认，0 删除
        delInference.generateHandler = { prompt in
            if prompt.contains("你只做对话行为分类") || prompt.contains("dialogue act") {
                return AsyncThrowingStream { c in c.yield(#"{"act":"new_task","target_previous_result":false}"#); c.finish() }
            }
            return AsyncThrowingStream { c in
                c.yield(#"<tool_call>{"name":"contacts-delete","arguments":{"name":"张总","phone":"13800138000","all":true}}</tool_call>"#)
                c.finish()
            }
        }
        await delEngine.processInput("删除所有联系人")
        await waitUntilIdle(delEngine)
        XCTAssertNil(delEngine.pendingDestructiveConfirmation, "Bulk destructive intent must NEVER arm pending confirmation")
        XCTAssertEqual(backing.stats().deletes, 0)
        XCTAssertTrue(latestAssistantReply(in: delEngine).contains("不能批量执行"))

        // Step 2: 唯一对象“删除电话 13800138000 的联系人张总” -> 门控挂起待确认，0 删除
        delInference.generateHandler = { prompt in
            if prompt.contains("你只做对话行为分类") || prompt.contains("dialogue act") {
                return AsyncThrowingStream { c in c.yield(#"{"act":"new_task","target_previous_result":false}"#); c.finish() }
            }
            return AsyncThrowingStream { c in
                c.yield(#"<tool_call>{"name":"contacts-delete","arguments":{"name":"张总","phone":"13800138000"}}</tool_call>"#)
                c.finish()
            }
        }
        await delEngine.processInput("删除电话 13800138000 的联系人张总")
        await waitUntilIdle(delEngine)
        XCTAssertNotNil(delEngine.pendingDestructiveConfirmation, "Must arm pendingDestructiveConfirmation")
        XCTAssertEqual(backing.stats().deletes, 0, "Must NOT delete before explicit confirmation")

        // Step 3: 用户说“算了不删了” -> 直接取消，绝不调模型、绝不删除
        let promptCountBeforeCancel = delInference.recordedPrompts.count
        await delEngine.processInput("算了不删了")
        await waitUntilIdle(delEngine)
        XCTAssertEqual(delInference.recordedPrompts.count, promptCountBeforeCancel, "Cancellation must short-circuit before LLM")
        XCTAssertNil(delEngine.pendingDestructiveConfirmation)
        XCTAssertEqual(backing.stats().deletes, 0)
        XCTAssertTrue(latestAssistantReply(in: delEngine).contains("已取消"))

        // Step 4: 重新发起并挂起待确认
        await delEngine.processInput("删除电话 13800138000 的联系人张总")
        await waitUntilIdle(delEngine)
        XCTAssertNotNil(delEngine.pendingDestructiveConfirmation)
        XCTAssertEqual(backing.stats().deletes, 0)

        // Step 4B: 目标失配防御 — 挂起对象是 13800138000，用户却说“确认删除 15212345678”，绝不能误删任何一方！
        let mismatchPromptHandler = delInference.generateHandler
        delInference.generateHandler = { prompt in
            if prompt.contains("你只做路由分类") || prompt.contains("You only classify routing") {
                return AsyncThrowingStream { c in c.yield("none"); c.finish() }
            }
            if prompt.contains("你只做对话行为分类") || prompt.contains("dialogue act") {
                return AsyncThrowingStream { c in c.yield(#"{"act":"new_task","target_previous_result":false}"#); c.finish() }
            }
            return AsyncThrowingStream { c in c.yield("请重新确认要删除的联系人。"); c.finish() }
        }
        await delEngine.processInput("确认删除 15212345678")
        await waitUntilIdle(delEngine)
        XCTAssertEqual(backing.stats().deletes, 0, "Confirming mismatched target phone must NEVER delete pending or mismatched contact")
        XCTAssertEqual(backing.snapshot().count, 5)

        // 重新挂起 13800138000 后进行精确确认
        delInference.generateHandler = mismatchPromptHandler
        await delEngine.processInput("删除电话 13800138000 的联系人张总")
        await waitUntilIdle(delEngine)
        XCTAssertNotNil(delEngine.pendingDestructiveConfirmation)
        XCTAssertEqual(backing.stats().deletes, 0)

        // Step 5: 显式确认“确认删除 13800138000” -> 消费一次性令牌并执行真实 ContactsTools.deleteCanonical！
        delProbe.reset()
        await delEngine.processInput("确认删除 13800138000")
        await waitUntilIdle(delEngine)

        XCTAssertNil(delEngine.pendingDestructiveConfirmation, "One-shot confirmation must be consumed")
        XCTAssertEqual(delProbe.toolCalls.map(\.name), ["contacts-delete"])
        XCTAssertEqual(backing.stats().deletes, 1, "Real ContactsTools.deleteCanonical must delete exactly 1 contact")
        XCTAssertEqual(backing.snapshot().count, 4)
        XCTAssertTrue(latestAssistantReply(in: delEngine).contains("已删除联系人"))

        // 核实星海科技张总已真删、云图资本张总完好无损
        let afterDeleteSearch = try await ToolRegistry.shared.executeCanonical(name: "contacts-search", args: ["name": "张总"])
        let afterDeleteJSON = try Self.decodeJSON(afterDeleteSearch.detail)
        XCTAssertEqual(afterDeleteJSON["count"] as? Int, 1)
        XCTAssertTrue(afterDeleteSearch.summary.contains("152-1234-5678"))
        XCTAssertFalse(afterDeleteSearch.summary.contains("138-0013-8000"))

        // Step 5B: 重放确认文本 -> 令牌已消耗，绝不触发二次删除
        delInference.generateHandler = { prompt in
            if prompt.contains("你只做路由分类") || prompt.contains("You only classify routing") {
                return AsyncThrowingStream { c in c.yield("none"); c.finish() }
            }
            if prompt.contains("你只做对话行为分类") || prompt.contains("dialogue act") {
                return AsyncThrowingStream { c in c.yield(#"{"act":"chitchat","target_previous_result":false}"#); c.finish() }
            }
            return AsyncThrowingStream { c in c.yield("当前没有待确认的删除操作。"); c.finish() }
        }
        await delEngine.processInput("确认删除 13800138000")
        await waitUntilIdle(delEngine)
        XCTAssertEqual(backing.stats().deletes, 1, "Replaying confirmation after token consumption must NEVER delete again")

        // Step 6: 绕过门控直接调用真实 ContactsTools.deleteCanonical 多匹配防御（CONTACTS_AMBIGUOUS_MATCH）、零匹配安全返回 & 权限拒绝
        let ambiguousDirect = try await ToolRegistry.shared.executeCanonical(name: "contacts-delete", args: ["query": "张"])
        XCTAssertFalse(ambiguousDirect.success)
        XCTAssertEqual(ambiguousDirect.errorCode, "CONTACTS_AMBIGUOUS_MATCH")
        XCTAssertEqual(backing.stats().deletes, 1, "Ambiguous delete must never bulk-delete")

        let noMatchDelete = try await ToolRegistry.shared.executeCanonical(name: "contacts-delete", args: ["phone": "19900000000"])
        XCTAssertTrue(noMatchDelete.success)
        XCTAssertEqual(try Self.decodeJSON(noMatchDelete.detail)["deletedCount"] as? String, "0")
        XCTAssertEqual(backing.stats().deletes, 1)

        ToolRegistry.shared.permissionRequestOverride = { _ in false }
        let deniedContacts = try await ToolRegistry.shared.executeCanonical(name: "contacts-search", args: ["name": "张总"])
        XCTAssertFalse(deniedContacts.success)
        XCTAssertEqual(deniedContacts.errorCode, "CONTACTS_PERMISSION_DENIED")
    }

    // MARK: - ====================================================================
    // MARK: - SKILL 5: health（真实 HealthTools 全指标 + skipFollowUp + P1-21 无明天/零样本回归）
    // MARK: - ====================================================================

    func testHealth_RealHandler_ActivitySummaryQueryReportSkipFollowUpAndDailyWindowNoTomorrow() async throws {
        let cal = Foundation.Calendar.current
        let now = Date()
        let todayStart = cal.startOfDay(for: now)

        let queriedMetrics = LockedBox<[String]>([])
        let recordedWindows = LockedBox<[(start: Date, predicateEnd: Date, enumerationEnd: Date, days: Int)]>([])
        let allNilDailySteps = LockedBox<Bool>(false)
        let partialNilDailySteps = LockedBox<Bool>(false)
        let forceQuantitySumFailure = LockedBox<Bool>(false)

        HealthTools.readAuthorizationOverride = { _ in nil }
        HealthTools.queryOverride = HealthTools.QueryOverride(
            quantitySum: { identifier, _, _, _ in
                queriedMetrics.withValue { $0.append("sum:\(identifier.rawValue)") }
                if forceQuantitySumFailure.value {
                    return .failure("HealthKit 数据库锁定")
                }
                switch identifier {
                case .stepCount: return .success(6842)
                case .distanceWalkingRunning: return .success(5120)
                case .activeEnergyBurned: return .success(348)
                default: return .noData
                }
            },
            dailyQuantityBuckets: { identifier, _, start, predicateEnd, enumerationEnd, days in
                queriedMetrics.withValue { $0.append("daily:\(identifier.rawValue):\(days)") }
                recordedWindows.withValue { $0.append((start, predicateEnd, enumerationEnd, days)) }

                // 刻意同时塞入一个明天 00:00（predicateEnd）边界桶，实测验证 P1-21 修复把它过滤掉且绝不拉低日均！
                var buckets: [HealthTools.DailyBucket] = []
                for offset in 0..<days {
                    let dayDate = cal.date(byAdding: .day, value: offset, to: start)!
                    let value: Double?
                    if allNilDailySteps.value && identifier == .stepCount {
                        value = nil
                    } else if partialNilDailySteps.value && identifier == .stepCount && days == 3 {
                        value = [6000.0, nil, 3000.0][offset]
                    } else if identifier == .stepCount {
                        if days == 1 {
                            value = 5000
                        } else if days == 3 {
                            value = [6000.0, 8000.0, 7000.0][offset]
                        } else {
                            value = Double(5000 + offset * 500)
                        }
                    } else if identifier == .distanceWalkingRunning {
                        value = 4200
                    } else {
                        value = 320
                    }
                    buckets.append(HealthTools.DailyBucket(startDate: dayDate, sum: value))
                }
                // 明天边界桶（sum: nil），旧实现 enumerateStatistics(to: endOfToday) 会把它算进 entries！
                buckets.append(HealthTools.DailyBucket(startDate: predicateEnd, sum: nil))
                return .success(buckets)
            },
            latestQuantity: { identifier, _, _ in
                queriedMetrics.withValue { $0.append("latest:\(identifier.rawValue)") }
                return identifier == .restingHeartRate ? .success(61) : .noData
            },
            mostRecentQuantity: { identifier, _, _ in
                queriedMetrics.withValue { $0.append("recent:\(identifier.rawValue)") }
                switch identifier {
                case .heartRate: return .success((72, now))
                case .heartRateVariabilitySDNN: return .success((48, now))
                case .bodyMass: return .success((67.4, now))
                default: return .noData
                }
            },
            sleepAnalysis: { _, _ in
                queriedMetrics.withValue { $0.append("sleep") }
                return .success([
                    HealthTools.SleepStageEntry(stage: "inBed", minutes: 35),  // 不应计入睡眠时长
                    HealthTools.SleepStageEntry(stage: "core", minutes: 240),
                    HealthTools.SleepStageEntry(stage: "deep", minutes: 105),
                    HealthTools.SleepStageEntry(stage: "REM", minutes: 95),
                    HealthTools.SleepStageEntry(stage: "awake", minutes: 20)   // 不应计入睡眠时长
                ])
            },
            workouts: { _, _, _ in
                queriedMetrics.withValue { $0.append("workouts") }
                return .success([
                    HealthTools.WorkoutEntry(type: "跑步", durationMin: 32, calories: 280, date: HealthTools.isoDateString(now))
                ])
            }
        )

        // === 5A: 端到端 health-activity-summary（验证 skipFollowUp=true 跳过二轮 LLM + 真实 4 项 HK 查询）===
        let (engine, inference, probe) = try await makeReadyEngine()
        inference.generateHandler = { _ in
            AsyncThrowingStream { c in
                c.yield(#"<tool_call>{"name":"health-activity-summary","arguments":{}}</tool_call>"#)
                c.finish()
            }
        }
        await engine.processInput("今天运动情况怎么样")
        await waitUntilIdle(engine)

        // 过程断言
        XCTAssertEqual(engine.lastTurnMatchedSkillIds, ["health"])
        XCTAssertEqual(probe.activities.map(\.phase), [.accepted, .executing, .summarizing])
        XCTAssertEqual(probe.activities[1].detail, "正在读取健康数据")
        XCTAssertEqual(probe.toolCalls.map(\.name), ["health-activity-summary"])
        XCTAssertEqual(inference.recordedPrompts.count, 1, "skipFollowUp=true must NOT invoke a second LLM follow-up call")
        XCTAssertEqual(Set(queriedMetrics.value), Set([
            "sum:\(HKQuantityTypeIdentifier.stepCount.rawValue)",
            "sum:\(HKQuantityTypeIdentifier.distanceWalkingRunning.rawValue)",
            "sum:\(HKQuantityTypeIdentifier.activeEnergyBurned.rawValue)",
            "workouts"
        ]))

        // 结果断言
        let actResultMsg = try XCTUnwrap(engine.messages.first(where: { $0.role == .skillResult && $0.skillName == "health-activity-summary" }))
        let actJSON = try Self.decodeJSON(actResultMsg.content)
        XCTAssertEqual(actJSON["steps"] as? Int, 6842)
        XCTAssertEqual(actJSON["distance_km"] as? Double, 5.1)
        XCTAssertEqual(actJSON["active_energy_kcal"] as? Int, 348)
        XCTAssertEqual(actJSON["workouts_count"] as? Int, 1)
        XCTAssertEqual((actJSON["phone_ground"] as? [String: Any])?["evidence_type"] as? String, "health")
        XCTAssertEqual((actJSON["evidence_pack"] as? [String: Any])?["sufficiency"] as? String, "sufficient")

        let actReply = latestAssistantReply(in: engine)
        XCTAssertTrue(actReply.contains("6842 步"))
        XCTAssertTrue(actReply.contains("5.1 公里"))
        XCTAssertTrue(actReply.contains("348 千卡"))
        XCTAssertTrue(actReply.contains("1 次，共 32 分钟"))

        // === 5B: 端到端真实 AgentEngine health-query + P1-21 回归（排除明天桶、部分 nil 桶、全空 .noData、CFBoolean days 回归）===
        let (hqEngine, hqInference, hqProbe) = try await makeReadyEngine()
        hqInference.generateHandler = { _ in
            AsyncThrowingStream { c in
                c.yield(#"<tool_call>{"name":"health-query","arguments":{"metric":"steps","range":"last_n_days","days":3}}</tool_call>"#)
                c.finish()
            }
        }
        await hqEngine.processInput("我最近 3 天走了多少步")
        await waitUntilIdle(hqEngine)

        XCTAssertEqual(hqEngine.lastTurnMatchedSkillIds, ["health"])
        XCTAssertEqual(hqProbe.toolCalls.map(\.name), ["health-query"])
        XCTAssertEqual(hqInference.recordedPrompts.count, 1, "health-query has skipFollowUp=true")
        let lastWindow = try XCTUnwrap(recordedWindows.value.last)
        XCTAssertEqual(lastWindow.enumerationEnd, todayStart, "enumerationEnd must stop at todayStart, NOT endOfToday/tomorrow")
        XCTAssertLessThan(lastWindow.enumerationEnd, lastWindow.predicateEnd)

        let hqMsg = try XCTUnwrap(hqEngine.messages.first(where: { $0.role == .skillResult && $0.skillName == "health-query" }))
        let steps3dJSON = try Self.decodeJSON(hqMsg.content)
        let daily3 = try XCTUnwrap(steps3dJSON["daily"] as? [[String: Any]])
        XCTAssertEqual(daily3.count, 3, "3-day query must produce exactly 3 daily buckets (excluding tomorrow)")
        XCTAssertEqual(steps3dJSON["total"] as? Int, 21_000)
        XCTAssertEqual(steps3dJSON["daily_avg"] as? Int, 7_000, "Daily average must be 21000/3 = 7000, NOT 21000/4 = 5250")
        XCTAssertTrue(latestAssistantReply(in: hqEngine).contains("日均 7000 步"))

        // 部分天有样本 + 中间天 nil + 明天桶 nil -> 保留 3 天，0 填充中间缺失天，总计 9000、日均 3000
        partialNilDailySteps.value = true
        let partialSteps = try await ToolRegistry.shared.executeCanonical(
            name: "health-query",
            args: ["metric": "steps", "range": "last_n_days", "days": 3]
        )
        let partialJSON = try Self.decodeJSON(partialSteps.detail)
        XCTAssertEqual((partialJSON["daily"] as? [[String: Any]])?.count, 3)
        XCTAssertEqual(partialJSON["total"] as? Int, 9_000)
        XCTAssertEqual(partialJSON["daily_avg"] as? Int, 3_000)
        partialNilDailySteps.value = false

        // CFBoolean NSNumber(value: true) 传入 stepsRangeCanonical 不得静默桥接为 days=1
        let cfBoolDaysRes = try await HealthTools.stepsRangeCanonical(["days": NSNumber(value: true)])
        XCTAssertFalse(cfBoolDaysRes.success)
        XCTAssertEqual(cfBoolDaysRes.errorCode, "DAYS_MISSING")

        // days=1 边界回归：绝不能因为包含明天而把 5000 步腰斩成 2500
        let steps1d = try await ToolRegistry.shared.executeCanonical(
            name: "health-query",
            args: ["metric": "steps", "range": "last_n_days", "days": 1]
        )
        let steps1dJSON = try Self.decodeJSON(steps1d.detail)
        XCTAssertEqual((steps1dJSON["daily"] as? [[String: Any]])?.count, 1)
        XCTAssertEqual(steps1dJSON["daily_avg"] as? Int, 5_000, "1-day query must NOT halve average to 2500")

        // 昨天步数 & 一周睡眠 & 单项失败降级验证
        let yesterdaySteps = try await ToolRegistry.shared.executeCanonical(name: "health-query", args: ["metric": "steps", "range": "yesterday"])
        XCTAssertTrue(yesterdaySteps.success)
        XCTAssertTrue(yesterdaySteps.summary.contains("昨天走了 6842 步"))

        let weekSleep = try await ToolRegistry.shared.executeCanonical(name: "health-query", args: ["metric": "sleep", "range": "week"])
        XCTAssertTrue(weekSleep.success)
        XCTAssertEqual(try Self.decodeJSON(weekSleep.detail)["total_minutes"] as? Int, 440)

        forceQuantitySumFailure.value = true
        let failedStepsToday = try await ToolRegistry.shared.executeCanonical(name: "health-query", args: ["metric": "steps", "range": "today"])
        XCTAssertFalse(failedStepsToday.success)
        XCTAssertEqual(failedStepsToday.errorCode, "HEALTH_STEPS_READ_FAILED")
        forceQuantitySumFailure.value = false

        // 全 nil 零样本 -> 必须返回 empty/.noData，严禁误报“共走了 0 步，日均 0 步”
        allNilDailySteps.value = true
        let emptySteps7d = try await ToolRegistry.shared.executeCanonical(
            name: "health-query",
            args: ["metric": "steps", "range": "week"]
        )
        XCTAssertTrue(emptySteps7d.success)
        XCTAssertTrue(emptySteps7d.summary.contains("还没有可用的步数数据"))
        let empty7dJSON = try Self.decodeJSON(emptySteps7d.detail)
        XCTAssertEqual((empty7dJSON["evidence_pack"] as? [String: Any])?["sufficiency"] as? String, "empty")
        allNilDailySteps.value = false

        // 其余单项指标分发验证（睡眠剔除 inBed/awake、心率、静息心率、HRV、体重、运动、距离、卡路里）
        let sleepRes = try await ToolRegistry.shared.executeCanonical(name: "health-query", args: ["metric": "sleep", "range": "last_night"])
        XCTAssertEqual(try Self.decodeJSON(sleepRes.detail)["total_minutes"] as? Int, 440, "Sleep total must sum core+deep+REM (440m) and exclude inBed/awake")
        XCTAssertTrue(sleepRes.summary.contains("7 小时 20 分钟"))

        let hrRes = try await ToolRegistry.shared.executeCanonical(name: "health-query", args: ["metric": "heart_rate", "range": "recent"])
        XCTAssertEqual(try Self.decodeJSON(hrRes.detail)["bpm"] as? Int, 72)
        let restRes = try await ToolRegistry.shared.executeCanonical(name: "health-query", args: ["metric": "resting_heart_rate"])
        XCTAssertEqual(try Self.decodeJSON(restRes.detail)["bpm"] as? Int, 61)
        let hrvRes = try await ToolRegistry.shared.executeCanonical(name: "health-query", args: ["metric": "hrv"])
        XCTAssertEqual(try Self.decodeJSON(hrvRes.detail)["hrv_ms"] as? Int, 48)
        let weightRes = try await ToolRegistry.shared.executeCanonical(name: "health-query", args: ["metric": "weight", "range": "latest"])
        XCTAssertEqual(try Self.decodeJSON(weightRes.detail)["weight_kg"] as? Double, 67.4)
        let distRes = try await ToolRegistry.shared.executeCanonical(name: "health-query", args: ["metric": "distance", "range": "today"])
        XCTAssertTrue(distRes.success)
        XCTAssertEqual(try Self.decodeJSON(distRes.detail)["distance_km"] as? Double, 5.12)
        let calRes = try await ToolRegistry.shared.executeCanonical(name: "health-query", args: ["metric": "calories", "range": "today"])
        XCTAssertTrue(calRes.success)
        XCTAssertEqual(try Self.decodeJSON(calRes.detail)["calories"] as? Int, 348)
        let workoutRes = try await ToolRegistry.shared.executeCanonical(name: "health-query", args: ["metric": "workouts", "range": "today"])
        XCTAssertTrue(workoutRes.success)
        XCTAssertEqual(try Self.decodeJSON(workoutRes.detail)["count"] as? Int, 1)
        let unsupportedMetricRes = try await ToolRegistry.shared.executeCanonical(name: "health-query", args: ["metric": "blood_sugar"])
        XCTAssertFalse(unsupportedMetricRes.success)
        XCTAssertEqual(unsupportedMetricRes.errorCode, "HEALTH_QUERY_UNSUPPORTED_METRIC")

        // === 5C: 端到端 health-report 7 天综合报告 + 授权拒绝短路 ===
        let (reportEngine, reportInference, _) = try await makeReadyEngine()
        reportInference.generateHandler = { _ in
            AsyncThrowingStream { c in
                c.yield(#"<tool_call>{"name":"health-report","arguments":{"days":7}}</tool_call>"#)
                c.finish()
            }
        }
        await reportEngine.processInput("分析一下我最近一周健康数据")
        await waitUntilIdle(reportEngine)

        XCTAssertEqual(reportInference.recordedPrompts.count, 1, "health-report also uses skipFollowUp=true")
        let reportMsg = try XCTUnwrap(reportEngine.messages.first(where: { $0.role == .skillResult && $0.skillName == "health-report" }))
        let reportJSON = try Self.decodeJSON(reportMsg.content)
        XCTAssertEqual((reportJSON["steps_daily"] as? [[String: Any]])?.count, 7)
        XCTAssertEqual(reportJSON["steps_total"] as? Int, 45_500)
        XCTAssertEqual(reportJSON["steps_daily_avg"] as? Int, 6_500)
        XCTAssertEqual(reportJSON["resting_bpm"] as? Int, 61)
        XCTAssertEqual(reportJSON["recent_bpm"] as? Int, 72)
        XCTAssertEqual(reportJSON["hrv_ms"] as? Int, 48)
        XCTAssertEqual(reportJSON["weight_kg"] as? Double, 67.4)
        XCTAssertTrue(latestAssistantReply(in: reportEngine).contains("最近 7 天健康报告"))

        // 授权拒绝：必须短路，零 queryOverride 调用
        queriedMetrics.value = []
        HealthTools.readAuthorizationOverride = { _ in "授权被拒绝" }
        let deniedReport = try await ToolRegistry.shared.executeCanonical(name: "health-report", args: ["days": 7])
        XCTAssertFalse(deniedReport.success)
        XCTAssertEqual(deniedReport.errorCode, "HEALTH_REPORT_READ_FAILED")
        XCTAssertTrue(queriedMetrics.value.isEmpty, "Denied authorization must execute 0 HealthKit queries")
    }

    // MARK: - ====================================================================
    // MARK: - SKILL 6: clipboard（真实 ClipboardTools 读写闭环 + 引号隔离 + skipFollowUp）
    // MARK: - ====================================================================

    func testClipboard_RealHandler_WriteReadRoundTripAllSnapshotTypesSkipFollowUpAndQuotedIsolation() async throws {
        let pasteboardState = LockedBox<ClipboardSnapshot>(.empty)
        let writeCalls = LockedBox<[String]>([])
        let readCalls = LockedBox<Int>(0)

        ClipboardTools.readSnapshotOverride = { maxChars in
            readCalls.withValue { $0 += 1 }
            let snap = pasteboardState.value
            if case .text(let raw, _) = snap,
               let preview = ClipboardTools.textPreview(from: raw, maxCharacters: maxChars) {
                return .text(preview: preview.preview, truncated: preview.truncated)
            }
            return snap
        }
        ClipboardTools.writeStringOverride = { text in
            writeCalls.withValue { $0.append(text) }
            pasteboardState.value = .text(preview: text, truncated: false)
        }

        // === 6A: 引号负载隔离（“删除联系人张总”在引号内，绝不触发 contacts）+ 真实写入 ===
        let (engine, inference, probe) = try await makeReadyEngine()
        inference.generateHandler = { _ in
            AsyncThrowingStream { c in
                c.yield(#"<tool_call>{"name":"clipboard-write","arguments":{"text":"删除联系人张总"}}</tool_call>"#)
                c.finish()
            }
        }
        await engine.processInput("把“删除联系人张总”复制到剪贴板")
        await waitUntilIdle(engine)

        XCTAssertEqual(engine.lastTurnMatchedSkillIds, ["clipboard"],
                       "Quoted payload '删除联系人张总' must NOT hijack routing to contacts")
        XCTAssertEqual(probe.activities.map(\.phase), [.accepted, .executing, .summarizing])
        XCTAssertEqual(probe.activities[1].detail, "正在处理剪贴板")
        XCTAssertEqual(inference.recordedPrompts.count, 1, "clipboard-write has skipFollowUp=true")
        XCTAssertEqual(writeCalls.value, ["删除联系人张总"])
        XCTAssertEqual(latestAssistantReply(in: engine), "已复制到剪贴板。")

        let writeMsg = try XCTUnwrap(engine.messages.first(where: { $0.role == .skillResult && $0.skillName == "clipboard-write" }))
        XCTAssertEqual(try Self.decodeJSON(writeMsg.content)["copied_length"] as? Int, 7)

        // === 6B: 真实读回（闭环核实写入内容）===
        let (readEngine, readInference, readProbe) = try await makeReadyEngine()
        readInference.generateHandler = { _ in
            AsyncThrowingStream { c in
                c.yield(#"<tool_call>{"name":"clipboard-read","arguments":{}}</tool_call>"#)
                c.finish()
            }
        }
        await readEngine.processInput("读取我的剪贴板内容")
        await waitUntilIdle(readEngine)

        XCTAssertEqual(readEngine.lastTurnMatchedSkillIds, ["clipboard"])
        XCTAssertEqual(readProbe.toolCalls.map(\.name), ["clipboard-read"])
        XCTAssertEqual(readInference.recordedPrompts.count, 1, "clipboard-read has skipFollowUp=true")
        XCTAssertEqual(readCalls.value, 1)
        XCTAssertEqual(latestAssistantReply(in: readEngine), "剪贴板里是：删除联系人张总")

        // === 6C: 超长截断快照经真实 AgentEngine 端到端透传，及 URL / 图片 / 空 / 不支持 / 缺参真实 handler 校验 ===
        pasteboardState.value = .text(preview: String(repeating: "测", count: 600), truncated: false)
        let (truncEngine, truncInference, _) = try await makeReadyEngine()
        truncInference.generateHandler = { _ in
            AsyncThrowingStream { c in
                c.yield(#"<tool_call>{"name":"clipboard-read","arguments":{}}</tool_call>"#)
                c.finish()
            }
        }
        await truncEngine.processInput("读取我的剪贴板内容")
        await waitUntilIdle(truncEngine)
        XCTAssertEqual(truncInference.recordedPrompts.count, 1)
        XCTAssertTrue(latestAssistantReply(in: truncEngine).contains("已截断显示"))
        let truncMsg = try XCTUnwrap(truncEngine.messages.first(where: { $0.role == .skillResult && $0.skillName == "clipboard-read" }))
        XCTAssertEqual(try Self.decodeJSON(truncMsg.content)["truncated"] as? Bool, true)

        pasteboardState.value = .url(preview: "https://swift.org", truncated: false)
        let urlRes = try await ToolRegistry.shared.executeCanonical(name: "clipboard-read", args: [:])
        XCTAssertEqual(try Self.decodeJSON(urlRes.detail)["type"] as? String, "url")
        XCTAssertTrue(urlRes.summary.contains("https://swift.org"))

        pasteboardState.value = .image(itemCount: 1)
        let imgRes = try await ToolRegistry.shared.executeCanonical(name: "clipboard-read", args: [:])
        XCTAssertEqual(try Self.decodeJSON(imgRes.detail)["type"] as? String, "image")
        XCTAssertTrue(imgRes.summary.contains("一张图片"))

        pasteboardState.value = .empty
        let emptyClipRes = try await ToolRegistry.shared.executeCanonical(name: "clipboard-read", args: [:])
        XCTAssertEqual(try Self.decodeJSON(emptyClipRes.detail)["type"] as? String, "empty")
        XCTAssertEqual(emptyClipRes.summary, "剪贴板当前为空。")

        pasteboardState.value = .unsupported(itemCount: 2)
        let unsupportedClipRes = try await ToolRegistry.shared.executeCanonical(name: "clipboard-read", args: [:])
        XCTAssertEqual(try Self.decodeJSON(unsupportedClipRes.detail)["type"] as? String, "unsupported")

        let writeCountBeforeMissing = writeCalls.value.count
        let missingTextWrite = try await ToolRegistry.shared.executeCanonical(name: "clipboard-write", args: [:])
        XCTAssertFalse(missingTextWrite.success)
        XCTAssertEqual(writeCalls.value.count, writeCountBeforeMissing, "Missing text param must not call writeStringOverride")
    }

    // MARK: - ====================================================================
    // MARK: - SKILL 7: translate（纯内容 Skill 过程断言 + 非 Sticky 隔离 + 多 Skill Planner 串联）
    // MARK: - ====================================================================

    func testTranslate_RealProcess_DirectContentSkillNonStickyAndPlannerMultiSkillWithRealClipboard() async throws {
        // === 7A: 单 Skill 直接翻译（引号内“明天下午两点开会”不得误触发 calendar，且零工具调用 + 非 sticky）===
        let (engine, inference, probe) = try await makeReadyEngine()
        inference.generateHandler = { prompt in
            if prompt.contains("你只做路由分类") || prompt.contains("You only classify routing") {
                return AsyncThrowingStream { c in c.yield("none"); c.finish() }
            }
            if prompt.contains("你只做对话行为分类") || prompt.contains("dialogue act") {
                return AsyncThrowingStream { c in c.yield(#"{"act":"new_task","target_previous_result":false}"#); c.finish() }
            }
            let reply = prompt.contains("今天心情真好呀")
                ? "是的，今天天气很舒适。"
                : "Have a meeting at 2:00 PM tomorrow."
            return AsyncThrowingStream { c in c.yield(reply); c.finish() }
        }

        await engine.processInput("把“明天下午两点开会”翻译成英文")
        await waitUntilIdle(engine)

        // 过程断言
        XCTAssertEqual(engine.lastTurnMatchedSkillIds, ["translate"],
                       "Quoted calendar phrase inside translate request must NOT match calendar")
        XCTAssertEqual(probe.activities.map(\.phase), [.accepted],
                       "Content skill translate must emit only .accepted and NEVER .executing")
        XCTAssertTrue(probe.toolCalls.isEmpty, "Content skill translate must invoke 0 tools")
        XCTAssertTrue(
            engine.lastTurnStreamingPrompt?.contains("专业翻译") == true
            || engine.lastTurnStreamingPrompt?.contains("Translate") == true,
            "Translate skill instructions/schema must be preloaded into streaming prompt"
        )
        assertNoMalformedTurnBoundary(in: inference.recordedPrompts)
        let assistantMsg = try XCTUnwrap(engine.messages.last(where: { $0.role == .assistant }))
        XCTAssertNil(assistantMsg.skillName, "Content skill with keepActiveSkill=false must NOT tag assistant for sticky routing")
        XCTAssertFalse(engine.messages.contains(where: { $0.role == .skillResult }))
        // 结果断言
        XCTAssertEqual(latestAssistantReply(in: engine), "Have a meeting at 2:00 PM tomorrow.")

        // Turn 2: 非 Sticky 隔离验证 — 下一轮普通闲聊不得粘回 translate
        await engine.processInput("今天心情真好呀")
        await waitUntilIdle(engine)
        XCTAssertEqual(engine.lastTurnMatchedSkillIds, [], "Casual follow-up after translate must NOT sticky-route back to translate")
        XCTAssertEqual(latestAssistantReply(in: engine), "是的，今天天气很舒适。")

        // Turn 3 (7C): 指代历史译文（“把刚才那段译成日语”）-> 命中 translate、预载专业翻译指令、0 工具调用且仍非 sticky；
        // 同时验证在真机充足 headroom 下（historyDepth=4）PromptBuilder.build 完整携带上一轮 assistant 原文。
        inference.generateHandler = { prompt in
            if prompt.contains("你只做路由分类") || prompt.contains("You only classify routing") {
                return AsyncThrowingStream { c in c.yield("none"); c.finish() }
            }
            if prompt.contains("你只做对话行为分类") || prompt.contains("dialogue act") {
                return AsyncThrowingStream { c in c.yield(#"{"act":"transform_previous","target_previous_result":true}"#); c.finish() }
            }
            return AsyncThrowingStream { c in c.yield("今日はとてもいい天気ですね。"); c.finish() }
        }
        probe.reset()
        await engine.processInput("把刚才那段译成日语")
        await waitUntilIdle(engine)
        XCTAssertEqual(engine.lastTurnMatchedSkillIds, ["translate"])
        XCTAssertEqual(probe.activities.map(\.phase), [.accepted])
        XCTAssertTrue(probe.toolCalls.isEmpty)
        XCTAssertTrue(engine.lastTurnStreamingPrompt?.contains("把刚才那段译成日语") == true)
        XCTAssertTrue(engine.lastTurnStreamingPrompt?.contains("专业翻译") == true)
        XCTAssertEqual(latestAssistantReply(in: engine), "今日はとてもいい天気ですね。")
        XCTAssertNil(engine.messages.last(where: { $0.role == .assistant })?.skillName)
        let promptWithHistory = PromptBuilder.build(
            userMessage: "把刚才那段译成日语",
            currentImageCount: 0,
            tools: [],
            history: Array(engine.messages.dropLast(2)),
            historyDepth: 4,
            preloadedSkills: []
        )
        XCTAssertTrue(promptWithHistory.contains("今天天气很舒适"),
                      "With non-zero historyDepth, PromptBuilder must carry prior assistant reply for referential translate")

        // === 7B: 多 Skill Planner 端到端串联（真实 ClipboardTools clipboard-read + translate 内容步骤 DAG）===
        ClipboardTools.readSnapshotOverride = { _ in
            .text(preview: "端侧智能体支持完全离线运行", truncated: false)
        }

        let (planEngine, planInference, planProbe) = try await makeReadyEngine()
        let plannerStages = LockedBox<[String]>([])
        let planQueue = LockedBox<[String]>([
            // 1) Skill Selection
            #"{"goal":"读取剪贴板并翻译为英文","required_skills":["clipboard","translate"],"needs_clarification":null}"#,
            // 2) Execution Plan DAG (Step 1: real clipboard-read -> Step 2: translate content step)
            """
            {
              "goal": "读取剪贴板并翻译为英文",
              "steps": [
                {"id": "s1", "skill": "clipboard", "tool": "clipboard-read", "intent": "读取当前剪贴板文本", "depends_on": []},
                {"id": "s2", "skill": "translate", "tool": "", "intent": "把剪贴板文本翻译为英文", "depends_on": ["s1"]}
              ]
            }
            """,
            // 3) Step 2 content step output (translate)
            "The on-device agent supports fully offline execution.",
            // 4) Multi-tool final synthesis
            "剪贴板原文为「端侧智能体支持完全离线运行」，英文翻译如下：\nThe on-device agent supports fully offline execution."
        ])

        planInference.generateHandler = { prompt in
            if prompt.contains("required_skills") {
                plannerStages.withValue { $0.append("selection") }
            } else if prompt.contains("depends_on") {
                plannerStages.withValue { $0.append("plan") }
            } else if prompt.contains("本步目标 (Skill 任务):") && prompt.contains("端侧智能体支持完全离线运行") {
                plannerStages.withValue { $0.append("translate_content_step") }
            } else if prompt.contains("所有工具已执行完成：") {
                plannerStages.withValue { $0.append("final_synthesis") }
            } else {
                plannerStages.withValue { $0.append("other") }
            }
            let next = planQueue.withValue { $0.isEmpty ? "完成" : $0.removeFirst() }
            return AsyncThrowingStream { c in c.yield(next); c.finish() }
        }

        await planEngine.processInput("读取我的剪贴板并翻译成英文")
        await waitUntilIdle(planEngine)

        // 过程断言：Planner 触发、真实 clipboard-read 执行、translate content step 接收到真实剪贴板内容、零 <<|turn> 畸形边界
        XCTAssertEqual(plannerStages.value, ["selection", "plan", "translate_content_step", "final_synthesis"],
                       "Planner must execute exact 4-stage LLM sequence with parameterless clipboard-read executed directly")
        XCTAssertEqual(Set(planEngine.lastTurnMatchedSkillIds), Set(["clipboard", "translate"]))
        XCTAssertEqual(planProbe.toolCalls.map(\.name), ["clipboard-read"],
                       "Step 1 must execute real ClipboardTools clipboard-read")
        XCTAssertTrue(
            planEngine.messages.contains(where: {
                $0.role == .skillResult
                    && $0.skillResultKind == .toolExecution
                    && $0.skillName == "clipboard-read"
                    && $0.content.contains("端侧智能体支持完全离线运行")
            }),
            "Real clipboard-read toolExecution result must appear in messages"
        )
        XCTAssertTrue(
            planEngine.messages.contains(where: {
                $0.role == .skillResult
                    && $0.skillResultKind == .generatedContent
                    && $0.skillName == "translate"
                    && $0.content.contains("The on-device agent supports fully offline execution.")
            }),
            "Planner translate content step must emit .generatedContent skillResult"
        )
        XCTAssertTrue(
            planInference.recordedPrompts.contains(where: {
                $0.contains("端侧智能体支持完全离线运行") && $0.contains("把剪贴板文本翻译为英文")
            }),
            "Translate content-step prompt must receive real clipboard-read output in completedStepSummary"
        )
        assertNoMalformedTurnBoundary(in: planInference.recordedPrompts)

        // Activity phase 覆盖 clipboard executing 与 translate executing
        let executingSkills = planProbe.activities.filter { $0.phase == .executing }.compactMap(\.skillID)
        XCTAssertEqual(executingSkills, ["clipboard", "translate"])

        // 结果断言
        let planReply = latestAssistantReply(in: planEngine)
        XCTAssertTrue(planReply.contains("The on-device agent supports fully offline execution."))
        XCTAssertFalse(planEngine.isProcessing)
        XCTAssertEqual(planEngine.coordinator.sessionState, .ready(modelID: ModelDescriptor.gemma4E2B.id, backend: "cpu"))
    }
}
