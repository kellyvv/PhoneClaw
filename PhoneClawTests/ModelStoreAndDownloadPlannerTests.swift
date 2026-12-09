import Foundation
import PhoneClawCore
import XCTest
@testable import PhoneClaw

final class ModelStoreAndDownloadPlannerTests: XCTestCase {

    private var tempDirs: [URL] = []
    private var isolatedSuites: [String] = []
    private var registeredStubHosts: [String] = []
    private var registeredStreamingHosts: [String] = []
    private var activeURLSessions: [URLSession] = []
    private var activeBackgroundSessions: [BackgroundDownloadSession] = []
    private var savedLanguage: AppLanguage = .auto

    override func setUp() {
        super.setUp()
        savedLanguage = LanguageService.shared.current.raw
        LanguageService.shared.setTemporaryLanguageForCurrentProcess(.zhHans)
    }

    override func tearDown() {
        ModelPaths.documentsRootOverride = nil

        for session in activeURLSessions {
            session.invalidateAndCancel()
        }
        activeURLSessions.removeAll()

        for bg in activeBackgroundSessions {
            bg.invalidateAndCancel()
        }
        activeBackgroundSessions.removeAll()

        for host in registeredStubHosts {
            StubURLProtocol.unregister(host: host)
        }
        registeredStubHosts.removeAll()

        for host in registeredStreamingHosts {
            StreamingStubURLProtocol.unregister(host: host)
        }
        registeredStreamingHosts.removeAll()

        for dir in tempDirs {
            try? FileManager.default.removeItem(at: dir)
        }
        tempDirs.removeAll()

        for suite in isolatedSuites {
            UserDefaults.standard.removePersistentDomain(forName: suite)
        }
        isolatedSuites.removeAll()

        LanguageService.shared.setTemporaryLanguageForCurrentProcess(savedLanguage)
        super.tearDown()
    }

    // MARK: - Helpers

    private func makeTempDir(prefix: String = "ModelStoreTests") throws -> URL {
        let dir = try TestTempDirectory.make(prefix: prefix)
        tempDirs.append(dir)
        return dir
    }

    private func makeIsolatedDefaults() -> UserDefaults {
        let suite = "ai.phoneclaw.tests.modelstore.\(UUID().uuidString)"
        isolatedSuites.append(suite)
        return UserDefaults(suiteName: suite)!
    }

    private func makeStubDownloadSessions() -> (urlSession: URLSession, backgroundSession: BackgroundDownloadSession) {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        let urlSession = URLSession(configuration: config)
        let bgSession = BackgroundDownloadSession(configuration: config)
        activeURLSessions.append(urlSession)
        activeBackgroundSessions.append(bgSession)
        return (urlSession, bgSession)
    }

