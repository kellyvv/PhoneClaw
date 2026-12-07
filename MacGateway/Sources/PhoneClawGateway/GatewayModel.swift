import AppKit
import Foundation
import PhoneClawRemoteProtocol

// MARK: - 桌面网关核心状态模型

@MainActor
@Observable
final class GatewayModel {
    let port: UInt16 = 18080
    let displayName = Host.current().localizedName ?? "Mac"
    let address = ProcessInfo.processInfo.hostName

    let macID: String = {
        let key = "PhoneClaw.gateway.macID"
        if let s = UserDefaults.standard.string(forKey: key) { return s }
        let v = UUID().uuidString
        UserDefaults.standard.set(v, forKey: key)
        return v
    }()

    private(set) var running = false
    private(set) var gatewayStatus = "正在启动..."
    private(set) var providerConfigError: String?
    private(set) var providers: [ProviderStatus] = []
    private(set) var pairedDevices: [PairedDevice] = []
    private(set) var pendingApprovals: [ApprovalRequest] = []
    private(set) var runtimeEvents: [RuntimeEvent] = []
    private(set) var providerTestResults: [UUID: String] = [:]

    /// 可配置提供方列表（持久化）。
    var providerConfigs: [ProviderConfig]

    @ObservationIgnored private var gateway: MacGateway?

    private func buildProviders(from configs: [ProviderConfig]? = nil) -> [any GatewayProvider] {
        (configs ?? providerConfigs)
            .filter { $0.enabled && ($0.kind.isMainRuntimeSource || $0.kind == .echo) }
            .map { makeProvider(from: $0) }
    }

