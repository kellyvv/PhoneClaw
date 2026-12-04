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
        XCTAssertNil(roleOnlyChunk.choices?.first?.delta.content)

        // SSE 文本增量帧
        let deltaChunk = try JSONDecoder().decode(
            GatewayChatCompletionChunk.self,
            from: Data(#"{"choices":[{"delta":{"content":"你好"}}]}"#.utf8)
        )
        XCTAssertEqual(deltaChunk.choices?.first?.delta.content, "你好")

        // SSE 用量尾帧
        let usageChunk = try JSONDecoder().decode(
            GatewayChatCompletionChunk.self,
            from: Data(#"{"choices":[],"usage":{"prompt_tokens":42,"completion_tokens":18}}"#.utf8)
        )
        XCTAssertEqual(usageChunk.usage?.promptTokens, 42)
        XCTAssertEqual(usageChunk.usage?.completionTokens, 18)
    }
}
