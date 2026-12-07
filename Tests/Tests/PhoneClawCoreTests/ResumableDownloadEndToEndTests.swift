import CryptoKit
import Foundation
import Network
import XCTest
@testable import PhoneClawCore

// MARK: - 真实本地回环 TCP/HTTP 下载端到端测试套件

/// 进程内真实回环 HTTP/1.1 服务器，基于 NWListener 监听 127.0.0.1 随机空闲端口，
/// 支持 HEAD、Range 206 续传、首轮中途强断 TCP 模拟真实断网以及伪装可执行文件下发。
private final class LoopbackDownloadHTTPServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "ai.phoneclaw.e2e.download-server")
    private let lock = NSLock()

    private let routes: [String: Data]
    private var abortFirstFullGetAfterBytes: [String: Int]
    private var observedRangeHeaders: [String] = []
    private var observedMethods: [String] = []

    private(set) var port: UInt16 = 0

    init(
        routes: [String: Data],
        abortFirstFullGetAfterBytes: [String: Int] = [:]
    ) throws {
        self.routes = routes
        self.abortFirstFullGetAfterBytes = abortFirstFullGetAfterBytes
        let listener = try NWListener(using: .tcp, on: .any)
        self.listener = listener

        let readySem = DispatchSemaphore(value: 0)
        final class StartResultBox: @unchecked Sendable {
            private let lock = NSLock()
            var error: Error?
            var port: UInt16 = 0

            func setReady(port: UInt16) {
                lock.lock()
                self.port = port
                lock.unlock()
            }

            func setError(_ error: Error) {
                lock.lock()
                self.error = error
                lock.unlock()
            }

            func snapshot() -> (UInt16, Error?) {
                lock.lock()
                defer { lock.unlock() }
                return (port, error)
            }
        }
        let resultBox = StartResultBox()

        listener.stateUpdateHandler = { state in
            switch state {
            case .ready:
                resultBox.setReady(port: listener.port?.rawValue ?? 0)
                readySem.signal()
            case .failed(let error):
                resultBox.setError(error)
                readySem.signal()
            default:
                break
            }
        }
        listener.newConnectionHandler = { [weak self] conn in
            self?.handleConnection(conn)
        }
        listener.start(queue: queue)
        let waitResult = readySem.wait(timeout: .now() + 5)
        if waitResult == .timedOut {
            listener.cancel()
            throw NSError(domain: "LoopbackDownloadHTTPServer", code: 1, userInfo: [NSLocalizedDescriptionKey: "server ready timeout"])
        }
        let (boundPort, startError) = resultBox.snapshot()
        if let startError {
            listener.cancel()
            throw startError
        }
        guard boundPort > 0 else {
            listener.cancel()
            throw NSError(domain: "LoopbackDownloadHTTPServer", code: 2, userInfo: [NSLocalizedDescriptionKey: "invalid bound port"])
        }
        self.port = boundPort
    }

    func stop() {
        listener.cancel()
    }

    func url(for path: String) -> URL {
        URL(string: "http://127.0.0.1:\(port)\(path)")!
    }

    func snapshotRangeHeaders() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return observedRangeHeaders
    }

    func snapshotMethods() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return observedMethods
    }

    private func handleConnection(_ conn: NWConnection) {
        conn.start(queue: queue)
        readRequest(on: conn, buffer: Data())
    }

    private func readRequest(on conn: NWConnection, buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 16384) { [weak self] data, _, isComplete, error in
            guard let self else {
                conn.cancel()
                return
            }
            var acc = buffer
            if let data, !data.isEmpty {
                acc.append(data)
            }
            let delimiter = Data("\r\n\r\n".utf8)
            if let headerEnd = acc.range(of: delimiter) {
                let headerText = String(decoding: acc[..<headerEnd.lowerBound], as: UTF8.self)
                self.respond(to: headerText, on: conn)
                return
            }
            if isComplete || error != nil || acc.count > 65536 {
                conn.cancel()
            } else {
                self.readRequest(on: conn, buffer: acc)
            }
        }
    }

    private func respond(to headerText: String, on conn: NWConnection) {
        let lines = headerText.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else {
            conn.cancel()
            return
        }
        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2 else {
            conn.cancel()
            return
        }
        let method = String(parts[0])
        let path = String(parts[1])
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            if let colon = line.firstIndex(of: ":") {
                let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                headers[key] = value
            }
        }

        lock.lock()
        observedMethods.append("\(method) \(path)")
        if let range = headers["range"] {
            observedRangeHeaders.append(range)
        }
        let abortLimit: Int?
        if method == "GET", headers["range"] == nil, let limit = abortFirstFullGetAfterBytes.removeValue(forKey: path) {
            abortLimit = limit
        } else {
            abortLimit = nil
        }
        lock.unlock()

        guard let payload = routes[path] else {
            let notFound = "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
            conn.send(content: Data(notFound.utf8), isComplete: true, completion: .contentProcessed { _ in conn.cancel() })
            return
        }

        let etag = "\"e2e-etag-\(payload.count)\""
        let lastModified = "Mon, 07 Dec 2026 00:00:00 GMT"

        func makeHeader(_ lines: [String]) -> Data {
            Data((lines.joined(separator: "\r\n") + "\r\n\r\n").utf8)
        }

        if method == "HEAD" {
            let head = makeHeader([
                "HTTP/1.1 200 OK",
                "Content-Length: \(payload.count)",
                "Accept-Ranges: bytes",
                "ETag: \(etag)",
                "Last-Modified: \(lastModified)",
                "Connection: close",
            ])
            conn.send(content: head, isComplete: true, completion: .contentProcessed { _ in conn.cancel() })
            return
        }

        if let range = headers["range"], range.hasPrefix("bytes="),
           let lower = Int(range.dropFirst("bytes=".count).split(separator: "-").first ?? ""),
           lower >= 0, lower < payload.count {
            let slice = payload.subdata(in: lower..<payload.count)
            var response = makeHeader([
                "HTTP/1.1 206 Partial Content",
                "Content-Length: \(slice.count)",
                "Content-Range: bytes \(lower)-\(payload.count - 1)/\(payload.count)",
                "Accept-Ranges: bytes",
                "ETag: \(etag)",
                "Last-Modified: \(lastModified)",
                "Connection: close",
            ])
            response.append(slice)
            conn.send(content: response, isComplete: true, completion: .contentProcessed { _ in conn.cancel() })
            return
        }

        // 模拟真实断网：宣告完整 Content-Length，发完部分字节后强制取消 TCP 连接
        if let abortLimit, abortLimit < payload.count {
            var partialPacket = makeHeader([
                "HTTP/1.1 200 OK",
                "Content-Length: \(payload.count)",
                "Accept-Ranges: bytes",
                "ETag: \(etag)",
                "Last-Modified: \(lastModified)",
                "Connection: close",
            ])
            partialPacket.append(payload.prefix(abortLimit))
            conn.send(content: partialPacket, isComplete: false, completion: .contentProcessed { _ in
                // 不发完整长度即强行关闭连接，触发客户端真实网络中断
                conn.cancel()
            })
            return
        }

        var response = makeHeader([
            "HTTP/1.1 200 OK",
            "Content-Length: \(payload.count)",
            "Accept-Ranges: bytes",
            "ETag: \(etag)",
            "Last-Modified: \(lastModified)",
            "Connection: close",
        ])
        response.append(payload)
        conn.send(content: response, isComplete: true, completion: .contentProcessed { _ in conn.cancel() })
    }
}

