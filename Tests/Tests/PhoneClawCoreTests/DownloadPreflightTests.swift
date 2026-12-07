import Foundation
import XCTest
@testable import PhoneClawCore

final class DownloadPreflightTests: XCTestCase {

    func testAvailableCapacityAndValidSpaceCheckOnTemporaryDirectory() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("DownloadPreflightTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let available = try XCTUnwrap(try DownloadPreflight.availableCapacity(for: tempDir))
        XCTAssertGreaterThan(available, 0)

        XCTAssertNoThrow(try DownloadPreflight.validateDiskSpace(requiredBytes: 0, at: tempDir))
        XCTAssertNoThrow(try DownloadPreflight.validateDiskSpace(requiredBytes: 1024, at: tempDir))
    }

    func testValidateDiskSpaceThrowsInsufficientDiskSpaceForImpossibleRequirement() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("DownloadPreflightTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        XCTAssertThrowsError(try DownloadPreflight.validateDiskSpace(requiredBytes: Int64.max, at: tempDir)) { error in
            guard case DownloadFailure.insufficientDiskSpace(let required, let available) = error else {
                return XCTFail("Expected DownloadFailure.insufficientDiskSpace, got \(error)")
            }
            XCTAssertEqual(required, Int64.max)
            XCTAssertGreaterThan(available, 0)
            XCTAssertLessThan(available, required)
        }
    }

    func testAvailableCapacityThrowsForNonexistentDirectory() {
        let missing = FileManager.default.temporaryDirectory
            .appendingPathComponent("DownloadPreflightTests-Missing-\(UUID().uuidString)", isDirectory: true)
        XCTAssertThrowsError(try DownloadPreflight.availableCapacity(for: missing))
    }
}
