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
    var providerConfigs: [ProviderConfig] = GatewayModel.loadConfigs()

    @ObservationIgnored private var gateway: MacGateway?

    private func buildProviders(from configs: [ProviderConfig]? = nil) -> [any GatewayProvider] {
        (configs ?? providerConfigs)
            .filter { $0.enabled && ($0.kind.isMainRuntimeSource || $0.kind == .echo) }
            .map { makeProvider(from: $0) }
    }

    private func makeProvider(from config: ProviderConfig) -> any GatewayProvider {
        let name = config.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let baseURL = config.baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        switch config.kind {
        case .codexCLI:
            return LocalCLIProvider(
                id: name,
                command: baseURL,
                mode: .codex,
                advertisedModels: Self.configuredModels(from: config.modelsText)
            )
        case .antigravityCLI:
            let antigravityModels = Self.configuredModels(from: config.modelsText)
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
        let apiKey = config.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        return OpenAICompatibleProvider(
            id: name,
            base: baseURL,
            apiKey: apiKey.isEmpty ? nil : apiKey,
            advertisedModels: Self.configuredModels(from: config.modelsText),
            extraHeaders: Self.providerExtraHeaders(for: config.kind),
            restrictToAdvertisedModels: config.kind == .ollama,
            supportsOllamaTags: config.kind == .ollama
        )
    }

    init() { start() }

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
    func revoke(_ device: PairedDevice) { gateway?.revoke(token: device.token); refreshPaired() }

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
        KeychainCredentialStore.delete(
            service: KeychainServiceNames.gatewayProviders,
            account: id.uuidString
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
        if !kind.commonlyUsesAPIKey {
            providerConfigs[index].apiKey = ""
            KeychainCredentialStore.delete(
                service: KeychainServiceNames.gatewayProviders,
                account: id.uuidString
            )
        }
        if kind == .echo {
            providerConfigs[index].apiKey = ""
            KeychainCredentialStore.delete(
                service: KeychainServiceNames.gatewayProviders,
                account: id.uuidString
            )
        }
    }

    func testProvider(_ config: ProviderConfig) async {
        let cleanName = config.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanName.isEmpty else {
            providerTestResults[config.uuid] = "Provider id 不能为空"
            return
        }
        if config.kind.needsAPIKey, config.apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            providerTestResults[config.uuid] = "需要 API Key"
            return
        }
        if config.kind.usesCommand, config.baseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            providerTestResults[config.uuid] = "需要 CLI 命令"
            return
        }
        providerTestResults[config.uuid] = "测试中..."
        let provider = makeProvider(from: config)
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

    static func loadConfigs() -> [ProviderConfig] {
        if let data = UserDefaults.standard.data(forKey: configsKey),
           var list = try? JSONDecoder().decode([ProviderConfig].self, from: data),
           !list.isEmpty {
            for index in list.indices {
                let account = list[index].uuid.uuidString
                if let key = KeychainCredentialStore.load(
                    service: KeychainServiceNames.gatewayProviders,
                    account: account
                ), !key.isEmpty {
                    list[index].apiKey = key
                } else if !list[index].apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    KeychainCredentialStore.save(
                        list[index].apiKey,
                        service: KeychainServiceNames.gatewayProviders,
                        account: account
                    )
                }
            }
            return normalizedRuntimeConfigs(from: list)
        }
        return defaultRuntimeConfigs()
    }

    static func saveConfigs(_ list: [ProviderConfig]) {
        var persisted = normalizedRuntimeConfigs(from: list)
        for index in persisted.indices {
            let key = persisted[index].apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
            let account = persisted[index].uuid.uuidString
            if key.isEmpty {
                KeychainCredentialStore.delete(
                    service: KeychainServiceNames.gatewayProviders,
                    account: account
                )
            } else {
                KeychainCredentialStore.save(
                    key,
                    service: KeychainServiceNames.gatewayProviders,
                    account: account
                )
            }
            persisted[index].apiKey = ""
        }
        if let data = try? JSONEncoder().encode(persisted) {
            UserDefaults.standard.set(data, forKey: configsKey)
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
