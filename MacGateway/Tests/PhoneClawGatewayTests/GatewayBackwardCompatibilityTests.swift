import Foundation
import PhoneClawRemoteProtocol
import XCTest
@testable import PhoneClawGateway

final class GatewayBackwardCompatibilityTests: XCTestCase {

    func testAll15LegacyProviderKindRawValuesDecode() throws {
        let rawValues = [
            "codexCLI", "antigravityCLI", "ollama",
            "openai", "openRouter", "deepSeek", "miniMax", "miMo",
            "aiHubMix", "senseAudio", "lmStudio", "liteLLM", "vLLM",
            "openAICompatible", "echo"
        ]

        for raw in rawValues {
            let json = Data("\"\(raw)\"".utf8)
            let decoded = try JSONDecoder().decode(ProviderKind.self, from: json)
            XCTAssertEqual(decoded.rawValue, raw)
        }
    }

    func testLegacyProviderConfigJSONWithMissingFieldsDecodesAndOmitsAPIKeyOnEncode() throws {
        let fixedUUID = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
        let legacyJSON = """
        [
          {
            "name": "legacy-echo",
            "baseURL": "",
            "enabled": false
          },
          {
            "name": "legacy-custom",
            "baseURL": "http://127.0.0.1:8080/v1",
            "enabled": true
          },
          {
            "uuid": "\(fixedUUID.uuidString)",
            "name": "openai-old",
            "baseURL": "https://api.openai.com/v1",
            "kind": "openai",
            "apiKey": "sk-legacy-secret-123",
            "modelsText": "gpt-4o",
            "enabled": true
          }
        ]
        """

        let configs = try JSONDecoder().decode([ProviderConfig].self, from: Data(legacyJSON.utf8))
        XCTAssertEqual(configs.count, 3)

        // 空 baseURL 且无 kind 应回退为 .echo
        XCTAssertEqual(configs[0].kind, .echo)
        XCTAssertEqual(configs[0].apiKey, "")
        XCTAssertEqual(configs[0].modelsText, "")

        // 非空 baseURL 且无 kind 应回退为 .openAICompatible
        XCTAssertEqual(configs[1].kind, .openAICompatible)

        // 含 apiKey 的旧配置能无损解码，但重新编码绝不能把 apiKey 写入 JSON
        XCTAssertEqual(configs[2].uuid, fixedUUID)
        XCTAssertEqual(configs[2].kind, .openai)
        XCTAssertEqual(configs[2].apiKey, "sk-legacy-secret-123")

        let reencoded = try JSONEncoder().encode(configs)
        let reencodedText = String(decoding: reencoded, as: UTF8.self)
        XCTAssertFalse(reencodedText.contains("sk-legacy-secret-123"))
        XCTAssertFalse(reencodedText.contains("\"apiKey\""))
    }

    func testGatewayBodyRewritesModelPreservingParametersAndParsesFragmentedHTTPRequests() throws {
        let originalBody = Data("""
        {
          "model": "ollama/qwen3:8b",
          "messages": [
            {"role": "system", "content": "sys"},
            {"role": "user", "content": "first"},
            {"role": "assistant", "content": "reply"},
            {"role": "user", "content": "latest question"}
          ],
          "stream": true,
          "temperature": 0.4,
          "max_tokens": 512
        }
        """.utf8)

        XCTAssertEqual(GatewayBody.model(originalBody), "ollama/qwen3:8b")
        XCTAssertEqual(GatewayBody.lastUserContent(originalBody), "latest question")

        let rewritten = GatewayBody.rewriteModel(originalBody, to: "qwen3:8b")
        let decoded = try JSONDecoder().decode(GatewayChatCompletionRequest.self, from: rewritten)
        XCTAssertEqual(decoded.model, "qwen3:8b")
        XCTAssertEqual(decoded.stream, true)
        XCTAssertEqual(decoded.temperature, 0.4)
        XCTAssertEqual(decoded.maxTokens, 512)
        XCTAssertEqual(decoded.messages.count, 4)

        // 半包 HTTP 请求应返回 nil，收齐后应完整解析
        let payload = #"{"name":"iPhone"}"#
        let rawHTTP = """
        POST /pair HTTP/1.1\r
        Host: localhost\r
        Content-Length: \(payload.utf8.count)\r
        \r
        \(payload)
        """
        let fullData = Data(rawHTTP.utf8)
        let halfData = fullData.prefix(fullData.count - 4)
        XCTAssertNil(GatewayHTTPRequest.parse(halfData))

        let parsed = try XCTUnwrap(GatewayHTTPRequest.parse(fullData))
        XCTAssertEqual(parsed.method, "POST")
        XCTAssertEqual(parsed.path, "/pair")
        XCTAssertEqual(GatewayBody.deviceName(parsed.body), "iPhone")
    }

