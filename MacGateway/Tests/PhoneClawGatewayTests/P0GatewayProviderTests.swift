import Darwin
import Foundation
import XCTest
@testable import PhoneClawGateway

// MARK: - Loopback Raw SSE Upstream Server (Tests Real OpenAICompatibleProvider)

private final class LoopbackSSEUpstreamServer: @unchecked Sendable {
    private let lock = NSLock()
    private var listenFD: Int32 = -1
    private var stopped = false
    private let chunks: [Data]
    private let chunkDelayMs: UInt32
    let port: UInt16
    private let acceptQueue = DispatchQueue(label: "phoneclaw.test.p0-sse-upstream.accept")

    init(chunks: [Data], chunkDelayMs: UInt32 = 5) throws {
        self.chunks = chunks
        self.chunkDelayMs = chunkDelayMs

        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        var reuse: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let bindRes = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindRes == 0 else {
            let err = errno
            Darwin.close(fd)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(err))
        }

        var boundAddr = sockaddr_in()
        var addrLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameRes = withUnsafeMutablePointer(to: &boundAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.getsockname(fd, sockPtr, &addrLen)
            }
        }
        guard nameRes == 0, Darwin.listen(fd, 8) == 0 else {
            let err = errno
            Darwin.close(fd)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(err))
        }

        self.listenFD = fd
        self.port = UInt16(bigEndian: boundAddr.sin_port)
        startAcceptLoop()
    }

    var baseURLString: String { "http://127.0.0.1:\(port)/v1" }

    func stop() {
        lock.lock()
        guard !stopped else { lock.unlock(); return }
        stopped = true
        let fd = listenFD
        listenFD = -1
        lock.unlock()
        if fd >= 0 {
            Darwin.shutdown(fd, SHUT_RDWR)
            Darwin.close(fd)
        }
    }

    deinit { stop() }

    private func startAcceptLoop() {
        acceptQueue.async { [weak self] in
            while let self {
                self.lock.lock()
                let fd = self.listenFD
                let isStopped = self.stopped
                self.lock.unlock()
                if isStopped || fd < 0 { break }

                var clientAddr = sockaddr_in()
                var clientLen = socklen_t(MemoryLayout<sockaddr_in>.size)
                let clientFD = withUnsafeMutablePointer(to: &clientAddr) { ptr in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                        Darwin.accept(fd, sockPtr, &clientLen)
                    }
                }
                if clientFD < 0 { continue }
                DispatchQueue.global(qos: .userInitiated).async {
                    self.handleClient(clientFD)
                }
            }
        }
    }

    private func handleClient(_ fd: Int32) {
        defer { Darwin.close(fd) }
        var noSigPipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

        // Drain request headers + body (small JSON request)
        var reqBuf = Data()
        var tmp = [UInt8](repeating: 0, count: 4096)
        let headerEnd = Data("\r\n\r\n".utf8)
        while reqBuf.range(of: headerEnd) == nil && reqBuf.count < 65_536 {
            let n = Darwin.read(fd, &tmp, tmp.count)
            if n <= 0 { return }
            reqBuf.append(tmp, count: n)
        }

        let headers = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nCache-Control: no-cache\r\nConnection: close\r\n\r\n"
        sendAll(fd, Data(headers.utf8))
        for chunk in chunks {
            sendAll(fd, chunk)
            if chunkDelayMs > 0 {
                usleep(chunkDelayMs * 1000)
            }
        }
    }

    private func sendAll(_ fd: Int32, _ data: Data) {
        data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var sent = 0
            while sent < data.count {
                let n = Darwin.write(fd, base.advanced(by: sent), data.count - sent)
                if n <= 0 { return }
                sent += n
            }
        }
    }
}

private final class LockedCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var parts: [String] = []

    func append(_ s: String) {
        lock.lock()
        parts.append(s)
        lock.unlock()
    }

    func joined() -> String {
        lock.lock()
        defer { lock.unlock() }
        return parts.joined()
    }
}

// MARK: - P0-9 Real GatewayProviders White-Box & Black-Box E2E Tests

