import Compression
import Foundation
import Observation
import PhoneClawCore
import XCTest
@testable import PhoneClaw

final class RuntimeCoordinatorAndInstallSecurityTests: XCTestCase {

    private var tempDirs: [URL] = []
    private var registeredStubHosts: [String] = []
    private var registeredStreamingStubHosts: [String] = []
    private var savedRemoteEndpoint: String?
    private var savedRemoteModelName: String?

    override func setUp() {
        super.setUp()
        savedRemoteEndpoint = UserDefaults.standard.string(forKey: RemoteInferenceService.endpointDefaultsKey)
        savedRemoteModelName = UserDefaults.standard.string(forKey: RemoteInferenceService.modelNameDefaultsKey)
        UserDefaults.standard.removeObject(forKey: RemoteInferenceService.endpointDefaultsKey)
        UserDefaults.standard.removeObject(forKey: RemoteInferenceService.modelNameDefaultsKey)
    }

    override func tearDown() {
        for dir in tempDirs {
            try? FileManager.default.removeItem(at: dir)
        }
        tempDirs.removeAll()
        for host in registeredStubHosts {
            StubURLProtocol.unregister(host: host)
        }
        registeredStubHosts.removeAll()
        for host in registeredStreamingStubHosts {
            StreamingStubURLProtocol.unregister(host: host)
        }
        registeredStreamingStubHosts.removeAll()
        if let savedRemoteEndpoint {
            UserDefaults.standard.set(savedRemoteEndpoint, forKey: RemoteInferenceService.endpointDefaultsKey)
        } else {
            UserDefaults.standard.removeObject(forKey: RemoteInferenceService.endpointDefaultsKey)
        }
        if let savedRemoteModelName {
            UserDefaults.standard.set(savedRemoteModelName, forKey: RemoteInferenceService.modelNameDefaultsKey)
        } else {
            UserDefaults.standard.removeObject(forKey: RemoteInferenceService.modelNameDefaultsKey)
        }
        super.tearDown()
    }

    private func makeTempDir() throws -> URL {
        let dir = try TestTempDirectory.make(prefix: "RuntimeSecurity")
        tempDirs.append(dir)
        return dir
    }

    // MARK: - 1. ModelRuntimeCoordinator 并发切模 / 抢占 / 后台与内存驱逐

    @MainActor
    func testCoordinatorRejectsUninstalledLocalModelButAllowsRemoteModel() async throws {
        let inference = ScriptedInferenceService()
        let installer = InMemoryModelInstaller()
        let coordinator = ModelRuntimeCoordinator(inference: inference, installer: installer)

        do {
            try await coordinator.load(modelID: "gemma-4-e2b-it-4bit", backend: "cpu")
            XCTFail("Expected modelNotInstalled")
        } catch let error as CoordinatorError {
            XCTAssertEqual(error, .modelNotInstalled("gemma-4-e2b-it-4bit"))
        }

        // 远程模型跳过本地资产门禁
        try await coordinator.load(modelID: "remote::mac-1::ollama/qwen3:8b", backend: "gpu")
        XCTAssertEqual(coordinator.sessionState, .ready(modelID: "remote::mac-1::ollama/qwen3:8b", backend: "gpu"))
        XCTAssertEqual(coordinator.activePrimaryBackend, "gpu")
    }

    @MainActor
    func testCoordinatorConcurrentUnloadPreemptsInFlightLoadAndReclaimsOrphanedBackend() async throws {
        let inference = ScriptedInferenceService()
        let installer = InMemoryModelInstaller()
        installer.setInstalled(modelID: "model-a")

        let loadStartedSignal = AsyncSignal()
        let releaseLoadSignal = AsyncSignal()

        inference.loadHandler = { _, _ in
            loadStartedSignal.signal()
            await releaseLoadSignal.wait()
        }

        let coordinator = ModelRuntimeCoordinator(inference: inference, installer: installer)

        let loadTask = Task {
            try await coordinator.load(modelID: "model-a", backend: "cpu")
        }

        await loadStartedSignal.wait()
        XCTAssertEqual(coordinator.sessionState, .loading(modelID: "model-a", phase: .loadingWeights))

        // 加载在途时并发执行 unload() 抢占代际
        let unloadResult = await coordinator.unload()
        XCTAssertEqual(unloadResult, .unloaded)
        XCTAssertEqual(coordinator.sessionState, .idle)

        // 释放挂起的底层 load，协调器应识别过期代际、回收孤儿后端并抛出 invalidStateTransition
        releaseLoadSignal.signal()

        do {
            try await loadTask.value
            XCTFail("Expected superseded load to throw invalidStateTransition")
        } catch let error as CoordinatorError {
            guard case .invalidStateTransition = error else {
                return XCTFail("Unexpected CoordinatorError: \(error)")
            }
        }

        XCTAssertEqual(coordinator.sessionState, .idle)
        XCTAssertFalse(inference.isLoaded, "Orphaned backend loaded after unload preemption must be torn down")
    }

    @MainActor
    func testCoordinatorCrossGenerationSupersedeNeverUnloadsNewerModel() async throws {
        let inference = ScriptedInferenceService()
        let installer = InMemoryModelInstaller()
        installer.setInstalled(modelID: "model-a")
        installer.setInstalled(modelID: "model-b")

        let modelAStartedSignal = AsyncSignal()
        let releaseModelASignal = AsyncSignal()

        inference.loadHandler = { modelID, _ in
            if modelID == "model-a" {
                modelAStartedSignal.signal()
                await releaseModelASignal.wait()
            }
        }

        let coordinator = ModelRuntimeCoordinator(inference: inference, installer: installer)

        let taskA = Task {
            try await coordinator.load(modelID: "model-a", backend: "cpu")
        }

        await modelAStartedSignal.wait()
        _ = await coordinator.unload()
        // 紧接着新代际加载 model-b 成功就绪
        try await coordinator.load(modelID: "model-b", backend: "cpu")
        XCTAssertEqual(coordinator.sessionState, .ready(modelID: "model-b", backend: "cpu"))
        let unloadCountBeforeAResumes = inference.unloadCount

        // 此时旧代际 model-a 异步完成，严禁误卸新代际 model-b！
        releaseModelASignal.signal()

        do {
            try await taskA.value
            XCTFail("Expected stale model-a load to throw")
        } catch is CoordinatorError {
            // expected
        }

        XCTAssertEqual(coordinator.sessionState, .ready(modelID: "model-b", backend: "cpu"))
        XCTAssertTrue(inference.isLoaded)
        XCTAssertEqual(inference.unloadCount, unloadCountBeforeAResumes, "Stale generation must never unload newer active model")
    }

