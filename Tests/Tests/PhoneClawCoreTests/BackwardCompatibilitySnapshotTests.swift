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

    func testCorePersistenceKeysAndAppBootstrapOrderRemainIntact() throws {
        XCTAssertEqual(KeychainServiceNames.remoteBindings, "ai.phoneclaw.remote.bindings")
        XCTAssertEqual(KeychainServiceNames.gatewayPairedDevices, "ai.phoneclaw.gateway.pairedDevices")
        XCTAssertEqual(KeychainServiceNames.gatewayProviders, "ai.phoneclaw.gateway.providers")
        XCTAssertEqual(BindingStore.defaultsKey, "PhoneClaw.remote.bindings")
        XCTAssertEqual(DisabledSkillDefaultsStore.defaultDisabledSkillIDsKey, "PhoneClaw.disabledSkillIDs")

        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let appSource = try String(
            contentsOf: repoRoot.appendingPathComponent("App/PhoneClawApp.swift"),
            encoding: .utf8
        )
        let bootstrapRange = try XCTUnwrap(appSource.range(of: "LiteRTBootstrap.bootstrap()"))
        let liveLandRange = try XCTUnwrap(appSource.range(of: "LiveLandBackgroundContinuation.shared.register()"))
        XCTAssertLessThan(
            bootstrapRange.lowerBound,
            liveLandRange.lowerBound,
            "PhoneClawApp.init() 必须保持 LiteRTBootstrap.bootstrap() 早于 LiveLandBackgroundContinuation 注册"
        )
    }
}
