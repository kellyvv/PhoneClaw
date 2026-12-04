import Foundation
import XCTest
@testable import PhoneClawCore

final class DownloadManifestStoreTests: XCTestCase {
    private var rootDirectory: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        rootDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("phoneclaw-download-manifest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: rootDirectory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let rootDirectory {
            try? FileManager.default.removeItem(at: rootDirectory)
        }
        rootDirectory = nil
        try super.tearDownWithError()
    }

    func testManifestRoundTripResumeStateAndOrphanPruning() async throws {
        let store = DownloadManifestStore(rootDirectory: rootDirectory)
        let now = Date(timeIntervalSince1970: 1_777_000_000)
        let metadata = DownloadFileMetadata(
            sourceURL: URL(string: "https://example.com/model.litertlm"),
            sourceHost: "example.com",
            etag: "\"abc123\"",
            contentLength: 42,
            lastModified: "Fri, 24 Apr 2026 00:00:00 GMT",
            checksumSHA256: "0123456789abcdef",
            updatedAt: now
        )
        let manifest = DownloadManifest(
            assetID: "gemma-4-e2b",
            createdAt: now,
            updatedAt: now,
            files: [
                DownloadManifestFile(
                    relativePath: "gemma-4-E2B-it.litertlm",
                    state: .downloading,
                    downloadedBytes: 21,
                    expectedBytes: 42,
                    selectedSourceLabel: "primary",
                    metadata: metadata
                )
            ]
        )

        try await store.writeManifest(manifest, for: manifest.assetID)
        let decodedManifest = try await store.readManifest(for: manifest.assetID)
        XCTAssertEqual(decodedManifest, manifest, "Manifest JSON round-trip should preserve all fields")

        let partialURL = try await store.partialFileURL(
            for: manifest.assetID,
            relativePath: "gemma-4-E2B-it.litertlm"
        )
        try Data(repeating: 0x42, count: 21).write(to: partialURL)

        let resumeState = try await store.resumeState(for: manifest.assetID)
        let unwrappedResumeState = try XCTUnwrap(resumeState, "Partial download should be resumable")
        XCTAssertEqual(unwrappedResumeState.downloadedBytes, 21)
        XCTAssertEqual(unwrappedResumeState.totalBytes, 42)
        XCTAssertEqual(unwrappedResumeState.resumableFileCount, 1)

        let completedManifest = DownloadManifest(
            assetID: manifest.assetID,
            createdAt: now,
            updatedAt: Date(timeIntervalSince1970: 1_777_000_060),
            files: [
                DownloadManifestFile(
                    relativePath: "gemma-4-E2B-it.litertlm",
                    state: .complete,
                    downloadedBytes: 42,
                    expectedBytes: 42,
                    selectedSourceLabel: "primary",
                    metadata: metadata
                )
            ]
        )
        try await store.writeManifest(completedManifest, for: completedManifest.assetID)
        let decodedCompletedManifest = try await store.readManifest(for: completedManifest.assetID)
        XCTAssertEqual(decodedCompletedManifest, completedManifest)

        let completedResumeState = try await store.resumeState(for: manifest.assetID)
        XCTAssertNil(completedResumeState, "Complete manifest should not be treated as resumable")

        let metadataData = try JSONEncoder.downloadManifestEncoder.encode(metadata)
        let decodedMetadata = try JSONDecoder.downloadManifestDecoder.decode(DownloadFileMetadata.self, from: metadataData)
        XCTAssertEqual(decodedMetadata, metadata)

        let workspaceRoot = try await store.workspaceRootDirectory()
        XCTAssertTrue(FileManager.default.fileExists(atPath: workspaceRoot.path))

        _ = try await store.workspaceDirectory(for: "stale-asset")
        _ = try await store.workspaceDirectory(for: "gemma-4-e2b")
        try await store.pruneOrphans(knownAssetIDs: ["gemma-4-e2b"])

        XCTAssertTrue(
            FileManager.default.fileExists(
                atPath: workspaceRoot.appendingPathComponent("gemma-4-e2b", isDirectory: true).path
            )
        )
        let staleURL = workspaceRoot.appendingPathComponent("stale-asset", isDirectory: true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: staleURL.path))
    }
}
