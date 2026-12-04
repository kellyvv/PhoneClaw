import Foundation
import XCTest
@testable import PhoneClawCore

final class BackgroundDownloadSessionConcurrencyTests: XCTestCase {

    override func tearDown() {
        BackgroundDownloadSession.setLogHandler(nil)
        super.tearDown()
    }

    func testConcurrentSetLogHandlerAndLoggingHasNoDataRace() async {
        defer { BackgroundDownloadSession.setLogHandler(nil) }

        await withTaskGroup(of: Void.self) { group in
            for worker in 0..<8 {
                group.addTask {
                    for iteration in 0..<250 {
                        if iteration % 5 == 0 {
                            BackgroundDownloadSession.setLogHandler(nil)
                        } else {
                            BackgroundDownloadSession.setLogHandler { message in
                                _ = message.utf8.count
                            }
                        }
                        if iteration % 2 == 0 {
                            BackgroundDownloadSession.logDebug("worker-\(worker)-iter-\(iteration)")
                        } else {
                            BackgroundDownloadSession.logWarning("warn-\(worker)", detail: "iter-\(iteration)")
                        }
                    }
                }
            }
        }
    }

    func testConcurrentDownloadProgressAccumulatorUpdatesMaintainMonotonicity() async {
        let expected: Int64 = 10_000_000
        let accumulator = DownloadProgressAccumulator(downloadedBytes: 0, expectedBytes: expected)

        await withTaskGroup(of: Void.self) { group in
            for worker in 0..<8 {
                group.addTask {
                    for step in 1...400 {
                        let candidate = Int64(worker * 1_000_000 + step * 1_500)
                        let result = accumulator.update(
                            downloadedBytes: candidate,
                            expectedBytes: expected,
                            resetBaseline: false
                        )
                        XCTAssertGreaterThanOrEqual(result.downloadedBytes, 0)
                        XCTAssertLessThanOrEqual(result.downloadedBytes, expected)
                        _ = accumulator.downloadedBytes
                        _ = accumulator.expectedBytes
                    }
                }
            }
        }

        // 无 resetBaseline 的并发更新最终值应等于全部并发写入的最大钳位值
        let maxCandidate = Int64(7 * 1_000_000 + 400 * 1_500) // 7_600_000
        XCTAssertEqual(accumulator.downloadedBytes, maxCandidate)
        XCTAssertEqual(accumulator.expectedBytes, expected)

        // 显式 resetBaseline 可以安全回退基线
        let resetResult = accumulator.update(downloadedBytes: 128, expectedBytes: expected, resetBaseline: true)
        XCTAssertEqual(resetResult.downloadedBytes, 128)
        XCTAssertEqual(accumulator.downloadedBytes, 128)
    }
}