    // MARK: - 对抗回归（P0-5）：钥匙串瞬态失败绝不清空已配对设备，迁移写入失败绝不擦除原明文

    func testTransientKeychainFailureNeverWipesPersistedPairedDevicesAndRecoversWhenUnlocked() throws {
        let suiteName = "ai.phoneclaw.gateway.tests.paired.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let macID = "mac-test-\(UUID().uuidString)"
        let deviceID = "device-iphone-16-pro"
        let secretToken = "tok-paired-valid-98765"
        let defaultsKey = "PhoneClaw.gateway.pairedDevices.\(macID)"

        let mockKeychain = InMemoryCredentialStore()
        try KeychainCredentialStore.withTestingBackend(mockKeychain) {
            // 1. 预置已成功迁入钥匙串的合法 iPhone 配对记录（UserDefaults 仅存 device-xxx 元数据，不含明文 token）
            XCTAssertTrue(
                mockKeychain.save(
                    secretToken,
                    service: KeychainServiceNames.gatewayPairedDevices,
                    account: "\(macID)::\(deviceID)"
                )
            )
            let persistedDevices = [
                PairedDevice(id: deviceID, name: "iPhone 16 Pro", pairedAt: Date(timeIntervalSinceReferenceDate: 766800000))
            ]
            defaults.set(try JSONEncoder().encode(persistedDevices), forKey: defaultsKey)

            // 2. 模拟 Mac 锁屏钥匙串返回瞬态错误 errSecInteractionNotAllowed
            mockKeychain.simulatedLoadError = errSecInteractionNotAllowed
            let loadedWhileLocked = MacGateway.loadPaired(macID: macID, defaults: defaults)
            XCTAssertEqual(loadedWhileLocked.count, 1, "锁屏瞬态失败时严禁过滤丢弃已配对设备")
            XCTAssertEqual(loadedWhileLocked.first?.id, deviceID)

            // UserDefaults 中的持久化设备列表严禁被覆写清空
            let rawAfterLockedLoad = try XCTUnwrap(defaults.data(forKey: defaultsKey))
            let decodedAfterLockedLoad = try JSONDecoder().decode([PairedDevice].self, from: rawAfterLockedLoad)
            XCTAssertEqual(decodedAfterLockedLoad.count, 1)
            XCTAssertEqual(decodedAfterLockedLoad.first?.id, deviceID)

            // 3. 钥匙串恢复解锁后重新加载，设备令牌完好无损恢复
            mockKeychain.simulatedLoadError = nil
            let loadedAfterUnlock = MacGateway.loadPaired(macID: macID, defaults: defaults)
            XCTAssertEqual(loadedAfterUnlock.count, 1)
            XCTAssertEqual(loadedAfterUnlock.first?.token, secretToken)
        }
    }

    func testLegacyPairedDeviceMigrationKeepsPlaintextIfKeychainSaveFails() throws {
        let suiteName = "ai.phoneclaw.gateway.tests.migrate-fail.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let macID = "mac-mig-\(UUID().uuidString)"
        let legacyPlainToken = "legacy-raw-token-555"
        let defaultsKey = "PhoneClaw.gateway.pairedDevices.\(macID)"
        // 旧版将 token 直接存在 id 字段中（无 device- 前缀）
        let legacyRawJSON = """
        [{"id":"\(legacyPlainToken)","name":"Old iPhone","pairedAt":766800000}]
        """
        defaults.set(Data(legacyRawJSON.utf8), forKey: defaultsKey)

        let mockKeychain = InMemoryCredentialStore()
        mockKeychain.simulatedSaveSuccess = false

        try KeychainCredentialStore.withTestingBackend(mockKeychain) {
            let loaded = MacGateway.loadPaired(macID: macID, defaults: defaults)
            XCTAssertEqual(loaded.count, 1)
            XCTAssertEqual(loaded.first?.token, legacyPlainToken)

            // 写入钥匙串失败时，UserDefaults 中的旧记录必须保留原样，不得被擦除导致永久丢钥
            let remainingData = try XCTUnwrap(defaults.data(forKey: defaultsKey))
            XCTAssertTrue(String(decoding: remainingData, as: UTF8.self).contains(legacyPlainToken))
        }
    }
}