    @MainActor
    func testCoordinatorPreemptsActiveGenerationOnModelSwitchAndHandlesBackendSwitchRecovery() async throws {
        let inference = ScriptedInferenceService()
        let installer = InMemoryModelInstaller()
        installer.setInstalled(modelID: "model-a")
        installer.setInstalled(modelID: "model-b")

        let coordinator = ModelRuntimeCoordinator(inference: inference, installer: installer)
        try await coordinator.load(modelID: "model-a", backend: "cpu")

        // 开启生成事务并模拟底层引擎真实处于生成态后直接切模，协调器必须先取消底层引擎并等事务终结、卸载旧模型，再加载新模型
        let txn = try XCTUnwrap(coordinator.beginGenerationIfPossible())
        inference.isGenerating = true
        txn.begin()
        XCTAssertTrue(coordinator.sessionState.isGenerating)

        let switchTask = Task {
            try await coordinator.load(modelID: "model-b", backend: "gpu")
        }

        // 模拟底层流收到取消后结束事务
        try await Task.sleep(for: .milliseconds(30))
        inference.isGenerating = false
        txn.markTerminated(reason: .userCancelled)
        try await switchTask.value

        XCTAssertEqual(coordinator.sessionState, .ready(modelID: "model-b", backend: "gpu"))
        XCTAssertGreaterThanOrEqual(inference.cancelCount, 1)
        XCTAssertGreaterThanOrEqual(inference.unloadCount, 1)

        // 后端切换失败 → .failed → recover(.switchBackend("cpu")) → .idle
        inference.loadHandler = { _, backend in
            if backend == "cpu" {
                throw NSError(domain: "Test", code: 1, userInfo: [NSLocalizedDescriptionKey: "Metal out of memory"])
            }
        }
        do {
            try await coordinator.switchBackend(to: "cpu")
            XCTFail("Expected switchBackend failure")
        } catch {
            // expected
        }
        guard case .failed = coordinator.sessionState else {
            return XCTFail("Expected .failed state after switchBackend failure")
        }

        try await coordinator.recover(option: .switchBackend("cpu"))
        XCTAssertEqual(coordinator.sessionState, .idle)

        // 错误分类工厂验证
        let oom = RuntimeError.from(NSError(domain: "T", code: 1, userInfo: [NSLocalizedDescriptionKey: "jetsam memory limit"]), backend: "gpu")
        XCTAssertEqual(oom.category, .outOfMemory)
        XCTAssertEqual(oom.recoveryOptions, [.switchBackend("cpu"), .reduceKVCache])

        let corrupt = RuntimeError.from(NSError(domain: "T", code: 2, userInfo: [NSLocalizedDescriptionKey: "corrupt model file"]))
        XCTAssertEqual(corrupt.category, .modelFileCorrupt)
        XCTAssertEqual(corrupt.recoveryOptions, [.redownloadModel])
    }

    @MainActor
    func testCoordinatorBackgroundMetalGPUGuardAndExpirationEviction() async throws {
        let inference = ScriptedInferenceService()
        let installer = InMemoryModelInstaller()
        installer.setInstalled(modelID: "gemma-4-e2b-it-4bit")

        let coordinator = ModelRuntimeCoordinator(inference: inference, installer: installer)
        coordinator.backgroundStateOverride = true

        // 后台无豁免：禁止本地 Metal GPU 加载，但放行 CPU 与远程模型
        do {
            try await coordinator.load(modelID: "gemma-4-e2b-it-4bit", backend: "gpu")
            XCTFail("Expected backgroundGPUExecutionDisallowed")
        } catch let error as CoordinatorError {
            XCTAssertEqual(error, .backgroundGPUExecutionDisallowed)
        }

        try await coordinator.load(modelID: "gemma-4-e2b-it-4bit", backend: "cpu")
        XCTAssertEqual(coordinator.sessionState, .ready(modelID: "gemma-4-e2b-it-4bit", backend: "cpu"))

        // 授予后台 GPU 豁免后可切换到 GPU 并开启生成，随后到期驱逐必须先排空生成再卸载至 .idle
        coordinator.isBackgroundGPUContinuationActive = true
        try await coordinator.switchBackend(to: "gpu")
        XCTAssertEqual(coordinator.sessionState, .ready(modelID: "gemma-4-e2b-it-4bit", backend: "gpu"))
        XCTAssertTrue(inference.usesMetalGPU)

        let txn = try XCTUnwrap(coordinator.beginGenerationIfPossible())
        txn.begin()

        let expireTask = Task {
            await coordinator.cancelAndUnloadForBackgroundExpiration()
        }
        try await Task.sleep(for: .milliseconds(30))
        txn.markTerminated(reason: .userCancelled)
        await expireTask.value

        XCTAssertFalse(coordinator.isBackgroundGPUContinuationActive)
        XCTAssertEqual(coordinator.sessionState, .idle)
        XCTAssertFalse(inference.isLoaded)
        XCTAssertFalse(inference.usesMetalGPU)
    }

    // MARK: - 2. ZipExtractor Zip Slip 防线与 STORED/DEFLATE 解压

    func testZipExtractorExtractsStoredDeflateEmptyAndUTF8Entries() throws {
        let dir = try makeTempDir()
        let archiveURL = dir.appendingPathComponent("valid.zip")
        let destURL = dir.appendingPathComponent("out", isDirectory: true)

        let plainPayload = Data("Hello PhoneClaw STORED payload!".utf8)
        let deflateSource = Data(String(repeating: "PhoneClaw DEFLATE 压缩数据 12345\n", count: 40).utf8)
        let deflatedPayload = try rawDeflate(deflateSource)

        let zipData = buildZipArchive(entries: [
            ZipBuilderEntry(name: "nested/子目录/", method: 0, payload: Data(), uncompressedSize: 0),
            ZipBuilderEntry(name: "nested/子目录/readme.txt", method: 0, payload: plainPayload, uncompressedSize: plainPayload.count),
            ZipBuilderEntry(
                name: "weights/compressed.bin",
                method: 8,
                payload: deflatedPayload,
                uncompressedSize: deflateSource.count,
                crc32: ZipExtractor.crc32Checksum(of: deflateSource)
            ),
            ZipBuilderEntry(name: "weights/empty.bin", method: 8, payload: Data(), uncompressedSize: 0, crc32: 0),
        ])
        try zipData.write(to: archiveURL)

        try ZipExtractor.extract(at: archiveURL, to: destURL)

        XCTAssertEqual(try Data(contentsOf: destURL.appendingPathComponent("nested/子目录/readme.txt")), plainPayload)
        XCTAssertEqual(try Data(contentsOf: destURL.appendingPathComponent("weights/compressed.bin")), deflateSource)
        XCTAssertEqual(try Data(contentsOf: destURL.appendingPathComponent("weights/empty.bin")), Data())
    }