final class ResumableDownloadEndToEndTests: XCTestCase {
    private var rootDirectory: URL!
    private var modelsDirectory: URL!
    private var urlSession: URLSession!
    private var backgroundSession: BackgroundDownloadSession!

    override func setUpWithError() throws {
        try super.setUpWithError()
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 20
        urlSession = URLSession(configuration: config)
        backgroundSession = BackgroundDownloadSession(configuration: config)

        rootDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("phoneclaw-e2e-download-\(UUID().uuidString)", isDirectory: true)
        modelsDirectory = rootDirectory.appendingPathComponent("models", isDirectory: true)
        try FileManager.default.createDirectory(at: modelsDirectory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        urlSession?.invalidateAndCancel()
        urlSession = nil
        backgroundSession?.invalidateAndCancel()
        backgroundSession = nil
        if let rootDirectory {
            try? FileManager.default.removeItem(at: rootDirectory)
        }
        rootDirectory = nil
        modelsDirectory = nil
        try super.tearDownWithError()
    }

    private func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// 端到端测试 1：通过真实本机 TCP/HTTP 服务器验证 Range 206 续传合并与首轮断网自愈重试，校验 SHA-256 逐字节一致。
    func testRealLoopbackHTTPRange206ResumeAndDisconnectRecoveryEndToEnd() async throws {
        // 1 MB 合法非可执行载荷（首 4 字节为 GGUF 魔数）
        var bytes = [UInt8](repeating: 0, count: 1024 * 1024)
        bytes[0] = 0x47
        bytes[1] = 0x47
        bytes[2] = 0x55
        bytes[3] = 0x46
        for i in 4..<bytes.count {
            bytes[i] = UInt8((i &* 31 &+ 7) % 251)
        }
        let modelPayload = Data(bytes)
        let expectedHash = sha256Hex(modelPayload)

        let server = try LoopbackDownloadHTTPServer(
            routes: [
                "/range-model.gguf": modelPayload,
                "/drop-model.gguf": modelPayload,
            ],
            abortFirstFullGetAfterBytes: [
                "/drop-model.gguf": 320 * 1024
            ]
        )
        defer { server.stop() }

        let manifestStore = DownloadManifestStore(rootDirectory: modelsDirectory)
        let downloader = ResumableAssetDownloader(
            manifestStore: manifestStore,
            urlSession: urlSession,
            backgroundSession: backgroundSession
        )

        // 场景 A：已有 384 KB 本地 .part，通过真实 HTTP 走 HEAD + Range 206 续传合并
        let rangeAssetID = "e2e-range-206"
        let rangeFileName = "range-model.gguf"
        let resumeOffset = 384 * 1024
        let partialURL = try await manifestStore.partialFileURL(for: rangeAssetID, relativePath: rangeFileName)
        try modelPayload.prefix(resumeOffset).write(to: partialURL)

        let rangeURL = server.url(for: "/range-model.gguf")
        let rangeAsset = DownloadAsset(
            id: rangeAssetID,
            displayName: "E2E Range Model",
            destinationDirectory: modelsDirectory,
            files: [
                DownloadFile(
                    relativePath: rangeFileName,
                    expectedSize: Int64(modelPayload.count),
                    expectedSHA256: expectedHash,
                    sources: [DownloadFile.Source(label: "loopback", url: rangeURL)]
                )
            ]
        )

        let rangeResult = try await downloader.download(asset: rangeAsset)
        XCTAssertEqual(rangeResult.assetID, rangeAssetID)
        let finalRangeData = try Data(contentsOf: modelsDirectory.appendingPathComponent(rangeFileName))
        XCTAssertEqual(sha256Hex(finalRangeData), expectedHash, "真实 HTTP Range 206 续传落盘文件必须逐字节一致")
        XCTAssertTrue(
            server.snapshotRangeHeaders().contains("bytes=\(resumeOffset)-"),
            "服务端必须真实收到 Range: bytes=\(resumeOffset)- 请求头，实际: \(server.snapshotRangeHeaders())"
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: partialURL.path), "落盘完成后 .part 必须已清理")

        // 场景 B：真实 TCP 首轮发到 320 KB 强制断连，下载器在真实网络异常下重试/续传并最终完整落盘
        let dropAssetID = "e2e-tcp-drop"
        let dropFileName = "drop-model.gguf"
        let dropURL = server.url(for: "/drop-model.gguf")
        let dropAsset = DownloadAsset(
            id: dropAssetID,
            displayName: "E2E Drop Recovery Model",
            destinationDirectory: modelsDirectory,
            files: [
                DownloadFile(
                    relativePath: dropFileName,
                    expectedSize: Int64(modelPayload.count),
                    expectedSHA256: expectedHash,
                    sources: [DownloadFile.Source(label: "loopback-drop", url: dropURL)]
                )
            ]
        )

        do {
            _ = try await downloader.download(asset: dropAsset)
        } catch {
            // 若首轮断连耗尽或直接抛错，再次触发下载必须续传/重下成功
            _ = try await downloader.download(asset: dropAsset)
        }
        let finalDropData = try Data(contentsOf: modelsDirectory.appendingPathComponent(dropFileName))
        XCTAssertEqual(sha256Hex(finalDropData), expectedHash, "真实 TCP 中途断连恢复后文件必须逐字节一致")
    }

