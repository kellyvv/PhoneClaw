import CryptoKit
import Darwin
import Foundation
import XCTest
@testable import PhoneClawCore

// MARK: - Loopback HTTP Test Server with Mutable Versioned Routes, 416 & 200-No-Range Support

private final class P0LoopbackDownloadServer: @unchecked Sendable {
    struct RouteState {
        var payload: Data
        var etag: String
        var lastModified: String
        var supportRange: Bool
        var forceStatusOnRange: Int?
        var bogusContentRangeStart: Int?
        var mutateAfterHeadTo: (payload: Data, etag: String)?
    }

    private let lock = NSLock()
    private var routes: [String: RouteState]
    private var observedRangeHeaders: [String] = []
    private var observedMethods: [String] = []
    private var listenFD: Int32 = -1
    private var stopped = false
    let port: UInt16
    private let acceptQueue = DispatchQueue(label: "phoneclaw.test.p0-loopback.accept")

    init(routes: [String: RouteState]) throws {
        self.routes = routes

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
        guard nameRes == 0, Darwin.listen(fd, 16) == 0 else {
            let err = errno
            Darwin.close(fd)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(err))
        }

        self.listenFD = fd
        self.port = UInt16(bigEndian: boundAddr.sin_port)
        startAcceptLoop()
    }

    func url(for path: String) -> URL {
        URL(string: "http://127.0.0.1:\(port)\(path)")!
    }

    func updateRoute(_ path: String, state: RouteState) {
        lock.lock()
        routes[path] = state
        lock.unlock()
    }

    func snapshotRangeHeaders() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return observedRangeHeaders
    }

    func stop() {
        lock.lock()
        guard !stopped else {
            lock.unlock()
            return
        }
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

        var buffer = Data()
        var temp = [UInt8](repeating: 0, count: 4096)
        let headerEnd = Data("\r\n\r\n".utf8)
        while buffer.range(of: headerEnd) == nil && buffer.count < 65_536 {
            let n = Darwin.read(fd, &temp, temp.count)
            if n <= 0 { return }
            buffer.append(temp, count: n)
        }

        let raw = String(decoding: buffer, as: UTF8.self)
        let lines = raw.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { return }
        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2 else { return }
        let method = String(parts[0])
        let path = String(parts[1])

        var headers: [String: String] = [:]
        for line in lines.dropFirst() where !line.isEmpty {
            if let colon = line.firstIndex(of: ":") {
                let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                let val = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                headers[key] = val
            }
        }

        lock.lock()
        observedMethods.append("\(method) \(path)")
        if let range = headers["range"] {
            observedRangeHeaders.append("\(path):\(range)")
        }
        let route = routes[path]
        lock.unlock()

        guard let route else {
            sendAll(fd, Data("HTTP/1.1 404 Not Found\r\nContent-Length: 9\r\nConnection: close\r\n\r\nNot Found".utf8))
            return
        }

        if method == "HEAD" {
            let resp = "HTTP/1.1 200 OK\r\nContent-Length: \(route.payload.count)\r\nETag: \(route.etag)\r\nLast-Modified: \(route.lastModified)\r\nAccept-Ranges: \(route.supportRange ? "bytes" : "none")\r\nConnection: close\r\n\r\n"
            if let nextVersion = route.mutateAfterHeadTo {
                lock.lock()
                if var updated = routes[path] {
                    updated.payload = nextVersion.payload
                    updated.etag = nextVersion.etag
                    updated.mutateAfterHeadTo = nil
                    routes[path] = updated
                }
                lock.unlock()
            }
            sendAll(fd, Data(resp.utf8))
            return
        }

        if let range = headers["range"] {
            if let forced = route.forceStatusOnRange {
                let resp = "HTTP/1.1 \(forced) Range Error\r\nContent-Length: 0\r\nContent-Range: bytes */\(route.payload.count)\r\nETag: \(route.etag)\r\nConnection: close\r\n\r\n"
                sendAll(fd, Data(resp.utf8))
                return
            }
            if route.supportRange, range.hasPrefix("bytes="),
               let lower = Int(range.dropFirst("bytes=".count).split(separator: "-").first ?? "") {
                if lower >= route.payload.count {
                    let resp = "HTTP/1.1 416 Range Not Satisfiable\r\nContent-Length: 0\r\nContent-Range: bytes */\(route.payload.count)\r\nETag: \(route.etag)\r\nConnection: close\r\n\r\n"
                    sendAll(fd, Data(resp.utf8))
                    return
                }
                let sliceStart = route.bogusContentRangeStart ?? lower
                let slice = route.payload.subdata(in: sliceStart..<route.payload.count)
                let resp = "HTTP/1.1 206 Partial Content\r\nContent-Length: \(slice.count)\r\nContent-Range: bytes \(sliceStart)-\(route.payload.count - 1)/\(route.payload.count)\r\nETag: \(route.etag)\r\nLast-Modified: \(route.lastModified)\r\nConnection: close\r\n\r\n"
                sendAll(fd, Data(resp.utf8))
                sendAll(fd, slice)
                return
            }
        }

        let resp = "HTTP/1.1 200 OK\r\nContent-Length: \(route.payload.count)\r\nETag: \(route.etag)\r\nLast-Modified: \(route.lastModified)\r\nConnection: close\r\n\r\n"
        sendAll(fd, Data(resp.utf8))
        sendAll(fd, route.payload)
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

// MARK: - P0-1, P0-8, P0-10 Core Regression & E2E Tests

final class P0CoreRemediationTests: XCTestCase {
    private var rootDirectory: URL!
    private var modelsDirectory: URL!
    private var urlSession: URLSession!
    private var backgroundSession: BackgroundDownloadSession!

    override func setUpWithError() throws {
        try super.setUpWithError()
        let config = URLSessionConfiguration.ephemeral
        urlSession = URLSession(configuration: config)
        backgroundSession = BackgroundDownloadSession(configuration: config)
        rootDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("phoneclaw-p0-core-\(UUID().uuidString)", isDirectory: true)
        modelsDirectory = rootDirectory.appendingPathComponent("models", isDirectory: true)
        try FileManager.default.createDirectory(at: modelsDirectory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        urlSession?.invalidateAndCancel()
        backgroundSession?.invalidateAndCancel()
        if let rootDirectory {
            try? FileManager.default.removeItem(at: rootDirectory)
        }
        try super.tearDownWithError()
    }

    private func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - P0-1: extractSystemBlock & All 8 Planner/ToolFollowUp Call Sites

    func testP0_1_ExtractSystemBlockDoesNotCrashOnSystemOnlyPromptAndDoesNotLeakAngleBracket() {
        let renderer = PromptCoreRenderer(locale: .zhHans)

        // 边界 1：仅包含 system turn，以 "<turn|>\n" 结尾（旧代码 ... 闭区间会触发 String index out of bounds 必崩）
        let systemOnly = "<|turn>system\n你是本地助手。<turn|>\n"
        let extractedSingle = renderer.extractSystemBlock(from: systemOnly)
        XCTAssertEqual(extractedSingle, systemOnly)

        // 边界 2：多轮提示词（旧代码 ... 会把下一段开头的 "<" 切进 systemBlock）
        let multiTurn = """
        <|turn>system
        你是本地助手。<turn|>
        <|turn>user
        上一轮问题<turn|>
        <|turn>model
        上一轮回答<turn|>
        <|turn>user
        当前问题<turn|>
        <|turn>model

        """
        let extractedMulti = renderer.extractSystemBlock(from: multiTurn)
        XCTAssertEqual(extractedMulti, "<|turn>system\n你是本地助手。<turn|>\n")
        XCTAssertFalse(extractedMulti.hasSuffix("<"), "extractSystemBlock 不得吞入下一 turn 的开头字符 '<'")

        // 边界 3：空字符串与无 turn 标记
        XCTAssertEqual(renderer.extractSystemBlock(from: ""), "")
        XCTAssertEqual(renderer.extractSystemBlock(from: "plain system"), "plain system")
    }

    func testP0_1_AllEightCallSitesProduceValidTurnBoundariesWithoutMalformedMarkers() {
        let systemOnly = "<|turn>system\n你是本地助手。<turn|>\n"
        let multiTurn = """
        <|turn>system
        你是本地助手。<turn|>
        <|turn>user
        你好<turn|>
        <|turn>model
        你好！<turn|>
        <|turn>user
        帮我查联系人<turn|>
        <|turn>model

        """

        for loc in [PromptLocale.zhHans, .en, .ja] {
            let renderer = PromptCoreRenderer(locale: loc)
            for basePrompt in [systemOnly, multiTurn] {
                let prompts: [(String, String)] = [
                    ("buildSkillToolSelectionPrompt", renderer.buildSkillToolSelectionPrompt(
                        originalPrompt: basePrompt,
                        userQuestion: "查一下王总电话",
                        skillInstructions: "使用 contacts-search",
                        allowedToolsSummary: "- contacts-search",
                        includeTimeAnchor: true
                    )),
                    ("buildSkillSelectionPrompt", renderer.buildSkillSelectionPrompt(
                        originalPrompt: basePrompt,
                        userQuestion: "查一下王总电话",
                        availableSkillsSummary: "- contacts"
                    )),
                    ("buildSkillPlanningPrompt", renderer.buildSkillPlanningPrompt(
                        originalPrompt: basePrompt,
                        userQuestion: "查一下王总电话并建日程",
                        availableSkillsSummary: "- contacts\n- calendar"
                    )),
                    ("buildPlannedToolArgumentsPrompt", renderer.buildPlannedToolArgumentsPrompt(
                        originalPrompt: basePrompt,
                        userQuestion: "查一下王总电话",
                        stepIntent: "查询联系人",
                        toolName: "contacts-search",
                        toolParameters: "name: 姓名",
                        includeTimeAnchor: true
                    )),
                    ("buildContentStepPrompt", renderer.buildContentStepPrompt(
                        originalPrompt: basePrompt,
                        userQuestion: "总结这段文本",
                        skillInstructions: "总结成三点",
                        stepIntent: "总结",
                        completedStepSummary: "上游数据"
                    )),
                    ("buildMultiToolAnswerPrompt", renderer.buildMultiToolAnswerPrompt(
                        originalPrompt: basePrompt,
                        toolResults: [("contacts-search", "王总 13800138000")],
                        userQuestion: "王总电话是多少"
                    )),
                    ("buildLoadedSkillPrompt", renderer.buildLoadedSkillPrompt(
                        originalPrompt: basePrompt,
                        userQuestion: "查一下王总电话",
                        skillInstructions: "使用 contacts-search",
                        availableTools: ["contacts-search"],
                        includeTimeAnchor: true
                    )),
                    ("buildSingleToolArgumentsPrompt", renderer.buildSingleToolArgumentsPrompt(
                        originalPrompt: basePrompt,
                        userQuestion: "查一下王总电话",
                        skillInstructions: "使用 contacts-search",
                        toolName: "contacts-search",
                        toolParameters: "name: 姓名",
                        includeTimeAnchor: true
                    )),
                ]

                for (name, rendered) in prompts {
                    XCTAssertFalse(
                        rendered.contains("<<|turn>"),
                        "\(name) (\(loc.language)) 产出了畸形控制标记 <<|turn>:\n\(rendered)"
                    )
                    XCTAssertTrue(
                        rendered.contains("<turn|>\n<|turn>user\n"),
                        "\(name) (\(loc.language)) 缺少合法的 <turn|>\\n<|turn>user\\n 边界"
                    )
                }
            }
        }
    }

    // MARK: - P0-8: ETag Change Must Restart (No Silent Prefix+Suffix Corruption)

    func testP0_8_ETagMismatchWithIdenticalContentLengthRestartsCleanlyWithoutSilentCorruption() async throws {
        // 构造两个完全等长（128 KB）但字节完全不同的模型版本 v1 与 v2
        let size = 128 * 1024
        var v1Bytes = [UInt8](repeating: 0x41, count: size)
        v1Bytes[0] = 0x47; v1Bytes[1] = 0x47; v1Bytes[2] = 0x55; v1Bytes[3] = 0x46 // GGUF
        let payloadV1 = Data(v1Bytes)

        var v2Bytes = [UInt8](repeating: 0x5A, count: size)
        v2Bytes[0] = 0x47; v2Bytes[1] = 0x47; v2Bytes[2] = 0x55; v2Bytes[3] = 0x46 // GGUF
        let payloadV2 = Data(v2Bytes)
        let expectedV2Hash = sha256Hex(payloadV2)

        // 服务器当前托管的是 v2（新 ETag，但 Content-Length 与 v1 完全一致）
        let server = try P0LoopbackDownloadServer(routes: [
            "/model.gguf": .init(
                payload: payloadV2,
                etag: "\"etag-v2\"",
                lastModified: "Thu, 01 May 2026 00:00:00 GMT",
                supportRange: true,
                forceStatusOnRange: nil
            )
        ])
        defer { server.stop() }

        let manifestStore = DownloadManifestStore(rootDirectory: modelsDirectory)
        let downloader = ResumableAssetDownloader(
            manifestStore: manifestStore,
            urlSession: urlSession,
            backgroundSession: backgroundSession
        )

        let assetID = "p0-etag-change"
        let fileName = "model.gguf"
        let partialURL = try await manifestStore.partialFileURL(for: assetID, relativePath: fileName)
        let resumeOffset = 64 * 1024
        // 本地残留的是旧版本 v1 的前 64 KB 分片，manifest 记录的是旧 ETag "etag-v1"
        try payloadV1.prefix(resumeOffset).write(to: partialURL)

        let now = Date()
        let staleMetadata = DownloadFileMetadata(
            sourceURL: server.url(for: "/model.gguf"),
            sourceHost: "127.0.0.1",
            etag: "\"etag-v1\"",
            contentLength: Int64(size),
            lastModified: "Wed, 30 Apr 2026 00:00:00 GMT",
            checksumSHA256: nil,
            updatedAt: now
        )
        try await manifestStore.writeManifest(
            DownloadManifest(
                assetID: assetID,
                createdAt: now,
                updatedAt: now,
                files: [
                    DownloadManifestFile(
                        relativePath: fileName,
                        state: .paused,
                        downloadedBytes: Int64(resumeOffset),
                        expectedBytes: Int64(size),
                        selectedSourceLabel: "loopback",
                        metadata: staleMetadata
                    )
                ]
            ),
            for: assetID
        )

        let asset = DownloadAsset(
            id: assetID,
            displayName: "Versioned Model",
            destinationDirectory: modelsDirectory,
            files: [
                DownloadFile(
                    relativePath: fileName,
                    expectedSize: Int64(size),
                    sources: [DownloadFile.Source(label: "loopback", url: server.url(for: "/model.gguf"))]
                )
            ]
        )

        _ = try await downloader.download(asset: asset)

        let finalURL = modelsDirectory.appendingPathComponent(fileName)
        let downloaded = try Data(contentsOf: finalURL)
        XCTAssertEqual(
            sha256Hex(downloaded),
            expectedV2Hash,
            "远端 ETag 变化但长度相同时必须从 0 重下，严禁把 v1 前缀与 v2 后缀静默拼接"
        )
        XCTAssertTrue(
            server.snapshotRangeHeaders().isEmpty,
            "ETag 失配后不得发送 Range 续传请求，实际收到: \(server.snapshotRangeHeaders())"
        )
    }

    // MARK: - P0-8: expectedSHA256 Must Be Enforced on Live Download, Recovery, and Existing File

    func testP0_8_ExpectedSHA256MismatchRejectsLiveDownloadCleansArtifactsAndRedownloadsCorruptExisting() async throws {
        var bytes = [UInt8](repeating: 0x33, count: 32 * 1024)
        bytes[0] = 0x47; bytes[1] = 0x47; bytes[2] = 0x55; bytes[3] = 0x46
        let payload = Data(bytes)
        let validHash = sha256Hex(payload)
        let wrongHash = String(repeating: "0", count: 64)

        let server = try P0LoopbackDownloadServer(routes: [
            "/verified.gguf": .init(
                payload: payload,
                etag: "\"etag-verified\"",
                lastModified: "Thu, 01 May 2026 00:00:00 GMT",
                supportRange: true,
                forceStatusOnRange: nil
            )
        ])
        defer { server.stop() }

        let manifestStore = DownloadManifestStore(rootDirectory: modelsDirectory)
        let downloader = ResumableAssetDownloader(
            manifestStore: manifestStore,
            urlSession: urlSession,
            backgroundSession: backgroundSession
        )

        // 1) 错误 expectedSHA256 必须拒收、清 .part、归零 manifest 且不落盘 finalURL
        let badAssetID = "p0-bad-sha256"
        let badFileName = "bad-sha.gguf"
        let badPartialURL = try await manifestStore.partialFileURL(for: badAssetID, relativePath: badFileName)
        let badAsset = DownloadAsset(
            id: badAssetID,
            displayName: "Bad Hash",
            destinationDirectory: modelsDirectory,
            files: [
                DownloadFile(
                    relativePath: badFileName,
                    expectedSize: Int64(payload.count),
                    expectedSHA256: wrongHash,
                    sources: [DownloadFile.Source(label: "loopback", url: server.url(for: "/verified.gguf"))]
                )
            ]
        )

        do {
            _ = try await downloader.download(asset: badAsset)
            XCTFail("expectedSHA256 不匹配时必须抛出校验失败")
        } catch let failure as DownloadFailure {
            guard case .validatorMismatch(_, _, let field) = failure, field == "sha256" else {
                return XCTFail("预期抛出 sha256 validatorMismatch，实际: \(failure)")
            }
        }

        XCTAssertFalse(FileManager.default.fileExists(atPath: badPartialURL.path), "SHA-256 失配必须清理 .part")
        XCTAssertFalse(FileManager.default.fileExists(atPath: modelsDirectory.appendingPathComponent(badFileName).path))
        let badManifest = try await manifestStore.readManifest(for: badAssetID)
        XCTAssertEqual(badManifest?.files.first?.downloadedBytes, 0)

        // 2) 目标路径已存在同长度但被篡改的损坏文件时，必须识别 SHA-256 不匹配并原子替换为完好文件
        let repairAssetID = "p0-repair-existing"
        let repairFileName = "repair.gguf"
        let repairFinalURL = modelsDirectory.appendingPathComponent(repairFileName)
        var corrupted = bytes
        corrupted[100] ^= 0xFF
        try Data(corrupted).write(to: repairFinalURL)

        let repairAsset = DownloadAsset(
            id: repairAssetID,
            displayName: "Repair Existing",
            destinationDirectory: modelsDirectory,
            files: [
                DownloadFile(
                    relativePath: repairFileName,
                    expectedSize: Int64(payload.count),
                    expectedSHA256: validHash,
                    sources: [DownloadFile.Source(label: "loopback", url: server.url(for: "/verified.gguf"))]
                )
            ]
        )

        _ = try await downloader.download(asset: repairAsset)
        let repairedData = try Data(contentsOf: repairFinalURL)
        XCTAssertEqual(sha256Hex(repairedData), validHash, "已落盘但哈希损坏的模型文件不得被静默放行")

        // P0-10 验证：目标目录和最终模型文件均必须标记 isExcludedFromBackup = true
        let dirExcluded = try modelsDirectory.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup
        let fileExcluded = try repairFinalURL.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup
        XCTAssertEqual(dirExcluded, true, "模型根目录必须排除 iCloud 备份")
        XCTAssertEqual(fileExcluded, true, "下载落盘的模型文件必须排除 iCloud 备份")
    }

    // MARK: - P0-8: HTTP 416 Handling Must Clean Stale Partial & Recover Cleanly

    func testP0_8_HTTP416CleansStalePartialAndRecoversFromZero() async throws {
        var bytes = [UInt8](repeating: 0x42, count: 64 * 1024)
        bytes[0] = 0x47; bytes[1] = 0x47; bytes[2] = 0x55; bytes[3] = 0x46
        let payload = Data(bytes)

        // 服务端在收到 Range 请求时强制返回 HTTP 416（模拟上游分片不可满足），无 Range 请求正常返回 200
        let server = try P0LoopbackDownloadServer(routes: [
            "/model-416.gguf": .init(
                payload: payload,
                etag: "\"etag-416\"",
                lastModified: "Thu, 01 May 2026 00:00:00 GMT",
                supportRange: true,
                forceStatusOnRange: 416
            )
        ])
        defer { server.stop() }

        let manifestStore = DownloadManifestStore(rootDirectory: modelsDirectory)
        let downloader = ResumableAssetDownloader(
            manifestStore: manifestStore,
            urlSession: urlSession,
            backgroundSession: backgroundSession
        )

        let assetID = "p0-http-416"
        let fileName = "model-416.gguf"
        let partialURL = try await manifestStore.partialFileURL(for: assetID, relativePath: fileName)
        try Data(repeating: 0x11, count: 32 * 1024).write(to: partialURL)

        let now = Date()
        try await manifestStore.writeManifest(
            DownloadManifest(
                assetID: assetID,
                createdAt: now,
                updatedAt: now,
                files: [
                    DownloadManifestFile(
                        relativePath: fileName,
                        state: .paused,
                        downloadedBytes: 32 * 1024,
                        expectedBytes: Int64(payload.count),
                        selectedSourceLabel: "loopback",
                        metadata: nil
                    )
                ]
            ),
            for: assetID
        )

        let asset = DownloadAsset(
            id: assetID,
            displayName: "416 Recovery",
            destinationDirectory: modelsDirectory,
            files: [
                DownloadFile(
                    relativePath: fileName,
                    expectedSize: Int64(payload.count),
                    expectedSHA256: sha256Hex(payload),
                    sources: [DownloadFile.Source(label: "loopback", url: server.url(for: "/model-416.gguf"))]
                )
            ]
        )

        _ = try await downloader.download(asset: asset)
        let finalData = try Data(contentsOf: modelsDirectory.appendingPathComponent(fileName))
        XCTAssertEqual(finalData, payload, "收到 HTTP 416 后必须清除旧 .part 并从 0 完整自愈下载")
    }

    // MARK: - P0-8: BackgroundDownloadSession Cold Rehydration Must Reject Non-2xx / Nil HTTP Status

    func testP0_8_ColdRehydrationRejectsNon2xxAndNilStatusOnFullAndResumeDataPaths() async throws {
        let bgSession = BackgroundDownloadSession(configuration: .ephemeral)
        defer { bgSession.invalidateAndCancel() }
        let manifestStore = DownloadManifestStore(rootDirectory: modelsDirectory)
        bgSession.registerManifestRoot(modelsDirectory)

        let assetID = "p0-cold-status"
        let partialURL = try await manifestStore.partialFileURL(for: assetID, relativePath: "model.bin")
        let resumeURL = try await manifestStore.resumeDataURL(for: assetID, relativePath: "model.bin")
        let manifestURL = try await manifestStore.manifestURL(for: assetID)

        let now = Date()
        let manifest = DownloadManifest(
            assetID: assetID,
            createdAt: now,
            updatedAt: now,
            files: [
                DownloadManifestFile(
                    relativePath: "model.bin",
                    state: .downloading,
                    downloadedBytes: 0,
                    expectedBytes: 1024,
                    selectedSourceLabel: "origin",
                    metadata: nil
                )
            ]
        )
        try await manifestStore.writeManifest(manifest, for: assetID)

        // 先验证合法 200 状态码能正常冷恢复（确保后续失败不是因为路径校验误拒）
        let validTmp = rootDirectory.appendingPathComponent("valid-200.bin")
        try Data(repeating: 0x47, count: 1024).write(to: validTmp)
        let okContext = BackgroundDownloadTaskContext(
            assetID: assetID,
            relativePath: "model.bin",
            sourceLabel: "origin",
            sourceURL: URL(string: "https://example.com/model.bin")!,
            partialFilePath: partialURL.path,
            resumeDataFilePath: resumeURL.path,
            manifestFilePath: manifestURL.path,
            rangeOffset: 0,
            usesResumeData: false
        )
        try bgSession.rehydrateColdCompletedFile(from: validTmp, context: okContext, statusCode: 200)
        XCTAssertTrue(FileManager.default.fileExists(atPath: partialURL.path))
        try? FileManager.default.removeItem(at: partialURL)

        // 再验证 404/500/403/nil 均精准抛出对应的 HTTP 状态/无效响应错误且不得落盘错误页
        for (usesResumeData, badStatus) in [(false, Optional(404)), (false, Optional(500)), (false, nil), (true, Optional(403)), (true, nil)] {
            let tmpFile = rootDirectory.appendingPathComponent("error-\(UUID().uuidString).html")
            try Data("<html>404 Not Found</html>".utf8).write(to: tmpFile)
            let context = BackgroundDownloadTaskContext(
                assetID: assetID,
                relativePath: "model.bin",
                sourceLabel: "origin",
                sourceURL: URL(string: "https://example.com/model.bin")!,
                partialFilePath: partialURL.path,
                resumeDataFilePath: resumeURL.path,
                manifestFilePath: manifestURL.path,
                rangeOffset: 0,
                usesResumeData: usesResumeData
            )
            do {
                try bgSession.rehydrateColdCompletedFile(from: tmpFile, context: context, statusCode: badStatus)
                XCTFail("冷恢复 (usesResumeData=\(usesResumeData), status=\(String(describing: badStatus))) 必须拒绝非 2xx/缺失状态码")
            } catch let failure as DownloadFailure {
                if let expectedCode = badStatus {
                    guard case .httpStatus(let actual) = failure, actual == expectedCode else {
                        return XCTFail("预期 httpStatus(\(expectedCode))，实际: \(failure)")
                    }
                } else {
                    guard case .invalidResponse = failure else {
                        return XCTFail("预期 invalidResponse，实际: \(failure)")
                    }
                }
            }
            XCTAssertFalse(
                FileManager.default.fileExists(atPath: partialURL.path),
                "被拒绝的错误页不得落盘为 partialFileURL"
            )
        }
    }

    // MARK: - P0-8: Malformed expectedSHA256 Must Fail Closed & 206 Content-Range/ETag TOCTOU Must Self-Heal

    func testP0_8_MalformedExpectedSHA256FailsClosedAndDoesNotSkipVerification() async throws {
        var bytes = [UInt8](repeating: 0x55, count: 16 * 1024)
        bytes[0] = 0x47; bytes[1] = 0x47; bytes[2] = 0x55; bytes[3] = 0x46
        let payload = Data(bytes)

        let server = try P0LoopbackDownloadServer(routes: [
            "/malformed.gguf": .init(
                payload: payload,
                etag: "\"etag-malformed\"",
                lastModified: "Thu, 01 May 2026 00:00:00 GMT",
                supportRange: true,
                forceStatusOnRange: nil
            )
        ])
        defer { server.stop() }

        let manifestStore = DownloadManifestStore(rootDirectory: modelsDirectory)
        let downloader = ResumableAssetDownloader(
            manifestStore: manifestStore,
            urlSession: urlSession,
            backgroundSession: backgroundSession
        )

        // Pre-place a file at finalURL to prove malformed expectedSHA256 also fails closed on pre-existing files
        let existingFile = modelsDirectory.appendingPathComponent("malformed.gguf")
        try payload.write(to: existingFile)

        for malformed in ["not-a-sha256", "sha256:\(sha256Hex(payload))", "zzzz"] {
            let asset = DownloadAsset(
                id: "p0-malformed-\(UUID().uuidString.prefix(6))",
                displayName: "Malformed SHA",
                destinationDirectory: modelsDirectory,
                files: [
                    DownloadFile(
                        relativePath: "malformed.gguf",
                        expectedSize: Int64(payload.count),
                        expectedSHA256: malformed,
                        sources: [DownloadFile.Source(label: "loopback", url: server.url(for: "/malformed.gguf"))]
                    )
                ]
            )
            do {
                _ = try await downloader.download(asset: asset)
                XCTFail("格式非法的 expectedSHA256 '\(malformed)' 必须 fail-closed 拒收，不得静默跳过校验")
            } catch let failure as DownloadFailure {
                guard case .validatorMismatch(_, _, let field) = failure, field == "sha256" else {
                    return XCTFail("预期抛出 sha256 validatorMismatch，实际: \(failure)")
                }
            }
        }
    }

    func testP0_8_Range206ContentRangeMismatchAndETagTOCTOURecoverCleanlyFromZero() async throws {
        let size = 64 * 1024
        var v1Bytes = [UInt8](repeating: 0x41, count: size)
        v1Bytes[0] = 0x47; v1Bytes[1] = 0x47; v1Bytes[2] = 0x55; v1Bytes[3] = 0x46
        let payloadV1 = Data(v1Bytes)

        var v2Bytes = [UInt8](repeating: 0x5A, count: size)
        v2Bytes[0] = 0x47; v2Bytes[1] = 0x47; v2Bytes[2] = 0x55; v2Bytes[3] = 0x46
        let payloadV2 = Data(v2Bytes)

        let server = try P0LoopbackDownloadServer(routes: [
            "/bogus-cr.gguf": .init(
                payload: payloadV1,
                etag: "\"etag-cr\"",
                lastModified: "Thu, 01 May 2026 00:00:00 GMT",
                supportRange: true,
                forceStatusOnRange: nil,
                bogusContentRangeStart: 0
            ),
            "/toctou.gguf": .init(
                payload: payloadV1,
                etag: "\"etag-v1\"",
                lastModified: "Wed, 30 Apr 2026 00:00:00 GMT",
                supportRange: true,
                forceStatusOnRange: nil,
                mutateAfterHeadTo: (payload: payloadV2, etag: "\"etag-v2\"")
            )
        ])
        defer { server.stop() }

        let manifestStore = DownloadManifestStore(rootDirectory: modelsDirectory)
        let downloader = ResumableAssetDownloader(
            manifestStore: manifestStore,
            urlSession: urlSession,
            backgroundSession: backgroundSession
        )

        // Case 1: Server returns HTTP 206 with Content-Range starting at 0 for a Range bytes=32768- request
        let crAssetID = "p0-bogus-cr"
        let crPartial = try await manifestStore.partialFileURL(for: crAssetID, relativePath: "bogus-cr.gguf")
        try payloadV1.prefix(32 * 1024).write(to: crPartial)
        let crAsset = DownloadAsset(
            id: crAssetID,
            displayName: "Bogus Content-Range",
            destinationDirectory: modelsDirectory,
            files: [
                DownloadFile(
                    relativePath: "bogus-cr.gguf",
                    expectedSize: Int64(size),
                    expectedSHA256: sha256Hex(payloadV1),
                    sources: [DownloadFile.Source(label: "loopback", url: server.url(for: "/bogus-cr.gguf"))]
                )
            ]
        )
        _ = try await downloader.download(asset: crAsset)
        XCTAssertEqual(try Data(contentsOf: modelsDirectory.appendingPathComponent("bogus-cr.gguf")), payloadV1)

        // Case 2: HEAD returns matching etag-v1, then object mutates to etag-v2 before Range 206 GET (TOCTOU)
        let toctouAssetID = "p0-etag-toctou"
        let toctouPartial = try await manifestStore.partialFileURL(for: toctouAssetID, relativePath: "toctou.gguf")
        try payloadV1.prefix(32 * 1024).write(to: toctouPartial)
        let now = Date()
        try await manifestStore.writeManifest(
            DownloadManifest(
                assetID: toctouAssetID,
                createdAt: now,
                updatedAt: now,
                files: [
                    DownloadManifestFile(
                        relativePath: "toctou.gguf",
                        state: .paused,
                        downloadedBytes: 32 * 1024,
                        expectedBytes: Int64(size),
                        selectedSourceLabel: "loopback",
                        metadata: DownloadFileMetadata(
                            sourceURL: server.url(for: "/toctou.gguf"),
                            sourceHost: "127.0.0.1",
                            etag: "\"etag-v1\"",
                            contentLength: Int64(size),
                            lastModified: "Wed, 30 Apr 2026 00:00:00 GMT",
                            checksumSHA256: nil,
                            updatedAt: now
                        )
                    )
                ]
            ),
            for: toctouAssetID
        )
        let toctouAsset = DownloadAsset(
            id: toctouAssetID,
            displayName: "TOCTOU ETag Change",
            destinationDirectory: modelsDirectory,
            files: [
                DownloadFile(
                    relativePath: "toctou.gguf",
                    expectedSize: Int64(size),
                    expectedSHA256: sha256Hex(payloadV2),
                    sources: [DownloadFile.Source(label: "loopback", url: server.url(for: "/toctou.gguf"))]
                )
            ]
        )
        _ = try await downloader.download(asset: toctouAsset)
        XCTAssertEqual(
            try Data(contentsOf: modelsDirectory.appendingPathComponent("toctou.gguf")),
            payloadV2,
            "HEAD 与 206 GET 之间发生 ETag TOCTOU 变更时，必须拒绝拼接旧前缀并从 0 重下得到完整 v2"
        )
    }
}