    func testZipExtractorBlocksAllZipSlipPathTraversalVariants() throws {
        let dir = try makeTempDir()
        let destURL = dir.appendingPathComponent("sandbox", isDirectory: true)
        try FileManager.default.createDirectory(at: destURL, withIntermediateDirectories: true)

        let maliciousNames = [
            "../escaped.txt",
            "subdir/../../escaped.txt",
            "/etc/passwd",
            "subdir\\..\\..\\evil.txt",
            "..",
            "",
            ".",
            "./",
            "safe\0/../evil.txt",
        ]

        for (index, maliciousName) in maliciousNames.enumerated() {
            let archiveURL = dir.appendingPathComponent("evil-\(index).zip")
            let payload = Data("pwned".utf8)
            let zipData = buildZipArchive(entries: [
                ZipBuilderEntry(name: maliciousName, method: 0, payload: payload, uncompressedSize: payload.count),
            ])
            try zipData.write(to: archiveURL)

            XCTAssertThrowsError(try ZipExtractor.extract(at: archiveURL, to: destURL), "Must block \(maliciousName)") { error in
                guard case ZipExtractorError.pathTraversal(let offending) = error else {
                    return XCTFail("Expected ZipExtractorError.pathTraversal for \(maliciousName), got \(error)")
                }
                XCTAssertEqual(offending, maliciousName)
            }
        }

        // 验证 Unix symlink 条目被拦截，且混合归档在预校验失败时不向磁盘残留先前合法条目
        let mixedArchiveURL = dir.appendingPathComponent("mixed-evil.zip")
        try buildZipArchive(entries: [
            ZipBuilderEntry(name: "should-not-exist.txt", method: 0, payload: Data("clean".utf8), uncompressedSize: 5),
            ZipBuilderEntry(name: "symlink-entry", method: 0, payload: Data("/etc/passwd".utf8), uncompressedSize: 11, externalAttributes: UInt32(0o120777) << 16),
        ]).write(to: mixedArchiveURL)
        XCTAssertThrowsError(try ZipExtractor.extract(at: mixedArchiveURL, to: destURL)) { error in
            guard case ZipExtractorError.pathTraversal("symlink-entry") = error else {
                return XCTFail("Expected pathTraversal for symlink entry, got \(error)")
            }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: destURL.appendingPathComponent("should-not-exist.txt").path))

