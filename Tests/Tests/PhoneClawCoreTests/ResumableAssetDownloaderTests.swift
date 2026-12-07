import Foundation
import XCTest
@testable import PhoneClawCore

private final class MockDownloadURLProtocol: URLProtocol {
    static let url = URL(string: "https://download.test/model.bin")!
    static let noRangeURL = URL(string: "https://no-range.test/model.bin")!
    static var payload = Data()
    static var rangeHeaders: [String] = []

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == url.host || request.url?.host == noRangeURL.host
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let client, let url = request.url else { return }

        let method = request.httpMethod ?? "GET"
        let etag = "\"fixture-etag\""
        let lastModified = "Fri, 24 Apr 2026 00:00:00 GMT"
        let fullLength = MockDownloadURLProtocol.payload.count

        if method == "HEAD" {
            let response = HTTPURLResponse(
                url: url,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: [
                    "Content-Length": "\(fullLength)",
                    "ETag": etag,
                    "Last-Modified": lastModified,
                ]
            )!
            client.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client.urlProtocolDidFinishLoading(self)
            return
        }

        var statusCode = 200
        var body = MockDownloadURLProtocol.payload
        var headers = [
            "Content-Length": "\(fullLength)",
            "ETag": etag,
            "Last-Modified": lastModified,
        ]

        if let range = request.value(forHTTPHeaderField: "Range") {
            let host = url.host ?? "unknown"
            MockDownloadURLProtocol.rangeHeaders.append("\(host):\(range)")
            if host == MockDownloadURLProtocol.noRangeURL.host {
                statusCode = 200
            } else if range.hasPrefix("bytes="),
               let lowerBound = Int(range.dropFirst("bytes=".count).split(separator: "-").first ?? ""),
               lowerBound < fullLength {
                statusCode = 206
                body = MockDownloadURLProtocol.payload.subdata(in: lowerBound..<fullLength)
                headers["Content-Length"] = "\(body.count)"
                headers["Content-Range"] = "bytes \(lowerBound)-\(fullLength - 1)/\(fullLength)"
            } else {
                statusCode = 416
                body = Data()
                headers["Content-Length"] = "0"
            }
        }

        let response = HTTPURLResponse(
            url: url,
            statusCode: statusCode,
            httpVersion: "HTTP/1.1",
            headerFields: headers
        )!
        client.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if !body.isEmpty {
            client.urlProtocol(self, didLoad: body)
        }
        client.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

final class ResumableAssetDownloaderTests: XCTestCase {
    private var rootDirectory: URL!
    private var modelsDirectory: URL!
    private var payload: Data!
    private var urlSession: URLSession!
    private var backgroundSession: BackgroundDownloadSession!

    override func setUpWithError() throws {
        try super.setUpWithError()
        payload = Data((0..<(2 * 1024 * 1024)).map { UInt8($0 % 251) })
        MockDownloadURLProtocol.payload = payload
        MockDownloadURLProtocol.rangeHeaders = []

        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockDownloadURLProtocol.self]
        urlSession = URLSession(configuration: configuration)
        backgroundSession = BackgroundDownloadSession(configuration: configuration)

        rootDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("phoneclaw-resumable-downloader-\(UUID().uuidString)", isDirectory: true)
        modelsDirectory = rootDirectory.appendingPathComponent("models", isDirectory: true)
        try FileManager.default.createDirectory(at: modelsDirectory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        urlSession?.invalidateAndCancel()
        urlSession = nil
        backgroundSession?.invalidateAndCancel()
        backgroundSession = nil
        MockDownloadURLProtocol.payload = Data()
        MockDownloadURLProtocol.rangeHeaders = []
        if let rootDirectory {
            try? FileManager.default.removeItem(at: rootDirectory)
        }
        rootDirectory = nil
        modelsDirectory = nil
        try super.tearDownWithError()
    }

