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

    // MARK: - 二次对抗复审回归（P0-4 & P1-7）：ProviderConfig 写钥匙串失败真保底、瞬态解锁同步回写防误删与未水合设备按令牌撤销

    @MainActor
    func testProviderConfigKeychainWriteFailurePreservesPlaintextInUserDefaults() throws {
        let suiteName = "ai.phoneclaw.gateway.tests.provider-fallback.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            GatewayModel.resetSecretTrackerForTesting()
        }
        GatewayModel.resetSecretTrackerForTesting()

        let id1 = UUID(uuidString: "AAAAAAAA-1111-2222-3333-444444444444")!
        let id2 = UUID(uuidString: "BBBBBBBB-1111-2222-3333-444444444444")!
        let legacyJSON = """
        [
          {
            "uuid": "\(id1.uuidString)",
            "name": "ollama",
            "baseURL": "http://127.0.0.1:11434",
            "kind": "ollama",
            "apiKey": "sk-preserve-on-failure-111",
            "modelsText": "qwen3:8b",
            "enabled": true
          },
          {
            "uuid": "\(id2.uuidString)",
            "name": "codex",
            "baseURL": "codex",
            "kind": "codexCLI",
            "apiKey": "sk-preserve-on-failure-222",
            "modelsText": "",
            "enabled": false
          }
        ]
        """
        defaults.set(Data(legacyJSON.utf8), forKey: "PhoneClaw.gateway.providers")

        let mockKeychain = InMemoryCredentialStore()
        mockKeychain.simulatedSaveSuccess = false

        try KeychainCredentialStore.withTestingBackend(mockKeychain) {
            // 1. loadConfigs 尝试迁移写入钥匙串失败时，重读 UserDefaults JSON 必须完好保留原明文
            let loaded = GatewayModel.loadConfigs(defaults: defaults)
            XCTAssertEqual(loaded.first(where: { $0.uuid == id1 })?.apiKey, "sk-preserve-on-failure-111")

            // 2. saveConfigs 再次写入钥匙串失败时，受控保底编码必须在 UserDefaults JSON 中真保留明文（而非被 ProviderConfig.encode 硬编码抹除）
            var edited = loaded
            if let idx = edited.firstIndex(where: { $0.uuid == id1 }) {
                edited[idx].apiKey = "sk-updated-while-keychain-broken-999"
            }
            GatewayModel.saveConfigs(edited, defaults: defaults)

            let persistedData = try XCTUnwrap(defaults.data(forKey: "PhoneClaw.gateway.providers"))
            let persistedRawText = String(decoding: persistedData, as: UTF8.self)
            XCTAssertTrue(
                persistedRawText.contains("sk-updated-while-keychain-broken-999"),
                "钥匙串写入失败时，UserDefaults 持久化 JSON 必须保留新密钥明文作为真实保底"
            )
            XCTAssertTrue(
                persistedRawText.contains("sk-preserve-on-failure-222"),
                "未改动且尚未迁入钥匙串的第二个账号旧明文同样不得在重编码时蒸发"
            )

            // 3. 钥匙串恢复可写后再次 saveConfigs，所有密钥迁入钥匙串且 UserDefaults 明文被彻底擦除
            mockKeychain.simulatedSaveSuccess = true
            GatewayModel.saveConfigs(edited, defaults: defaults)
            XCTAssertEqual(
                mockKeychain.load(service: KeychainServiceNames.gatewayProviders, account: id1.uuidString),
                "sk-updated-while-keychain-broken-999"
            )
            let scrubbedData = try XCTUnwrap(defaults.data(forKey: "PhoneClaw.gateway.providers"))
            let scrubbedText = String(decoding: scrubbedData, as: UTF8.self)
            XCTAssertFalse(scrubbedText.contains("sk-updated-while-keychain-broken-999"))
            XCTAssertFalse(scrubbedText.contains("sk-preserve-on-failure-222"))
        }
    }

    @MainActor
    func testTransientRecoverySyncsInMemoryProviderConfigsAndNeverDeletesSecretOnSubsequentSave() async throws {
        let suiteName = "ai.phoneclaw.gateway.tests.transient-sync.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            GatewayModel.resetSecretTrackerForTesting()
        }
        GatewayModel.resetSecretTrackerForTesting()

        let providerUUID = UUID(uuidString: "CCCCCCCC-1111-2222-3333-444444444444")!
        let realAPIKey = "sk-real-keychain-secret-888"
        let mockKeychain = InMemoryCredentialStore()

        try KeychainCredentialStore.withTestingBackend(mockKeychain) {
            // 1. 预置钥匙串中的真实 API Key 与 UserDefaults 中已脱敏的 ProviderConfig
            XCTAssertTrue(
                mockKeychain.save(
                    realAPIKey,
                    service: KeychainServiceNames.gatewayProviders,
                    account: providerUUID.uuidString
                )
            )
            let storedConfig = ProviderConfig(
                uuid: providerUUID,
                name: "ollama",
                baseURL: "http://127.0.0.1:11434",
                kind: .ollama,
                apiKey: "",
                modelsText: "qwen3:8b",
                enabled: true
            )
            defaults.set(try JSONEncoder().encode([storedConfig]), forKey: "PhoneClaw.gateway.providers")

            // 2. 模拟 Mac 锁屏状态下启动 GatewayModel：内存中 apiKey 为空，账号标记为瞬态不可达
            mockKeychain.simulatedLoadError = errSecInteractionNotAllowed
            let model = GatewayModel(defaults: defaults, autoStart: false)
            let lockedConfig = try XCTUnwrap(model.providerConfigs.first(where: { $0.uuid == providerUUID }))
            XCTAssertEqual(lockedConfig.apiKey, "")

            // 3. 钥匙串解锁后调用真实生产方法 model.makeProvider(from:) 触发瞬态恢复
            mockKeychain.simulatedLoadError = nil
            _ = model.makeProvider(from: lockedConfig)

            // 断言：内存中权威 providerConfigs 已被同步回写，随后调用 saveConfigs 绝不会误判为“用户主动清空”而删除真密钥
            let syncedConfig = try XCTUnwrap(model.providerConfigs.first(where: { $0.uuid == providerUUID }))
            XCTAssertEqual(syncedConfig.apiKey, realAPIKey)

            GatewayModel.saveConfigs(model.providerConfigs, defaults: defaults)
            XCTAssertEqual(
                mockKeychain.load(service: KeychainServiceNames.gatewayProviders, account: providerUUID.uuidString),
                realAPIKey,
                "瞬态恢复后执行 saveConfigs 严禁误删钥匙串中的真实 API Key"
            )
        }

        // 进一步验证：锁屏启动后需要 API Key 的 Provider（如 openRouter）在解锁后直接调用 testProvider，
        // 必须先自动从钥匙串水合恢复密钥，绝不能被上游 needsAPIKey 检查提前拦截报错“需要 API Key”！
        GatewayModel.resetSecretTrackerForTesting()
        let cloudUUID = UUID(uuidString: "DDDDDDDD-2222-3333-4444-555555555555")!
        let cloudKey = "sk-or-recovered-after-unlock-888"
        try await KeychainCredentialStore.withTestingBackend(mockKeychain) {
            XCTAssertTrue(
                mockKeychain.save(
                    cloudKey,
                    service: KeychainServiceNames.gatewayProviders,
                    account: cloudUUID.uuidString
                )
            )
            // 先在锁屏下用包含 ollama 的记录触发瞬态加载，随后往 model.providerConfigs 注入锁屏态空密钥的 openRouter 配置
            let seed = [
                ProviderConfig(
                    uuid: cloudUUID,
                    name: "ollama",
                    baseURL: "http://127.0.0.1:1",
                    kind: .ollama,
                    apiKey: "",
                    modelsText: "",
                    enabled: true
                )
            ]
            defaults.set(try JSONEncoder().encode(seed), forKey: "PhoneClaw.gateway.providers")
            mockKeychain.simulatedLoadError = errSecInteractionNotAllowed
            let model2 = GatewayModel(defaults: defaults, autoStart: false)
            if let idx = model2.providerConfigs.firstIndex(where: { $0.uuid == cloudUUID }) {
                model2.providerConfigs[idx].kind = .openRouter
                model2.providerConfigs[idx].baseURL = "http://127.0.0.1:1"
            }
            let lockedCloudConfig = try XCTUnwrap(model2.providerConfigs.first(where: { $0.uuid == cloudUUID }))
            XCTAssertEqual(lockedCloudConfig.apiKey, "")

            // 解锁后直接调用 testProvider（不提前手动调 makeProvider）
            mockKeychain.simulatedLoadError = nil
            await model2.testProvider(lockedCloudConfig)
            XCTAssertNotEqual(
                model2.providerTestResults[cloudUUID],
                "需要 API Key",
                "解锁后 testProvider 必须先自动水合瞬态 API Key，不得误报缺少 API Key"
            )
            XCTAssertEqual(
                model2.providerConfigs.first(where: { $0.uuid == cloudUUID })?.apiKey,
                cloudKey
            )
        }
    }

    func testMacGatewayRevokeByTokenHydratesAndRemovesLockedStartupDeviceAfterUnlock() throws {
        let suiteName = "ai.phoneclaw.gateway.tests.revoke-locked.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let macID = "mac-revoke-\(UUID().uuidString)"
        let deviceID = "device-iphone-locked-01"
        let secretToken = "tok-locked-revoke-654321"
        let defaultsKey = "PhoneClaw.gateway.pairedDevices.\(macID)"

        let mockKeychain = InMemoryCredentialStore()
        try KeychainCredentialStore.withTestingBackend(mockKeychain) {
            XCTAssertTrue(
                mockKeychain.save(
                    secretToken,
                    service: KeychainServiceNames.gatewayPairedDevices,
                    account: "\(macID)::\(deviceID)"
                )
            )
            let persisted = [
                PairedDevice(id: deviceID, name: "iPhone Locked", pairedAt: Date(timeIntervalSinceReferenceDate: 766800000))
            ]
            defaults.set(try JSONEncoder().encode(persisted), forKey: defaultsKey)

            // 锁屏状态下构造 MacGateway（不启动端口监听），内存中设备 token 为空且处于待水合集合
            mockKeychain.simulatedLoadError = errSecInteractionNotAllowed
            let gateway = MacGateway(
                port: 18089,
                macID: macID,
                name: "Test Mac",
                providers: [EchoProvider(id: "echo")],
                defaultProviderID: "echo",
                defaults: defaults
            )
            XCTAssertEqual(gateway.pairedDevicesSnapshot().count, 1)
            XCTAssertEqual(gateway.pairedDevicesSnapshot().first?.token, "")

            // 解锁后设备尚未发来任何请求触发懒水合，此时直接按 token 撤销必须先锁外水合再精准移除
            mockKeychain.simulatedLoadError = nil
            gateway.revoke(token: secretToken)

            XCTAssertTrue(gateway.pairedDevicesSnapshot().isEmpty, "解锁后按 token 撤销必须成功移除锁屏启动期间未水合的设备")
            XCTAssertNil(
                mockKeychain.load(
                    service: KeychainServiceNames.gatewayPairedDevices,
                    account: "\(macID)::\(deviceID)"
                )
            )
        }
    }

    func testMacGatewayMonotonicHydrationCooldownSurvivesClockChangesAndRecoversAfterUnlock() throws {
        let suiteName = "ai.phoneclaw.gateway.tests.mono-cooldown.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        final class SimulatedMonotonicClock: @unchecked Sendable {
            private let lock = NSLock()
            private var current: TimeInterval

            init(_ initial: TimeInterval) {
                self.current = initial
            }

            func now() -> TimeInterval {
                lock.lock()
                defer { lock.unlock() }
                return current
            }

            func set(_ value: TimeInterval) {
                lock.lock()
                current = value
                lock.unlock()
            }
        }

        let macID = "mac-mono-\(UUID().uuidString)"
        let deviceID = "device-iphone-mono-01"
        let secretToken = "tok-mono-cooldown-998877"
        let defaultsKey = "PhoneClaw.gateway.pairedDevices.\(macID)"
        let clock = SimulatedMonotonicClock(5_000.0)

        let mockKeychain = InMemoryCredentialStore()
        try KeychainCredentialStore.withTestingBackend(mockKeychain) {
            XCTAssertTrue(
                mockKeychain.save(
                    secretToken,
                    service: KeychainServiceNames.gatewayPairedDevices,
                    account: "\(macID)::\(deviceID)"
                )
            )
            let persisted = [
                PairedDevice(id: deviceID, name: "iPhone Mono", pairedAt: Date(timeIntervalSinceReferenceDate: 766800000))
            ]
            defaults.set(try JSONEncoder().encode(persisted), forKey: defaultsKey)

            mockKeychain.simulatedLoadError = errSecInteractionNotAllowed
            let gateway = MacGateway(
                port: 18090,
                macID: macID,
                name: "Test Mac Mono",
                providers: [EchoProvider(id: "echo")],
                defaultProviderID: "echo",
                defaults: defaults,
                monotonicClock: { clock.now() }
            )

            // 1. 锁屏期间首次鉴权失败，记录冷却起点 t = 5000.0
            XCTAssertFalse(gateway.markDeviceSeenIfAuthorized(token: secretToken))

            // 2. 钥匙串刚解锁，在 0.2 秒冷却窗口内仍受节流保护
            mockKeychain.simulatedLoadError = nil
            clock.set(5_000.2)
            XCTAssertFalse(gateway.markDeviceSeenIfAuthorized(token: secretToken))

            // 3. 即使发生极端时钟异常回退（例如模拟回退 3600 秒），也绝不能锁死 1 小时无法鉴权
            clock.set(1_400.0)
            XCTAssertTrue(
                gateway.markDeviceSeenIfAuthorized(token: secretToken),
                "即使时钟读数异常回退，解锁后的合法配对设备也严禁被持续 401 锁死"
            )
            XCTAssertEqual(gateway.pairedDevicesSnapshot().first?.token, secretToken)
        }
    }
}
