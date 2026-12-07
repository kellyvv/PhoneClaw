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

    func testColdRange206RehydrationAllowsMidStreamMagicCoincidenceAndBlocksSplitHeaderExecutable() throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("phoneclaw-cold-range-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let session = BackgroundDownloadSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }

        // 1. 正向验证：.part 前 8 字节为合法模型头，Range 206 非零偏移切片前 4 字节偶合 64 位 Mach-O 魔数 (0xCFFAEDFE) 时严禁误杀
        let assetDir1 = tempRoot.appendingPathComponent("valid-weight", isDirectory: true)
        try FileManager.default.createDirectory(at: assetDir1, withIntermediateDirectories: true)
        let partURL1 = assetDir1.appendingPathComponent("weights.bin.part")
        let resumeURL1 = assetDir1.appendingPathComponent("weights.bin.resume")
        let manifestURL1 = assetDir1.appendingPathComponent("manifest.json")
        let chunkURL1 = tempRoot.appendingPathComponent("range-chunk-valid.tmp")

        let safeHeader = Data("GGUF0001".utf8) // 8 字节合法头部
        let coincidentalChunk = Data([0xCF, 0xFA, 0xED, 0xFE, 0x11, 0x22, 0x33, 0x44])
        try safeHeader.write(to: partURL1)
        try coincidentalChunk.write(to: chunkURL1)

        let validRangeContext = BackgroundDownloadTaskContext(
            assetID: "valid-weight",
            relativePath: "weights.bin",
            sourceLabel: "primary",
            sourceURL: URL(string: "https://example.com/weights.bin")!,
            partialFilePath: partURL1.path,
            resumeDataFilePath: resumeURL1.path,
            manifestFilePath: manifestURL1.path,
            rangeOffset: 8,
            usesResumeData: false
        )
        XCTAssertNoThrow(
            try session.rehydrateColdCompletedFile(
                from: chunkURL1,
                context: validRangeContext,
                statusCode: 206
            ),
            "Range 206 非零偏移中间数据块偶合魔数时不得被误判为原生可执行文件"
        )
        let mergedValid = try Data(contentsOf: partURL1)
        XCTAssertEqual(mergedValid, safeHeader + coincidentalChunk)

        // 2. 反向对抗：跨断点拆分 4 字节 Mach-O 文件头（.part 含前 2 字节，Range 206 补后 2 字节）拼接后必须在偏移 0 被拦截并清除污染分片
        let assetDir2 = tempRoot.appendingPathComponent("split-macho", isDirectory: true)
        try FileManager.default.createDirectory(at: assetDir2, withIntermediateDirectories: true)
        let partURL2 = assetDir2.appendingPathComponent("evil.bin.part")
        let resumeURL2 = assetDir2.appendingPathComponent("evil.bin.resume")
        let manifestURL2 = assetDir2.appendingPathComponent("manifest.json")
        let chunkURL2 = tempRoot.appendingPathComponent("range-chunk-evil.tmp")

        try Data([0xCF, 0xFA]).write(to: partURL2)
        try Data([0xED, 0xFE, 0x07, 0x00, 0x00, 0x01]).write(to: chunkURL2)

        let splitEvilContext = BackgroundDownloadTaskContext(
            assetID: "split-macho",
            relativePath: "evil.bin",
            sourceLabel: "primary",
            sourceURL: URL(string: "https://example.com/evil.bin")!,
            partialFilePath: partURL2.path,
            resumeDataFilePath: resumeURL2.path,
            manifestFilePath: manifestURL2.path,
            rangeOffset: 2,
            usesResumeData: false
        )
        XCTAssertThrowsError(
            try session.rehydrateColdCompletedFile(
                from: chunkURL2,
                context: splitEvilContext,
                statusCode: 206
            ),
            "跨 Range 206 拼接形成完整 Mach-O 文件头的恶意分片必须被冷恢复校验拦截"
        )
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: partURL2.path),
            "检出拼接后文件头为原生可执行魔数时必须同步清除已被污染的 .part 文件"
        )
    }
}