    func testResumeFromValidatedPartialWithMetadata() async throws {
        let manifestStore = DownloadManifestStore(rootDirectory: modelsDirectory)
        let downloader = ResumableAssetDownloader(
            manifestStore: manifestStore,
            urlSession: urlSession,
            backgroundSession: backgroundSession
        )

        let assetID = "fixture-model"
        let fileName = "model.bin"
        let resumeOffset = 512 * 1024
        let partialURL = try await manifestStore.partialFileURL(for: assetID, relativePath: fileName)
        try payload.prefix(resumeOffset).write(to: partialURL)

        let now = Date(timeIntervalSince1970: 1_777_000_000)
        let metadata = DownloadFileMetadata(
            sourceURL: MockDownloadURLProtocol.url,
            sourceHost: MockDownloadURLProtocol.url.host,
            etag: "\"fixture-etag\"",
            contentLength: Int64(payload.count),
            lastModified: "Fri, 24 Apr 2026 00:00:00 GMT",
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
                        expectedBytes: Int64(payload.count),
                        selectedSourceLabel: "fixture",
                        metadata: metadata
                    )
                ]
            ),
            for: assetID
        )

        let asset = DownloadAsset(
            id: assetID,
            displayName: "Fixture",
            destinationDirectory: modelsDirectory,
            files: [
                DownloadFile(
                    relativePath: fileName,
                    expectedSize: Int64(payload.count),
                    sources: [
                        DownloadFile.Source(label: "fixture", url: MockDownloadURLProtocol.url)
                    ]
                )
            ]
        )

        _ = try await downloader.download(asset: asset)

        let finalURL = modelsDirectory.appendingPathComponent(fileName)
        let finalData = try Data(contentsOf: finalURL)
        XCTAssertEqual(finalData, payload, "Resumed download should match source payload")
        XCTAssertTrue(
            MockDownloadURLProtocol.rangeHeaders.contains("download.test:bytes=\(resumeOffset)-"),
            "Downloader should request a byte range when a validated partial file exists"
        )
    }

    func testResumeFromPartialWithoutMetadata() async throws {
        let manifestStore = DownloadManifestStore(rootDirectory: modelsDirectory)
        let downloader = ResumableAssetDownloader(
            manifestStore: manifestStore,
            urlSession: urlSession,
            backgroundSession: backgroundSession
        )

        let now = Date(timeIntervalSince1970: 1_777_000_000)
        let assetID = "fixture-model-no-metadata"
        let fileName = "model-no-metadata.bin"
        let offset = 384 * 1024
        let partialURL = try await manifestStore.partialFileURL(for: assetID, relativePath: fileName)
        try payload.prefix(offset).write(to: partialURL)

        try await manifestStore.writeManifest(
            DownloadManifest(
                assetID: assetID,
                createdAt: now,
                updatedAt: now,
                files: [
                    DownloadManifestFile(
                        relativePath: fileName,
                        state: .paused,
                        downloadedBytes: Int64(offset),
                        expectedBytes: Int64(payload.count),
                        selectedSourceLabel: "fixture",
                        metadata: nil
                    )
                ]
            ),
            for: assetID
        )

        _ = try await downloader.download(
            asset: DownloadAsset(
                id: assetID,
                displayName: "Fixture No Metadata",
                destinationDirectory: modelsDirectory,
                files: [
                    DownloadFile(
                        relativePath: fileName,
                        expectedSize: Int64(payload.count),
                        sources: [
                            DownloadFile.Source(label: "fixture", url: MockDownloadURLProtocol.url)
                        ]
                    )
                ]
            )
        )

        let finalData = try Data(contentsOf: modelsDirectory.appendingPathComponent(fileName))
        XCTAssertEqual(finalData, payload)
        XCTAssertTrue(
            MockDownloadURLProtocol.rangeHeaders.contains("download.test:bytes=\(offset)-"),
            "Downloader should resume same-source partials even when early cancellation left no metadata"
        )
    }

    func testRangeFallbackSwitchesToSecondarySourceWhenPrimaryIgnoresRange() async throws {
        let manifestStore = DownloadManifestStore(rootDirectory: modelsDirectory)
        let downloader = ResumableAssetDownloader(
            manifestStore: manifestStore,
            urlSession: urlSession,
            backgroundSession: backgroundSession
        )

        let now = Date(timeIntervalSince1970: 1_777_000_000)
        let assetID = "fixture-model-range-fallback"
        let fileName = "model-range-fallback.bin"
        let offset = 256 * 1024
        let partialURL = try await manifestStore.partialFileURL(for: assetID, relativePath: fileName)
        try payload.prefix(offset).write(to: partialURL)

        try await manifestStore.writeManifest(
            DownloadManifest(
                assetID: assetID,
                createdAt: now,
                updatedAt: now,
                files: [
                    DownloadManifestFile(
                        relativePath: fileName,
                        state: .paused,
                        downloadedBytes: Int64(offset),
                        expectedBytes: Int64(payload.count),
                        selectedSourceLabel: "no-range",
                        metadata: nil
                    )
                ]
            ),
            for: assetID
        )

        _ = try await downloader.download(
            asset: DownloadAsset(
                id: assetID,
                displayName: "Fixture Range Fallback",
                destinationDirectory: modelsDirectory,
                files: [
                    DownloadFile(
                        relativePath: fileName,
                        expectedSize: Int64(payload.count),
                        sources: [
                            DownloadFile.Source(label: "no-range", url: MockDownloadURLProtocol.noRangeURL, priority: 0),
                            DownloadFile.Source(label: "fixture", url: MockDownloadURLProtocol.url, priority: 1),
                        ]
                    )
                ]
            )
        )

        let finalData = try Data(contentsOf: modelsDirectory.appendingPathComponent(fileName))
        XCTAssertEqual(finalData, payload)
        XCTAssertTrue(
            MockDownloadURLProtocol.rangeHeaders.contains("no-range.test:bytes=\(offset)-"),
            "Downloader should first try to resume from the sticky source"
        )
        XCTAssertTrue(
            MockDownloadURLProtocol.rangeHeaders.contains("download.test:bytes=\(offset)-"),
            "Downloader should keep metadata-free partials and try another source when one source ignores Range"
        )
    }

    func testRemainingExpectedBytesIgnoresStaleResumeBytesWhenPartialExists() async throws {
        let manifestStore = DownloadManifestStore(rootDirectory: modelsDirectory)
        let downloader = ResumableAssetDownloader(
            manifestStore: manifestStore,
            urlSession: urlSession,
            backgroundSession: backgroundSession
        )

        let now = Date(timeIntervalSince1970: 1_777_000_000)
        let expectedSize: Int64 = 1_000_000
        let partialSize = 100_000
        let staleResumeDownloaded: Int64 = 900_000

        // 场景 1：.part (100KB) 与残留 .resumeData (历史记录 900KB) 并存时，
        // 实际下载路径会忽略 .resumeData 并从 100KB 走 Range 续传 + 临时文件双倍合并，
        // 峰值空间必须严格按 2 * (1_000_000 - 100_000) = 1_800_000 核算，严禁被 900KB 低估为 200KB。
        let assetIDBoth = "fixture-space-partial-and-resume"
        let fileName = "weights.bin"
        let partialURL = try await manifestStore.partialFileURL(for: assetIDBoth, relativePath: fileName)
        let resumeURL = try await manifestStore.resumeDataURL(for: assetIDBoth, relativePath: fileName)
        try Data(repeating: 0x11, count: partialSize).write(to: partialURL)
        try Data(repeating: 0x22, count: 512).write(to: resumeURL)

        let manifestBoth = DownloadManifest(
            assetID: assetIDBoth,
            createdAt: now,
            updatedAt: now,
            files: [
                DownloadManifestFile(
                    relativePath: fileName,
                    state: .paused,
                    downloadedBytes: staleResumeDownloaded,
                    expectedBytes: expectedSize,
                    selectedSourceLabel: "fixture",
                    metadata: nil
                )
            ]
        )
        let assetBoth = DownloadAsset(
            id: assetIDBoth,
            displayName: "Space Both",
            destinationDirectory: modelsDirectory,
            files: [
                DownloadFile(
                    relativePath: fileName,
                    expectedSize: expectedSize,
                    sources: [DownloadFile.Source(label: "fixture", url: MockDownloadURLProtocol.url)]
                )
            ]
        )

        let requiredWhenBothExist = try await downloader.remainingExpectedBytes(for: assetBoth, manifest: manifestBoth)
        XCTAssertEqual(
            requiredWhenBothExist,
            (expectedSize - Int64(partialSize)) * 2,
            ".part 与 .resumeData 并存时必须按 partialBytes 计算剩余空间与 Range 合并双倍峰值"
        )

        // 场景 2：无 .part 仅有 .resumeData 时，走 URLSession resumeData 续传，无 Range 合并峰值，按历史进度抵扣为 100KB。
        try FileManager.default.removeItem(at: partialURL)
        let requiredWhenResumeOnly = try await downloader.remainingExpectedBytes(for: assetBoth, manifest: manifestBoth)
        XCTAssertEqual(
            requiredWhenResumeOnly,
            expectedSize - staleResumeDownloaded,
            "仅存在 .resumeData 且无 .part 时应按历史进度抵扣剩余空间"
        )

        // 场景 3：异常超长脏 .part (partialBytes > expected) 会重置重下，不复用已占空间。
        try Data(repeating: 0x33, count: Int(expectedSize) + 128).write(to: partialURL)
        let requiredWhenOversizedPartial = try await downloader.remainingExpectedBytes(for: assetBoth, manifest: manifestBoth)
        XCTAssertEqual(
            requiredWhenOversizedPartial,
            expectedSize,
            "超过期望大小的异常脏 .part 必须按完整大小重新核算所需空间"
        )
    }

    func testFinalizeRecoveredPartialRejectsExecutableMagicAndDeletesResumeData() async throws {
        let manifestStore = DownloadManifestStore(rootDirectory: modelsDirectory)
        let downloader = ResumableAssetDownloader(
            manifestStore: manifestStore,
            urlSession: urlSession,
            backgroundSession: backgroundSession
        )

        let now = Date(timeIntervalSince1970: 1_777_000_000)
        let assetID = "fixture-recovered-macho"
        let fileName = "poisoned.bin"
        let expectedSize: Int64 = 4096

        let partialURL = try await manifestStore.partialFileURL(for: assetID, relativePath: fileName)
        let resumeURL = try await manifestStore.resumeDataURL(for: assetID, relativePath: fileName)
        var evilData = Data([0xCF, 0xFA, 0xED, 0xFE])
        evilData.append(Data(repeating: 0x00, count: Int(expectedSize) - evilData.count))
        try evilData.write(to: partialURL)
        try Data("stale-resume-blob".utf8).write(to: resumeURL)

        try await manifestStore.writeManifest(
            DownloadManifest(
                assetID: assetID,
                createdAt: now,
                updatedAt: now,
                files: [
                    DownloadManifestFile(
                        relativePath: fileName,
                        state: .downloading,
                        downloadedBytes: expectedSize,
                        expectedBytes: expectedSize,
                        selectedSourceLabel: "fixture",
                        metadata: nil
                    )
                ]
            ),
            for: assetID
        )

        let asset = DownloadAsset(
            id: assetID,
            displayName: "Poisoned Partial",
            destinationDirectory: modelsDirectory,
            files: [
                DownloadFile(
                    relativePath: fileName,
                    expectedSize: expectedSize,
                    sources: [DownloadFile.Source(label: "fixture", url: MockDownloadURLProtocol.url)]
                )
            ]
        )

        do {
            _ = try await downloader.download(asset: asset)
            XCTFail("含原生可执行魔数的完整冷恢复分片必须被拒绝")
        } catch let failure as DownloadFailure {
            guard case .invalidResponse = failure else {
                return XCTFail("预期抛出 DownloadFailure.invalidResponse，实际得到: \(failure)")
            }
        }

        XCTAssertFalse(FileManager.default.fileExists(atPath: partialURL.path), "魔数拦截后必须删除已污染的 .part")
        XCTAssertFalse(FileManager.default.fileExists(atPath: resumeURL.path), "魔数拦截后必须同步删除同文件 .resumeData")
        XCTAssertFalse(FileManager.default.fileExists(atPath: modelsDirectory.appendingPathComponent(fileName).path))
        let resetManifest = try await manifestStore.readManifest(for: assetID)
        XCTAssertEqual(
            resetManifest?.files.first(where: { $0.relativePath == fileName })?.downloadedBytes,
            0,
            "完整冷恢复分片魔数拦截后必须同步归零 manifest 已下载字节数"
        )
    }

    func testLiveDownloadExecutableMagicRejectsAndResetsManifestProgress() async throws {
        let manifestStore = DownloadManifestStore(rootDirectory: modelsDirectory)
        let downloader = ResumableAssetDownloader(
            manifestStore: manifestStore,
            urlSession: urlSession,
            backgroundSession: backgroundSession
        )

        let assetID = "fixture-live-elf"
        let fileName = "live-poisoned.bin"
        var evilPayload = Data([0x7F, 0x45, 0x4C, 0x46])
        evilPayload.append(Data(repeating: 0x2A, count: 4092))
        MockDownloadURLProtocol.payload = evilPayload

        let partialURL = try await manifestStore.partialFileURL(for: assetID, relativePath: fileName)
        let resumeURL = try await manifestStore.resumeDataURL(for: assetID, relativePath: fileName)
        try Data("stale-live-resume".utf8).write(to: resumeURL)

        let asset = DownloadAsset(
            id: assetID,
            displayName: "Live Poisoned",
            destinationDirectory: modelsDirectory,
            files: [
                DownloadFile(
                    relativePath: fileName,
                    expectedSize: Int64(evilPayload.count),
                    sources: [DownloadFile.Source(label: "fixture", url: MockDownloadURLProtocol.url)]
                )
            ]
        )

        do {
            _ = try await downloader.download(asset: asset)
            XCTFail("热下载返回原生 ELF 可执行魔数负载必须被拦截")
        } catch let failure as DownloadFailure {
            guard case .invalidResponse = failure else {
                return XCTFail("预期抛出 DownloadFailure.invalidResponse，实际得到: \(failure)")
            }
        }

        XCTAssertFalse(FileManager.default.fileExists(atPath: partialURL.path), "热下载魔数拦截后必须删除 .part")
        XCTAssertFalse(FileManager.default.fileExists(atPath: resumeURL.path), "热下载魔数拦截后必须删除 .resumeData")
        XCTAssertFalse(FileManager.default.fileExists(atPath: modelsDirectory.appendingPathComponent(fileName).path))
        let resetManifest = try await manifestStore.readManifest(for: assetID)
        XCTAssertEqual(
            resetManifest?.files.first(where: { $0.relativePath == fileName })?.downloadedBytes,
            0,
            "热下载魔数拦截落入失败持久化后，manifest 不得残留 100% 满字节进度"
        )
    }
}