    /// 按需从已解锁的钥匙串水合瞬态未加载的 API Key，并同步回写至内存权威 `providerConfigs` 后再确认追踪状态。
    @discardableResult
    private func hydrateTransientAPIKeyIfNeeded(for config: inout ProviderConfig) -> String {
        var cleanKey = config.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard cleanKey.isEmpty,
              let recovered = Self.recoverTransientAPIKeyIfAvailable(forAccount: config.uuid.uuidString) else {
            return cleanKey
        }
        cleanKey = recovered
        config.apiKey = recovered
        if let index = providerConfigs.firstIndex(where: { $0.uuid == config.uuid }) {
            if providerConfigs[index].apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                providerConfigs[index].apiKey = recovered
            }
            Self.confirmTransientAPIKeyHydrated(forAccount: config.uuid.uuidString)
        }
        return cleanKey
    }

    func makeProvider(from config: ProviderConfig) -> any GatewayProvider {
        var resolvedConfig = config
        let name = resolvedConfig.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let baseURL = resolvedConfig.baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        switch resolvedConfig.kind {
        case .codexCLI:
            return LocalCLIProvider(
                id: name,
                command: baseURL,
                mode: .codex,
                advertisedModels: Self.configuredModels(from: resolvedConfig.modelsText)
            )
        case .antigravityCLI:
            let antigravityModels = Self.configuredModels(from: resolvedConfig.modelsText)
                .filter { $0 != "antigravity" }
            return LocalCLIProvider(
                id: name,
                command: baseURL,
                mode: .antigravity,
                advertisedModels: antigravityModels
            )
        case .echo:
            return EchoProvider(id: name)
        default:
            break
        }
        let apiKey = hydrateTransientAPIKeyIfNeeded(for: &resolvedConfig)
        return OpenAICompatibleProvider(
            id: name,
            base: baseURL,
            apiKey: apiKey.isEmpty ? nil : apiKey,
            advertisedModels: Self.configuredModels(from: resolvedConfig.modelsText),
            extraHeaders: Self.providerExtraHeaders(for: resolvedConfig.kind),
            restrictToAdvertisedModels: resolvedConfig.kind == .ollama,
            supportsOllamaTags: resolvedConfig.kind == .ollama
        )
    }

    init(defaults: UserDefaults = .standard, autoStart: Bool = true) {
        self.providerConfigs = GatewayModel.loadConfigs(defaults: defaults)
        if autoStart {
            start()
        }
    }

    // MARK: - 启停控制

    func start() {
        guard !running else { return }
        guard let normalized = validateAndNormalizeConfigs(providerConfigs) else {
            gatewayStatus = providerConfigError ?? "Provider 配置错误"
            providers = []
            recordEvent(gatewayStatus)
            return
        }
        providerConfigs = normalized
        GatewayModel.saveConfigs(normalized)
        let enabledConfigs = normalized.filter(\.enabled)
        gatewayStatus = "正在启动..."
        recordEvent(gatewayStatus)
        let gw = MacGateway(
            port: port, macID: macID, name: displayName,
            providers: buildProviders(from: normalized),
            defaultProviderID: enabledConfigs.first?.name ?? "ollama",
            onPairRequest: { [weak self] name in await self?.requestApproval(name) ?? false },
            onPairedChanged: { [weak self] in Task { @MainActor in self?.refreshPaired() } },
            onRuntimeEvent: { [weak self] message in
                Task { @MainActor in self?.handleRuntimeEvent(message) }
            }
        )
        do {
            try gw.start()
            gateway = gw
            running = true
        } catch {
            running = false
            gatewayStatus = "启动失败: \(error.localizedDescription)"
            recordEvent(gatewayStatus)
            NSLog("[PhoneClawGateway] start failed: \(error.localizedDescription)")
        }
        refreshPaired()
        Task { await refreshProviders() }
    }

    func stop() {
        gateway?.stop()
        gateway = nil
        running = false
        pendingApprovals.forEach { $0.resume(false) }
        pendingApprovals.removeAll()
    }

    private func handleRuntimeEvent(_ message: String) {
        if message.hasPrefix("启动失败") {
            gatewayStatus = message
            recordEvent(message)
            running = false
            gateway?.stop()
            gateway = nil
            return
        }
        if message == "已停止" {
            return
        }
        gatewayStatus = message
        recordEvent(message)
    }

    private func recordEvent(_ message: String) {
        runtimeEvents.insert(RuntimeEvent(timestamp: Date(), message: message), at: 0)
        if runtimeEvents.count > 80 {
            runtimeEvents.removeLast(runtimeEvents.count - 80)
        }
    }

    // MARK: - 配对审批

    func requestApproval(_ name: String) async -> Bool {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "允许「\(name)」连接?"
        alert.informativeText = "这台设备想通过本机网关使用 LLM 推理。"
        alert.addButton(withTitle: "允许")
        alert.addButton(withTitle: "拒绝")
        return alert.runModal() == .alertFirstButtonReturn
    }

    func approve(_ req: ApprovalRequest) {
        req.resume(true)
        pendingApprovals.removeAll { $0.id == req.id }
    }

    func deny(_ req: ApprovalRequest) {
        req.resume(false)
        pendingApprovals.removeAll { $0.id == req.id }
    }

    // MARK: - 设备与运行源管理

    func refreshPaired() { pairedDevices = gateway?.pairedDevicesSnapshot() ?? [] }
    func revoke(_ device: PairedDevice) {
        if !device.id.isEmpty {
            gateway?.revoke(deviceID: device.id)
        } else {
            gateway?.revoke(token: device.token)
        }
        refreshPaired()
    }

    func refreshAll() {
        refreshPaired()
        Task { await refreshProviders() }
    }

    func scanProvider(_ config: ProviderConfig) async {
        await testProvider(config)
        await refreshProviders()
    }

    func addProvider(kind: ProviderKind) {
        guard kind.canSelectAsRuntimeSource else { return }
        if providerConfigs.contains(where: { $0.kind == kind }) {
            selectRuntimeSource(kind)
            return
        }
        providerConfigs.append(ProviderConfig(
            name: uniqueProviderID(for: kind),
            baseURL: kind.defaultBaseURL,
            kind: kind,
            modelsText: kind.defaultModelsText,
            enabled: false
        ))
        selectRuntimeSource(kind)
    }

    func selectRuntimeSource(_ kind: ProviderKind, applyNow: Bool = true) {
        guard kind.canSelectAsRuntimeSource else { return }
        if !providerConfigs.contains(where: { $0.kind == kind }) {
            providerConfigs.append(ProviderConfig(
                name: uniqueProviderID(for: kind),
                baseURL: kind.defaultBaseURL,
                kind: kind,
                modelsText: kind.defaultModelsText,
                enabled: false
            ))
        }
        for index in providerConfigs.indices {
            providerConfigs[index].enabled = providerConfigs[index].kind == kind
        }
        if applyNow {
            applyConfigs()
        }
    }

    func removeProvider(id: UUID) {
        providerConfigs.removeAll { $0.uuid == id }
        providerTestResults.removeValue(forKey: id)
        let account = id.uuidString
        Self.markAccountExplicitlyCleared(account)
        KeychainCredentialStore.delete(
            service: KeychainServiceNames.gatewayProviders,
            account: account
        )
    }

    func applyProviderKind(_ kind: ProviderKind, to id: UUID) {
        guard kind.canSelectAsRuntimeSource || kind == .echo else { return }
        guard let index = providerConfigs.firstIndex(where: { $0.uuid == id }) else { return }
        providerConfigs[index].kind = kind
        if providerConfigs[index].name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
            providerConfigs[index].name.hasPrefix("provider") ||
            ProviderKind.allCases.map(\.defaultID).contains(providerConfigs[index].name) {
            providerConfigs[index].name = uniqueProviderID(for: kind, excluding: id)
        }
        providerConfigs[index].baseURL = kind.defaultBaseURL
        providerConfigs[index].modelsText = kind.defaultModelsText
        if !kind.commonlyUsesAPIKey || kind == .echo {
            let account = id.uuidString
            providerConfigs[index].apiKey = ""
            Self.markAccountExplicitlyCleared(account)
            KeychainCredentialStore.delete(
                service: KeychainServiceNames.gatewayProviders,
                account: account
            )
        }
    }

    func testProvider(_ config: ProviderConfig) async {
        var resolvedConfig = config
        _ = hydrateTransientAPIKeyIfNeeded(for: &resolvedConfig)
        let cleanName = resolvedConfig.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanName.isEmpty else {
            providerTestResults[resolvedConfig.uuid] = "Provider id 不能为空"
            return
        }
        if resolvedConfig.kind.needsAPIKey, resolvedConfig.apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            providerTestResults[resolvedConfig.uuid] = "需要 API Key"
            return
        }
        if resolvedConfig.kind.usesCommand, resolvedConfig.baseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            providerTestResults[resolvedConfig.uuid] = "需要 CLI 命令"
            return
        }
        providerTestResults[resolvedConfig.uuid] = "测试中..."
        let provider = makeProvider(from: resolvedConfig)
        let health = await provider.health()
        if health.reachable {
            let modelInfo = health.models.isEmpty ? "未返回模型" : "\(health.models.count) 个模型"
            providerTestResults[config.uuid] = "可用 · \(modelInfo)"
        } else {
            let detail = health.detail ?? "未知错误"
            if detail.contains("桥接待接入") {
                providerTestResults[config.uuid] = "待接入"
            } else if detail.contains("not found") || detail.contains("未找到") {
                providerTestResults[config.uuid] = "不可用 · 未找到命令"
            } else {
                providerTestResults[config.uuid] = "不可用"
            }
        }
    }

    func refreshProviders() async {
        var result: [ProviderStatus] = []
        for config in providerConfigs where config.kind.isMainRuntimeSource || config.kind == .echo {
            let p = makeProvider(from: config)
            let health = await p.health()
            result.append(ProviderStatus(
                id: p.id,
                reachable: health.reachable,
                modelCount: health.models.count,
                detail: health.detail
            ))
        }
        providers = result
    }

    /// 应用配置并重启网关。
    func applyConfigs() {
        guard let normalized = validateAndNormalizeConfigs(providerConfigs) else {
            gatewayStatus = providerConfigError ?? "Provider 配置错误"
            providers = []
            recordEvent(gatewayStatus)
            return
        }
        providerConfigs = normalized
        GatewayModel.saveConfigs(normalized)
        if running { stop() }
        start()
    }

    private func validateAndNormalizeConfigs(_ configs: [ProviderConfig]) -> [ProviderConfig]? {
        var normalized: [ProviderConfig] = []
        var seen = Set<String>()
        let allowedID = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-")

        for original in configs {
            guard original.kind.isMainRuntimeSource || original.kind == .echo else { continue }
            var cfg = original
            _ = hydrateTransientAPIKeyIfNeeded(for: &cfg)
            cfg.name = cfg.name.trimmingCharacters(in: .whitespacesAndNewlines)
            cfg.baseURL = cfg.baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
            cfg.apiKey = cfg.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
            cfg.modelsText = cfg.modelsText.trimmingCharacters(in: .whitespacesAndNewlines)

            guard !cfg.name.isEmpty else {
                providerConfigError = "Provider id 不能为空"
                return nil
            }
            guard cfg.name.rangeOfCharacter(from: allowedID.inverted) == nil else {
                providerConfigError = "Provider id 只能包含字母、数字、点、下划线和短横线"
                return nil
            }
            let foldedName = cfg.name.lowercased()
            guard seen.insert(foldedName).inserted else {
                providerConfigError = "Provider id 不能重复: \(cfg.name)"
                return nil
            }
            if cfg.kind.usesCommand {
                guard !cfg.baseURL.isEmpty else {
                    providerConfigError = "\(cfg.name) 需要 CLI 命令"
                    return nil
                }
            } else if cfg.kind != .echo {
                guard let url = URL(string: cfg.baseURL),
                      let scheme = url.scheme?.lowercased(),
                      ["http", "https"].contains(scheme),
                      url.host?.isEmpty == false else {
                    providerConfigError = "\(cfg.name) 的 baseURL 必须是有效的 http/https 地址"
                    return nil
                }
                if cfg.kind.needsAPIKey, cfg.apiKey.isEmpty {
                    providerConfigError = "\(cfg.name) 需要 API Key"
                    return nil
                }
            }
            normalized.append(cfg)
        }

        guard normalized.contains(where: \.enabled) else {
            providerConfigError = "请选择一个运行源"
            return nil
        }
        providerConfigError = nil
        return normalized
    }

    private static func configuredModels(from text: String) -> [String] {
        text
            .split { $0 == "," || $0 == "\n" || $0 == ";" }
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    private static func providerExtraHeaders(for kind: ProviderKind) -> [String: String] {
        switch kind {
        case .openRouter:
            return [
                "HTTP-Referer": "https://phoneclaw.local",
                "X-Title": "PhoneClaw Gateway",
            ]
        default:
            return [:]
        }
    }

    private func uniqueProviderID(for kind: ProviderKind, excluding excludedID: UUID? = nil) -> String {
        let used = Set(providerConfigs.compactMap { cfg -> String? in
            guard cfg.uuid != excludedID else { return nil }
            return cfg.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        })
        let base = kind.defaultID
        if !used.contains(base) { return base }
        var suffix = 2
        while used.contains("\(base)\(suffix)") {
            suffix += 1
        }
        return "\(base)\(suffix)"
    }

    // MARK: - 配置持久化（UserDefaults + Keychain 密钥隔离）

    private static let configsKey = "PhoneClaw.gateway.providers"

    /// 跟踪每个 Provider 账号的钥匙串读取与显式清除状态，防止瞬态读取失败导致 saveConfigs 误删既有密钥。
    private final class ProviderSecretStateTracker: @unchecked Sendable {
        let lock = NSLock()
        var transientlyUnavailableAccounts: Set<String> = []
        var knownNonEmptyAccounts: Set<String> = []
        var explicitlyClearedAccounts: Set<String> = []
        var unmigratedPlaintextByAccount: [String: String] = [:]
    }

    private static let secretTracker = ProviderSecretStateTracker()

    /// 显式标记某个 Provider 账号的 API Key 已被用户清空。
    static func markAccountExplicitlyCleared(_ account: String) {
        secretTracker.lock.lock()
        secretTracker.explicitlyClearedAccounts.insert(account)
        secretTracker.transientlyUnavailableAccounts.remove(account)
        secretTracker.unmigratedPlaintextByAccount.removeValue(forKey: account)
        secretTracker.lock.unlock()
    }

    static func resetSecretTrackerForTesting() {
        secretTracker.lock.lock()
        secretTracker.transientlyUnavailableAccounts.removeAll()
        secretTracker.knownNonEmptyAccounts.removeAll()
        secretTracker.explicitlyClearedAccounts.removeAll()
        secretTracker.unmigratedPlaintextByAccount.removeAll()
        secretTracker.lock.unlock()
    }

    /// 探测锁屏恢复后钥匙串中的 API Key；注意此处仅读取返回，不提前翻转追踪器状态，
    /// 必须由持有权威内存配置数组的调用方在完成回写后调用 `confirmTransientAPIKeyHydrated` 确认。
    static func recoverTransientAPIKeyIfAvailable(forAccount account: String) -> String? {
        secretTracker.lock.lock()
        let isTransient = secretTracker.transientlyUnavailableAccounts.contains(account)
        secretTracker.lock.unlock()
        guard isTransient else { return nil }

        if case .value(let key) = KeychainCredentialStore.loadResult(
            service: KeychainServiceNames.gatewayProviders,
            account: account
        ) {
            let clean = key.trimmingCharacters(in: .whitespacesAndNewlines)
            if !clean.isEmpty {
                return clean
            }
        }
        return nil
    }

    static func confirmTransientAPIKeyHydrated(forAccount account: String) {
        secretTracker.lock.lock()
        secretTracker.transientlyUnavailableAccounts.remove(account)
        secretTracker.knownNonEmptyAccounts.insert(account)
        secretTracker.explicitlyClearedAccounts.remove(account)
        secretTracker.lock.unlock()
    }

    private static func encodeConfigsForPersistence(
        _ configs: [ProviderConfig],
        preservingPlaintextIDs: Set<UUID>
    ) -> Data? {
        let encoder = JSONEncoder()
        if !preservingPlaintextIDs.isEmpty {
            encoder.userInfo[ProviderConfig.preservedPlaintextAccountsUserInfoKey] = preservingPlaintextIDs
        }
        return try? encoder.encode(configs)
    }

    static func loadConfigs(defaults: UserDefaults = .standard) -> [ProviderConfig] {
        if let data = defaults.data(forKey: configsKey),
           var list = try? JSONDecoder().decode([ProviderConfig].self, from: data),
           !list.isEmpty {
            var shouldScrubPersistedPlaintext = false
            var scrubbedCopy = list
            var preservedPlaintextIDs = Set<UUID>()

            for index in list.indices {
                let account = list[index].uuid.uuidString
                let storedPlaintext = list[index].apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
                let loadStatus = KeychainCredentialStore.loadResult(
                    service: KeychainServiceNames.gatewayProviders,
                    account: account
                )

                switch loadStatus {
                case .value(let key) where !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty:
                    let cleanKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
                    list[index].apiKey = cleanKey
                    secretTracker.lock.lock()
                    secretTracker.transientlyUnavailableAccounts.remove(account)
                    secretTracker.knownNonEmptyAccounts.insert(account)
                    secretTracker.explicitlyClearedAccounts.remove(account)
                    secretTracker.unmigratedPlaintextByAccount.removeValue(forKey: account)
                    secretTracker.lock.unlock()
                    if !list[index].apiKey.isEmpty && !storedPlaintext.isEmpty {
                        scrubbedCopy[index].apiKey = ""
                        shouldScrubPersistedPlaintext = true
                    }

                case .transientError:
                    if !storedPlaintext.isEmpty {
                        if KeychainCredentialStore.save(
                            storedPlaintext,
                            service: KeychainServiceNames.gatewayProviders,
                            account: account
                        ) {
                            list[index].apiKey = storedPlaintext
                            scrubbedCopy[index].apiKey = ""
                            shouldScrubPersistedPlaintext = true
                            secretTracker.lock.lock()
                            secretTracker.transientlyUnavailableAccounts.remove(account)
                            secretTracker.knownNonEmptyAccounts.insert(account)
                            secretTracker.unmigratedPlaintextByAccount.removeValue(forKey: account)
                            secretTracker.lock.unlock()
                        } else {
                            // 迁移保存失败时保留旧明文字段，严禁清空。
                            list[index].apiKey = storedPlaintext
                            scrubbedCopy[index].apiKey = storedPlaintext
                            preservedPlaintextIDs.insert(list[index].uuid)
                            secretTracker.lock.lock()
                            secretTracker.knownNonEmptyAccounts.insert(account)
                            secretTracker.unmigratedPlaintextByAccount[account] = storedPlaintext
                            secretTracker.lock.unlock()
                        }
                    } else {
                        // 钥匙串瞬态不可读导致内存中密钥为空，记录瞬态标记以防后续 saveConfigs 误删。
                        list[index].apiKey = ""
                        secretTracker.lock.lock()
                        secretTracker.transientlyUnavailableAccounts.insert(account)
                        secretTracker.knownNonEmptyAccounts.remove(account)
                        secretTracker.lock.unlock()
                    }

                case .itemNotFound, .value:
                    secretTracker.lock.lock()
                    secretTracker.transientlyUnavailableAccounts.remove(account)
                    secretTracker.lock.unlock()
                    if !storedPlaintext.isEmpty {
                        if KeychainCredentialStore.save(
                            storedPlaintext,
                            service: KeychainServiceNames.gatewayProviders,
                            account: account
                        ) {
                            list[index].apiKey = storedPlaintext
                            scrubbedCopy[index].apiKey = ""
                            shouldScrubPersistedPlaintext = true
                            secretTracker.lock.lock()
                            secretTracker.knownNonEmptyAccounts.insert(account)
                            secretTracker.explicitlyClearedAccounts.remove(account)
                            secretTracker.unmigratedPlaintextByAccount.removeValue(forKey: account)
                            secretTracker.lock.unlock()
                        } else {
                            // 写入钥匙串失败时严禁清空 UserDefaults 中的旧明文字段。
                            list[index].apiKey = storedPlaintext
                            scrubbedCopy[index].apiKey = storedPlaintext
                            preservedPlaintextIDs.insert(list[index].uuid)
                            secretTracker.lock.lock()
                            secretTracker.knownNonEmptyAccounts.insert(account)
                            secretTracker.unmigratedPlaintextByAccount[account] = storedPlaintext
                            secretTracker.lock.unlock()
                        }
                    } else {
                        secretTracker.lock.lock()
                        secretTracker.knownNonEmptyAccounts.remove(account)
                        secretTracker.unmigratedPlaintextByAccount.removeValue(forKey: account)
                        secretTracker.lock.unlock()
                    }
                }
            }

            if shouldScrubPersistedPlaintext,
               let scrubbedData = encodeConfigsForPersistence(scrubbedCopy, preservingPlaintextIDs: preservedPlaintextIDs) {
                defaults.set(scrubbedData, forKey: configsKey)
            }
            return normalizedRuntimeConfigs(from: list)
        }
        return defaultRuntimeConfigs()
    }

    static func saveConfigs(_ list: [ProviderConfig], defaults: UserDefaults = .standard) {
        let existingStoredPlaintext: [String: String] = {
            guard let data = defaults.data(forKey: configsKey),
                  let raw = try? JSONDecoder().decode([ProviderConfig].self, from: data) else {
                return [:]
            }
            var map: [String: String] = [:]
            for item in raw {
                let clean = item.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
                if !clean.isEmpty {
                    map[item.uuid.uuidString] = clean
                }
            }
            return map
        }()

        var persisted = normalizedRuntimeConfigs(from: list)
        var preservedPlaintextIDs = Set<UUID>()
        for index in persisted.indices {
            let key = persisted[index].apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
            let account = persisted[index].uuid.uuidString
            if key.isEmpty {
                secretTracker.lock.lock()
                let wasTransient = secretTracker.transientlyUnavailableAccounts.contains(account)
                let wasKnownNonEmpty = secretTracker.knownNonEmptyAccounts.contains(account)
                let wasExplicitlyCleared = secretTracker.explicitlyClearedAccounts.contains(account)
                let unmigratedPlaintext = secretTracker.unmigratedPlaintextByAccount[account] ?? existingStoredPlaintext[account]
                secretTracker.lock.unlock()

                if wasTransient && !wasExplicitlyCleared {
                    // 锁屏瞬态未水合配置回写时严禁删除钥匙串真实密钥。
                    persisted[index].apiKey = ""
                } else if !wasTransient && (wasKnownNonEmpty || wasExplicitlyCleared) {
                    // 仅当确认用户曾持有密钥并主动清空（或显式重置），且当前非钥匙串瞬态错误时，才执行删除。
                    let currentStatus = KeychainCredentialStore.loadResult(
                        service: KeychainServiceNames.gatewayProviders,
                        account: account
                    )
                    if case .transientError = currentStatus {
                        // 当前钥匙串瞬态不可达，跳过删除以保护既有密钥。
                        if let unmigratedPlaintext, !wasExplicitlyCleared {
                            persisted[index].apiKey = unmigratedPlaintext
                            preservedPlaintextIDs.insert(persisted[index].uuid)
                        } else {
                            persisted[index].apiKey = ""
                        }
                    } else if KeychainCredentialStore.delete(
                        service: KeychainServiceNames.gatewayProviders,
                        account: account
                    ) {
                        secretTracker.lock.lock()
                        secretTracker.knownNonEmptyAccounts.remove(account)
                        secretTracker.explicitlyClearedAccounts.remove(account)
                        secretTracker.unmigratedPlaintextByAccount.removeValue(forKey: account)
                        secretTracker.lock.unlock()
                        persisted[index].apiKey = ""
                    } else if let unmigratedPlaintext, !wasExplicitlyCleared {
                        persisted[index].apiKey = unmigratedPlaintext
                        preservedPlaintextIDs.insert(persisted[index].uuid)
                    } else {
                        persisted[index].apiKey = ""
                    }
                } else {
                    persisted[index].apiKey = ""
                }
            } else {
                let saved = KeychainCredentialStore.save(
                    key,
                    service: KeychainServiceNames.gatewayProviders,
                    account: account
                )
                if saved {
                    secretTracker.lock.lock()
                    secretTracker.transientlyUnavailableAccounts.remove(account)
                    secretTracker.knownNonEmptyAccounts.insert(account)
                    secretTracker.explicitlyClearedAccounts.remove(account)
                    secretTracker.unmigratedPlaintextByAccount.removeValue(forKey: account)
                    secretTracker.lock.unlock()
                    persisted[index].apiKey = ""
                } else {
                    // 钥匙串写入失败时，必须在锁内读取历史未迁移明文并通过受控保底编码保留，防止密钥静默蒸发或字典并发数据竞争。
                    let fallbackPlaintext: String? = {
                        secretTracker.lock.lock()
                        defer { secretTracker.lock.unlock() }
                        let candidate = !key.isEmpty
                            ? key
                            : (secretTracker.unmigratedPlaintextByAccount[account] ?? existingStoredPlaintext[account])
                        if let candidate, !candidate.isEmpty {
                            secretTracker.unmigratedPlaintextByAccount[account] = candidate
                            secretTracker.knownNonEmptyAccounts.insert(account)
                            return candidate
                        }
                        return nil
                    }()
                    if let fallbackPlaintext {
                        persisted[index].apiKey = fallbackPlaintext
                        preservedPlaintextIDs.insert(persisted[index].uuid)
                    } else {
                        persisted[index].apiKey = ""
                    }
                }
            }
        }
        if let data = encodeConfigsForPersistence(persisted, preservingPlaintextIDs: preservedPlaintextIDs) {
            defaults.set(data, forKey: configsKey)
        }
    }

    private static func defaultRuntimeConfigs() -> [ProviderConfig] {
        ProviderKind.catalogCases.map { kind in
            ProviderConfig(
                name: kind.defaultID,
                baseURL: kind.defaultBaseURL,
                kind: kind,
                modelsText: kind.defaultModelsText,
                enabled: kind == .ollama
            )
        }
    }

    private static func normalizedRuntimeConfigs(from list: [ProviderConfig]) -> [ProviderConfig] {
        var result = defaultRuntimeConfigs()
        for config in list where config.kind.isMainRuntimeSource {
            guard let index = result.firstIndex(where: { $0.kind == config.kind }) else { continue }
            result[index] = migratedRuntimeConfig(config)
        }
        if !result.contains(where: \.enabled) {
            if let index = result.firstIndex(where: { $0.kind == .ollama }) {
                result[index].enabled = true
            }
        } else {
            var didKeepFirstEnabled = false
            for index in result.indices {
                if result[index].enabled, !didKeepFirstEnabled {
                    didKeepFirstEnabled = true
                } else {
                    result[index].enabled = false
                }
            }
        }
        return result
    }

    private static func migratedRuntimeConfig(_ config: ProviderConfig) -> ProviderConfig {
        var migrated = config
        let models = configuredModels(from: migrated.modelsText)
        if migrated.kind == .codexCLI,
           models.isEmpty || models.contains(where: isStaleCodexDefaultModel) {
            migrated.modelsText = ""
        }
        if migrated.kind == .ollama,
           models.contains(where: isStaleOllamaDefaultModel) {
            migrated.modelsText = ""
        }
        if migrated.kind == .antigravityCLI {
            let command = migrated.baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
            if command.isEmpty || command == "antigravity" {
                migrated.baseURL = ProviderKind.antigravityCLI.defaultBaseURL
            }
            if models.isEmpty || models.contains("antigravity") {
                migrated.modelsText = ""
            }
        }
        return migrated
    }

    private static func isStaleCodexDefaultModel(_ model: String) -> Bool {
        ["codex", "gpt-5-codex", "gpt-5", "o4-mini"].contains(model.lowercased())
    }

    private static func isStaleOllamaDefaultModel(_ model: String) -> Bool {
        ["gemma3:4b", "gpt-oss:20b", "qwen3:8b"].contains(model.lowercased())
    }
}
