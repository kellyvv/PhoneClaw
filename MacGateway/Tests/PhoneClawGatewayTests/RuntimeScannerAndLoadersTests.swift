import Foundation
import Network
import XCTest
@testable import PhoneClawGateway

final class RuntimeScannerAndLoadersTests: XCTestCase {

    private var tempDirs: [URL] = []

    override func tearDown() {
        for dir in tempDirs {
            try? FileManager.default.removeItem(at: dir)
        }
        tempDirs.removeAll()
        super.tearDown()
    }

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("RuntimeScannerTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let resolved = dir.resolvingSymlinksInPath()
        tempDirs.append(resolved)
        return resolved
    }

    private func createExecutable(at url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "#!/bin/sh\nexit 0\n".write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }

    // MARK: - LocalRuntimeScanner

    func testLocalRuntimeScanIsInstalledTruthTable() {
        XCTAssertFalse(LocalRuntimeScan(executablePath: nil, appPath: nil).isInstalled)
        XCTAssertTrue(LocalRuntimeScan(executablePath: "/usr/local/bin/codex", appPath: nil).isInstalled)
        XCTAssertTrue(LocalRuntimeScan(executablePath: nil, appPath: "/Applications/Ollama.app").isInstalled)
        XCTAssertTrue(LocalRuntimeScan(executablePath: "/opt/homebrew/bin/ollama", appPath: "/Applications/Ollama.app").isInstalled)
    }