    /// 端到端测试 2：真实本机 HTTP 服务器下发伪装为 .onnx 的 Mach-O 原生可执行文件，必须拦截并清理分片与清单进度。
    func testRealLoopbackHTTPRejectsDisguisedMachOExecutableAndResetsManifest() async throws {
        var disguisedMachO = Data([0xCF, 0xFA, 0xED, 0xFE])
        disguisedMachO.append(Data(repeating: 0x22, count: 64 * 1024))

        let server = try LoopbackDownloadHTTPServer(routes: ["/evil-model.onnx": disguisedMachO])
        defer { server.stop() }

        let manifestStore = DownloadManifestStore(rootDirectory: modelsDirectory)
        let downloader = ResumableAssetDownloader(
            manifestStore: manifestStore,
            urlSession: urlSession,
            backgroundSession: backgroundSession
        )

        let assetID = "e2e-macho-blocked"
        let fileName = "evil-model.onnx"
        let asset = DownloadAsset(
            id: assetID,
            displayName: "E2E Disguised Mach-O",
            destinationDirectory: modelsDirectory,
            files: [
                DownloadFile(
                    relativePath: fileName,
                    expectedSize: Int64(disguisedMachO.count),
                    sources: [DownloadFile.Source(label: "loopback-evil", url: server.url(for: "/evil-model.onnx"))]
                )
            ]
        )

        do {
            _ = try await downloader.download(asset: asset)
            XCTFail("真实 HTTP 下载伪装为 .onnx 的 Mach-O 可执行文件必须被魔数防线拦截")
        } catch let failure as DownloadFailure {
            if case .invalidResponse(let detail) = failure {
                XCTAssertTrue(detail.contains("Mach-O"), "拦截原因应包含 Mach-O 魔数标识，实际: \(detail)")
            } else {
                XCTFail("预期 DownloadFailure.invalidResponse，实际: \(failure)")
            }
        }

        let finalURL = modelsDirectory.appendingPathComponent(fileName)
        let partialURL = try await manifestStore.partialFileURL(for: assetID, relativePath: fileName)
        let resumeURL = try await manifestStore.resumeDataURL(for: assetID, relativePath: fileName)
        XCTAssertFalse(FileManager.default.fileExists(atPath: finalURL.path), "被拦截的可执行文件严禁落盘至最终模型目录")
        XCTAssertFalse(FileManager.default.fileExists(atPath: partialURL.path), "被拦截后 .part 必须清除")
        XCTAssertFalse(FileManager.default.fileExists(atPath: resumeURL.path), "被拦截后 .resumeData 必须清除")

        let manifest = try await manifestStore.readManifest(for: assetID)
        XCTAssertEqual(manifest?.files.first?.downloadedBytes, 0, "魔数拦截后清单进度必须归零")
    }
}