        // 验证目标目录之外未产生任何逃逸文件
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("escaped.txt").path))
    }

    func testZipExtractorRejectsMissingMalformedZip64AndUnsupportedCompression() throws {
        let dir = try makeTempDir()
        let destURL = dir.appendingPathComponent("out", isDirectory: true)

        // 1) 文件不存在
        XCTAssertThrowsError(try ZipExtractor.extract(at: dir.appendingPathComponent("missing.zip"), to: destURL)) { error in
            guard case ZipExtractorError.fileNotFound = error else {
                return XCTFail("Expected fileNotFound, got \(error)")
            }
        }

        // 2) 小于 22 字节截断归档
        let tinyURL = dir.appendingPathComponent("tiny.zip")
        try Data("short".utf8).write(to: tinyURL)
        XCTAssertThrowsError(try ZipExtractor.extract(at: tinyURL, to: destURL)) { error in
            guard case ZipExtractorError.invalidArchive = error else {
                return XCTFail("Expected invalidArchive, got \(error)")
            }
        }

        // 3) 不支持的压缩算法 method=99
        let unsupportedURL = dir.appendingPathComponent("method99.zip")
        let payload = Data("abc".utf8)
        try buildZipArchive(entries: [
            ZipBuilderEntry(name: "a.bin", method: 99, payload: payload, uncompressedSize: payload.count),
        ]).write(to: unsupportedURL)
        XCTAssertThrowsError(try ZipExtractor.extract(at: unsupportedURL, to: destURL)) { error in
            guard case ZipExtractorError.unsupportedFeature = error else {
                return XCTFail("Expected unsupportedFeature, got \(error)")
            }
        }

        // 4) Zip64 哨兵（totalEntries = 0xFFFF）
        var zip64 = Data(count: 22)
        zip64[0] = 0x50; zip64[1] = 0x4B; zip64[2] = 0x05; zip64[3] = 0x06
        zip64[10] = 0xFF; zip64[11] = 0xFF
        let zip64URL = dir.appendingPathComponent("zip64.zip")
        try zip64.write(to: zip64URL)
        XCTAssertThrowsError(try ZipExtractor.extract(at: zip64URL, to: destURL)) { error in
            guard case ZipExtractorError.unsupportedFeature = error else {
                return XCTFail("Expected unsupportedFeature for Zip64, got \(error)")
            }
        }

        // 5) 加密条目（general purpose flag bit 0）→ unsupportedFeature
        let encryptedURL = dir.appendingPathComponent("encrypted.zip")
        try buildZipArchive(entries: [
            ZipBuilderEntry(name: "secret.bin", method: 0, payload: payload, uncompressedSize: payload.count, flags: 0x0001),
        ]).write(to: encryptedURL)
        XCTAssertThrowsError(try ZipExtractor.extract(at: encryptedURL, to: destURL)) { error in
            guard case ZipExtractorError.unsupportedFeature = error else {
                return XCTFail("Expected unsupportedFeature for encrypted entry, got \(error)")
            }
        }

        // 6) STORED 压缩前后长度不一致 → invalidArchive
        let mismatchURL = dir.appendingPathComponent("stored-mismatch.zip")
        try buildZipArchive(entries: [
            ZipBuilderEntry(name: "corrupt.bin", method: 0, payload: payload, uncompressedSize: payload.count + 10),
        ]).write(to: mismatchURL)
        XCTAssertThrowsError(try ZipExtractor.extract(at: mismatchURL, to: destURL)) { error in
            guard case ZipExtractorError.invalidArchive = error else {
                return XCTFail("Expected invalidArchive for STORED size mismatch, got \(error)")
            }
        }
    }

    func testZipExtractorVerifiesCRC32AndRejectsEqualLengthCorruptionWithoutLeavingPartialFiles() throws {
        // 1) 标准 IEEE 802.3 CRC-32 向量与空数据基线
        XCTAssertEqual(ZipExtractor.crc32Checksum(of: Data()), 0)
        XCTAssertEqual(ZipExtractor.crc32Checksum(of: Data("123456789".utf8)), 0xCBF43926)

        let dir = try makeTempDir()
        let destURL = dir.appendingPathComponent("crc-out", isDirectory: true)
        try FileManager.default.createDirectory(at: destURL, withIntermediateDirectories: true)

        // 预先放置一个已存在的宿主文件，确认解压回滚绝不误删既有文件
        let preexistingURL = destURL.appendingPathComponent("keep-me.txt")
        try Data("preexisting".utf8).write(to: preexistingURL)

        // 2) STORED 等长静默损坏（翻转 1 字节但保持长度不变）→ 必须报 CRC-32 校验失败且不得落盘
        let storedPayload = Data("PhoneClaw-Model-Weights-Payload-0123456789".utf8)
        let storedArchiveURL = dir.appendingPathComponent("corrupt-stored.zip")
        var storedZip = buildZipArchive(entries: [
            ZipBuilderEntry(name: "model/stored.bin", method: 0, payload: storedPayload, uncompressedSize: storedPayload.count),
        ])
        let payloadRange = try XCTUnwrap(storedZip.range(of: storedPayload))
        storedZip[payloadRange.lowerBound] ^= 0xFF
        try storedZip.write(to: storedArchiveURL)

        XCTAssertThrowsError(try ZipExtractor.extract(at: storedArchiveURL, to: destURL)) { error in
            guard case ZipExtractorError.extractionFailed(let reason) = error else {
                return XCTFail("Expected extractionFailed for STORED CRC-32 mismatch, got \(error)")
            }
            XCTAssertTrue(reason.contains("CRC-32"), "Unexpected error message: \(reason)")
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: destURL.appendingPathComponent("model/stored.bin").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: destURL.appendingPathComponent("model").path))

        // 3) DEFLATE 等长内容篡改（相同长度、不同明文，保留原 CRC-32）→ 必须报 CRC-32 校验失败且回滚先前合法条目
        let originalPlain = Data(String(repeating: "AAAA-1111-BBBB-2222\n", count: 20).utf8)
        let tamperedPlain = Data(String(repeating: "AAAA-1111-BBBB-2223\n", count: 20).utf8)
        XCTAssertEqual(originalPlain.count, tamperedPlain.count)
        let tamperedDeflated = try rawDeflate(tamperedPlain)

        let multiArchiveURL = dir.appendingPathComponent("corrupt-deflate-multi.zip")
        let validSibling = Data("valid sibling entry".utf8)
        try buildZipArchive(entries: [
            ZipBuilderEntry(name: "bundle.mlmodelc/", method: 0, payload: Data(), uncompressedSize: 0),
            ZipBuilderEntry(name: "bundle.mlmodelc/ok.txt", method: 0, payload: validSibling, uncompressedSize: validSibling.count),
            ZipBuilderEntry(
                name: "bundle.mlmodelc/weights/tampered.bin",
                method: 8,
                payload: tamperedDeflated,
                uncompressedSize: originalPlain.count,
                crc32: ZipExtractor.crc32Checksum(of: originalPlain)
            ),
        ]).write(to: multiArchiveURL)

        XCTAssertThrowsError(try ZipExtractor.extract(at: multiArchiveURL, to: destURL)) { error in
            guard case ZipExtractorError.extractionFailed(let reason) = error else {
                return XCTFail("Expected extractionFailed for DEFLATE CRC-32 mismatch, got \(error)")
            }
            XCTAssertTrue(reason.contains("CRC-32"), "Unexpected error message: \(reason)")
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: destURL.appendingPathComponent("bundle.mlmodelc/weights/tampered.bin").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: destURL.appendingPathComponent("bundle.mlmodelc/ok.txt").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: destURL.appendingPathComponent("bundle.mlmodelc").path))
        XCTAssertEqual(try Data(contentsOf: preexistingURL), Data("preexisting".utf8))
    }

    func testZipExtractorRestoresPreexistingFileWhenLaterEntryFailsCRC32() throws {
        let dir = try makeTempDir()
        let destURL = dir.appendingPathComponent("restore-out", isDirectory: true)
        try FileManager.default.createDirectory(at: destURL, withIntermediateDirectories: true)

        let existingFile = destURL.appendingPathComponent("existing.txt")
        let originalContent = Data("original-v1-content".utf8)
        try originalContent.write(to: existingFile)

        let overwrittenContent = Data("overwritten-v2-content".utf8)
        let badPayload = Data("corrupted-entry-payload".utf8)
        let archiveURL = dir.appendingPathComponent("partial-overwrite.zip")
        try buildZipArchive(entries: [
            ZipBuilderEntry(name: "existing.txt", method: 0, payload: overwrittenContent, uncompressedSize: overwrittenContent.count),
            ZipBuilderEntry(
                name: "later/corrupt.bin",
                method: 0,
                payload: badPayload,
                uncompressedSize: badPayload.count,
                crc32: ZipExtractor.crc32Checksum(of: badPayload) ^ 0xDEAD_BEEF
            ),
        ]).write(to: archiveURL)

        XCTAssertThrowsError(try ZipExtractor.extract(at: archiveURL, to: destURL)) { error in
            guard case ZipExtractorError.extractionFailed(let reason) = error else {
                return XCTFail("Expected extractionFailed, got \(error)")
            }
            XCTAssertTrue(reason.contains("CRC-32"))
        }

        // 覆盖过的既有文件必须恢复原内容，且新目录不得残留
        XCTAssertEqual(try Data(contentsOf: existingFile), originalContent)
        XCTAssertFalse(FileManager.default.fileExists(atPath: destURL.appendingPathComponent("later").path))
    }

    func testZipExtractorRejectsDeflateStreamExceedingDeclaredUncompressedSizeAndSupportsDataDescriptor() throws {
        let dir = try makeTempDir()
        let destURL = dir.appendingPathComponent("deflate-edge-out", isDirectory: true)

        // 1) 伪造 uncompressedSize 小于真实解压长度，且把 CDH CRC-32 伪造成前 10 字节的 CRC-32 → 必须拦截溢出解压流
        let fullPlain = Data("0123456789EXTRA_TRAILING_BYTES".utf8)
        let fullDeflated = try rawDeflate(fullPlain)
        let forgedPrefix = fullPlain.prefix(10)
        let overflowArchiveURL = dir.appendingPathComponent("deflate-overflow.zip")
        try buildZipArchive(entries: [
            ZipBuilderEntry(
                name: "forged.bin",
                method: 8,
                payload: fullDeflated,
                uncompressedSize: forgedPrefix.count,
                crc32: ZipExtractor.crc32Checksum(of: Data(forgedPrefix))
            ),
        ]).write(to: overflowArchiveURL)

        XCTAssertThrowsError(try ZipExtractor.extract(at: overflowArchiveURL, to: destURL)) { error in
            guard case ZipExtractorError.extractionFailed = error else {
                return XCTFail("Expected extractionFailed for deflate stream exceeding declared size, got \(error)")
            }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: destURL.appendingPathComponent("forged.bin").path))

        // 2) PKWARE data descriptor 模式（flag bit 3 = 0x0008，LFH 的 CRC/sizes 全为 0，仅 CDH 携带真实 CRC/sizes）+ >2MB DEFLATE 负载
        var largePlain = Data(capacity: 2_200_000)
        let block = Data("PhoneClaw-Large-Model-Block-0123456789abcdef\n".utf8)
        while largePlain.count < 2_200_000 {
            largePlain.append(block)
        }
        let largeDeflated = try rawDeflate(largePlain)
        let ddArchiveURL = dir.appendingPathComponent("data-descriptor.zip")
        try buildZipArchive(entries: [
            ZipBuilderEntry(
                name: "model/weights.bin",
                method: 8,
                payload: largeDeflated,
                uncompressedSize: largePlain.count,
                crc32: ZipExtractor.crc32Checksum(of: largePlain),
                flags: 0x0008,
                useDataDescriptor: true
            ),
        ]).write(to: ddArchiveURL)

        try ZipExtractor.extract(at: ddArchiveURL, to: destURL)
        XCTAssertEqual(try Data(contentsOf: destURL.appendingPathComponent("model/weights.bin")), largePlain)
    }

    func testPhoneClawAppUnitTestHostDetection() {
        // 当前运行在 XCTest 宿主进程中，必须识别为单元测试宿主模式以隔离后台 ContentView/AgentEngine 启动
        XCTAssertTrue(PhoneClawApp.isRunningUnitTestHost())
        XCTAssertTrue(PhoneClawApp.isRunningUnitTestHost(environment: ["XCTestConfigurationFilePath": "/tmp/test.xctestconfiguration"]))
        XCTAssertTrue(PhoneClawApp.isRunningUnitTestHost(environment: ["XCTestBundlePath": "/tmp/PhoneClawTests.xctest"]))
        XCTAssertTrue(PhoneClawApp.isRunningUnitTestHost(environment: ["XCTestSessionIdentifier": "session-1"]))
        XCTAssertFalse(PhoneClawApp.isRunningUnitTestHost(environment: [:]))
        XCTAssertFalse(PhoneClawApp.isRunningUnitTestHost(environment: ["HOME": "/var/mobile"]))
    }

    // MARK: - 3. RemoteInferenceService 错误处理、SSE 流式解析与失败重连

    func testRemoteInferenceServiceErrorsLegacyPrepareFallbackSSEStreamingAndReconnect() async throws {
        let host = "remote-svc-\(UUID().uuidString.prefix(8).lowercased()).test"
        registeredStubHosts.append(host)

        // 1) 未配置 endpoint → notConfigured
        let unconfigured = RemoteInferenceService(
            baseURL: nil,
            remoteModelName: "",
            authToken: nil,
            urlSession: StubURLProtocol.makeSession()
        )
        do {
            try await unconfigured.load(modelID: "remote::x::m")
            XCTFail("Expected RemoteInferenceError.notConfigured")
        } catch let error as RemoteInferenceError {
            guard case .notConfigured = error else {
                return XCTFail("Expected .notConfigured, got \(error)")
            }
        }

        // 2) 模拟网关先 503 不可达 → 随后恢复（含 prepare 404 兼容老网关 + SSE 流式返回）
        let gatewayHealthy = LockedBox(false)
        let chatHTTPStatus = LockedBox(200)

        StubURLProtocol.register(host: host) { request in
            let url = request.url!
            let path = url.path
            let healthy = gatewayHealthy.value
            let chatStatus = chatHTTPStatus.value

            if path == "/v1/models" {
                let code = healthy ? 200 : 503
                let resp = HTTPURLResponse(url: url, statusCode: code, httpVersion: nil, headerFields: nil)!
                return (resp, Data("{\"data\":[]}".utf8))
            }
            if path == "/v1/model/prepare" {
                // 404 模拟兼容不支持 prepare 端点的旧 OpenAI 网关
                let resp = HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!
                return (resp, Data())
            }
            if path == "/v1/chat/completions" {
                XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer tok-xyz")
                if chatStatus != 200 {
                    let resp = HTTPURLResponse(url: url, statusCode: chatStatus, httpVersion: nil, headerFields: nil)!
                    return (resp, Data("{\"error\":\"fail\"}".utf8))
                }
                let sse = [
                    ": keepalive",
                    "data: ",
                    "data: {malformed-json}",
                    "data: {\"choices\":[{\"delta\":{\"content\":\"你好\"}}]}",
                    "data: {\"choices\":[{\"delta\":{\"content\":\"，世界\"}}]}",
                    "data: [DONE]",
                    "",
                ].joined(separator: "\n")
                let resp = HTTPURLResponse(
                    url: url,
                    statusCode: 200,
                    httpVersion: nil,
                    headerFields: ["Content-Type": "text/event-stream"]
                )!
                return (resp, Data(sse.utf8))
            }
            let resp = HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!
            return (resp, Data())
        }

        let service = RemoteInferenceService(
            baseURL: URL(string: "http://\(host):11434/v1"),
            remoteModelName: "ollama/qwen3:8b",
            authToken: "tok-xyz",
            urlSession: StubURLProtocol.makeSession()
        )

        // 首次连接失败 → unreachable，isLoaded 必须保持 false
        do {
            try await service.load(modelID: "remote::m::ollama/qwen3:8b")
            XCTFail("Expected RemoteInferenceError.unreachable")
        } catch let error as RemoteInferenceError {
            guard case .unreachable = error else {
                return XCTFail("Expected .unreachable, got \(error)")
            }
        }
        XCTAssertFalse(service.isLoaded)

        // 网关恢复后重连成功（兼容 prepare 404）
        gatewayHealthy.value = true
        try await service.load(modelID: "remote::m::ollama/qwen3:8b")
        XCTAssertTrue(service.isLoaded)

        // 流式生成验证：跳过心跳和损坏行，精准拼接 delta 内容
        var collected = ""
        let gemmaPrompt = "<|turn>system\n你是助手<turn|>\n<|turn>user\n打招呼<turn|>\n<|turn>model\n"
        for try await chunk in service.generate(prompt: gemmaPrompt) {
            collected += chunk
        }
        XCTAssertEqual(collected, "你好，世界")
        XCTAssertEqual(service.stats.totalChunks, 2)
        XCTAssertFalse(service.isGenerating)

        // 推理接口返回 HTTP 401 → 抛出 httpStatus(401) 且复位 isGenerating
        chatHTTPStatus.value = 401
        do {
            for try await _ in service.generate(prompt: gemmaPrompt) {}
            XCTFail("Expected RemoteInferenceError.httpStatus(401)")
        } catch let error as RemoteInferenceError {
            guard case .httpStatus(401) = error else {
                return XCTFail("Expected .httpStatus(401), got \(error)")
            }
        }
        XCTAssertFalse(service.isGenerating)

        await service.unloadAsync()
        XCTAssertFalse(service.isLoaded)
    }

    func testRemoteInferenceServiceClearsStaleEndpointOnResolverMissAndClearsIsLoadedOnFailedReload() async throws {
        let hostA = "remote-a-\(UUID().uuidString.prefix(8).lowercased()).test"
        registeredStubHosts.append(hostA)

        let hostARequestCount = LockedBox(0)
        let hostAHealthy = LockedBox(true)

        StubURLProtocol.register(host: hostA) { request in
            hostARequestCount.withValue { $0 += 1 }
            let url = request.url!
            let code = hostAHealthy.value ? 200 : 503
            let body = url.path == "/v1/model/prepare" ? "{\"status\":\"loaded\"}" : "{\"data\":[]}"
            let resp = HTTPURLResponse(url: url, statusCode: code, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
            return (resp, Data(body.utf8))
        }

        let service = RemoteInferenceService(
            baseURL: nil,
            remoteModelName: "",
            authToken: nil,
            urlSession: StubURLProtocol.makeSession()
        )
        service.endpointResolver = { modelID in
            if modelID == "remote::mac-a::ollama/qwen3:8b" {
                return (URL(string: "http://\(hostA):11434/v1")!, "tok-a", "ollama/qwen3:8b")
            }
            return nil
        }

        // 1) 成功加载 Mac A
        try await service.load(modelID: "remote::mac-a::ollama/qwen3:8b")
        XCTAssertTrue(service.isLoaded)
        let requestsAfterA = hostARequestCount.value

        // 2) 切到无法解析绑定的 Mac B：必须抛出 notConfigured、清空 isLoaded，且绝不能串台请求 Mac A
        do {
            try await service.load(modelID: "remote::mac-b::ollama/llama3")
            XCTFail("Expected RemoteInferenceError.notConfigured for unresolved remote binding")
        } catch let error as RemoteInferenceError {
            guard case .notConfigured = error else {
                return XCTFail("Expected .notConfigured, got \(error)")
            }
        }
        XCTAssertFalse(service.isLoaded)
        XCTAssertNil(service.baseURL)
        XCTAssertEqual(hostARequestCount.value, requestsAfterA, "Unresolved Mac B must never hit stale Mac A endpoint")

        // 3) 重新加载 Mac A 成功后，若再次重载遇到 503 失败，isLoaded 必须被复位为 false
        try await service.load(modelID: "remote::mac-a::ollama/qwen3:8b")
        XCTAssertTrue(service.isLoaded)

        hostAHealthy.value = false
        do {
            try await service.load(modelID: "remote::mac-a::ollama/qwen3:8b")
            XCTFail("Expected RemoteInferenceError.unreachable")
        } catch let error as RemoteInferenceError {
            guard case .unreachable = error else {
                return XCTFail("Expected .unreachable, got \(error)")
            }
        }
        XCTAssertFalse(service.isLoaded)

        // 4) generate 后立即 cancel() 不挂起、不发起陈旧请求，且以 CancellationError 终止（不按静默 .success 误报）
        hostAHealthy.value = true
        try await service.load(modelID: "remote::mac-a::ollama/qwen3:8b")
        let countBeforeCancelledStream = hostARequestCount.value
        let stream = service.generate(prompt: "<|turn>user\nhi<turn|>\n<|turn>model\n")
        service.cancel()
        var cancelledChunks: [String] = []
        var preStartCancelError: Error?
        do {
            for try await chunk in stream {
                cancelledChunks.append(chunk)
            }
        } catch {
            preStartCancelError = error
        }
        XCTAssertTrue(cancelledChunks.isEmpty)
        XCTAssertTrue(preStartCancelError is CancellationError, "Pre-start cancelled stream must throw CancellationError")
        XCTAssertFalse(service.isGenerating)
        XCTAssertEqual(hostARequestCount.value, countBeforeCancelledStream)
    }

    func testRemoteInferenceServiceConcurrentCancelAndUnloadAreDataRaceFree() async throws {
        let host = "remote-race-\(UUID().uuidString.prefix(8).lowercased()).test"
        registeredStubHosts.append(host)

        StubURLProtocol.register(host: host) { request in
            let url = request.url!
            if url.path == "/v1/chat/completions" {
                let sse = [
                    "data: {\"choices\":[{\"delta\":{\"content\":\"chunk-1\"}}]}",
                    "data: {\"choices\":[{\"delta\":{\"content\":\"chunk-2\"}}]}",
                    "data: [DONE]",
                    "",
                ].joined(separator: "\n")
                let resp = HTTPURLResponse(
                    url: url,
                    statusCode: 200,
                    httpVersion: nil,
                    headerFields: ["Content-Type": "text/event-stream"]
                )!
                return (resp, Data(sse.utf8))
            }
            let body = url.path == "/v1/model/prepare" ? "{\"status\":\"loaded\"}" : "{\"data\":[]}"
            let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
            return (resp, Data(body.utf8))
        }

        let service = RemoteInferenceService(
            baseURL: URL(string: "http://\(host):11434/v1"),
            remoteModelName: "ollama/qwen3:8b",
            authToken: "tok-race",
            urlSession: StubURLProtocol.makeSession()
        )
        try await service.load(modelID: "remote::mac-race::ollama/qwen3:8b")

        for _ in 0..<12 {
            let stream = service.generate(prompt: "<|turn>user\nhi<turn|>\n<|turn>model\n")
            await withTaskGroup(of: Void.self) { group in
                group.addTask {
                    do {
                        for try await _ in stream {}
                    } catch {
                        // Cancellation or stream end
                    }
                }
                group.addTask {
                    service.cancel()
                    _ = service.isGenerating
                    _ = service.isLoaded
                    _ = service.stats.totalChunks
                    _ = service.statusMessage
                }
                group.addTask { @MainActor in
                    _ = service.isGenerating
                    _ = service.isLoading
                }
            }
        }

        await service.unloadAsync()
        XCTAssertFalse(service.isGenerating)
        XCTAssertFalse(service.isLoaded)
        XCTAssertFalse(service.isLoading)
    }

    func testRemoteInferenceServiceCancelDuringLoadAndUnloadAsyncNeverWedgesState() async throws {
        let host = "remote-lifecycle-\(UUID().uuidString.prefix(8).lowercased()).test"
        registeredStreamingStubHosts.append(host)

        let streamStarted = AsyncSignal()
        let streamCancelled = AsyncSignal()
        let allowStreamRelease = AsyncSignal()
        let onStreamCancelHook = LockedBox<(@Sendable () -> Void)?>(nil)
        let prepareEntered = AsyncSignal()
        let allowPrepareFinish = AsyncSignal()

        StreamingStubURLProtocol.register(host: host) { request, responder in
            let url = request.url!
            if url.path == "/v1/models" {
                let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
                responder.sendResponse(resp)
                responder.sendData(Data("{\"data\":[]}".utf8))
                responder.finish()
                return
            }
            if url.path == "/v1/model/prepare" {
                prepareEntered.signal()
                let sem = DispatchSemaphore(value: 0)
                responder.setCancelHandler { sem.signal() }
                Task {
                    await allowPrepareFinish.wait()
                    sem.signal()
                }
                _ = sem.wait(timeout: .now() + 3)
                guard !responder.isTerminated else { return }
                let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
                responder.sendResponse(resp)
                responder.sendData(Data("{\"status\":\"loaded\"}".utf8))
                responder.finish()
                return
            }
            if url.path == "/v1/chat/completions" {
                let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "text/event-stream"])!
                responder.sendResponse(resp)
                responder.sendData(Data("data: {\"choices\":[{\"delta\":{\"content\":\"chunk-1\"}}]}\n".utf8))
                streamStarted.signal()
                let sem = DispatchSemaphore(value: 0)
                responder.setCancelHandler {
                    onStreamCancelHook.value?()
                    streamCancelled.signal()
                    sem.signal()
                }
                Task {
                    await allowStreamRelease.wait()
                    sem.signal()
                }
                _ = sem.wait(timeout: .now() + 3)
                if !responder.isTerminated {
                    responder.sendData(Data("data: [DONE]\n".utf8))
                    responder.finish()
                }
                return
            }
            let resp = HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!
            responder.sendResponse(resp)
            responder.finish()
        }

        // 1) load(modelID:) 在途时调用 cancel()，绝对不得把 isLoading 永久卡死在 true
        let resolverEntered = AsyncSignal()
        let releaseResolver = AsyncSignal()
        let service1 = RemoteInferenceService(
            baseURL: nil,
            remoteModelName: "",
            authToken: nil,
            urlSession: StreamingStubURLProtocol.makeSession()
        )
        service1.endpointResolver = { _ in
            resolverEntered.signal()
            await releaseResolver.wait()
            return (URL(string: "http://\(host):11434/v1")!, "tok-1", "ollama/qwen3:8b")
        }
        allowPrepareFinish.signal()

        let loadTask1 = Task {
            try await service1.load(modelID: "remote::mac-1::ollama/qwen3:8b")
        }
        await resolverEntered.wait()
        XCTAssertTrue(service1.isLoading)

        service1.cancel()
        releaseResolver.signal()
        try await loadTask1.value
        XCTAssertFalse(service1.isLoading, "cancel() during load must never wedge isLoading == true")
        XCTAssertTrue(service1.isLoaded)

        // 2) 中途流式生成时并发触发 unloadAsync() + cancel()：unloadAsync 返回后 isLoaded 必须为 false 且 statusMessage 清空
        let stream = service1.generate(prompt: "<|turn>user\nhi<turn|>\n<|turn>model\n")
        let receivedFirst = AsyncSignal()
        let consumerTask = Task { () -> (chunks: [String], error: Error?) in
            var chunks: [String] = []
            do {
                for try await chunk in stream {
                    chunks.append(chunk)
                    receivedFirst.signal()
                }
                return (chunks, nil)
            } catch {
                return (chunks, error)
            }
        }
        await streamStarted.wait()
        await receivedFirst.wait()
        XCTAssertTrue(service1.isGenerating)

        // 保证 cancel() 确定性地插队在 unloadAsync() 挂起等待 taskToCancel?.value 期间执行
        onStreamCancelHook.value = {
            service1.cancel()
        }
        let unloadTask = Task {
            await service1.unloadAsync()
        }
        let didCancelStream = await streamCancelled.wait(timeoutSeconds: 3.0)
        XCTAssertTrue(didCancelStream, "unloadAsync must terminate the active streaming HTTP request")
        allowStreamRelease.signal()
        await unloadTask.value
        let outcome = await consumerTask.value
        XCTAssertEqual(outcome.chunks, ["chunk-1"])
        XCTAssertTrue(
            outcome.error is CancellationError,
            "Aborted stream during unloadAsync()+cancel() must throw CancellationError rather than finishing silently"
        )
        XCTAssertFalse(service1.isLoaded, "cancel() interleaved with unloadAsync() must never leave isLoaded == true")
        XCTAssertFalse(service1.isLoading)
        XCTAssertFalse(service1.isGenerating)
        XCTAssertEqual(service1.statusMessage, "")
    }

    func testRemoteInferenceServiceSupersededLoadDoesNotClobberStatusAndTaskCancelThrowsCancellationError() async throws {
        let host = "remote-stale-\(UUID().uuidString.prefix(8).lowercased()).test"
        registeredStreamingStubHosts.append(host)

        let modelsGate = LockedBox(false)
        let modelsEntered = AsyncSignal()
        let prepareEntered = AsyncSignal()
        let releasePrepare = AsyncSignal()

        StreamingStubURLProtocol.register(host: host) { request, responder in
            let url = request.url!
            if url.path == "/v1/models" {
                if modelsGate.value {
                    modelsEntered.signal()
                    let sem = DispatchSemaphore(value: 0)
                    responder.setCancelHandler { sem.signal() }
                    _ = sem.wait(timeout: .now() + 3)
                    return
                }
                let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
                responder.sendResponse(resp)
                responder.sendData(Data("{\"data\":[]}".utf8))
                responder.finish()
                return
            }
            if url.path == "/v1/model/prepare" {
                prepareEntered.signal()
                let sem = DispatchSemaphore(value: 0)
                Task {
                    await releasePrepare.wait()
                    sem.signal()
                }
                _ = sem.wait(timeout: .now() + 3)
                guard !responder.isTerminated else { return }
                let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
                responder.sendResponse(resp)
                responder.sendData(Data("{\"status\":\"loaded\"}".utf8))
                responder.finish()
                return
            }
            let resp = HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!
            responder.sendResponse(resp)
            responder.finish()
        }

        let service = RemoteInferenceService(
            baseURL: URL(string: "http://\(host):11434/v1"),
            remoteModelName: "ollama/qwen3:8b",
            authToken: "tok-stale",
            urlSession: StreamingStubURLProtocol.makeSession()
        )

        // 1) load 在 /v1/model/prepare 期间被 unload() 抢占，prepare 延迟返回 200 不得覆写 statusMessage
        let staleLoad = Task {
            try await service.load(modelID: "remote::mac-a::ollama/qwen3:8b")
        }
        await prepareEntered.wait()
        service.unload()
        XCTAssertEqual(service.statusMessage, "")

        releasePrepare.signal()
        do {
            try await staleLoad.value
            XCTFail("Expected CancellationError for superseded load")
        } catch is CancellationError {
            // expected
        }
        XCTAssertFalse(service.isLoaded)
        XCTAssertFalse(service.isLoading)
        XCTAssertEqual(service.statusMessage, "", "Superseded load must never overwrite unloaded statusMessage")

        // 2) 外部 Task.cancel() 取消在途 /v1/models 探测时必须抛出 CancellationError 而非 RemoteInferenceError.unreachable
        modelsGate.value = true
        let cancelledLoad = Task {
            try await service.load(modelID: "remote::mac-a::ollama/qwen3:8b")
        }
        await modelsEntered.wait()
        cancelledLoad.cancel()
        do {
            try await cancelledLoad.value
            XCTFail("Expected CancellationError when load task is cancelled")
        } catch is CancellationError {
            // expected
        }
        XCTAssertFalse(service.isLoading)
        XCTAssertFalse(service.isLoaded)
    }

    func testRemoteInferenceServiceOverlappingStreamsPreserveNewerStatsAndEmitObservationUpdates() async throws {
        let host = "remote-obs-\(UUID().uuidString.prefix(8).lowercased()).test"
        registeredStreamingStubHosts.append(host)

        let requestIndex = LockedBox(0)
        let firstStreamEntered = AsyncSignal()
        let firstStreamCancelled = AsyncSignal()
        let allowFirstFinish = AsyncSignal()

        StreamingStubURLProtocol.register(host: host) { request, responder in
            let url = request.url!
            if url.path == "/v1/models" {
                let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
                responder.sendResponse(resp)
                responder.sendData(Data("{\"data\":[]}".utf8))
                responder.finish()
                return
            }
            if url.path == "/v1/model/prepare" {
                let resp = HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!
                responder.sendResponse(resp)
                responder.finish()
                return
            }
            if url.path == "/v1/chat/completions" {
                let idx = requestIndex.withValue { count -> Int in
                    count += 1
                    return count
                }
                let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "text/event-stream"])!
                responder.sendResponse(resp)
                if idx == 1 {
                    firstStreamEntered.signal()
                    let sem = DispatchSemaphore(value: 0)
                    responder.setCancelHandler {
                        firstStreamCancelled.signal()
                        sem.signal()
                    }
                    Task {
                        await allowFirstFinish.wait()
                        sem.signal()
                    }
                    _ = sem.wait(timeout: .now() + 3)
                    if !responder.isTerminated {
                        responder.sendData(Data("data: [DONE]\n".utf8))
                        responder.finish()
                    }
                    return
                }
                let sse = [
                    "data: {\"choices\":[{\"delta\":{\"content\":\"A\"}}]}",
                    "data: {\"choices\":[{\"delta\":{\"content\":\"B\"}}]}",
                    "data: [DONE]",
                    "",
                ].joined(separator: "\n")
                responder.sendData(Data(sse.utf8))
                responder.finish()
                return
            }
            let resp = HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!
            responder.sendResponse(resp)
            responder.finish()
        }

        let service = RemoteInferenceService(
            baseURL: nil,
            remoteModelName: "ollama/qwen3:8b",
            authToken: "tok-obs",
            urlSession: StreamingStubURLProtocol.makeSession()
        )

        // 1) 验证 @Observable withObservationTracking 真实触发属性变更通知
        let baseURLChanged = AsyncSignal()
        withObservationTracking {
            _ = service.baseURL
        } onChange: {
            baseURLChanged.signal()
        }
        service.baseURL = URL(string: "http://\(host):11434/v1")
        await baseURLChanged.wait()

        let isLoadedChanged = AsyncSignal()
        let statusChanged = AsyncSignal()
        withObservationTracking {
            _ = service.isLoaded
        } onChange: {
            isLoadedChanged.signal()
        }
        withObservationTracking {
            _ = service.statusMessage
        } onChange: {
            statusChanged.signal()
        }
        try await service.load(modelID: "remote::mac-obs::ollama/qwen3:8b")
        await isLoadedChanged.wait()
        await statusChanged.wait()

        // 2) 重叠流：stream 1 挂起期间直接启动 stream 2 → 必须取消旧流，且旧流退场绝不得把新流 stats.totalChunks 覆盖回 0
        let statsChanged = AsyncSignal()
        withObservationTracking {
            _ = service.stats
        } onChange: {
            statsChanged.signal()
        }

        let stream1 = service.generate(prompt: "<|turn>user\nfirst<turn|>\n<|turn>model\n")
        let task1 = Task {
            for try await _ in stream1 {}
        }
        await firstStreamEntered.wait()

        let stream2 = service.generate(prompt: "<|turn>user\nsecond<turn|>\n<|turn>model\n")
        var stream2Output = ""
        for try await chunk in stream2 {
            stream2Output += chunk
        }
        let firstWasCancelled = await firstStreamCancelled.wait(timeoutSeconds: 3.0)
        XCTAssertTrue(firstWasCancelled, "Starting a second stream must cancel the superseded stream task")
        allowFirstFinish.signal()
        _ = try? await task1.value
        let didObserveStats = await statsChanged.wait(timeoutSeconds: 2.0)
        XCTAssertTrue(didObserveStats)

        XCTAssertEqual(stream2Output, "AB")
        XCTAssertEqual(service.stats.totalChunks, 2, "Superseded stream teardown must not clobber newer stream stats")
        XCTAssertFalse(service.isGenerating)
    }

    // MARK: - ZIP Binary Builder Helpers

    private struct ZipBuilderEntry {
        let name: String
        let method: UInt16
        let payload: Data
        let uncompressedSize: Int
        var crc32: UInt32? = nil
        var flags: UInt16 = 0
        var externalAttributes: UInt32 = 0
        var useDataDescriptor: Bool = false
    }

    private func buildZipArchive(entries: [ZipBuilderEntry]) -> Data {
        var archive = Data()
        var centralDirectory = Data()

        for entry in entries {
            let nameData = Data(entry.name.utf8)
            let localOffset = UInt32(archive.count)
            let resolvedCRC32 = entry.crc32 ?? ZipExtractor.crc32Checksum(of: entry.payload)
            let lfhCRC32: UInt32 = entry.useDataDescriptor ? 0 : resolvedCRC32
            let lfhCompSize: UInt32 = entry.useDataDescriptor ? 0 : UInt32(entry.payload.count)
            let lfhUncompSize: UInt32 = entry.useDataDescriptor ? 0 : UInt32(entry.uncompressedSize)

            // Local File Header (30 bytes + name)
            appendUInt32LE(0x04034b50, to: &archive)
            appendUInt16LE(20, to: &archive)                      // version needed
            appendUInt16LE(entry.flags, to: &archive)             // flags
            appendUInt16LE(entry.method, to: &archive)            // compression method
            appendUInt16LE(0, to: &archive)                       // mod time
            appendUInt16LE(0, to: &archive)                       // mod date
            appendUInt32LE(lfhCRC32, to: &archive)                // crc32
            appendUInt32LE(lfhCompSize, to: &archive)
            appendUInt32LE(lfhUncompSize, to: &archive)
            appendUInt16LE(UInt16(nameData.count), to: &archive)
            appendUInt16LE(0, to: &archive)                       // extra len
            archive.append(nameData)
            archive.append(entry.payload)
            if entry.useDataDescriptor {
                appendUInt32LE(0x08074b50, to: &archive)
                appendUInt32LE(resolvedCRC32, to: &archive)
                appendUInt32LE(UInt32(entry.payload.count), to: &archive)
                appendUInt32LE(UInt32(entry.uncompressedSize), to: &archive)
            }

            // Central Directory Header (46 bytes + name)
            appendUInt32LE(0x02014b50, to: &centralDirectory)
            appendUInt16LE(20, to: &centralDirectory)             // version made by
            appendUInt16LE(20, to: &centralDirectory)             // version needed
            appendUInt16LE(entry.flags, to: &centralDirectory)    // flags
            appendUInt16LE(entry.method, to: &centralDirectory)
            appendUInt16LE(0, to: &centralDirectory)              // mod time
            appendUInt16LE(0, to: &centralDirectory)              // mod date
            appendUInt32LE(resolvedCRC32, to: &centralDirectory)  // crc32
            appendUInt32LE(UInt32(entry.payload.count), to: &centralDirectory)
            appendUInt32LE(UInt32(entry.uncompressedSize), to: &centralDirectory)
            appendUInt16LE(UInt16(nameData.count), to: &centralDirectory)
            appendUInt16LE(0, to: &centralDirectory)              // extra len
            appendUInt16LE(0, to: &centralDirectory)              // comment len
            appendUInt16LE(0, to: &centralDirectory)              // disk start
            appendUInt16LE(0, to: &centralDirectory)              // internal attrs
            appendUInt32LE(entry.externalAttributes, to: &centralDirectory) // external attrs
            appendUInt32LE(localOffset, to: &centralDirectory)
            centralDirectory.append(nameData)
        }

        let cdOffset = UInt32(archive.count)
        let cdSize = UInt32(centralDirectory.count)
        archive.append(centralDirectory)

        // End of Central Directory Record (22 bytes)
        appendUInt32LE(0x06054b50, to: &archive)
        appendUInt16LE(0, to: &archive)
        appendUInt16LE(0, to: &archive)
        appendUInt16LE(UInt16(entries.count), to: &archive)
        appendUInt16LE(UInt16(entries.count), to: &archive)
        appendUInt32LE(cdSize, to: &archive)
        appendUInt32LE(cdOffset, to: &archive)
        appendUInt16LE(0, to: &archive)

        return archive
    }

    private func rawDeflate(_ source: Data) throws -> Data {
        let destCount = max(64, source.count * 2)
        var dest = Data(count: destCount)
        let encodedSize = dest.withUnsafeMutableBytes { outBuf -> Int in
            guard let outBase = outBuf.bindMemory(to: UInt8.self).baseAddress else { return 0 }
            return source.withUnsafeBytes { inBuf -> Int in
                guard let inBase = inBuf.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                return compression_encode_buffer(
                    outBase, destCount,
                    inBase, source.count,
                    nil,
                    COMPRESSION_ZLIB
                )
            }
        }
        XCTAssertGreaterThan(encodedSize, 0)
        return dest.prefix(encodedSize)
    }

    private func appendUInt16LE(_ value: UInt16, to data: inout Data) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    private func appendUInt32LE(_ value: UInt32, to data: inout Data) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }
}