    func testScannerResolvesCodexFromNVMByNewestModificationDateAndFallsBackToShell() throws {
        let root = try makeTempDir()
        let home = root.appendingPathComponent("home", isDirectory: true)
        let sysBin = root.appendingPathComponent("sysbin", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: sysBin, withIntermediateDirectories: true)

        // 1) 未安装且无 shell fallback
        let emptyScan = LocalRuntimeScanner.scan(
            kind: .codexCLI,
            homeDirectory: home,
            systemBinDirectories: [sysBin.path],
            applicationDirectories: [],
            shellLookup: { _ in nil }
        )
        XCTAssertFalse(emptyScan.isInstalled)

        // 2) 非可执行普通文件不得被误判为已安装
        let nonExec = sysBin.appendingPathComponent("codex")
        try "not executable".write(to: nonExec, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: nonExec.path)
        let nonExecScan = LocalRuntimeScanner.scan(
            kind: .codexCLI,
            homeDirectory: home,
            systemBinDirectories: [sysBin.path],
            applicationDirectories: [],
            shellLookup: { _ in nil }
        )
        XCTAssertNil(nonExecScan.executablePath)

        // 3) 多个 NVM Node 版本时优先选择修改时间更新的版本
        let oldVersionDir = home.appendingPathComponent(".nvm/versions/node/v20.10.0", isDirectory: true)
        let newVersionDir = home.appendingPathComponent(".nvm/versions/node/v22.5.0", isDirectory: true)
        let oldCodex = oldVersionDir.appendingPathComponent("bin/codex")
        let newCodex = newVersionDir.appendingPathComponent("bin/codex")
        try createExecutable(at: oldCodex)
        try createExecutable(at: newCodex)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_700_000_000)], ofItemAtPath: oldVersionDir.path)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_800_000_000)], ofItemAtPath: newVersionDir.path)

        let nvmScan = LocalRuntimeScanner.scan(
            kind: .codexCLI,
            homeDirectory: home,
            systemBinDirectories: [sysBin.path],
            applicationDirectories: [],
            shellLookup: { _ in nil }
        )
        let resolvedNVMPath = nvmScan.executablePath.map {
            URL(fileURLWithPath: $0).resolvingSymlinksInPath().path
        }
        XCTAssertEqual(resolvedNVMPath, newCodex.resolvingSymlinksInPath().path)

        // 4) Antigravity CLI 支持 shellLookup 回退
        let shellAgy = root.appendingPathComponent("custom/agy")
        try createExecutable(at: shellAgy)
        let agyScan = LocalRuntimeScanner.scan(
            kind: .antigravityCLI,
            homeDirectory: home,
            systemBinDirectories: [sysBin.path],
            applicationDirectories: [],
            shellLookup: { cmd in cmd == "agy" ? shellAgy.path : nil }
        )
        XCTAssertEqual(agyScan.executablePath, shellAgy.path)
    }

    func testScannerResolvesOllamaBundleAndIgnoresCloudProviders() throws {
        let root = try makeTempDir()
        let home = root.appendingPathComponent("home", isDirectory: true)
        let apps = root.appendingPathComponent("Applications", isDirectory: true)
        let ollamaApp = apps.appendingPathComponent("Ollama.app", isDirectory: true)
        let bundledCLI = ollamaApp.appendingPathComponent("Contents/Resources/ollama")
        try createExecutable(at: bundledCLI)

        let ollamaScan = LocalRuntimeScanner.scan(
            kind: .ollama,
            homeDirectory: home,
            systemBinDirectories: [],
            applicationDirectories: [apps.path],
            shellLookup: { _ in nil }
        )
        XCTAssertTrue(ollamaScan.isInstalled)
        XCTAssertEqual(ollamaScan.executablePath, bundledCLI.path)
        XCTAssertEqual(ollamaScan.appPath, ollamaApp.path)

        // 云端 provider 不扫描本机二进制
        let cloudScan = LocalRuntimeScanner.scan(
            kind: .openai,
            homeDirectory: home,
            systemBinDirectories: [],
            applicationDirectories: [apps.path],
            shellLookup: { _ in bundledCLI.path }
        )
        XCTAssertFalse(cloudScan.isInstalled)
    }

    // MARK: - CodexCLIModelListLoader

    func testCodexModelListLoaderParsesCacheFiltersVisibilitySortsPriorityAndFallsBackToConfigToml() throws {
        let home = try makeTempDir()
        let codexDir = home.appendingPathComponent(".codex", isDirectory: true)
        try FileManager.default.createDirectory(at: codexDir, withIntermediateDirectories: true)

        // 1) 无缓存且无 config.toml → 空列表
        XCTAssertEqual(CodexCLIModelListLoader.load(homeDirectory: home), [])

        // 2) models_cache.json 正常解析：过滤 hidden、按 priority 升序、跳空 slug、display_name 缺省回退 slug
        let cacheJSON = """
        {
          "models": [
            { "slug": "gpt-5-low", "display_name": "GPT-5 Low", "visibility": "list", "priority": 20 },
            { "slug": "hidden-model", "display_name": "Hidden", "visibility": "hidden", "priority": 1 },
            { "slug": "  gpt-5-top ", "display_name": "  ", "priority": 5 },
            { "slug": "   ", "display_name": "Empty Slug", "visibility": "list", "priority": 0 },
            { "slug": "gpt-5-no-prio", "display_name": "No Prio", "visibility": "list" }
          ]
        }
        """
        let cacheURL = codexDir.appendingPathComponent("models_cache.json")
        try cacheJSON.write(to: cacheURL, atomically: true, encoding: .utf8)

        let fromCache = CodexCLIModelListLoader.load(homeDirectory: home)
        XCTAssertEqual(fromCache, [
            CodexCLIModelOption(id: "gpt-5-top", title: "gpt-5-top", priority: 5),
            CodexCLIModelOption(id: "gpt-5-low", title: "GPT-5 Low", priority: 20),
            CodexCLIModelOption(id: "gpt-5-no-prio", title: "No Prio", priority: Int.max),
        ])

        // 3) 缓存全部 hidden 或损坏时，回退读取 config.toml 的顶层 model 字段（支持行内注释与引号内 #）
        try "{ invalid json".write(to: cacheURL, atomically: true, encoding: .utf8)
        let toml = """
        # model = "commented-out"
        model_provider = "openai"
        model\t= "gpt-5.3-codex#preview" # inline comment should be stripped

        [profiles.legacy]
        model = "o3-mini"
        """
        try toml.write(to: codexDir.appendingPathComponent("config.toml"), atomically: true, encoding: .utf8)

        let fromConfig = CodexCLIModelListLoader.load(homeDirectory: home)
        XCTAssertEqual(fromConfig, [
            CodexCLIModelOption(id: "gpt-5.3-codex#preview", title: "gpt-5.3-codex#preview", priority: 0),
        ])

        // 4) 仅子表 [profiles.*] 含 model 而顶层缺失时，绝不得误读子表配置
        let sectionOnlyToml = """
        # top-level model omitted
        [profiles.dev]
        model = "o3-mini"
        """
        try sectionOnlyToml.write(to: codexDir.appendingPathComponent("config.toml"), atomically: true, encoding: .utf8)
        XCTAssertEqual(CodexCLIModelListLoader.load(homeDirectory: home), [])

        // 5) 双反斜杠结尾的双引号值与转义引号边界：必须正确剥离行尾注释并按 TOML 语义反转义基本字符串
        let escapedBackslashToml = #"""
        model = "foo\\" # trailing comment after escaped backslash
        """#
        try escapedBackslashToml.write(to: codexDir.appendingPathComponent("config.toml"), atomically: true, encoding: .utf8)
        XCTAssertEqual(CodexCLIModelListLoader.load(homeDirectory: home), [
            CodexCLIModelOption(id: #"foo\"#, title: #"foo\"#, priority: 0),
        ])

        // 6) 双引号内含尾部单引号或转义引号时，不得被贪婪 trimmingCharacters 误删，且单引号字面量保持原样不反转义
        let trailingSingleQuoteToml = #"""
        model = "foo'" # keep inner single quote
        """#
        try trailingSingleQuoteToml.write(to: codexDir.appendingPathComponent("config.toml"), atomically: true, encoding: .utf8)
        XCTAssertEqual(CodexCLIModelListLoader.load(homeDirectory: home), [
            CodexCLIModelOption(id: "foo'", title: "foo'", priority: 0),
        ])

        let escapedQuoteToml = #"""
        model = "gpt-5\"beta" # escaped double quote
        """#
        try escapedQuoteToml.write(to: codexDir.appendingPathComponent("config.toml"), atomically: true, encoding: .utf8)
        XCTAssertEqual(CodexCLIModelListLoader.load(homeDirectory: home), [
            CodexCLIModelOption(id: #"gpt-5"beta"#, title: #"gpt-5"beta"#, priority: 0),
        ])

        let literalBackslashToml = #"""
        model = 'foo\\' # literal string keeps both backslashes
        """#
        try literalBackslashToml.write(to: codexDir.appendingPathComponent("config.toml"), atomically: true, encoding: .utf8)
        XCTAssertEqual(CodexCLIModelListLoader.load(homeDirectory: home), [
            CodexCLIModelOption(id: #"foo\\"#, title: #"foo\\"#, priority: 0),
        ])
    }

    func testStripTOMLInlineCommentHandlesEscapedBackslashAndQuoteStateMachine() {
        // 双引号值以转义反斜杠结尾（偶数个反斜杠）→ 闭合引号生效，后续 # 注释必须剥离
        XCTAssertEqual(
            CodexCLIModelListLoader.stripTOMLInlineComment(#"model = "foo\\" # comment"#),
            #"model = "foo\\" "#
        )
        XCTAssertEqual(
            CodexCLIModelListLoader.stripTOMLInlineComment(#"model = "foo\\\\" # comment"#),
            #"model = "foo\\\\" "#
        )

        // 双引号内奇数个反斜杠 + 引号（转义引号）→ 仍在引号内，其后的 # 不得剥离
        XCTAssertEqual(
            CodexCLIModelListLoader.stripTOMLInlineComment(##"model = "foo\"#inside" # comment"##),
            ##"model = "foo\"#inside" "##
        )
        XCTAssertEqual(
            CodexCLIModelListLoader.stripTOMLInlineComment(##"model = "foo\\\"#inside" # comment"##),
            ##"model = "foo\\\"#inside" "##
        )

        // TOML 单引号字面量不支持反斜杠转义 → 'foo\' 正常闭合，后续 # 必须剥离
        XCTAssertEqual(
            CodexCLIModelListLoader.stripTOMLInlineComment(#"model = 'foo\' # comment"#),
            #"model = 'foo\' "#
        )

        // 异种引号嵌套：双引号内的单引号与单引号内的双引号不得干扰闭合状态
        XCTAssertEqual(
            CodexCLIModelListLoader.stripTOMLInlineComment(#"model = "it's#fine" # comment"#),
            #"model = "it's#fine" "#
        )
        XCTAssertEqual(
            CodexCLIModelListLoader.stripTOMLInlineComment(#"model = 'say "hi#1"' # comment"#),
            #"model = 'say "hi#1"' "#
        )

        // 单行三引号字面量 / 基本字符串内部包含单个引号与 # 不得提前截断
        XCTAssertEqual(
            CodexCLIModelListLoader.stripTOMLInlineComment(##"model = """foo " # still inside""" # real comment"##),
            ##"model = """foo " # still inside""" "##
        )
        XCTAssertEqual(
            CodexCLIModelListLoader.stripTOMLInlineComment(##"model = '''foo ' # still inside''' # real comment"##),
            ##"model = '''foo ' # still inside''' "##
        )
    }

    // MARK: - OllamaModelListLoader (真实回环 HTTP 测试)

    func testOllamaModelListLoaderParsesNativeTagsWithBadgesSizesAndV1PathStripping() async throws {
        let server = try LoopbackStubHTTPServer { path in
            if path == "/api/tags" {
                let body = """
                {
                  "models": [
                    {
                      "name": "qwen3:8b",
                      "size": 4700000000,
                      "details": { "parameter_size": "8B" },
                      "capabilities": ["completion", "tools"]
                    },
                    {
                      "name": "qwen3:8b",
                      "size": 4700000000
                    },
                    {
                      "model": "deepseek-v3-cloud",
                      "size": 500000,
                      "remote_host": "https://ollama.com",
                      "details": { "parameter_size": "671B" },
                      "capabilities": ["tools"]
                    },
                    {
                      "name": "llama3:latest",
                      "size": 2100000000
                    }
                  ]
                }
                """
                return (200, body)
            }
            return (404, "{}")
        }
        defer { server.stop() }

        // 传入带 /v1 后缀的 baseURL，应自动剥离 /v1 访问 /api/tags
        let options = try await OllamaModelListLoader.fetchOptions(baseURL: "http://127.0.0.1:\(server.port)/v1")
        XCTAssertEqual(options.map(\.id), ["qwen3:8b", "deepseek-v3-cloud", "llama3:latest"])

        XCTAssertEqual(options[0].subtitle, "8B 参数 · 本地模型")
        XCTAssertEqual(options[0].badge, "推荐")
        XCTAssertEqual(options[0].trailing, "4.7 GB")

        XCTAssertEqual(options[1].subtitle, "671B 参数 · 云端模型")
        XCTAssertEqual(options[1].badge, "云端")
        XCTAssertNil(options[1].trailing) // < 1_000_000 bytes 不显示大小

        XCTAssertEqual(options[2].subtitle, "本地模型")
        XCTAssertNil(options[2].badge)
        XCTAssertEqual(options[2].trailing, "2.1 GB")
    }

    func testOllamaModelListLoaderFallsBackToOpenAICompatibleModelsAndReportsErrors() async throws {
        let fallbackServer = try LoopbackStubHTTPServer { path in
            if path == "/api/tags" {
                return (404, "{\"error\":\"not found\"}")
            }
            if path == "/v1/models" {
                return (200, "{\"data\":[{\"id\":\" gemma3:12b \"},{\"id\":\"gemma3:12b\"},{\"id\":\"\"},{\"id\":\"mistral:7b\"}]}")
            }
            return (404, "{}")
        }
        defer { fallbackServer.stop() }

        let ids = try await OllamaModelListLoader.fetch(baseURL: "http://127.0.0.1:\(fallbackServer.port)")
        XCTAssertEqual(ids, ["gemma3:12b", "mistral:7b"])

        let options = try await OllamaModelListLoader.fetchOptions(baseURL: "http://127.0.0.1:\(fallbackServer.port)/v1")
        XCTAssertEqual(options.map(\.subtitle), ["Ollama 模型", "Ollama 模型"])

        // 双端点均返回 500 → 抛出 httpStatus(500)
        let errorServer = try LoopbackStubHTTPServer { _ in (500, "boom") }
        defer { errorServer.stop() }
        do {
            _ = try await OllamaModelListLoader.fetch(baseURL: "http://127.0.0.1:\(errorServer.port)")
            XCTFail("Expected HTTP 500 error")
        } catch let error as GatewayProviderError {
            if case .httpStatus(500) = error {
                // expected
            } else {
                XCTFail("Unexpected GatewayProviderError: \(error)")
            }
        }

        // 无效 JSON → invalidResponse
        let badJSONServer = try LoopbackStubHTTPServer { _ in (200, "not-json") }
        defer { badJSONServer.stop() }
        do {
            _ = try await OllamaModelListLoader.fetch(baseURL: "http://127.0.0.1:\(badJSONServer.port)")
            XCTFail("Expected invalidResponse error")
        } catch let error as GatewayProviderError {
            if case .invalidResponse = error {
                // expected
            } else {
                XCTFail("Unexpected GatewayProviderError: \(error)")
            }
        }

        // 无效 URL（畸形、空串、缺少协议、非 HTTP 协议）均抛出 invalidBaseURL
        for badURL in ["http://[invalid", "", "localhost:11434", "ftp://127.0.0.1:11434"] {
            do {
                _ = try await OllamaModelListLoader.fetch(baseURL: badURL)
                XCTFail("Expected invalidBaseURL error for '\(badURL)'")
            } catch let error as GatewayProviderError {
                if case .invalidBaseURL = error {
                    // expected
                } else {
                    XCTFail("Unexpected GatewayProviderError for '\(badURL)': \(error)")
                }
            }
        }
    }
}

