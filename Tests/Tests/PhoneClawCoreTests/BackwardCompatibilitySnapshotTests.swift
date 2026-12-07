import Foundation
import PhoneClawRemoteProtocol
import XCTest
@testable import PhoneClawCore

final class BackwardCompatibilitySnapshotTests: XCTestCase {

    // MARK: - DownloadManifest 旧版 JSON 快照反序列化

    func testLegacyDownloadManifestJSONWithOptionalFieldsOmittedDecodesLosslessly() throws {
        // 模拟基线 647cd629 落盘的 .download-manifest.json（包含缺失可选字段的条目）
        let legacyJSON = """
        {
          "assetID": "gemma-4-e2b",
          "createdAt": "2026-04-20T08:30:00Z",
          "files": [
            {
              "downloadedBytes": 0,
              "relativePath": "tokenizer.model",
              "state": "pending"
            },
            {
              "downloadedBytes": 1048576,
              "expectedBytes": 4194304,
              "metadata": {
                "checksumSHA256": "deadbeef",
                "contentLength": 4194304,
                "etag": "\\"v1\\"",
                "lastModified": "Mon, 20 Apr 2026 08:00:00 GMT",
                "sourceHost": "huggingface.co",
                "sourceURL": "https://huggingface.co/model/weights.litertlm",
                "updatedAt": "2026-04-20T08:35:00Z"
              },
              "relativePath": "weights.litertlm",
              "selectedSourceLabel": "mirror",
              "state": "paused"
            },
            {
              "downloadedBytes": 512,
              "expectedBytes": 512,
              "relativePath": "config.json",
              "state": "complete"
            }
          ],
          "schemaVersion": 1,
          "updatedAt": "2026-04-20T08:35:00Z"
        }
        """

        let data = try XCTUnwrap(legacyJSON.data(using: .utf8))
        let manifest = try JSONDecoder.downloadManifestDecoder.decode(DownloadManifest.self, from: data)

        XCTAssertEqual(manifest.schemaVersion, 1)
        XCTAssertEqual(manifest.assetID, "gemma-4-e2b")
        XCTAssertEqual(manifest.files.count, 3)

        XCTAssertEqual(manifest.files[0].relativePath, "tokenizer.model")
        XCTAssertEqual(manifest.files[0].state, .pending)
        XCTAssertNil(manifest.files[0].expectedBytes)
        XCTAssertNil(manifest.files[0].selectedSourceLabel)
        XCTAssertNil(manifest.files[0].metadata)

        XCTAssertEqual(manifest.files[1].state, .paused)
        XCTAssertEqual(manifest.files[1].downloadedBytes, 1_048_576)
        XCTAssertEqual(manifest.files[1].metadata?.sourceHost, "huggingface.co")
        XCTAssertEqual(manifest.files[1].metadata?.etag, "\"v1\"")

        XCTAssertEqual(manifest.files[2].state, .complete)

        // 写入 DownloadManifestStore 后应保持 resumeState 语义兼容
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("phoneclaw-legacy-manifest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let store = DownloadManifestStore(rootDirectory: tempRoot)
        let manifestURL = awaitWorkaroundWriteAndReadResume(store: store, manifest: manifest, data: data)
        XCTAssertTrue(FileManager.default.fileExists(atPath: manifestURL.path))
    }

    private func awaitWorkaroundWriteAndReadResume(
        store: DownloadManifestStore,
        manifest: DownloadManifest,
        data: Data
    ) -> URL {
        let expectation = XCTestExpectation(description: "Read legacy manifest from store")
        var resolvedURL = URL(fileURLWithPath: "/")
        Task {
            do {
                let url = try await store.manifestURL(for: manifest.assetID)
                try data.write(to: url)
                let loaded = try await store.readManifest(for: manifest.assetID)
                XCTAssertEqual(loaded, manifest)
                let resume = try await store.resumeState(for: manifest.assetID)
                XCTAssertEqual(resume?.downloadedBytes, 1_048_576)
                XCTAssertEqual(resume?.totalBytes, 4_194_304)
                XCTAssertEqual(resume?.resumableFileCount, 1)
                resolvedURL = url
            } catch {
                XCTFail("读取旧版 manifest 失败: \(error)")
            }
            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 5.0)
        return resolvedURL
    }

    // MARK: - MacBinding 旧版明文密钥 JSON 快照反序列化与自动迁移脱敏

    func testLegacyMacBindingJSONWithoutEndpointAndWithPlaintextSecretMigratesToCredentialStore() throws {
        let suiteName = "ai.phoneclaw.tests.legacy-binding.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        // 模拟早期版本在 UserDefaults 中落盘的旧版 [MacBinding] JSON（带明文 secret 且缺少 endpoint）
        let legacyJSON = """
        [
          {
            "macID": "legacy-mac-01",
            "name": "My MacBook Pro",
            "secret": "legacy-plaintext-secret-999",
            "boundAt": 766800000
          },
          {
            "macID": "legacy-mac-pending",
            "name": "Pending Mac",
            "secret": "(pending-handshake)",
            "boundAt": 766800100,
            "endpoint": "http://192.168.1.25:18080"
          }
        ]
        """
        defaults.set(Data(legacyJSON.utf8), forKey: BindingStore.defaultsKey)

        let credentialStore = InMemoryCredentialStore()
        let store = BindingStore(defaults: defaults, credentialStore: credentialStore)

        let bindings = store.all()
        XCTAssertEqual(bindings.count, 2)
        XCTAssertEqual(bindings[0].macID, "legacy-mac-01")
        XCTAssertEqual(bindings[0].secret, "legacy-plaintext-secret-999")
        XCTAssertNil(bindings[0].endpoint)

        // 旧版明文密钥应已被迁入凭证存储
        XCTAssertEqual(
            credentialStore.load(service: KeychainServiceNames.remoteBindings, account: "legacy-mac-01"),
            "legacy-plaintext-secret-999"
        )
        // "(pending-handshake)" 占位符不得写入钥匙串
        XCTAssertNil(
            credentialStore.load(service: KeychainServiceNames.remoteBindings, account: "legacy-mac-pending")
        )

        // UserDefaults 中重新落盘的 JSON 不得再包含明文密钥
        let scrubbedData = try XCTUnwrap(defaults.data(forKey: BindingStore.defaultsKey))
        let scrubbedString = String(decoding: scrubbedData, as: UTF8.self)
        XCTAssertFalse(scrubbedString.contains("legacy-plaintext-secret-999"))
    }

    // MARK: - PairedDevice 旧版 JSON 反序列化

    func testLegacyPairedDeviceJSONDecodesSafelyAndReencodingOmitsToken() throws {
        // 含可选 lastSeenAt 缺失以及意外残留 token 字段的旧样本
        let legacyJSON = """
        [
          {
            "id": "device-old-1",
            "name": "iPhone 15",
            "pairedAt": 766800000
          },
          {
            "id": "device-old-2",
            "name": "iPhone 16",
            "pairedAt": 766800200,
            "lastSeenAt": 766800300,
            "token": "should-be-ignored-on-decode"
          }
        ]
        """

        let devices = try JSONDecoder().decode([PairedDevice].self, from: Data(legacyJSON.utf8))
        XCTAssertEqual(devices.count, 2)
        XCTAssertNil(devices[0].lastSeenAt)
        XCTAssertEqual(devices[0].token, "")
        XCTAssertNotNil(devices[1].lastSeenAt)
        XCTAssertEqual(devices[1].token, "")

        let reencoded = try JSONEncoder().encode(devices)
        let reencodedText = String(decoding: reencoded, as: UTF8.self)
        XCTAssertFalse(reencodedText.contains("should-be-ignored-on-decode"))
        XCTAssertFalse(reencodedText.contains("\"token\""))
    }

    // MARK: - 四大网关 HTTP 接口 JSON 契约快照回归

    func testGatewayFourEndpointsWireJSONContracts() throws {
        // 1. POST /pair 请求、响应与错误响应
        let pairReq = try JSONDecoder().decode(
            GatewayPairRequest.self,
            from: Data(#"{"name":"iPhone 16 Pro"}"#.utf8)
        )
        XCTAssertEqual(pairReq.name, "iPhone 16 Pro")

        let pairResp = try JSONDecoder().decode(
            GatewayPairResponse.self,
            from: Data(#"{"token":"tok_abc123"}"#.utf8)
        )
        XCTAssertEqual(pairResp.token, "tok_abc123")

        let errResp = try JSONDecoder().decode(
            GatewayErrorResponse.self,
            from: Data(#"{"error":"Pairing denied"}"#.utf8)
        )
        XCTAssertEqual(errResp.error, "Pairing denied")

        // 2. GET /v1/models 响应（含 display_name 与省略 display_name）
        let modelsJSON = """
        {
          "object": "list",
          "data": [
            {
              "id": "ollama/qwen3:8b",
              "object": "model",
              "owned_by": "ollama",
              "display_name": "Qwen 3 8B"
            },
            {
              "id": "codex/gpt-5",
              "object": "model",
              "owned_by": "codex"
            }
          ]
        }
        """
        let modelsResp = try JSONDecoder().decode(GatewayModelsListResponse.self, from: Data(modelsJSON.utf8))
        XCTAssertEqual(modelsResp.object, "list")
        XCTAssertEqual(modelsResp.data.count, 2)
        XCTAssertEqual(modelsResp.data[0].ownedBy, "ollama")
        XCTAssertEqual(modelsResp.data[0].displayName, "Qwen 3 8B")
        XCTAssertNil(modelsResp.data[1].displayName)

        // 3. POST /v1/model/prepare 请求与响应
        let prepReq = try JSONDecoder().decode(
            GatewayModelPrepareRequest.self,
            from: Data(#"{"model":"ollama/qwen3:8b"}"#.utf8)
        )
        XCTAssertEqual(prepReq.model, "ollama/qwen3:8b")

        let prepJSON = """
        {
          "ok": true,
          "provider": "ollama",
          "model": "qwen3:8b",
          "status": "loaded",
          "loaded": true,
          "detail": "warm"
        }
        """
        let prepResp = try JSONDecoder().decode(GatewayModelPrepareResponse.self, from: Data(prepJSON.utf8))
        XCTAssertTrue(prepResp.ok)
        XCTAssertEqual(prepResp.provider, "ollama")
        XCTAssertEqual(prepResp.model, "qwen3:8b")
        XCTAssertEqual(prepResp.status, "loaded")
        XCTAssertTrue(prepResp.loaded)
        XCTAssertEqual(prepResp.detail, "warm")

        // 4. POST /v1/chat/completions 请求（含 snake_case 键）与 SSE 增量/用量块
        let chatReqJSON = """
        {
          "model": "qwen3:8b",
          "messages": [
            {"role": "system", "content": "Be concise."},
            {"role": "user", "content": "Hello"}
          ],
          "stream": true,
          "stream_options": {"include_usage": true},
          "temperature": 0.7,
          "top_p": 0.95,
          "max_tokens": 1024
        }
        """
        let chatReq = try JSONDecoder().decode(GatewayChatCompletionRequest.self, from: Data(chatReqJSON.utf8))
        XCTAssertEqual(chatReq.model, "qwen3:8b")
        XCTAssertEqual(chatReq.messages.count, 2)
        XCTAssertEqual(chatReq.stream, true)
        XCTAssertEqual(chatReq.streamOptions?.includeUsage, true)
        XCTAssertEqual(chatReq.topP, 0.95)
        XCTAssertEqual(chatReq.maxTokens, 1024)

        // 验证编码后键名保持 snake_case
        let encodedChatReq = try JSONEncoder().encode(chatReq)
        let encodedDict = try XCTUnwrap(try JSONSerialization.jsonObject(with: encodedChatReq) as? [String: Any])
        XCTAssertNotNil(encodedDict["stream_options"])
        XCTAssertEqual(encodedDict["top_p"] as? Double, 0.95)
        XCTAssertEqual(encodedDict["max_tokens"] as? Int, 1024)

        // SSE 首帧（无 content 只有 role）
        let roleOnlyChunk = try JSONDecoder().decode(
            GatewayChatCompletionChunk.self,
            from: Data(#"{"choices":[{"delta":{"role":"assistant"}}]}"#.utf8)
        )
        XCTAssertNil(roleOnlyChunk.choices?.first?.delta?.content)

        // SSE 文本增量帧
        let deltaChunk = try JSONDecoder().decode(
            GatewayChatCompletionChunk.self,
            from: Data(#"{"choices":[{"delta":{"content":"你好"}}]}"#.utf8)
        )
        XCTAssertEqual(deltaChunk.choices?.first?.delta?.content, "你好")

        // SSE 用量尾帧
        let usageChunk = try JSONDecoder().decode(
            GatewayChatCompletionChunk.self,
            from: Data(#"{"choices":[],"usage":{"prompt_tokens":42,"completion_tokens":18}}"#.utf8)
        )
        XCTAssertEqual(usageChunk.usage?.promptTokens, 42)
        XCTAssertEqual(usageChunk.usage?.completionTokens, 18)

        // 对抗回归（P0-3）：兼容缺省 delta 的结束帧、单侧 usage 帧，以及同帧同时携带 usage 与尾段 delta.content
        let finishWithoutDeltaChunk = try JSONDecoder().decode(
            GatewayChatCompletionChunk.self,
            from: Data(#"{"choices":[{"finish_reason":"stop"}]}"#.utf8)
        )
        XCTAssertNil(finishWithoutDeltaChunk.choices?.first?.delta)

        let partialUsageAndContentChunk = try JSONDecoder().decode(
            GatewayChatCompletionChunk.self,
            from: Data(#"{"choices":[{"delta":{"content":"尾段正文"}}],"usage":{"prompt_tokens":15}}"#.utf8)
        )
        XCTAssertEqual(partialUsageAndContentChunk.usage?.promptTokens, 15)
        XCTAssertEqual(partialUsageAndContentChunk.usage?.completionTokens, 0)
        XCTAssertEqual(partialUsageAndContentChunk.choices?.first?.delta?.content, "尾段正文")
    }

    // MARK: - 对抗回归：钥匙串写入失败防丢、HTTP 协议头严格校验、路径穿越与二进制拦截、启动时序

    func testBindingStorePreservesPlaintextWhenCredentialSaveFailsAndKeychainRoundTrips() throws {
        let suiteName = "ai.phoneclaw.tests.binding-fail.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let legacyJSON = """
        [{"macID":"mac-fail-01","name":"Studio","secret":"precious-secret-token","boundAt":766800000}]
        """
        defaults.set(Data(legacyJSON.utf8), forKey: BindingStore.defaultsKey)

        let failingCredStore = InMemoryCredentialStore()
        failingCredStore.simulatedSaveSuccess = false
        let storeWhenFail = BindingStore(defaults: defaults, credentialStore: failingCredStore)
        let loadedWhenFail = storeWhenFail.all()
        XCTAssertEqual(loadedWhenFail.first?.secret, "precious-secret-token")

        // 钥匙串写入失败时，UserDefaults 中的原始明文严禁被提前擦除
        let persistedData = try XCTUnwrap(defaults.data(forKey: BindingStore.defaultsKey))
        XCTAssertTrue(String(decoding: persistedData, as: UTF8.self).contains("precious-secret-token"))

        // 验证 KeychainCredentialStore 测试钩子完整读写删回环
        let memoryBackend = InMemoryCredentialStore()
        KeychainCredentialStore.withTestingBackend(memoryBackend) {
            XCTAssertEqual(KeychainCredentialStore.loadResult(service: KeychainServiceNames.remoteBindings, account: "acc1"), .itemNotFound)
            XCTAssertTrue(KeychainCredentialStore.save("tok-123", service: KeychainServiceNames.remoteBindings, account: "acc1"))
            XCTAssertEqual(KeychainCredentialStore.loadResult(service: KeychainServiceNames.remoteBindings, account: "acc1"), .value("tok-123"))

            memoryBackend.simulatedLoadError = errSecInteractionNotAllowed
            XCTAssertEqual(
                KeychainCredentialStore.loadResult(service: KeychainServiceNames.remoteBindings, account: "acc1"),
                .transientError(errSecInteractionNotAllowed)
            )
            memoryBackend.simulatedLoadError = nil
            XCTAssertTrue(KeychainCredentialStore.delete(service: KeychainServiceNames.remoteBindings, account: "acc1"))
            XCTAssertEqual(KeychainCredentialStore.loadResult(service: KeychainServiceNames.remoteBindings, account: "acc1"), .itemNotFound)
        }
    }

    func testGatewayHTTPParserRejectsMalformedContentLengthAndNonHTTPLoopbackOrigins() {
        let negativeLengthHTTP = Data("POST /pair HTTP/1.1\r\nHost: localhost\r\nContent-Length: -5\r\n\r\n{}".utf8)
        XCTAssertNil(GatewayHTTPRequest.parse(negativeLengthHTTP))
        XCTAssertEqual(GatewayHTTPRequest.parseResult(negativeLengthHTTP), .failure(.invalidContentLength("-5")))

        let alphaLengthHTTP = Data("POST /pair HTTP/1.1\r\nHost: localhost\r\nContent-Length: abc\r\n\r\n{}".utf8)
        XCTAssertNil(GatewayHTTPRequest.parse(alphaLengthHTTP))
        XCTAssertEqual(GatewayHTTPRequest.parseResult(alphaLengthHTTP), .failure(.invalidContentLength("abc")))

        XCTAssertTrue(PairOriginPolicy.isAllowedLoopbackOrigin("http://localhost:3000"))
        XCTAssertTrue(PairOriginPolicy.isAllowedLoopbackOrigin("https://127.0.0.1:8443"))
        XCTAssertTrue(PairOriginPolicy.isAllowedLoopbackOrigin("http://[::1]:8080"))
        XCTAssertFalse(PairOriginPolicy.isAllowedLoopbackOrigin("javascript://localhost/x"))
        XCTAssertFalse(PairOriginPolicy.isAllowedLoopbackOrigin("file://localhost/etc/passwd"))
        XCTAssertFalse(PairOriginPolicy.isAllowedLoopbackOrigin("https://evil.example.com"))
    }

    func testDownloadPathSecurityBlocksTraversalBundleSegmentsAndVersionedSharedObjects() async {
        // 资产 ID 与相对路径穿越拦截
        XCTAssertTrue(DownloadPathSecurity.isValidAssetID("gemma-4-e2b_v1.0"))
        XCTAssertFalse(DownloadPathSecurity.isValidAssetID(".."))
        XCTAssertFalse(DownloadPathSecurity.isValidAssetID("../escape"))
        XCTAssertFalse(DownloadPathSecurity.isValidAssetID("foo..bar"))
        XCTAssertFalse(DownloadPathSecurity.isValidAssetID("/abs"))

        XCTAssertTrue(DownloadPathSecurity.isValidRelativePath("subdir/model.onnx"))
        XCTAssertFalse(DownloadPathSecurity.isValidRelativePath("../secret.json"))
        XCTAssertFalse(DownloadPathSecurity.isValidRelativePath("subdir/../../escape.bin"))
        XCTAssertFalse(DownloadPathSecurity.isValidRelativePath("/etc/passwd"))

        // 原生二进制全路径段与版本号共享库拦截（P1-4）
        XCTAssertNil(DownloadPathSecurity.nativeBinaryViolationReason(forPath: "weights/model.onnx"))
        XCTAssertNotNil(DownloadPathSecurity.nativeBinaryViolationReason(forPath: "Malicious.framework/Malicious"))
        XCTAssertNotNil(DownloadPathSecurity.nativeBinaryViolationReason(forPath: "Plugin.bundle/Contents/MacOS/exec"))
        XCTAssertNotNil(DownloadPathSecurity.nativeBinaryViolationReason(forPath: "lib/libexploit.so.1"))
        XCTAssertNotNil(DownloadPathSecurity.nativeBinaryViolationReason(forPath: "lib/libexploit.so.1.2.3"))
        XCTAssertNotNil(DownloadPathSecurity.nativeBinaryViolationReason(forPath: "lib/payload.dylib"))

        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("phoneclaw-traversal-check-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let store = DownloadManifestStore(rootDirectory: tempRoot)
        do {
            _ = try await store.partialFileURL(for: "valid-asset", relativePath: "../outside.part")
            XCTFail("包含 .. 的相对路径必须抛出目录穿越拦截错误")
        } catch {
            // 预期拦截成功
        }
    }

    func testCorePersistenceKeysAndAppBootstrapOrderRemainIntact() {
        // 1. 核验全仓 13 个核心 UserDefaults 持久化键名与钥匙串服务名零漂移
        XCTAssertEqual(KeychainServiceNames.remoteBindings, "ai.phoneclaw.remote.bindings")
        XCTAssertEqual(KeychainServiceNames.gatewayPairedDevices, "ai.phoneclaw.gateway.pairedDevices")
        XCTAssertEqual(KeychainServiceNames.gatewayProviders, "ai.phoneclaw.gateway.providers")
        XCTAssertEqual(BindingStore.defaultsKey, PhoneClawDefaultsKeys.remoteBindings)
        XCTAssertEqual(DisabledSkillDefaultsStore.defaultDisabledSkillIDsKey, PhoneClawDefaultsKeys.disabledSkillIDs)
        XCTAssertEqual(DisabledSkillDefaultsStore.defaultEnabledSkillIDsKey, PhoneClawDefaultsKeys.enabledSkillIDs)

        XCTAssertEqual(PhoneClawDefaultsKeys.selectedModelID, "PhoneClaw.selectedModelID")
        XCTAssertEqual(PhoneClawDefaultsKeys.enableThinking, "PhoneClaw.enableThinking")
        XCTAssertEqual(PhoneClawDefaultsKeys.preferredBackend, "PhoneClaw.preferredBackend")
        XCTAssertEqual(PhoneClawDefaultsKeys.preferredBackendDefaultGPUMigration, "PhoneClaw.preferredBackendDefaultGPU.v1")
        XCTAssertEqual(PhoneClawDefaultsKeys.enableSpeculativeDecoding, "PhoneClaw.enableSpeculativeDecoding")
        XCTAssertEqual(PhoneClawDefaultsKeys.currentSessionID, "PhoneClaw.currentSessionID")
        XCTAssertEqual(PhoneClawDefaultsKeys.appLanguage, "PhoneClaw.appLanguage")
        XCTAssertEqual(PhoneClawDefaultsKeys.disabledSkillIDs, "PhoneClaw.disabledSkillIDs")
        XCTAssertEqual(PhoneClawDefaultsKeys.enabledSkillIDs, "PhoneClaw.enabledSkillIDs")
        XCTAssertEqual(PhoneClawDefaultsKeys.coreMLV46Cleanup, "PhoneClaw.coreMLV46Cleanup.v1")
        XCTAssertEqual(PhoneClawDefaultsKeys.remoteBindings, "PhoneClaw.remote.bindings")
        XCTAssertEqual(PhoneClawDefaultsKeys.gatewayMacID, "PhoneClaw.gateway.macID")
        XCTAssertEqual(PhoneClawDefaultsKeys.gatewayProviders, "PhoneClaw.gateway.providers")

        // 2. 通过真实 AppStartupOrchestrator 行为执行验证运行时引导顺序，彻底淘汰读源码比对子串下标
        var executionTrace: [String] = []
        let phases = AppStartupOrchestrator.run(
            bootstrapRuntime: { executionTrace.append("bootstrap") },
            registerBackgroundContinuation: { executionTrace.append("register_liveland") },
            installDownloadLogger: { executionTrace.append("install_logger") }
        )
        XCTAssertEqual(
            phases,
            [.bootstrapRuntime, .registerBackgroundContinuation, .installDownloadLogger]
        )
        XCTAssertEqual(executionTrace, ["bootstrap", "register_liveland", "install_logger"])
    }

    func testChatSessionDiskStoreLegacySnapshotAndAttachmentRoundTrip() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("phoneclaw-sessions-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let suiteName = "ai.phoneclaw.tests.sessions.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        // 1. 验证既有会话存档 JSON 快照（含图片、语音附件、skillResult 与 ISO8601 时间）无损解码
        let legacySessionID = UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE")!
        let legacyMsg1ID = UUID(uuidString: "11111111-1111-1111-1111-111111111111")!
        let legacyMsg2ID = UUID(uuidString: "22222222-2222-2222-2222-222222222222")!
        let legacyImgID = UUID(uuidString: "33333333-3333-3333-3333-333333333333")!
        let legacyAudID = UUID(uuidString: "44444444-4444-4444-4444-444444444444")!

        let legacySessionJSON = """
        {
          "id": "\(legacySessionID.uuidString)",
          "title": "帮我看看这张发票",
          "preview": "总金额为 128 元",
          "updatedAt": "2026-04-20T10:05:00Z",
          "messages": [
            {
              "id": "\(legacyMsg1ID.uuidString)",
              "role": "user",
              "content": "帮我看看这张发票",
              "images": [{"id": "\(legacyImgID.uuidString)", "data": "aGVsbG8="}],
              "audios": [{"id": "\(legacyAudID.uuidString)", "wavData": "d2F2", "duration": 1.5, "sampleRate": 16000, "waveform": [0.1, 0.6]}],
              "timestamp": "2026-04-20T10:00:00Z"
            },
            {
              "id": "\(legacyMsg2ID.uuidString)",
              "role": "skillResult",
              "content": "总金额为 128 元",
              "images": [],
              "audios": [],
              "timestamp": "2026-04-20T10:05:00Z",
              "skillName": "ocr",
              "skillResultKind": "toolExecution"
            }
          ]
        }
        """
        let legacyIndexJSON = """
        [
          {
            "id": "\(legacySessionID.uuidString)",
            "title": "帮我看看这张发票",
            "preview": "总金额为 128 元",
            "updatedAt": "2026-04-20T10:05:00Z"
          }
        ]
        """
        try Data(legacySessionJSON.utf8).write(to: tempDir.appendingPathComponent("\(legacySessionID.uuidString).json"))
        try Data(legacyIndexJSON.utf8).write(to: tempDir.appendingPathComponent(ChatSessionDiskStore.sessionsIndexFileName))
        defaults.set(legacySessionID.uuidString, forKey: PhoneClawDefaultsKeys.currentSessionID)

        let store = ChatSessionDiskStore(sessionsDirectory: tempDir, defaults: defaults)
        let loadedMessages = store.loadPersistedSessions()
        XCTAssertEqual(store.currentSessionID, legacySessionID)
        XCTAssertEqual(loadedMessages.count, 2)
        XCTAssertEqual(loadedMessages[0].images.first?.data, Data("hello".utf8))
        XCTAssertEqual(loadedMessages[0].audios.first?.wavData, Data("wav".utf8))
        XCTAssertEqual(loadedMessages[1].role, .skillResult)
        XCTAssertEqual(loadedMessages[1].skillName, "ocr")
        XCTAssertEqual(loadedMessages[1].skillResultKind, .toolExecution)

        // 2. 新建第二条会话（含流式光标 ▍），保存后验证光标自动剥离、索引按时间降序排列、切换与删除回退正常
        let newerSessionID = store.newSession()
        let newerTime = Date(timeIntervalSince1970: 1_800_000_000)
        let newerMessages = [
            ChatMessage(role: .user, content: "今天天气怎么样", timestamp: newerTime),
            ChatMessage(role: .assistant, content: "今天晴朗温暖▍", timestamp: newerTime.addingTimeInterval(2))
        ]
        let summary = try XCTUnwrap(try store.saveSession(id: newerSessionID, messages: newerMessages, language: .zhHans))
        XCTAssertEqual(summary.title, "今天天气怎么样")
        XCTAssertEqual(summary.preview, "今天晴朗温暖")
        XCTAssertEqual(store.sessionSummaries.map(\.id), [newerSessionID, legacySessionID])

        let reloadedNewer = try XCTUnwrap(store.loadSessionRecord(id: newerSessionID))
        XCTAssertEqual(reloadedNewer.messages.last?.content, "今天晴朗温暖")

        // 切换回旧会话后再切回新会话，删除当前活跃新会话后应自动回退至旧会话
        XCTAssertEqual(store.switchToSession(id: legacySessionID)?.count, 2)
        XCTAssertEqual(store.switchToSession(id: newerSessionID)?.count, 2)
        let fallbackMessages = try XCTUnwrap(store.deleteSession(id: newerSessionID))
        XCTAssertEqual(store.currentSessionID, legacySessionID)
        XCTAssertEqual(fallbackMessages.count, 2)
        XCTAssertEqual(defaults.string(forKey: PhoneClawDefaultsKeys.currentSessionID), legacySessionID.uuidString)
    }

    func testBindingStoreProtectsSecretsAcrossLockScreenTOCTOUAndFailedWrites() throws {
        let suiteName = "ai.phoneclaw.tests.binding-toctou.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let keychain = InMemoryCredentialStore()
        let store = BindingStore(defaults: defaults, credentialStore: keychain)
        let macID = "mac-studio-01"
        let realToken = "tok-real-secret-777"

        // 1. 正常保存绑定，令牌进入钥匙串，UserDefaults 不含明文
        store.save(MacBinding(macID: macID, name: "Mac Studio", secret: realToken, boundAt: Date(), endpoint: "http://192.168.1.10:18080"))
        XCTAssertEqual(keychain.load(service: KeychainServiceNames.remoteBindings, account: macID), realToken)

        // 2. 模拟锁屏读取返回瞬态错误 -> bindings[0].secret 为空；紧接着钥匙串解锁（TOCTOU 窗口）并调用 save 回写该空 secret
        keychain.simulatedLoadError = errSecInteractionNotAllowed
        let lockedList = store.all()
        XCTAssertEqual(lockedList.count, 1)
        XCTAssertEqual(lockedList[0].secret, "")

        // 钥匙串在 save 前一毫秒解锁！并发存在的两路局域网端点自愈（均持锁屏时读到的空 secret 快照）先后执行 save：
        // 旧实现在第一次 save 内部调 all() 顺手抹除了瞬态保护标记，导致第二次并发 save 直接调用 delete 永久误删真密钥！
        keychain.simulatedLoadError = nil
        var concurrentHealedCopy1 = lockedList[0]
        concurrentHealedCopy1.endpoint = "http://192.168.1.87:18080"
        var concurrentHealedCopy2 = lockedList[0]
        concurrentHealedCopy2.endpoint = "http://192.168.1.88:18080"

        store.save(concurrentHealedCopy1)
        store.save(concurrentHealedCopy2)

        XCTAssertEqual(
            keychain.load(service: KeychainServiceNames.remoteBindings, account: macID),
            realToken,
            "锁屏读取为空后在解锁瞬间连续并发回写非密钥元数据，严禁触发 TOCTOU 误删真实配对令牌"
        )
        XCTAssertEqual(store.all().first?.secret, realToken)
        XCTAssertEqual(store.all().first?.endpoint, "http://192.168.1.88:18080")

        // 3. 重新握手写入 (pending-handshake) 占位符时，严禁删除既有正式令牌
        store.save(MacBinding(macID: macID, name: "Mac Studio", secret: BindingStore.pendingHandshakeSentinel, boundAt: Date()))
        XCTAssertEqual(keychain.load(service: KeychainServiceNames.remoteBindings, account: macID), realToken)

        // 4. 新配对设备首次写钥匙串失败时，UserDefaults 必须保底暂存令牌防止新配对令牌凭空蒸发
        keychain.simulatedSaveSuccess = false
        let newMacID = "mac-mini-new"
        let newToken = "tok-brand-new-999"
        store.save(MacBinding(macID: newMacID, name: "Mac mini", secret: newToken, boundAt: Date()))
        XCTAssertEqual(store.all().first(where: { $0.macID == newMacID })?.secret, newToken)
    }

    func testGatewayHTTPParserRejectsSmugglingDuplicateAndEmptySecurityHeadersAndToleratesMalformedUsage() throws {
        // Transfer-Encoding 走私拦截
        let chunkedHTTP = Data("POST /pair HTTP/1.1\r\nHost: localhost\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n".utf8)
        XCTAssertEqual(GatewayHTTPRequest.parseResult(chunkedHTTP), .failure(.unsupportedTransferEncoding))

        // 重复安全敏感头拦截（Origin / Authorization / Host / Referer）
        let dupOriginHTTP = Data("POST /pair HTTP/1.1\r\nHost: localhost\r\nOrigin: https://evil.com\r\nOrigin: http://localhost:3000\r\nContent-Length: 2\r\n\r\n{}".utf8)
        XCTAssertEqual(GatewayHTTPRequest.parseResult(dupOriginHTTP), .failure(.duplicateHeader("origin")))

        let dupAuthHTTP = Data("GET /v1/models HTTP/1.1\r\nHost: localhost\r\nAuthorization: Bearer bad\r\nAuthorization: Bearer good\r\n\r\n".utf8)
        XCTAssertEqual(GatewayHTTPRequest.parseResult(dupAuthHTTP), .failure(.duplicateHeader("authorization")))

        // 空 Origin / 空 Referer 预裁剪绕过拦截
        let blankOriginHTTP = Data("POST /pair HTTP/1.1\r\nHost: localhost\r\nOrigin:    \r\nContent-Length: 2\r\n\r\n{}".utf8)
        XCTAssertEqual(GatewayHTTPRequest.parseResult(blankOriginHTTP), .failure(.emptySecurityHeader("origin")))

        let emptyRefererHTTP = Data("POST /pair HTTP/1.1\r\nHost: localhost\r\nReferer:\r\nContent-Length: 2\r\n\r\n{}".utf8)
        XCTAssertEqual(GatewayHTTPRequest.parseResult(emptyRefererHTTP), .failure(.emptySecurityHeader("referer")))

        // SSE 增量帧含多候选 index 与异常 usage 字段时，必须保留同帧 choices 正文不丢字
        let malformedUsageSSE = Data("""
        {
          "choices": [
            {"index": 0, "delta": {"content": "主候选最后一句"}, "finish_reason": "stop"},
            {"index": 1, "delta": {"content": "次候选不应混入"}, "finish_reason": "stop"}
          ],
          "usage": {"prompt_tokens": "invalid-string", "completion_tokens": 12}
        }
        """.utf8)
        let chunkWithBadUsage = try JSONDecoder().decode(GatewayChatCompletionChunk.self, from: malformedUsageSSE)
        let badUsageChoices = try XCTUnwrap(chunkWithBadUsage.choices)
        XCTAssertEqual(badUsageChoices.count, 2)
        XCTAssertEqual(badUsageChoices[0].index, 0)
        XCTAssertEqual(badUsageChoices[0].delta?.content, "主候选最后一句")
        XCTAssertEqual(chunkWithBadUsage.usage?.promptTokens, 0, "单个损坏 token 字段安全回退为 0 而不抛错炸毁同帧 choices 正文")
        XCTAssertEqual(chunkWithBadUsage.usage?.completionTokens, 12)

        // 当整个 usage 字段为非对象畸形值时安全降级为 nil，同帧 choices 正文依然完好保留
        let nonObjectUsageSSE = Data("""
        {
          "choices": [{"index": 0, "delta": {"content": "非对象 usage 亦不丢字"}}],
          "usage": "unexpected-string-payload"
        }
        """.utf8)
        let chunkWithNonObjectUsage = try JSONDecoder().decode(GatewayChatCompletionChunk.self, from: nonObjectUsageSSE)
        XCTAssertEqual(chunkWithNonObjectUsage.choices?.first?.delta?.content, "非对象 usage 亦不丢字")
        XCTAssertNil(chunkWithNonObjectUsage.usage)

        let floatUsageSSE = Data("""
        {
          "choices": [{"index": 0, "delta": {"content": "完成"}}],
          "usage": {"prompt_tokens": 18.0, "completion_tokens": 7.0, "total_tokens": 25.0}
        }
        """.utf8)
        let chunkWithFloatUsage = try JSONDecoder().decode(GatewayChatCompletionChunk.self, from: floatUsageSSE)
        XCTAssertEqual(chunkWithFloatUsage.usage?.promptTokens, 18)
        XCTAssertEqual(chunkWithFloatUsage.usage?.completionTokens, 7)
        XCTAssertEqual(chunkWithFloatUsage.usage?.totalTokens, 25)
    }

    func testDownloadSecurityBlocksSymlinkLeafDanglingSymlinkMagicBytesDuplicateManifestAndCancelledColdGhost() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("phoneclaw-dl-sec-\(UUID().uuidString)", isDirectory: true)
        let outsideRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("phoneclaw-dl-outside-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outsideRoot, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: tempRoot)
            try? FileManager.default.removeItem(at: outsideRoot)
        }

        // 1. 目标文件自身是符号链接时必须被 assertContained 拦截
        let outsideFile = outsideRoot.appendingPathComponent("secret.txt")
        try Data("TOPSECRET".utf8).write(to: outsideFile)
        let leafSymlink = tempRoot.appendingPathComponent("weights.bin")
        try FileManager.default.createSymbolicLink(at: leafSymlink, withDestinationURL: outsideFile)
        XCTAssertThrowsError(try DownloadPathSecurity.assertContained(leafSymlink, within: tempRoot, label: "leaf-symlink"))

        // 2. 指向尚不存在外部目录的悬空符号链接（fileExists 返回 false）同样必须被 lstat 拦截
        let danglingTarget = outsideRoot.appendingPathComponent("nonexistent-dir/escape.bin")
        let danglingSymlinkDir = tempRoot.appendingPathComponent("dangling-sub")
        try FileManager.default.createSymbolicLink(
            at: danglingSymlinkDir,
            withDestinationURL: outsideRoot.appendingPathComponent("nonexistent-dir")
        )
        XCTAssertThrowsError(
            try DownloadPathSecurity.assertContained(
                danglingSymlinkDir.appendingPathComponent("escape.bin"),
                within: tempRoot,
                label: "dangling-symlink"
            )
        )
        _ = danglingTarget

        // 3. 伪装成 .onnx / .bin 扩展名的 Mach-O 与 ELF 原生可执行文件魔数拦截
        let fakeMachO = tempRoot.appendingPathComponent("disguised.onnx")
        try Data([0xCF, 0xFA, 0xED, 0xFE, 0x07, 0x00, 0x00, 0x01]).write(to: fakeMachO)
        XCTAssertNotNil(DownloadPathSecurity.nativeExecutableMagicViolation(inFileAt: fakeMachO))

        let fakeELF = tempRoot.appendingPathComponent("disguised.bin")
        try Data([0x7F, 0x45, 0x4C, 0x46, 0x02, 0x01, 0x01, 0x00]).write(to: fakeELF)
        XCTAssertNotNil(DownloadPathSecurity.nativeExecutableMagicViolation(inFileAt: fakeELF))

        let safeWeights = tempRoot.appendingPathComponent("real-weights.bin")
        try Data("SAFE_TENSOR_PAYLOAD".utf8).write(to: safeWeights)
        XCTAssertNil(DownloadPathSecurity.nativeExecutableMagicViolation(inFileAt: safeWeights))

        // 4. 下载源 URL 协议白名单（拒绝 file:// 与无 host URL）
        XCTAssertTrue(DownloadPathSecurity.isValidHTTPSourceURL(URL(string: "https://huggingface.co/m/w.bin")!))
        XCTAssertFalse(DownloadPathSecurity.isValidHTTPSourceURL(URL(fileURLWithPath: "/etc/passwd")))
        XCTAssertFalse(DownloadPathSecurity.isValidHTTPSourceURL(URL(string: "ftp://example.com/w.bin")!))

        // 5. 损坏清单包含重复 relativePath 时，DownloadManifestStore 抛 manifestCorrupt 而非 fatalError 崩溃
        let storeRoot = tempRoot.appendingPathComponent("store-root", isDirectory: true)
        try FileManager.default.createDirectory(at: storeRoot, withIntermediateDirectories: true)
        let store = DownloadManifestStore(rootDirectory: storeRoot)
        let manifestURL = try await store.manifestURL(for: "dup-asset")
        try FileManager.default.createDirectory(at: manifestURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let dupManifestJSON = """
        {
          "assetID": "dup-asset",
          "createdAt": "2026-04-20T08:30:00Z",
          "updatedAt": "2026-04-20T08:35:00Z",
          "schemaVersion": 1,
          "files": [
            {"relativePath": "model.bin", "state": "pending", "downloadedBytes": 0},
            {"relativePath": "model.bin", "state": "complete", "downloadedBytes": 100}
          ]
        }
        """
        try Data(dupManifestJSON.utf8).write(to: manifestURL)
        do {
            _ = try await store.readManifest(for: "dup-asset")
            XCTFail("含重复 relativePath 的损坏清单必须抛出 manifestCorrupt")
        } catch let error as DownloadFailure {
            if case .manifestCorrupt = error {
                // 预期捕获成功，绝不触发 Dictionary(uniqueKeysWithValues:) fatalError
            } else {
                XCTFail("错误类型不符: \(error)")
            }
        }

        // 6. BackgroundDownloadSession 主动取消任务后，紧随到达的 didCompleteWithError 不得误入冷恢复写回幽灵 resumeData
        let cancelDir = tempRoot.appendingPathComponent("cancel-ghost", isDirectory: true)
        try FileManager.default.createDirectory(at: cancelDir, withIntermediateDirectories: true)
        let controlResumeURL = cancelDir.appendingPathComponent("control.resume")
        let ghostResumeURL = cancelDir.appendingPathComponent("ghost.resume")
        let inFlightResumeURL = cancelDir.appendingPathComponent("inflight.resume")
        let ghostPartialURL = cancelDir.appendingPathComponent("ghost.part")
        let ghostManifestURL = cancelDir.appendingPathComponent("manifest.json")

        let bgSession = BackgroundDownloadSession(configuration: .ephemeral)
        defer { bgSession.invalidateAndCancel() }

        let dummySession = URLSession(configuration: .ephemeral)
        defer { dummySession.invalidateAndCancel() }

        // 正向对照组：未主动取消的冷恢复任务收到携带 resumeData 的错误回调时，确实应写出 resumeData 文件
        let uncancelledTask = dummySession.downloadTask(with: URL(string: "https://example.com/control.bin")!)
        let controlCtx = BackgroundDownloadTaskContext(
            assetID: "gemma4-e2b",
            relativePath: "control.bin",
            sourceLabel: "primary",
            sourceURL: URL(string: "https://example.com/control.bin")!,
            partialFilePath: ghostPartialURL.path,
            resumeDataFilePath: controlResumeURL.path,
            manifestFilePath: ghostManifestURL.path,
            rangeOffset: 0,
            usesResumeData: false
        )
        uncancelledTask.taskDescription = controlCtx.taskDescription
        let transientNetError = NSError(
            domain: NSURLErrorDomain,
            code: NSURLErrorNetworkConnectionLost,
            userInfo: [NSURLSessionDownloadTaskResumeData: Data("VALID_COLD_RESUME".utf8)]
        )
        bgSession.urlSession(dummySession, task: uncancelledTask, didCompleteWithError: transientNetError)
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: controlResumeURL.path),
            "正向对照：未取消的合法上下文任务应正常落盘冷恢复 resumeData"
        )

        // 反例 A：已主动调用 cancel 的任务（即使不在 transfers 中）收到延迟 didCompleteWithError 不得复活幽灵文件
        let dummyTask = dummySession.downloadTask(with: URL(string: "https://example.com/model.bin")!)
        let ctx = BackgroundDownloadTaskContext(
            assetID: "gemma4-e2b",
            relativePath: "model.bin",
            sourceLabel: "primary",
            sourceURL: URL(string: "https://example.com/model.bin")!,
            partialFilePath: ghostPartialURL.path,
            resumeDataFilePath: ghostResumeURL.path,
            manifestFilePath: ghostManifestURL.path,
            rangeOffset: 0,
            usesResumeData: false
        )
        dummyTask.taskDescription = ctx.taskDescription
        bgSession.cancel(taskIdentifier: dummyTask.taskIdentifier)
        let cancelledError = NSError(
            domain: NSURLErrorDomain,
            code: NSURLErrorCancelled,
            userInfo: [NSURLSessionDownloadTaskResumeData: Data("GHOST_RESUME_PAYLOAD".utf8)]
        )
        bgSession.urlSession(dummySession, task: dummyTask, didCompleteWithError: cancelledError)
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: ghostResumeURL.path),
            "已主动取消的下载任务在收到延迟 didCompleteWithError 时严禁误入冷恢复复活幽灵文件"
        )

        // 反例 B：通过 start(...) 正常登记进 transfers 后立刻 cancel()，系统自身回调同样不得写出冷恢复幽灵文件
        let inFlightCtx = BackgroundDownloadTaskContext(
            assetID: "gemma4-e2b",
            relativePath: "inflight.bin",
            sourceLabel: "primary",
            sourceURL: URL(string: "https://127.0.0.1:1/inflight.bin")!,
            partialFilePath: ghostPartialURL.path,
            resumeDataFilePath: inFlightResumeURL.path,
            manifestFilePath: ghostManifestURL.path,
            rangeOffset: 0,
            usesResumeData: false
        )
        let handle = bgSession.start(
            request: URLRequest(url: URL(string: "https://127.0.0.1:1/inflight.bin")!),
            resumeData: nil,
            context: inFlightCtx,
            progress: { _, _ in }
        )
        let waitTask = Task { try await handle.wait() }
        waitTask.cancel()
        _ = await waitTask.result
        XCTAssertFalse(FileManager.default.fileExists(atPath: inFlightResumeURL.path))

        // 7. Range 续传磁盘空间预检：全新下载 4,000 字节预算为 4,000；已有 3,000 字节 .part 分片（剩 1,000 字节需临时文件追加合并）预算必须为 2,000 字节
        let spaceRoot = tempRoot.appendingPathComponent("range-space", isDirectory: true)
        let destRoot = tempRoot.appendingPathComponent("range-dest", isDirectory: true)
        try FileManager.default.createDirectory(at: spaceRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: destRoot, withIntermediateDirectories: true)
        let spaceStore = DownloadManifestStore(rootDirectory: spaceRoot)
        let downloader = ResumableAssetDownloader(manifestStore: spaceStore, backgroundSession: bgSession)
        let rangeAsset = DownloadAsset(
            id: "range-budget-asset",
            displayName: "Range Budget Asset",
            destinationDirectory: destRoot,
            files: [
                DownloadFile(
                    relativePath: "weights.litertlm",
                    expectedSize: 4_000,
                    sources: [DownloadFile.Source(label: "primary", url: URL(string: "https://example.com/weights.litertlm")!)]
                )
            ]
        )
        let freshRequired = try await downloader.estimatedRequiredDiskBytes(for: rangeAsset)
        XCTAssertEqual(freshRequired, 4_000)

        let existingPartURL = try await spaceStore.partialFileURL(for: "range-budget-asset", relativePath: "weights.litertlm")
        try Data(repeating: 0xAA, count: 3_000).write(to: existingPartURL)
        let rangeRequired = try await downloader.estimatedRequiredDiskBytes(for: rangeAsset)
        XCTAssertEqual(
            rangeRequired,
            2_000,
            "Range 续传剩余 1,000 字节时需同时容纳临时下载文件与 .part 追加增长，峰值磁盘空间预检必须为 2,000 字节"
        )

        // 即使磁盘上同时残留非空 .resume 文件，只要已有非空 .part (offset > 0)，实际传输仍走 Range 追加合并，预算仍须为 2,000 字节
        let staleResumeURL = try await spaceStore.resumeDataURL(for: "range-budget-asset", relativePath: "weights.litertlm")
        try Data("STALE_RESUME_DATA".utf8).write(to: staleResumeURL)
        let rangeWithStaleResumeRequired = try await downloader.estimatedRequiredDiskBytes(for: rangeAsset)
        XCTAssertEqual(
            rangeWithStaleResumeRequired,
            2_000,
            ".part 与残留 .resume 并存时仍须计入 Range 追加合并临时空间"
        )
    }

    func testGatewayUsageOverflowPrimaryChoiceFilteringOriginStrictnessAndConcurrentBindingStore() async throws {
        let decoder = JSONDecoder()

        // 1. P1-2: 64 位平台 Double(Int.max) == 2^63 (9223372036854775808.0) 及省略 total_tokens 时的超大整数相加严禁触发运行时溢出陷阱崩溃
        let floatBoundaryChunkJSON = """
        {
          "choices": [{"index": 0, "delta": {"content": "边界存活"}}],
          "usage": {
            "prompt_tokens": 9223372036854775808.0,
            "completion_tokens": 12.6
          }
        }
        """
        let boundaryChunk = try decoder.decode(GatewayChatCompletionChunk.self, from: Data(floatBoundaryChunkJSON.utf8))
        XCTAssertEqual(boundaryChunk.primaryDeltaContent, "边界存活")
        XCTAssertEqual(boundaryChunk.usage?.promptTokens, 0)
        XCTAssertEqual(boundaryChunk.usage?.completionTokens, 13)
        XCTAssertEqual(boundaryChunk.usage?.totalTokens, 13)

        let saturatingSumJSON = """
        {
          "prompt_tokens": \(Int.max - 5),
          "completion_tokens": 100
        }
        """
        let saturatedUsage = try decoder.decode(GatewayChatUsage.self, from: Data(saturatingSumJSON.utf8))
        XCTAssertEqual(saturatedUsage.totalTokens, Int.max, "省略 total_tokens 时超大 token 求和必须饱和至 Int.max 而不溢出闪退")
        XCTAssertEqual(GatewayChatUsage(promptTokens: Int.max, completionTokens: Int.max).totalTokens, Int.max)

        // 2. P1-6: 同帧多候选与分帧单独下发 index: 1 次候选帧均严禁混入主候选文本流
        let multiChoiceJSON = """
        {
          "choices": [
            {"index": 1, "delta": {"content": "次候选污染"}},
            {"index": 0, "delta": {"content": "主候选正文"}}
          ]
        }
        """
        let multiChunk = try decoder.decode(GatewayChatCompletionChunk.self, from: Data(multiChoiceJSON.utf8))
        XCTAssertEqual(multiChunk.primaryDeltaContent, "主候选正文")

        let secondaryOnlyJSON = """
        {
          "choices": [
            {"index": 1, "delta": {"content": "分帧次候选"}}
          ]
        }
        """
        let secondaryOnlyChunk = try decoder.decode(GatewayChatCompletionChunk.self, from: Data(secondaryOnlyJSON.utf8))
        XCTAssertEqual(secondaryOnlyChunk.primaryDeltaContent, "", "仅含 index > 0 的分帧次候选必须被丢弃，严禁回退 choices.first 混入正文")

        // 3. P2-4: Origin 头严禁附带 path / query / fragment，而 Referer 头允许合法本地路径与查询参数
        XCTAssertFalse(PairOriginPolicy.allows(origin: "http://localhost:5173/pair", referer: nil))
        XCTAssertFalse(PairOriginPolicy.allows(origin: "http://127.0.0.1:5173?x=1", referer: nil))
        XCTAssertFalse(PairOriginPolicy.allows(origin: "http://127.0.0.1:5173#frag", referer: nil))
        XCTAssertTrue(PairOriginPolicy.allows(origin: "http://127.0.0.1:5173", referer: "http://localhost:5173/pair?step=1"))

        // 4. P1-8: BindingStore 并发 save 零更新丢失，且锁屏解锁瞬间多路并发自愈回写空密钥绝不误删钥匙串真令牌
        let suiteName = "ai.phoneclaw.tests.concurrent-bindings.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        final class ThreadSafeMockCredentialStore: CredentialStoring, @unchecked Sendable {
            private let lock = NSLock()
            private var storage: [String: String] = [:]
            private var transientLocked = false

            func setTransientLocked(_ locked: Bool) {
                lock.lock()
                transientLocked = locked
                lock.unlock()
            }

            func load(service: String, account: String) -> String? {
                if case .value(let secret) = loadResult(service: service, account: account) {
                    return secret
                }
                return nil
            }

            func loadResult(service: String, account: String) -> KeychainLoadResult {
                lock.lock()
                defer { lock.unlock() }
                if transientLocked {
                    return .transientError(-25308)
                }
                if let value = storage["\(service)::\(account)"] {
                    return .value(value)
                }
                return .itemNotFound
            }

            func save(_ value: String, service: String, account: String) -> Bool {
                lock.lock()
                defer { lock.unlock() }
                if transientLocked { return false }
                storage["\(service)::\(account)"] = value
                return true
            }

            @discardableResult
            func delete(service: String, account: String) -> Bool {
                lock.lock()
                defer { lock.unlock() }
                storage.removeValue(forKey: "\(service)::\(account)")
                return true
            }
        }

        let credStore = ThreadSafeMockCredentialStore()
        let bindingStore = BindingStore(defaults: defaults, credentialStore: credStore)

        await withTaskGroup(of: Void.self) { group in
            for idx in 0..<16 {
                group.addTask {
                    bindingStore.save(
                        MacBinding(
                            macID: "mac-\(idx)",
                            name: "Mac \(idx)",
                            secret: "secret-\(idx)",
                            boundAt: Date(timeIntervalSince1970: 1_700_000_000),
                            endpoint: "http://192.168.1.\(10 + idx):8787"
                        )
                    )
                }
            }
        }
        XCTAssertEqual(bindingStore.all().count, 16, "并发 save 不同设备严禁因读改写交错丢失任何绑定记录")

        // 模拟锁屏期间读出空 secret 快照，随后钥匙串刚解锁瞬间 8 路协程并发回写端点更新
        credStore.setTransientLocked(true)
        let lockedSnapshots = bindingStore.all()
        let targetLocked = try XCTUnwrap(lockedSnapshots.first(where: { $0.macID == "mac-0" }))
        XCTAssertEqual(targetLocked.secret, "")

        credStore.setTransientLocked(false)
        await withTaskGroup(of: Void.self) { group in
            for portOffset in 0..<8 {
                group.addTask {
                    var healed = targetLocked
                    healed.endpoint = "http://192.168.1.99:\(8800 + portOffset)"
                    bindingStore.save(healed)
                }
            }
        }
        XCTAssertEqual(
            bindingStore.binding(macID: "mac-0")?.secret,
            "secret-0",
            "解锁瞬间多路并发回写锁屏期空 secret 快照时，严禁因内部 all() 抹除瞬态标记而误删钥匙串真实凭证"
        )
    }

    func testBindingStoreEmptySecretSaveAfterUnlockAllPreservesKeychainAndUnmigratedPlaintext() throws {
        let suiteName = "ai.phoneclaw.tests.binding-cross-all.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let keychain = InMemoryCredentialStore()
        let store = BindingStore(defaults: defaults, credentialStore: keychain)
        let macID = "mac-studio-cross-all"
        let realToken = "tok-real-across-unlock-window"

        // 1. 写入正式绑定
        store.save(MacBinding(
            macID: macID,
            name: "Mac Studio",
            secret: realToken,
            boundAt: Date(timeIntervalSince1970: 1_780_000_000),
            endpoint: "http://192.168.1.10:18080"
        ))

        // 2. 模拟锁屏期读出空 secret 快照，并挂起等待局域网解析
        keychain.simulatedLoadError = errSecInteractionNotAllowed
        let staleLockedSnapshot = try XCTUnwrap(store.all().first(where: { $0.macID == macID }))
        XCTAssertEqual(staleLockedSnapshot.secret, "")

        // 3. 屏幕解锁后，另一路径先执行了多次 all()/binding(macID:) 读取（复现旧实现清除瞬态标记的击穿窗口）
        keychain.simulatedLoadError = nil
        XCTAssertEqual(store.all().first(where: { $0.macID == macID })?.secret, realToken)
        XCTAssertEqual(store.binding(macID: macID)?.secret, realToken)

        // 4. 挂起的旧空 secret 快照恢复并回写新端点与设备名，严禁借空 secret 误删钥匙串真令牌
        var healed = staleLockedSnapshot
        healed.name = "Mac Studio 客厅"
        healed.endpoint = "http://192.168.1.99:18080"
        store.save(healed)

        XCTAssertEqual(
            keychain.load(service: KeychainServiceNames.remoteBindings, account: macID),
            realToken,
            "跨 all() 解锁窗口后的空 secret 回写只能更新非秘密元数据，严禁删除钥匙串既有正式凭证"
        )
        let afterSave = try XCTUnwrap(store.binding(macID: macID))
        XCTAssertEqual(afterSave.secret, realToken)
        XCTAssertEqual(afterSave.name, "Mac Studio 客厅")
        XCTAssertEqual(afterSave.endpoint, "http://192.168.1.99:18080")

        // 5. 若某设备因钥匙串写入失败仍暂存未迁移明文，空 secret 元数据回写同样不得擦除该保底明文
        let fallbackMacID = "mac-unmigrated-fallback"
        keychain.simulatedSaveSuccess = false
        store.save(MacBinding(
            macID: fallbackMacID,
            name: "Mac Mini",
            secret: "tok-fallback-plaintext",
            boundAt: Date(timeIntervalSince1970: 1_780_000_100),
            endpoint: "http://192.168.1.20:18080"
        ))
        store.save(MacBinding(
            macID: fallbackMacID,
            name: "Mac Mini 新地址",
            secret: "",
            boundAt: Date(timeIntervalSince1970: 1_780_000_100),
            endpoint: "http://192.168.1.21:18080"
        ))
        let unmigratedAfterEmptySave = try XCTUnwrap(store.binding(macID: fallbackMacID))
        XCTAssertEqual(unmigratedAfterEmptySave.secret, "tok-fallback-plaintext")
        XCTAssertEqual(unmigratedAfterEmptySave.endpoint, "http://192.168.1.21:18080")

        // 5b. 待握手状态 (pending-handshake) 下空 secret 元数据回写亦不得抹除待握手占位标记
        let pendingMacID = "mac-pending-handshake"
        store.save(MacBinding(
            macID: pendingMacID,
            name: "MacBook Pro",
            secret: BindingStore.pendingHandshakeSentinel,
            boundAt: Date(timeIntervalSince1970: 1_780_000_200),
            endpoint: nil
        ))
        store.save(MacBinding(
            macID: pendingMacID,
            name: "MacBook Pro 书房",
            secret: "",
            boundAt: Date(timeIntervalSince1970: 1_780_000_200),
            endpoint: "http://192.168.1.30:18080"
        ))
        let pendingAfterEmptySave = try XCTUnwrap(store.binding(macID: pendingMacID))
        XCTAssertEqual(pendingAfterEmptySave.secret, BindingStore.pendingHandshakeSentinel)
        XCTAssertEqual(pendingAfterEmptySave.endpoint, "http://192.168.1.30:18080")

        // 6. 显式 remove(macID:) 仍须彻底清除绑定与钥匙串凭证
        keychain.simulatedSaveSuccess = true
        store.remove(macID: macID)
        XCTAssertNil(store.binding(macID: macID))
        XCTAssertNil(keychain.load(service: KeychainServiceNames.remoteBindings, account: macID))
    }
}