final class P0GatewayProviderTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("phoneclaw-p0-gateway-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        try super.tearDownWithError()
    }

    private func makeExecutableScript(name: String, content: String) throws -> String {
        let url = tempDir.appendingPathComponent(name)
        try content.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url.path
    }

    // MARK: - 1. Real OpenAICompatibleProvider Preserves SSE Blank-Line Event Framing

    func testP0_9_OpenAICompatibleProviderPreservesSSEBlankLineFramingEndToEnd() async throws {
        // 真实上游返回包含标准 WHATWG SSE 空行分隔符和多字节中文拆包的流
        let fullSSE = [
            "event: message\n",
            "data: {\"choices\":[{\"delta\":{\"content\":\"你好\"}}]}\n",
            "\n",
            "data: {\"choices\":[{\"delta\":{\"content\":\"，世界🚀\"}}]}\n",
            "\n",
            "data: [DONE]\n",
            "\n",
        ].joined()
        let rawBytes = Array(fullSSE.utf8)
        // 故意在多字节 UTF-8 字符中间切分 TCP 分片
        var splitChunks: [Data] = []
        var idx = 0
        while idx < rawBytes.count {
            let step = min(7, rawBytes.count - idx)
            splitChunks.append(Data(rawBytes[idx..<(idx + step)]))
            idx += step
        }

        let upstream = try LoopbackSSEUpstreamServer(chunks: splitChunks, chunkDelayMs: 2)
        defer { upstream.stop() }

        let provider = OpenAICompatibleProvider(
            id: "openai-e2e",
            base: upstream.baseURLString,
            apiKey: nil,
            advertisedModels: ["gpt-test"]
        )

        let collector = LockedCollector()
        let reqBody = try JSONSerialization.data(withJSONObject: [
            "model": "gpt-test",
            "stream": true,
            "messages": [["role": "user", "content": "hi"]]
        ])

        try await provider.chat(model: "gpt-test", body: reqBody) { chunk in
            collector.append(chunk)
        }

        let forwarded = collector.joined()
        XCTAssertEqual(forwarded, fullSSE, "OpenAICompatibleProvider.chat 必须原样保留 SSE 空行事件分隔符，不得用 bytes.lines 吞掉空行")

        // 按 WHATWG SSE 规范用 "\n\n" 拆帧，必须完整还原 3 个独立事件
        let frames = forwarded
            .components(separatedBy: "\n\n")
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        XCTAssertEqual(frames.count, 3, "必须严格保留 3 个由空行分隔的 SSE 事件帧，实际输出:\n\(forwarded)")
        guard frames.count == 3 else { return }
        XCTAssertTrue(frames[0].contains("你好"))
        XCTAssertTrue(frames[1].contains("，世界🚀"))
        XCTAssertEqual(frames[2], "data: [DONE]")
    }

    // MARK: - 2. Real LocalCLIProvider (Codex) Prevents Option Injection via "--" & Model Validation

    func testP0_9_CodexCLIGuardsAgainstPromptOptionInjectionAndDashPrefixedModel() async throws {
        let argvLogURL = tempDir.appendingPathComponent("codex-argv.txt")
        // 伪造 codex 可执行文件：将所有收到的参数逐行落盘，并按 --json 协议输出最终消息
        let script = """
        #!/usr/bin/env python3
        import json, sys
        with open(\(String(reflecting: argvLogURL.path)), "w", encoding="utf-8") as f:
            for arg in sys.argv[1:]:
                f.write(arg + "\\n")
        print(json.dumps({"type": "item.completed", "item": {"type": "agent_message", "text": "safe-ok"}}), flush=True)
        """
        let fakeCodex = try makeExecutableScript(name: "fake-codex.py", content: script)
        let provider = LocalCLIProvider(
            id: "codex-e2e",
            command: fakeCodex,
            mode: .codex,
            advertisedModels: ["gpt-5-codex"]
        )

        // 攻击 1：手机端发送以 "--" 开头的恶意 prompt 试图覆盖 --sandbox
        let attackPrompt = "--sandbox=danger-full-access --cd /"
        let body = try JSONSerialization.data(withJSONObject: [
            "model": "gpt-5-codex",
            "messages": [["role": "user", "content": attackPrompt]]
        ])
        let collector = LockedCollector()
        try await provider.chat(model: "gpt-5-codex", body: body) { chunk in
            collector.append(chunk)
        }

        let recordedArgs = try String(contentsOf: argvLogURL, encoding: .utf8)
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init)
            .filter { !$0.isEmpty }

        guard let separatorIdx = recordedArgs.firstIndex(of: "--") else {
            return XCTFail("Codex CLI 参数列表必须在 prompt 前包含 '--' 终止符，实际 argv=\(recordedArgs)")
        }
        XCTAssertEqual(
            recordedArgs.last,
            attackPrompt,
            "恶意 prompt 必须作为最后一个位置参数出现"
        )
        XCTAssertEqual(
            separatorIdx,
            recordedArgs.count - 2,
            "'--' 终止符必须紧邻在 prompt 之前，实际 argv=\(recordedArgs)"
        )
        XCTAssertTrue(collector.joined().contains("safe-ok"))

        // 攻击 2：以 "-" 开头的非法模型名必须直接拒绝，严禁执行子进程
        try? FileManager.default.removeItem(at: argvLogURL)
        do {
            try await provider.chat(model: "--sandbox=danger-full-access", body: body) { _ in }
            XCTFail("以 '-' 开头的模型名必须被拒绝以防止 CLI 参数注入")
        } catch let error as GatewayProviderError {
            guard case .unsupportedCLI = error else {
                return XCTFail("预期抛出 unsupportedCLI，实际: \(error)")
            }
        }
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: argvLogURL.path),
            "非法模型名被拒后绝不能拉起外部子进程"
        )
    }

    // MARK: - 3. Real LocalCLIProvider Handles Split Multi-Byte UTF-8 Chunks & Tail Flush Without Truncation

    func testP0_9_CodexStreamingHandlesSplitMultibyteUTF8AndDrainsTailOnImmediateExit() async throws {
        // 子进程故意把 3 字节中文与 4 字节 Emoji 拆成碎片分批写入 stdout，最后一条写完立即退出（测尾部排空）
        let script = """
        #!/usr/bin/env python3
        import json, sys, time
        line1 = (json.dumps({"type": "response.output_text.delta", "delta": "中文分片🚀测试"}, ensure_ascii=False) + "\\n").encode("utf-8")
        # 故意按 2 字节写入，100% 在多字节 UTF-8 字符中间切断
        for i in range(0, len(line1), 2):
            sys.stdout.buffer.write(line1[i:i+2])
            sys.stdout.buffer.flush()
            time.sleep(0.002)
        tail = (json.dumps({"type": "item.completed", "item": {"type": "agent_message", "text": "中文分片🚀测试-尾段完整"}}, ensure_ascii=False) + "\\n").encode("utf-8")
        sys.stdout.buffer.write(tail)
        sys.stdout.buffer.flush()
        """
        let fakeCodex = try makeExecutableScript(name: "fake-codex-utf8.py", content: script)
        let provider = LocalCLIProvider(
            id: "codex-utf8",
            command: fakeCodex,
            mode: .codex,
            advertisedModels: ["gpt-5-codex"]
        )

        let body = try JSONSerialization.data(withJSONObject: [
            "model": "gpt-5-codex",
            "messages": [["role": "user", "content": "test utf8"]]
        ])
        final class ChunkRecorder: @unchecked Sendable {
            private let lock = NSLock()
            var items: [String] = []
            func record(_ s: String) { lock.lock(); items.append(s); lock.unlock() }
            func snapshot() -> [String] { lock.lock(); defer { lock.unlock() }; return items }
        }
        let recorder = ChunkRecorder()
        try await provider.chat(model: "gpt-5-codex", body: body) { chunk in
            recorder.record(chunk)
        }

        let chunks = recorder.snapshot()
        let output = chunks.joined()
        XCTAssertTrue(
            chunks.contains(where: { $0.contains("中文分片🚀测试") && !$0.contains("-尾段完整") }),
            "增量分片 delta 必须在流式阶段就完整解码出中文与 Emoji，而不是靠末尾整段兜底，chunks=\(chunks)"
        )
        XCTAssertTrue(output.contains("-尾段完整"), "子进程退出前写入的尾段绝不能被截断，实际: \(output)")
        XCTAssertTrue(output.contains("data: [DONE]"))
    }

    // MARK: - 4. Real Antigravity / runExecutable Handles >1MB Multi-Byte UTF-8 Without Dropping Whole Output

    func testP0_9_RunExecutable1MBTruncationOnMultibyteUTF8DoesNotBlankOutOutput() async throws {
        // 输出 400,000 个 3 字节汉字 "中" = 1,200,000 字节；1,000,000 % 3 == 1，恰好砍在汉字第 1 字节后！
        let script = """
        #!/usr/bin/env python3
        import sys
        sys.stdout.buffer.write(("中" * 400000).encode("utf-8"))
        sys.stdout.buffer.flush()
        """
        let fakeAgy = try makeExecutableScript(name: "fake-agy-1mb.py", content: script)
        let provider = LocalCLIProvider(
            id: "agy-1mb",
            command: fakeAgy,
            mode: .antigravity,
            advertisedModels: ["antigravity"]
        )

        let body = try JSONSerialization.data(withJSONObject: [
            "model": "antigravity",
            "messages": [["role": "user", "content": "big output"]]
        ])
        let collector = LockedCollector()
        try await provider.chat(model: "antigravity", body: body) { chunk in
            collector.append(chunk)
        }

        let sse = collector.joined()
        XCTAssertTrue(sse.contains("中中中中中"), "1 MB 截断落在多字节 UTF-8 中间时不得让整段输出静默变空")
        XCTAssertFalse(sse.contains("\u{FFFD}"), "截断边界应修剪不完整尾部字节，不产生乱码替换符")
    }

    // MARK: - 5. Task Cancellation Promptly Terminates Subprocess Without Blocking Cooperative Pool

    func testP0_9_LocalCLICancellationTerminatesSubprocessPromptly() async throws {
        let script = """
        #!/usr/bin/env python3
        import time
        time.sleep(30)
        """
        let fakeCodex = try makeExecutableScript(name: "fake-codex-slow.py", content: script)
        let provider = LocalCLIProvider(
            id: "codex-slow",
            command: fakeCodex,
            mode: .codex,
            advertisedModels: ["gpt-5-codex"]
        )
        let body = try JSONSerialization.data(withJSONObject: [
            "model": "gpt-5-codex",
            "messages": [["role": "user", "content": "wait"]]
        ])

        let start = CFAbsoluteTimeGetCurrent()
        let task = Task {
            try await provider.chat(model: "gpt-5-codex", body: body) { _ in }
        }
        try await Task.sleep(for: .milliseconds(100))
        task.cancel()

        do {
            try await task.value
            XCTFail("取消后的 CLI 任务应抛出 CancellationError")
        } catch is CancellationError {
            // Expected
        } catch {
            // Also acceptable if terminated with signal error during cancel
        }
        let elapsed = CFAbsoluteTimeGetCurrent() - start
        XCTAssertLessThan(elapsed, 3.0, "取消本地 CLI 任务必须在 3 秒内终止子进程，不能死等 300s 超时")
    }

    // MARK: - 6. Antigravity Catalog Models Pass CLI Validation While Malicious Model Args Remain Rejected

    func testP0_9_AntigravityCatalogModelsPassCLIValidationAndExecuteCleanly() async throws {
        // Every model in AntigravityModelCatalog contains spaces & parentheses and must NOT be broken by CLI validation.
        for model in AntigravityModelCatalog.models {
            let validated = try LocalCLIProvider.validatedCLIModelArgument(
                model.id,
                defaultAlias: "antigravity",
                allowDisplaySpacesAndParens: true
            )
            XCTAssertEqual(validated, model.id, "Antigravity 目录模型 \(model.id) 必须通过合法校验")
        }

        // Malicious model arguments must still be rejected for Antigravity
        for bad in ["--sandbox=danger", "-p", "Gemini;rm -rf /", "Gemini\n--flag", "Gemini`id`"] {
            XCTAssertThrowsError(
                try LocalCLIProvider.validatedCLIModelArgument(
                    bad,
                    defaultAlias: "antigravity",
                    allowDisplaySpacesAndParens: true
                ),
                "恶意模型参数 '\(bad)' 必须被拒绝"
            )
        }

        // End-to-end subprocess test with a real Antigravity catalog model containing spaces and parentheses
        let argvLogURL = tempDir.appendingPathComponent("agy-argv.txt")
        let script = """
        #!/usr/bin/env python3
        import sys
        with open(\(String(reflecting: argvLogURL.path)), "w", encoding="utf-8") as f:
            for arg in sys.argv[1:]:
                f.write(arg + "\\n")
        print("agy-catalog-ok", flush=True)
        """
        let fakeAgy = try makeExecutableScript(name: "fake-agy-catalog.py", content: script)
        let modelID = "Gemini 3.5 Flash (Medium)"
        let provider = LocalCLIProvider(
            id: "agy-catalog",
            command: fakeAgy,
            mode: .antigravity,
            advertisedModels: [modelID]
        )
        let body = try JSONSerialization.data(withJSONObject: [
            "model": modelID,
            "messages": [["role": "user", "content": "hello"]]
        ])
        let collector = LockedCollector()
        try await provider.chat(model: modelID, body: body) { chunk in
            collector.append(chunk)
        }
        let recordedArgs = try String(contentsOf: argvLogURL, encoding: .utf8)
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init)
            .filter { !$0.isEmpty }
        XCTAssertEqual(recordedArgs, ["--model", modelID, "--prompt", "hello"])
        XCTAssertTrue(collector.joined().contains("agy-catalog-ok"))
    }

    // MARK: - 7. Pre-Cancelled & Racing CLI Cancellations Never Crash (No Unbalanced DispatchGroup) or Data Race

    func testP0_9_PreCancelledAndRacingCancellationsNeverCrashOrRace() async throws {
        let script = """
        #!/usr/bin/env python3
        import time
        time.sleep(5)
        """
        let fakeCodex = try makeExecutableScript(name: "fake-codex-race.py", content: script)
        let provider = LocalCLIProvider(
            id: "codex-race",
            command: fakeCodex,
            mode: .codex,
            advertisedModels: ["gpt-5-codex"]
        )
        let body = try JSONSerialization.data(withJSONObject: [
            "model": "gpt-5-codex",
            "messages": [["role": "user", "content": "race"]]
        ])

        for i in 0..<20 {
            let task = Task {
                try await provider.chat(model: "gpt-5-codex", body: body) { _ in }
            }
            if i % 2 == 0 {
                // Cancel immediately (hits pre-start & concurrent scheduleTimeout windows)
                task.cancel()
            } else {
                try? await Task.sleep(for: .milliseconds(5))
                task.cancel()
            }
            _ = try? await task.value
        }
    }
}
