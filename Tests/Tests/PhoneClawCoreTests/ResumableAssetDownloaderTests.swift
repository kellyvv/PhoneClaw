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
}