    private func makeStreamingDownloadSessions() -> (urlSession: URLSession, backgroundSession: BackgroundDownloadSession) {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StreamingStubURLProtocol.self]
        let urlSession = URLSession(configuration: config)
        let bgSession = BackgroundDownloadSession(configuration: config)
        activeURLSessions.append(urlSession)
        activeBackgroundSessions.append(bgSession)
        return (urlSession, bgSession)
    }

    private func makeTestDescriptor(
        id: String = "test-model-1",
        fileName: String = "test-model.litertlm",
        expectedFileSize: Int64 = 1024,
        downloadURLs: [URL] = [URL(string: "https://modelstore.test/test-model.litertlm")!],
        companionFiles: [CompanionFile] = []
    ) -> ModelDescriptor {
        ModelDescriptor(
            id: id,
            displayName: "Test Model",
            family: .gemma4,
            artifactKind: companionFiles.isEmpty ? .litertlmFile : .ggufBundle,
            downloadURLs: downloadURLs,
            fileName: fileName,
            expectedFileSize: expectedFileSize,
            companionFiles: companionFiles,
            capabilities: ModelCapabilities(),
            runtimeProfile: MLXModelProfiles.gemma4_e2b
        )
    }

    /// 构造标准无压缩（stored）ZIP，供 companion 归档解压链路测试。
    private func makeStoredZip(entries: [(name: String, data: Data)]) -> Data {
        func appendLE16(_ v: UInt16, to data: inout Data) {
            var le = v.littleEndian
            data.append(Data(bytes: &le, count: 2))
        }
        func appendLE32(_ v: UInt32, to data: inout Data) {
            var le = v.littleEndian
            data.append(Data(bytes: &le, count: 4))
        }
        func crc32(_ bytes: Data) -> UInt32 {
            var crc: UInt32 = 0xFFFF_FFFF
            for byte in bytes {
                crc ^= UInt32(byte)
                for _ in 0..<8 {
                    let mask = UInt32(bitPattern: -Int32(crc & 1))
                    crc = (crc >> 1) ^ (0xEDB8_8320 & mask)
                }
            }
            return ~crc
        }

        var archive = Data()
        var centralDirectory = Data()
        for entry in entries {
            let nameData = Data(entry.name.utf8)
            let checksum = crc32(entry.data)
            let localOffset = UInt32(archive.count)

            appendLE32(0x0403_4B50, to: &archive)
            appendLE16(20, to: &archive)
            appendLE16(0, to: &archive)
            appendLE16(0, to: &archive) // stored
            appendLE16(0, to: &archive)
            appendLE16(0, to: &archive)
            appendLE32(checksum, to: &archive)
            appendLE32(UInt32(entry.data.count), to: &archive)
            appendLE32(UInt32(entry.data.count), to: &archive)
            appendLE16(UInt16(nameData.count), to: &archive)
            appendLE16(0, to: &archive)
            archive.append(nameData)
            archive.append(entry.data)

            appendLE32(0x0201_4B50, to: &centralDirectory)
            appendLE16(20, to: &centralDirectory)
            appendLE16(20, to: &centralDirectory)
            appendLE16(0, to: &centralDirectory)
            appendLE16(0, to: &centralDirectory)
            appendLE16(0, to: &centralDirectory)
            appendLE16(0, to: &centralDirectory)
            appendLE32(checksum, to: &centralDirectory)
            appendLE32(UInt32(entry.data.count), to: &centralDirectory)
            appendLE32(UInt32(entry.data.count), to: &centralDirectory)
            appendLE16(UInt16(nameData.count), to: &centralDirectory)
            appendLE16(0, to: &centralDirectory)
            appendLE16(0, to: &centralDirectory)
            appendLE16(0, to: &centralDirectory)
            appendLE16(0, to: &centralDirectory)
            appendLE32(0, to: &centralDirectory)
            appendLE32(localOffset, to: &centralDirectory)
            centralDirectory.append(nameData)
        }

        let cdOffset = UInt32(archive.count)
        archive.append(centralDirectory)
        appendLE32(0x0605_4B50, to: &archive)
        appendLE16(0, to: &archive)
        appendLE16(0, to: &archive)
        appendLE16(UInt16(entries.count), to: &archive)
        appendLE16(UInt16(entries.count), to: &archive)
        appendLE32(UInt32(centralDirectory.count), to: &archive)
        appendLE32(cdOffset, to: &archive)
        appendLE16(0, to: &archive)
        return archive
    }

    // MARK: - 1. ModelPaths 路径解析与隔离覆写

    func testModelPathsDefaultAndOverride() throws {
        ModelPaths.documentsRootOverride = nil
        let defaultRoot = ModelPaths.documentsRoot()
        XCTAssertEqual(defaultRoot.lastPathComponent, "models")
        XCTAssertTrue(defaultRoot.hasDirectoryPath)

        let customRoot = try makeTempDir(prefix: "ModelPathsOverride")
        ModelPaths.documentsRootOverride = customRoot
        XCTAssertEqual(ModelPaths.documentsRoot(), customRoot)

        ModelPaths.documentsRootOverride = nil
        XCTAssertEqual(ModelPaths.documentsRoot(), defaultRoot)
    }

    // MARK: - 2. LiveDownloadPlanner 固化清单、Tree API、前缀过滤、目录递归与安全防御

    func testLiveDownloadPlannerBakedManifestSourcesTotalBytesAndValidation() async throws {
        let asset = LiveModelAsset(
            id: "test-baked",
            displayName: "Test Baked",
            directoryName: "test-baked-dir",
            repositoryID: "owner/repo",
            modelScopeRepositoryID: "msowner/msrepo",
            repositoryPathPrefix: "sub prefix",
            requiredFiles: ["model.onnx", "dir/meta.json"],
            excludePatterns: [],
            downloadManifest: [
                .init("model.onnx", expectedSize: 500),
                .init("dir/meta.json", expectedSize: 250)
            ]
        )

        let plan = try await LiveDownloadPlanner.makePlan(for: asset)
        XCTAssertEqual(plan.listingHost, "manifest")
        XCTAssertEqual(plan.totalBytes, 750)
        XCTAssertEqual(plan.files.count, 2)
        XCTAssertEqual(plan.files[0].sources.map(\.label), ["modelscope.cn", "huggingface.co"])
        XCTAssertEqual(plan.files[0].sources[0].priority, 0)
        XCTAssertEqual(plan.files[0].sources[1].priority, 1)
        XCTAssertTrue(plan.files[0].sources[0].url.absoluteString.contains("sub%20prefix/model.onnx"))

        let destination = try makeTempDir(prefix: "LivePlanDest")
        let dlAsset = plan.downloadAsset(destinationDirectory: destination, preservesWorkspaceOnCompletion: true)
        XCTAssertEqual(dlAsset.id, "test-baked")
        XCTAssertTrue(dlAsset.preservesWorkspaceOnCompletion)

        // 含未知体积条目或 <= 0 体积时 totalBytes 应为 nil，且仅无 ModelScope 时只生成 HuggingFace 源
        let unknownSizeAsset = LiveModelAsset(
            id: "test-unknown-size",
            displayName: "Unknown Size",
            directoryName: "unknown-dir",
            repositoryID: "owner/repo",
            requiredFiles: ["a.bin"],
            excludePatterns: [],
            downloadManifest: [.init("a.bin", expectedSize: 0)]
        )
        let unknownPlan = try await LiveDownloadPlanner.makePlan(for: unknownSizeAsset)
        XCTAssertNil(unknownPlan.totalBytes)
        XCTAssertEqual(unknownPlan.files[0].sources.map(\.label), ["huggingface.co"])

        // 固化清单缺必需文件应立刻失败（防止下载残缺资产）
        let incompleteManifestAsset = LiveModelAsset(
            id: "test-incomplete-manifest",
            displayName: "Incomplete",
            directoryName: "incomplete-dir",
            repositoryID: "owner/repo",
            requiredFiles: ["required.onnx"],
            excludePatterns: [],
            downloadManifest: [.init("other.txt", expectedSize: 10)]
        )
        do {
            _ = try await LiveDownloadPlanner.makePlan(for: incompleteManifestAsset)
            XCTFail("Expected missing required file error")
        } catch let DownloadFailure.invalidResponse(message) {
            XCTAssertTrue(message.contains("missing required files"))
        }

        // 固化清单包含原生二进制或路径穿越应被红线拦截
        let evilAssets: [LiveModelAsset] = [
            LiveModelAsset(
                id: "evil-dylib",
                displayName: "Evil",
                directoryName: "evil-dir",
                repositoryID: "owner/repo",
                requiredFiles: ["libfoo.dylib"],
                excludePatterns: [],
                downloadManifest: [.init("libfoo.dylib", expectedSize: 100)]
            ),
            LiveModelAsset(
                id: "evil-framework",
                displayName: "EvilFW",
                directoryName: "evil-fw-dir",
                repositoryID: "owner/repo",
                requiredFiles: ["Bad.framework/Bad"],
                excludePatterns: [],
                downloadManifest: [.init("Bad.framework/Bad", expectedSize: 100)]
            ),
            LiveModelAsset(
                id: "evil-traversal",
                displayName: "EvilTrav",
                directoryName: "evil-trav-dir",
                repositoryID: "owner/repo",
                requiredFiles: ["../escape.bin"],
                excludePatterns: [],
                downloadManifest: [.init("../escape.bin", expectedSize: 100)]
            )
        ]
        for evil in evilAssets {
            do {
                _ = try await LiveDownloadPlanner.makePlan(for: evil)
                XCTFail("Expected native binary / traversal rejection for \(evil.id)")
            } catch is DownloadFailure {
                // expected
            }
        }

        // 所有内置 LiveModelDefinition 资产均能合法生成下载计划
        let builtIns = [
            LiveModelDefinition.asr,
            LiveModelDefinition.asrJA,
            LiveModelDefinition.tts,
            LiveModelDefinition.vad,
            LiveModelDefinition.asrEN,
            LiveModelDefinition.ttsEN,
            LiveModelDefinition.ttsPiperPlusJA,
            LiveModelDefinition.ttsJA
        ]
        let builtInPlans = try await LiveDownloadPlanner.makePlans(for: builtIns)
        XCTAssertEqual(builtInPlans.count, builtIns.count)
    }

    func testLiveDownloadPlannerTreeAPIPrefixExcludesWhitelistAndDirectoryWalkFallback() async throws {
        let host = "huggingface.co"
        registeredStubHosts.append(host)

        // 回归测试：repositoryPathPrefix 非空时，excludePatterns 与 requiredFiles 白名单必须按剥离前缀后的 local 路径判定，
        // 且目录排除 "graphs/" 不得误杀同前缀文件 "graphs_v2.json"
        StubURLProtocol.register(host: host) { request in
            let url = request.url!
            let path = url.path
            let query = url.query ?? ""
            func jsonResponse(_ items: [[String: Any]]) -> (HTTPURLResponse, Data) {
                let data = try! JSONSerialization.data(withJSONObject: items)
                let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
                return (resp, data)
            }

            if path.contains("/owner/prefixed/tree/main"), query.contains("recursive=true") {
                return jsonResponse([
                    ["type": "file", "path": "other-asset/ignored.onnx", "size": 10],
                    ["type": "file", "path": "voice-pkg/model.onnx", "size": 1000],
                    ["type": "file", "path": "voice-pkg/espeak-ng-data/en_dict", "size": 200],
                    ["type": "file", "path": "voice-pkg/espeak-ng-data/fr_dict", "size": 200],
                    ["type": "file", "path": "voice-pkg/graphs/debug.bin", "size": 50],
                    ["type": "file", "path": "voice-pkg/graphs_v2.json", "size": 80],
                    ["type": "file", "path": "voice-pkg/README.md", "size": 30]
                ])
            }

            // Directory walk fallback：recursive=true 返回 404，逐层目录遍历成功且去重自循环目录
            if path.contains("/owner/walk/tree/main"), query.contains("recursive=true") {
                let resp = HTTPURLResponse(url: url, statusCode: 404, httpVersion: "HTTP/1.1", headerFields: nil)!
                return (resp, Data())
            }
            if path.hasSuffix("/owner/walk/tree/main") {
                return jsonResponse([
                    ["type": "file", "path": "tokens.txt", "size": 12],
                    ["type": "directory", "path": "sub"]
                ])
            }
            if path.hasSuffix("/owner/walk/tree/main/sub") {
                return jsonResponse([
                    ["type": "file", "path": "sub/weights.bin", "size": 40],
                    ["type": "directory", "path": "sub"] // 模拟环路，应被 visitedDirectories 剪枝
                ])
            }

            // 超深目录嵌套：触发 maxDirectoryWalkDepth 防御
            if path.contains("/owner/deep/tree/main"), query.contains("recursive=true") {
                let resp = HTTPURLResponse(url: url, statusCode: 404, httpVersion: "HTTP/1.1", headerFields: nil)!
                return (resp, Data())
            }
            if path.contains("/owner/deep/tree/main") {
                let suffix = path.components(separatedBy: "/owner/deep/tree/main").last ?? ""
                let nextPath = suffix.isEmpty ? "d1" : "\(suffix.dropFirst())/d"
                return jsonResponse([["type": "directory", "path": nextPath]])
            }

            let resp = HTTPURLResponse(url: url, statusCode: 500, httpVersion: "HTTP/1.1", headerFields: nil)!
            return (resp, Data())
        }

        let session = StubURLProtocol.makeSession()
        activeURLSessions.append(session)

        // 1) Prefix + requiredFiles whitelist + excludePatterns 精确匹配验证
        let prefixedAsset = LiveModelAsset(
            id: "tree-prefixed",
            displayName: "Tree Prefixed",
            directoryName: "tree-prefixed",
            repositoryID: "owner/prefixed",
            repositoryPathPrefix: "voice-pkg",
            requiredFiles: ["model.onnx", "espeak-ng-data/en_dict"],
            excludePatterns: ["README.md", "*_dict", "graphs/"],
            downloadManifest: nil
        )
        let prefixedPlan = try await LiveDownloadPlanner.makePlan(for: prefixedAsset, session: session)
        XCTAssertEqual(prefixedPlan.listingHost, "huggingface.co")
        XCTAssertEqual(
            prefixedPlan.files.map(\.relativePath),
            ["espeak-ng-data/en_dict", "graphs_v2.json", "model.onnx"],
            "en_dict must survive *_dict via requiredFiles whitelist; graphs_v2.json must survive graphs/ exclude; fr_dict/graphs/debug.bin/README.md/other-asset must be filtered"
        )
        XCTAssertEqual(prefixedPlan.totalBytes, 1280)

        // 2) Recursive API 404 → 自动回退逐层目录遍历 + 环路剪枝
        let walkAsset = LiveModelAsset(
            id: "tree-walk",
            displayName: "Tree Walk",
            directoryName: "tree-walk",
            repositoryID: "owner/walk",
            requiredFiles: ["tokens.txt", "sub"],
            excludePatterns: [],
            downloadManifest: nil
        )
        let walkPlan = try await LiveDownloadPlanner.makePlan(for: walkAsset, session: session)
        XCTAssertEqual(walkPlan.files.map(\.relativePath), ["sub/weights.bin", "tokens.txt"])

        // 3) 超过最大目录深度（> 8）抛出 invalidResponse
        let deepAsset = LiveModelAsset(
            id: "tree-deep",
            displayName: "Tree Deep",
            directoryName: "tree-deep",
            repositoryID: "owner/deep",
            requiredFiles: ["x.bin"],
            excludePatterns: [],
            downloadManifest: nil
        )
        do {
            _ = try await LiveDownloadPlanner.makePlan(for: deepAsset, session: session)
            XCTFail("Expected max directory walk depth error")
        } catch let DownloadFailure.invalidResponse(message) {
            XCTAssertTrue(message.contains("maximum depth"))
        }
    }

    // MARK: - 3. LiteRTModelStore 合规红线、CoreML 存量清理、下载/解压/取消/校验与删除

    @MainActor
    func testLiteRTModelStoreNativeBinaryGuardDoesNotCrashAndBlocksAllForbiddenVariants() {
        let valid = makeTestDescriptor(fileName: "gemma4.litertlm")
        XCTAssertNoThrow(try LiteRTModelStore.assertNoNativeBinaryDownloads(in: valid))

        let forbiddenNames = [
            "Runtime.framework",
            "Lib.xcframework",
            "libhack.dylib",
            "libnative.so",
            "libnative.so.1",
            "libstatic.a",
            "Plug.bundle",
            "Nested.framework/Nested",
            "../escape.litertlm"
        ]
        for badName in forbiddenNames {
            let descriptor = makeTestDescriptor(fileName: badName)
            XCTAssertThrowsError(try LiteRTModelStore.assertNoNativeBinaryDownloads(in: descriptor)) { error in
                guard case InstallerError.forbiddenNativeBinaryDownload = error else {
                    return XCTFail("Unexpected error for \(badName): \(error)")
                }
            }
        }

        // companion 的 extractedDirectoryName 同样受检
        let badExtractedCompanion = CompanionFile(
            role: .coreMLVisionEncoder,
            fileName: "vision.zip",
            downloadURLs: [URL(string: "https://example.com/vision.zip")!],
            expectedFileSize: 100,
            archive: .zip,
            extractedDirectoryName: "Evil.framework",
            isRequired: false
        )
        let badCompanionModel = makeTestDescriptor(companionFiles: [badExtractedCompanion])
        XCTAssertThrowsError(try LiteRTModelStore.assertNoNativeBinaryDownloads(in: badCompanionModel))
    }

    @MainActor
    func testLiteRTModelStoreObsoleteCoreMLV46CleanupPreservesMainResumeAndIsIdempotent() throws {
        let modelsDir = try makeTempDir(prefix: "LiteRTCleanup")
        let defaults = makeIsolatedDefaults()
        let fm = FileManager.default

        // 放置旧版 CoreML 残留文件/目录
        let obsoleteZip = modelsDir.appendingPathComponent("coreml_minicpmv46_vit_all_f32.mlmodelc.zip")
        let obsoleteCompiledDir = modelsDir.appendingPathComponent("coreml_minicpmv46_vit_all_f32.mlmodelc", isDirectory: true)
        try Data("zip".utf8).write(to: obsoleteZip)
        try fm.createDirectory(at: obsoleteCompiledDir, withIntermediateDirectories: true)

        // 放置 V4.6 下载工作区：包含主模型 .part（必须保留）与 coreml .part/.resumeData（必须删除）
        let workspaceDir = modelsDir
            .appendingPathComponent(DownloadManifestStore.workspaceDirectoryName, isDirectory: true)
            .appendingPathComponent("minicpm-v-4_6-q4_k_m", isDirectory: true)
        try fm.createDirectory(at: workspaceDir, withIntermediateDirectories: true)

        let keepPart = workspaceDir.appendingPathComponent("MiniCPM-V-4_6.gguf.part")
        let dropPart = workspaceDir.appendingPathComponent("coreml_minicpmv46_vit_all_f32.mlmodelc.zip.part")
        let dropResume = workspaceDir.appendingPathComponent("coreml_minicpmv46_vit_all_f32.mlmodelc.zip.resumeData")
        try Data("main-llm-partial".utf8).write(to: keepPart)
        try Data("coreml-partial".utf8).write(to: dropPart)
        try Data("coreml-resume".utf8).write(to: dropResume)

        // 写入含主模型 + coreml 条目的 manifest.json
        let now = Date()
        let manifest = DownloadManifest(
            schemaVersion: DownloadManifest.currentSchemaVersion,
            assetID: "minicpm-v-4_6-q4_k_m",
            createdAt: now,
            updatedAt: now,
            files: [
                DownloadManifestFile(
                    relativePath: "MiniCPM-V-4_6.gguf",
                    state: .paused,
                    downloadedBytes: 1024,
                    expectedBytes: 2048,
                    selectedSourceLabel: "ModelScope",
                    metadata: nil
                ),
                DownloadManifestFile(
                    relativePath: "coreml_minicpmv46_vit_all_f32.mlmodelc.zip",
                    state: .paused,
                    downloadedBytes: 512,
                    expectedBytes: 1024,
                    selectedSourceLabel: "ModelScope",
                    metadata: nil
                )
            ]
        )
        let manifestURL = workspaceDir.appendingPathComponent(DownloadManifestStore.manifestFileName)
        try JSONEncoder.downloadManifestEncoder.encode(manifest).write(to: manifestURL)

        let _ = LiteRTModelStore(
            modelsDirectory: modelsDir,
            defaults: defaults,
            models: [],
            registerBackgroundSession: false
        )

        XCTAssertTrue(defaults.bool(forKey: PhoneClawDefaultsKeys.coreMLV46Cleanup))
        XCTAssertFalse(fm.fileExists(atPath: obsoleteZip.path))
        XCTAssertFalse(fm.fileExists(atPath: obsoleteCompiledDir.path))
        XCTAssertFalse(fm.fileExists(atPath: dropPart.path))
        XCTAssertFalse(fm.fileExists(atPath: dropResume.path))
        XCTAssertTrue(fm.fileExists(atPath: keepPart.path), "Main LLM partial download must be preserved")

        let rewritten = try JSONDecoder.downloadManifestDecoder.decode(DownloadManifest.self, from: Data(contentsOf: manifestURL))
        XCTAssertEqual(rewritten.files.map(\.relativePath), ["MiniCPM-V-4_6.gguf"])
    }

    @MainActor
    func testLiteRTModelStoreArtifactValidationPurgeInstallArchiveCompanionRemoveAndErrors() async throws {
        let modelsDir = try makeTempDir(prefix: "LiteRTStoreInstall")
        let defaults = makeIsolatedDefaults()
        let host = "litert-store.test"
        registeredStubHosts.append(host)

        let primaryBytes = Data(repeating: 0x41, count: 2048)
        let companionBytes = Data(repeating: 0x42, count: 512)
        let zipBytes = makeStoredZip(entries: [
            (name: "vision.mlmodelc/model.bin", data: Data("vision-data".utf8))
        ])

        let payloads: [String: Data] = [
            "/main.gguf": primaryBytes,
            "/mmproj.gguf": companionBytes,
            "/vision.zip": zipBytes,
            "/truncated.litertlm": Data(repeating: 0x43, count: 100) // < 90% of expected 2048
        ]

        StubURLProtocol.register(host: host) { request in
            let url = request.url!
            guard let body = payloads[url.path] else {
                let resp = HTTPURLResponse(url: url, statusCode: 404, httpVersion: "HTTP/1.1", headerFields: nil)!
                return (resp, Data())
            }
            let headers = ["Content-Length": "\(body.count)"]
            let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers)!
            return (resp, request.httpMethod == "HEAD" ? Data() : body)
        }

        let (urlSession, bgSession) = makeStubDownloadSessions()

        let mmproj = CompanionFile(
            role: .multimodalProjector,
            fileName: "mmproj.gguf",
            downloadURLs: [URL(string: "https://\(host)/mmproj.gguf")!],
            expectedFileSize: Int64(companionBytes.count),
            isRequired: true
        )
        let visionZip = CompanionFile(
            role: .coreMLVisionEncoder,
            fileName: "vision.zip",
            downloadURLs: [URL(string: "https://\(host)/vision.zip")!],
            expectedFileSize: Int64(zipBytes.count),
            archive: .zip,
            extractedDirectoryName: "vision.mlmodelc",
            isRequired: true
        )
        let bundleModel = makeTestDescriptor(
            id: "bundle-model",
            fileName: "main.gguf",
            expectedFileSize: Int64(primaryBytes.count),
            downloadURLs: [URL(string: "https://\(host)/main.gguf")!],
            companionFiles: [mmproj, visionZip]
        )
        let truncatedModel = makeTestDescriptor(
            id: "truncated-model",
            fileName: "truncated.litertlm",
            expectedFileSize: 2048,
            downloadURLs: [URL(string: "https://\(host)/truncated.litertlm")!]
        )

        // 预先在磁盘放一个不足 90% 的残缺文件，验证初始化 refreshInstallStates 自动清理
        let staleTruncatedURL = modelsDir.appendingPathComponent("truncated.litertlm")
        try Data(repeating: 0x01, count: 500).write(to: staleTruncatedURL)

        let store = LiteRTModelStore(
            modelsDirectory: modelsDir,
            defaults: defaults,
            models: [bundleModel, truncatedModel],
            registerBackgroundSession: false,
            downloadSession: urlSession,
            backgroundSession: bgSession
        )

        XCTAssertFalse(FileManager.default.fileExists(atPath: staleTruncatedURL.path), "Incomplete primary artifact must be auto-purged")
        XCTAssertEqual(store.installState(for: bundleModel.id), .notInstalled)

        // 完整安装：主文件 + 必需 companion + zip 自动解压并清理 .zip
        try await store.install(model: bundleModel)
        XCTAssertEqual(store.installState(for: bundleModel.id), .downloaded)
        XCTAssertNotNil(store.artifactPath(for: bundleModel))
        XCTAssertTrue(store.hasLocalArtifacts(for: bundleModel))
        XCTAssertTrue(FileManager.default.fileExists(atPath: modelsDir.appendingPathComponent("vision.mlmodelc/model.bin").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: modelsDir.appendingPathComponent("vision.zip").path))

        // 重复安装已下载模型直接短路成功
        try await store.install(model: bundleModel)
        XCTAssertEqual(store.installState(for: bundleModel.id), .downloaded)

        // 下载体积低于 90% 的文件应校验失败并清理落盘文件
        do {
            try await store.install(model: truncatedModel)
            XCTFail("Expected truncated file validation failure")
        } catch {
            if case .failed = store.installState(for: truncatedModel.id) {} else {
                XCTFail("Expected .failed state after truncated download")
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: staleTruncatedURL.path))
        }

        // 删除模型：主文件与所有 companions 均被移除
        try store.remove(model: bundleModel)
        XCTAssertEqual(store.installState(for: bundleModel.id), .notInstalled)
        XCTAssertNil(store.artifactPath(for: bundleModel))
        XCTAssertFalse(FileManager.default.fileExists(atPath: modelsDir.appendingPathComponent("main.gguf").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: modelsDir.appendingPathComponent("mmproj.gguf").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: modelsDir.appendingPathComponent("vision.mlmodelc").path))

        // 镜像名称与错误文案映射覆盖
        XCTAssertEqual(store.mirrorName(for: URL(string: "https://modelscope.cn/a")!), "ModelScope")
        XCTAssertEqual(store.mirrorName(for: URL(string: "https://hf-mirror.com/a")!), "HF Mirror")
        XCTAssertEqual(store.mirrorName(for: URL(string: "https://huggingface.co/a")!), "HuggingFace")
        XCTAssertEqual(store.mirrorName(for: URL(string: "https://cdn.example.com/a")!), "cdn.example.com")
        XCTAssertTrue(store.userVisibleErrorMessage(for: DownloadFailure.httpStatus(503)).contains("503"))
        XCTAssertTrue(store.userVisibleErrorMessage(for: DownloadFailure.insufficientDiskSpace(required: 1_000_000, available: 100_000)).contains("磁盘空间不足"))
        XCTAssertTrue(store.userVisibleErrorMessage(for: DownloadFailure.validatorMismatch(expected: "a", actual: "b", field: "etag")).contains("校验不一致"))
        XCTAssertTrue(store.userVisibleErrorMessage(for: DownloadFailure.manifestCorrupt("bad")).contains("损坏"))
        XCTAssertTrue(store.userVisibleErrorMessage(for: DownloadFailure.cancelled).contains("取消"))
        XCTAssertTrue(store.userVisibleErrorMessage(for: DownloadFailure.invalidResponse("x")).contains("检查网络"))
    }

    // MARK: - 4. LiveModelStore 状态刷新、遗留清理、全流程下载、取消、错误与移除

    @MainActor
    func testLiveModelStoreFullDownloadLegacyPartialCleanupCancelFailureAndRemoveAll() async throws {
        let modelsRoot = try makeTempDir(prefix: "LiveModelStoreRoot")
        ModelPaths.documentsRootOverride = modelsRoot

        let assetA = LiveModelAsset(
            id: "test-live-asr",
            displayName: "Test ASR",
            directoryName: "test-live-asr-dir",
            repositoryID: "owner/live",
            modelScopeRepositoryID: "msowner/live",
            repositoryPathPrefix: "asr",
            requiredFiles: ["encoder.onnx", "tokens.txt"],
            excludePatterns: [],
            downloadManifest: [
                .init("encoder.onnx", expectedSize: 256),
                .init("tokens.txt", expectedSize: 32)
            ]
        )

        // 放置无 manifest 的遗留 .partial 目录，应被 cleanupLegacyPartialsWithoutManifest 清除
        let legacyPartial = LiveModelDefinition.partialDirectory(for: assetA)
        try FileManager.default.createDirectory(at: legacyPartial, withIntermediateDirectories: true)
        LiveModelStore.cleanupLegacyPartialsWithoutManifest(for: [assetA])
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacyPartial.path))

        // 注册 ModelScope 桩响应
        let msHost = "modelscope.cn"
        let hfHost = "huggingface.co"
        registeredStubHosts.append(msHost)
        registeredStubHosts.append(hfHost)

        let encoderData = Data(repeating: 0x55, count: 256)
        let tokensData = Data(repeating: 0x66, count: 32)
        let shouldFail = LockedBox<Bool>(false)

        let handler: StubURLProtocol.RequestHandler = { request in
            let url = request.url!
            if shouldFail.value {
                let resp = HTTPURLResponse(url: url, statusCode: 502, httpVersion: "HTTP/1.1", headerFields: nil)!
                return (resp, Data())
            }
            let body: Data
            if url.path.hasSuffix("encoder.onnx") {
                body = encoderData
            } else if url.path.hasSuffix("tokens.txt") {
                body = tokensData
            } else {
                let resp = HTTPURLResponse(url: url, statusCode: 404, httpVersion: "HTTP/1.1", headerFields: nil)!
                return (resp, Data())
            }
            let resp = HTTPURLResponse(
                url: url,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Length": "\(body.count)"]
            )!
            return (resp, request.httpMethod == "HEAD" ? Data() : body)
        }
        StubURLProtocol.register(host: msHost, handler: handler)
        StubURLProtocol.register(host: hfHost, handler: handler)

        let (urlSession, bgSession) = makeStubDownloadSessions()
        let store = LiveModelStore(
            assetsProvider: { [assetA] },
            checksAuxiliaryResources: false,
            downloadSession: urlSession,
            backgroundSession: bgSession,
            plannerSession: urlSession
        )

        store.refreshState()
        XCTAssertEqual(store.installState, .notInstalled)
        XCTAssertFalse(store.isAvailable)
        XCTAssertEqual(store.completedAssetCount, 0)

        // 1) 失败路径：HTTP 502 反映为 .failed 状态
        shouldFail.value = true
        await store.downloadAll()
        if case .failed(let message) = store.installState {
            XCTAssertTrue(message.contains("502"))
        } else {
            XCTFail("Expected .failed state on HTTP 502, got \(store.installState)")
        }

        // 2) 成功路径：staging → validate → atomic finalize → purge workspace → .downloaded
        shouldFail.value = false
        await store.downloadAll()
        XCTAssertEqual(store.installState, .downloaded)
        XCTAssertTrue(store.isAvailable)
        XCTAssertEqual(store.completedAssetCount, 1)

        let finalDir = LiveModelDefinition.downloadedDirectory(for: assetA)
        XCTAssertEqual(try Data(contentsOf: finalDir.appendingPathComponent("encoder.onnx")), encoderData)
        XCTAssertEqual(try Data(contentsOf: finalDir.appendingPathComponent("tokens.txt")), tokensData)

        // 3) removeAll 清理落盘目录并复位状态
        try await store.removeAll()
        XCTAssertEqual(store.installState, .notInstalled)
        XCTAssertFalse(store.isAvailable)
        XCTAssertFalse(FileManager.default.fileExists(atPath: finalDir.path))

        // 4) 中途取消下载：回到 .notInstalled 而非 .failed
        let streamStarted = AsyncSignal()
        let streamHost = "modelscope.cn"
        registeredStreamingHosts.append(streamHost)
        StreamingStubURLProtocol.register(host: streamHost) { request, responder in
            let url = request.url!
            if request.httpMethod == "HEAD" {
                let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Length": "4096"])!
                responder.sendResponse(resp)
                responder.finish()
                return
            }
            let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Length": "4096"])!
            responder.sendResponse(resp)
            responder.sendData(Data(repeating: 0x11, count: 64))
            streamStarted.signal()
            // 保持连接挂起等待取消
        }

        let (streamURLSession, streamBGSession) = makeStreamingDownloadSessions()
        let cancelAsset = LiveModelAsset(
            id: "test-live-cancel",
            displayName: "Cancel Asset",
            directoryName: "test-live-cancel-dir",
            repositoryID: "owner/live",
            modelScopeRepositoryID: "msowner/live",
            requiredFiles: ["encoder.onnx"],
            excludePatterns: [],
            downloadManifest: [.init("encoder.onnx", expectedSize: 4096)]
        )
        let cancelStore = LiveModelStore(
            assetsProvider: { [cancelAsset] },
            checksAuxiliaryResources: false,
            downloadSession: streamURLSession,
            backgroundSession: streamBGSession,
            plannerSession: streamURLSession
        )

        let downloadTask = Task {
            await cancelStore.downloadAll()
        }
        let started = await streamStarted.wait(timeoutSeconds: 3.0)
        XCTAssertTrue(started)
        cancelStore.cancelDownload()
        await downloadTask.value
        XCTAssertEqual(cancelStore.installState, .notInstalled, "Cancelled LIVE download must return to .notInstalled, not .failed")

        // 5) userVisibleErrorMessage 全分支覆盖
        XCTAssertTrue(store.userVisibleErrorMessage(for: DownloadFailure.httpStatus(404)).contains("404"))
        XCTAssertTrue(store.userVisibleErrorMessage(for: DownloadFailure.insufficientDiskSpace(required: 500_000, available: 100_000)).contains("磁盘空间不足"))
        XCTAssertTrue(store.userVisibleErrorMessage(for: DownloadFailure.manifestCorrupt("x")).contains("损坏"))
        XCTAssertTrue(store.userVisibleErrorMessage(for: DownloadFailure.cancelled).contains("取消"))
        XCTAssertTrue(store.userVisibleErrorMessage(for: DownloadFailure.invalidResponse("x")).contains("网络"))
    }

    // MARK: - 5. 对抗复审回归：路径前缀边界隔离、取消重装代际保护、残缺 Companion 清理与 removeAll 竞态

    @MainActor
    func testLiteRTAndLiveModelStorePathPrefixBoundaryCancelReinstallRaceAndTruncatedCompanionPurge() async throws {
        let baseDir = try makeTempDir(prefix: "ModelStorePrefixBoundary")
        let modelsDir = baseDir.appendingPathComponent("models", isDirectory: true)
        let siblingBundleDir = baseDir.appendingPathComponent("models_bundle", isDirectory: true)
        try FileManager.default.createDirectory(at: modelsDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: siblingBundleDir, withIntermediateDirectories: true)

        let bundledFile = siblingBundleDir.appendingPathComponent("sibling.litertlm")
        try Data(repeating: 0x7A, count: 1024).write(to: bundledFile)

        let siblingModel = makeTestDescriptor(
            id: "sibling-bundle-model",
            fileName: "sibling.litertlm",
            expectedFileSize: 1024
        )
        let boundaryStore = LiteRTModelStore(
            modelsDirectory: modelsDir,
            defaults: makeIsolatedDefaults(),
            models: [siblingModel],
            registerBackgroundSession: false,
            bundleLookup: { name, ext in
                (name == "sibling" && ext == "litertlm") ? bundledFile : nil
            }
        )

        // 1) 同前缀兄弟目录 /.../models_bundle/ 必须判为 .bundled 且 remove() 严禁删除目录外文件
        XCTAssertFalse(boundaryStore.isUserModelPath(bundledFile), "Sibling directory sharing path prefix must not match isUserModelPath")
        XCTAssertEqual(boundaryStore.installState(for: siblingModel.id), .bundled)
        try boundaryStore.remove(model: siblingModel)
        XCTAssertTrue(FileManager.default.fileExists(atPath: bundledFile.path), "remove() must never delete bundled artifact outside modelsDirectory")

        // 2) 截断 required companion (<90%) 下载后必须清理磁盘残缺 companion 文件
        let host = "companion-purge.test"
        registeredStubHosts.append(host)
        let okPrimary = Data(repeating: 0x31, count: 1024)
        let badCompanion = Data(repeating: 0x32, count: 64) // < 90% of expected 1024
        StubURLProtocol.register(host: host) { request in
            let url = request.url!
            let body = url.path.hasSuffix("main.gguf") ? okPrimary : badCompanion
            let resp = HTTPURLResponse(
                url: url,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Length": "\(body.count)"]
            )!
            return (resp, request.httpMethod == "HEAD" ? Data() : body)
        }
        let (stubSession, stubBG) = makeStubDownloadSessions()
        let requiredCompanion = CompanionFile(
            role: .multimodalProjector,
            fileName: "mmproj-short.gguf",
            downloadURLs: [URL(string: "https://\(host)/mmproj-short.gguf")!],
            expectedFileSize: 1024,
            isRequired: true
        )
        let shortCompanionModel = makeTestDescriptor(
            id: "short-companion-model",
            fileName: "main.gguf",
            expectedFileSize: 1024,
            downloadURLs: [URL(string: "https://\(host)/main.gguf")!],
            companionFiles: [requiredCompanion]
        )
        let companionStore = LiteRTModelStore(
            modelsDirectory: modelsDir,
            defaults: makeIsolatedDefaults(),
            models: [shortCompanionModel],
            registerBackgroundSession: false,
            downloadSession: stubSession,
            backgroundSession: stubBG
        )
        do {
            try await companionStore.install(model: shortCompanionModel)
            XCTFail("Expected truncated required companion validation failure")
        } catch {
            XCTAssertFalse(
                FileManager.default.fileExists(atPath: modelsDir.appendingPathComponent("mmproj-short.gguf").path),
                "Truncated required companion must be purged on validation failure"
            )
        }

        // 3) cancelInstall 后立刻重新 install：旧取消任务的 catch 分支绝不能把新安装的状态覆写回 .notInstalled
        let raceHost = "cancel-reinstall.test"
        registeredStreamingHosts.append(raceHost)
        let firstAttemptStarted = AsyncSignal()
        let requestNumber = LockedBox<Int>(0)
        let fullPayload = Data(repeating: 0x5A, count: 1024)
        StreamingStubURLProtocol.register(host: raceHost) { request, responder in
            let url = request.url!
            if request.httpMethod == "HEAD" {
                let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Length": "\(fullPayload.count)"])!
                responder.sendResponse(resp)
                responder.finish()
                return
            }
            let seq = requestNumber.withValue { count -> Int in
                count += 1
                return count
            }
            if seq == 1 {
                let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Length": "\(fullPayload.count)"])!
                responder.sendResponse(resp)
                responder.sendData(Data(repeating: 0x5A, count: 32))
                firstAttemptStarted.signal()
                // 保持第一次请求挂起等待取消
                return
            }
            let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Length": "\(fullPayload.count)"])!
            responder.sendResponse(resp)
            responder.sendData(fullPayload)
            responder.finish()
        }

        let (streamSession, streamBG) = makeStreamingDownloadSessions()
        let raceDir = try makeTempDir(prefix: "CancelReinstallRace")
        let raceModel = makeTestDescriptor(
            id: "race-model",
            fileName: "race.litertlm",
            expectedFileSize: Int64(fullPayload.count),
            downloadURLs: [URL(string: "https://\(raceHost)/race.litertlm")!]
        )
        let raceStore = LiteRTModelStore(
            modelsDirectory: raceDir,
            defaults: makeIsolatedDefaults(),
            models: [raceModel],
            registerBackgroundSession: false,
            downloadSession: streamSession,
            backgroundSession: streamBG
        )

        let firstInstall = Task { try await raceStore.install(model: raceModel) }
        let enteredFirst = await firstAttemptStarted.wait(timeoutSeconds: 3.0)
        XCTAssertTrue(enteredFirst)

        raceStore.cancelInstall(modelID: raceModel.id)
        let secondInstall = Task { try await raceStore.install(model: raceModel) }
        _ = await firstInstall.result
        try await secondInstall.value

        XCTAssertEqual(raceStore.installState(for: raceModel.id), .downloaded, "Cancelled first install must not clobber immediate re-install")
        XCTAssertNotNil(raceStore.artifactPath(for: raceModel))

        // 4) LiveModelStore.removeAll() 并发取消在途 downloadAll() 并等待其退出，避免旧下载残留文件
        let liveRaceRoot = try makeTempDir(prefix: "LiveRemoveAllRace")
        ModelPaths.documentsRootOverride = liveRaceRoot
        let liveStarted = AsyncSignal()
        let liveHost = "modelscope.cn"
        registeredStreamingHosts.append(liveHost)
        StreamingStubURLProtocol.register(host: liveHost) { request, responder in
            let url = request.url!
            if request.httpMethod == "HEAD" {
                let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Length": "4096"])!
                responder.sendResponse(resp)
                responder.finish()
                return
            }
            let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Length": "4096"])!
            responder.sendResponse(resp)
            responder.sendData(Data(repeating: 0x22, count: 64))
            liveStarted.signal()
        }
        let (liveStreamSession, liveStreamBG) = makeStreamingDownloadSessions()
        let liveAsset = LiveModelAsset(
            id: "test-live-remove-race",
            displayName: "Remove Race",
            directoryName: "test-live-remove-race-dir",
            repositoryID: "owner/live",
            modelScopeRepositoryID: "msowner/live",
            requiredFiles: ["encoder.onnx"],
            excludePatterns: [],
            downloadManifest: [.init("encoder.onnx", expectedSize: 4096)]
        )
        let liveRaceStore = LiveModelStore(
            assetsProvider: { [liveAsset] },
            checksAuxiliaryResources: false,
            downloadSession: liveStreamSession,
            backgroundSession: liveStreamBG,
            plannerSession: liveStreamSession
        )
        let liveDownloadTask = Task { await liveRaceStore.downloadAll() }
        let liveEntered = await liveStarted.wait(timeoutSeconds: 3.0)
        XCTAssertTrue(liveEntered)

        try await liveRaceStore.removeAll()
        await liveDownloadTask.value
        XCTAssertEqual(liveRaceStore.installState, .notInstalled)
        XCTAssertFalse(FileManager.default.fileExists(atPath: LiveModelDefinition.downloadedDirectory(for: liveAsset).path))
    }
}
