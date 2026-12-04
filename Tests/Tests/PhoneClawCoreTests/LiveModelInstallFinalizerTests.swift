import Foundation
import XCTest
@testable import PhoneClawCore

final class LiveModelInstallFinalizerTests: XCTestCase {
    private var rootDirectory: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        rootDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("phoneclaw-live-download-store-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: rootDirectory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let rootDirectory {
            try? FileManager.default.removeItem(at: rootDirectory)
        }
        rootDirectory = nil
        try super.tearDownWithError()
    }

    func testValidateAndFinalizeMovesStagingToFinalDirectory() throws {
        let staging = rootDirectory.appendingPathComponent(".downloads/live-vad/staging", isDirectory: true)
        let final = rootDirectory.appendingPathComponent("models/silero-vad-coreml", isDirectory: true)
        let requiredDirectory = "silero-vad-unified-256ms-v6.0.0.mlmodelc"
        let requiredFile = "\(requiredDirectory)/coremldata.bin"

        try FileManager.default.createDirectory(
            at: staging.appendingPathComponent(requiredDirectory, isDirectory: true),
            withIntermediateDirectories: true
        )
        try Data([1, 2, 3]).write(to: staging.appendingPathComponent(requiredFile))

        try LiveModelInstallFinalizer.validateRequiredFiles(
            requiredFiles: [requiredDirectory],
            assetID: "live-vad",
            at: staging
        )
        try LiveModelInstallFinalizer.finalize(stagingDirectory: staging, finalDirectory: final)

        XCTAssertTrue(FileManager.default.fileExists(atPath: final.appendingPathComponent(requiredFile).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: staging.path))
    }

    func testFinalizeRollsBackPreviousFinalDirectoryWhenStagingIsMissing() throws {
        let rollbackRoot = rootDirectory.appendingPathComponent("rollback", isDirectory: true)
        let existingFinal = rollbackRoot.appendingPathComponent("models/asr", isDirectory: true)
        let missingStaging = rollbackRoot.appendingPathComponent(".downloads/live-asr/staging", isDirectory: true)
        try FileManager.default.createDirectory(at: existingFinal, withIntermediateDirectories: true)
        try Data([9]).write(to: existingFinal.appendingPathComponent("old.bin"))

        XCTAssertThrowsError(
            try LiveModelInstallFinalizer.finalize(
                stagingDirectory: missingStaging,
                finalDirectory: existingFinal
            )
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: existingFinal.appendingPathComponent("old.bin").path))
    }

    func testValidateRequiredFilesRejectsEmptyFile() throws {
        let invalidStaging = rootDirectory.appendingPathComponent("invalid/staging", isDirectory: true)
        try FileManager.default.createDirectory(at: invalidStaging, withIntermediateDirectories: true)
        try Data().write(to: invalidStaging.appendingPathComponent("empty.bin"))

        do {
            try LiveModelInstallFinalizer.validateRequiredFiles(
                requiredFiles: ["empty.bin"],
                assetID: "live-test",
                at: invalidStaging
            )
            XCTFail("Expected validateRequiredFiles to reject empty required file")
        } catch DownloadFailure.invalidResponse {
            // 符合预期
        }
    }
}
