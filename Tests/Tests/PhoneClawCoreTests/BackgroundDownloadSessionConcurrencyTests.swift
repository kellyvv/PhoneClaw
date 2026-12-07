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
        try Data("stale-resume-206".utf8).write(to: resumeURL2)
        try Data([0xED, 0xFE, 0x07, 0x00, 0x00, 0x01]).write(to: chunkURL2)
        let now206 = Date(timeIntervalSince1970: 1_780_001_000)
        try JSONEncoder.downloadManifestEncoder.encode(
            DownloadManifest(
                assetID: "split-macho",
                createdAt: now206,
                updatedAt: now206,
                files: [
                    DownloadManifestFile(
                        relativePath: "evil.bin",
                        state: .downloading,
                        downloadedBytes: 512,
                        expectedBytes: 1024,
                        selectedSourceLabel: "primary",
                        metadata: nil
                    )
                ]
            )
        ).write(to: manifestURL2)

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
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: resumeURL2.path),
            "检出 Range 206 拼接可执行魔数时必须同步清除同文件 .resume 文件"
        )
        let resetManifest206 = try JSONDecoder.downloadManifestDecoder.decode(
            DownloadManifest.self,
            from: Data(contentsOf: manifestURL2)
        )
        XCTAssertEqual(resetManifest206.files.first?.downloadedBytes, 0, "魔数拦截后 manifest 已下载进度必须归零")
        XCTAssertEqual(resetManifest206.files.first?.state, .failed)
    }

    func testColdRehydration200AndNonRangeExecutableMagicCleanupDeletesPartialAndResumeData() throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("phoneclaw-cold-magic-cleanup-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let session = BackgroundDownloadSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }

        // 1. Range 请求返回 HTTP 200 全量分支检出 Mach-O 魔数时，必须同时清除 location、旧 .part 与 .resumeData
        let assetDir200 = tempRoot.appendingPathComponent("cold-200-macho", isDirectory: true)
        try FileManager.default.createDirectory(at: assetDir200, withIntermediateDirectories: true)
        let partURL200 = assetDir200.appendingPathComponent("evil200.bin.part")
        let resumeURL200 = assetDir200.appendingPathComponent("evil200.bin.resumeData")
        let manifestURL200 = assetDir200.appendingPathComponent("manifest.json")
        let locURL200 = tempRoot.appendingPathComponent("cold-200-location.tmp")

        try Data("old-part".utf8).write(to: partURL200)
        try Data("stale-resume-200".utf8).write(to: resumeURL200)
        try Data([0xCF, 0xFA, 0xED, 0xFE, 0x01, 0x02, 0x03, 0x04]).write(to: locURL200)
        let nowCold = Date(timeIntervalSince1970: 1_780_002_000)
        try JSONEncoder.downloadManifestEncoder.encode(
            DownloadManifest(
                assetID: "cold-200-macho",
                createdAt: nowCold,
                updatedAt: nowCold,
                files: [
                    DownloadManifestFile(
                        relativePath: "evil200.bin",
                        state: .downloading,
                        downloadedBytes: 2048,
                        expectedBytes: 4096,
                        selectedSourceLabel: "primary",
                        metadata: nil
                    )
                ]
            )
        ).write(to: manifestURL200)

        let context200 = BackgroundDownloadTaskContext(
            assetID: "cold-200-macho",
            relativePath: "evil200.bin",
            sourceLabel: "primary",
            sourceURL: URL(string: "https://example.com/evil200.bin")!,
            partialFilePath: partURL200.path,
            resumeDataFilePath: resumeURL200.path,
            manifestFilePath: manifestURL200.path,
            rangeOffset: 8,
            usesResumeData: false
        )
        XCTAssertThrowsError(
            try session.rehydrateColdCompletedFile(from: locURL200, context: context200, statusCode: 200)
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: locURL200.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: partURL200.path), "HTTP 200 魔数拦截后必须清理旧 .part")
        XCTAssertFalse(FileManager.default.fileExists(atPath: resumeURL200.path), "HTTP 200 魔数拦截后必须清理 .resumeData")
        let resetManifest200 = try JSONDecoder.downloadManifestDecoder.decode(
            DownloadManifest.self,
            from: Data(contentsOf: manifestURL200)
        )
        XCTAssertEqual(resetManifest200.files.first?.downloadedBytes, 0, "HTTP 200 魔数拦截后 manifest 已下载进度必须归零")
        XCTAssertEqual(resetManifest200.files.first?.state, .failed)

        // 2. 非 Range / usesResumeData 分支检出 ELF 魔数时，必须同时清除 location、旧 .part 与 .resumeData，并归零 manifest
        let assetDirNonRange = tempRoot.appendingPathComponent("cold-nonrange-elf", isDirectory: true)
        try FileManager.default.createDirectory(at: assetDirNonRange, withIntermediateDirectories: true)
        let partURLNonRange = assetDirNonRange.appendingPathComponent("evil-elf.bin.part")
        let resumeURLNonRange = assetDirNonRange.appendingPathComponent("evil-elf.bin.resumeData")
        let manifestURLNonRange = assetDirNonRange.appendingPathComponent("manifest.json")
        let locURLNonRange = tempRoot.appendingPathComponent("cold-nonrange-location.tmp")

        try Data("old-part-nonrange".utf8).write(to: partURLNonRange)
        try Data("stale-resume-nonrange".utf8).write(to: resumeURLNonRange)
        try Data([0x7F, 0x45, 0x4C, 0x46, 0x02, 0x01, 0x01, 0x00]).write(to: locURLNonRange)
        try JSONEncoder.downloadManifestEncoder.encode(
            DownloadManifest(
                assetID: "cold-nonrange-elf",
                createdAt: nowCold,
                updatedAt: nowCold,
                files: [
                    DownloadManifestFile(
                        relativePath: "evil-elf.bin",
                        state: .downloading,
                        downloadedBytes: 4096,
                        expectedBytes: 4096,
                        selectedSourceLabel: "primary",
                        metadata: nil
                    )
                ]
            )
        ).write(to: manifestURLNonRange)

        let contextNonRange = BackgroundDownloadTaskContext(
            assetID: "cold-nonrange-elf",
            relativePath: "evil-elf.bin",
            sourceLabel: "primary",
            sourceURL: URL(string: "https://example.com/evil-elf.bin")!,
            partialFilePath: partURLNonRange.path,
            resumeDataFilePath: resumeURLNonRange.path,
            manifestFilePath: manifestURLNonRange.path,
            rangeOffset: 0,
            usesResumeData: true
        )
        XCTAssertThrowsError(
            try session.rehydrateColdCompletedFile(from: locURLNonRange, context: contextNonRange, statusCode: 200)
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: locURLNonRange.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: partURLNonRange.path), "非 Range 魔数拦截后必须清理旧 .part")
        XCTAssertFalse(FileManager.default.fileExists(atPath: resumeURLNonRange.path), "非 Range 魔数拦截后必须清理 .resumeData")
        let resetManifestNonRange = try JSONDecoder.downloadManifestDecoder.decode(
            DownloadManifest.self,
            from: Data(contentsOf: manifestURLNonRange)
        )
        XCTAssertEqual(resetManifestNonRange.files.first?.downloadedBytes, 0, "非 Range 魔数拦截后 manifest 已下载进度必须归零")
        XCTAssertEqual(resetManifestNonRange.files.first?.state, .failed)
    }
}