// MARK: - 轻量本地回环 HTTP 测试桩

private final class LoopbackStubHTTPServer: @unchecked Sendable {
    let port: UInt16
    private let listener: NWListener
    private let queue = DispatchQueue(label: "ai.phoneclaw.tests.stub-http")
    private let handler: @Sendable (String) -> (Int, String)

    init(handler: @escaping @Sendable (String) -> (Int, String)) throws {
        self.handler = handler
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let listener = try NWListener(using: params)
        self.listener = listener

        let sem = DispatchSemaphore(value: 0)
        var resolvedPort: UInt16 = 0
        var startError: Error?

        listener.stateUpdateHandler = { state in
            switch state {
            case .ready:
                resolvedPort = listener.port?.rawValue ?? 0
                sem.signal()
            case .failed(let error):
                startError = error
                sem.signal()
            default:
                break
            }
        }
        listener.newConnectionHandler = { [queue, handler] connection in
            Self.handle(connection, queue: queue, handler: handler)
        }
        listener.start(queue: queue)
        sem.wait()
        if let startError {
            throw startError
        }
        self.port = resolvedPort
    }

    func stop() {
        listener.cancel()
    }

    private static func handle(
        _ connection: NWConnection,
        queue: DispatchQueue,
        handler: @escaping @Sendable (String) -> (Int, String)
    ) {
        connection.start(queue: queue)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [handler] data, _, _, _ in
            let requestText = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            let firstLine = requestText.components(separatedBy: "\r\n").first ?? ""
            let parts = firstLine.split(separator: " ")
            let path = parts.count >= 2 ? String(parts[1]) : "/"
            let (status, body) = handler(path)
            let bodyData = Data(body.utf8)
            let statusText = status == 200 ? "OK" : (status == 404 ? "Not Found" : "Error")
            let header = "HTTP/1.1 \(status) \(statusText)\r\nContent-Type: application/json\r\nContent-Length: \(bodyData.count)\r\nConnection: close\r\n\r\n"
            var responseData = Data(header.utf8)
            responseData.append(bodyData)
            connection.send(content: responseData, completion: .contentProcessed { _ in
                connection.cancel()
            })
        }
    }
}
