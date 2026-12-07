import Foundation

/// 手机与 Mac 网关的持久绑定记录。密钥仅进钥匙串，不落盘 UserDefaults。
public struct MacBinding: Codable, Equatable, Sendable {
    public let macID: String
    public var name: String
    public var secret: String
    public var boundAt: Date
    public var endpoint: String? = nil

    public init(
        macID: String,
        name: String,
        secret: String,
        boundAt: Date,
        endpoint: String? = nil
    ) {
        self.macID = macID
        self.name = name
        self.secret = secret
        self.boundAt = boundAt
        self.endpoint = endpoint
    }
}

/// 绑定持久化存储。UserDefaults 仅保存非秘密元数据，令牌由凭证存储管理。
public final class BindingStore {
    public static let defaultsKey = "PhoneClaw.remote.bindings"
    private let defaults: UserDefaults
    private let credentialStore: any CredentialStoring

    public init(
        defaults: UserDefaults = .standard,
        credentialStore: any CredentialStoring = SystemKeychainCredentialStore()
    ) {
        self.defaults = defaults
        self.credentialStore = credentialStore
    }

    public func all() -> [MacBinding] {
        guard let list = rawStoredBindings() else {
            return []
        }

        var needsScrub = false
        var unmigratedSecrets: [String: String] = [:]
        let hydrated = list.map { stored -> MacBinding in
            var binding = stored
            let loadStatus = credentialStore.loadResult(
                service: KeychainServiceNames.remoteBindings,
                account: binding.macID
            )
            if case .value(let secret) = loadStatus, !secret.isEmpty {
                binding.secret = secret
                if !stored.secret.isEmpty {
                    needsScrub = true
                }
            } else {
                let legacySecret = stored.secret.trimmingCharacters(in: .whitespacesAndNewlines)
                if !legacySecret.isEmpty && legacySecret != "(pending-handshake)" {
                    let saved = credentialStore.save(
                        legacySecret,
                        service: KeychainServiceNames.remoteBindings,
                        account: binding.macID
                    )
                    binding.secret = legacySecret
                    if saved {
                        needsScrub = true
                    } else {
                        // 钥匙串写入失败时严禁擦除旧明文字段，留待后续重试迁移。
                        unmigratedSecrets[binding.macID] = stored.secret
                    }
                } else if !stored.secret.isEmpty {
                    needsScrub = true
                }
            }
            return binding
        }
        if needsScrub {
            persist(hydrated, preservingPlaintextFor: unmigratedSecrets)
        }
        return hydrated
    }

    public func binding(macID: String) -> MacBinding? {
        all().first { $0.macID == macID }
    }

    public func save(_ binding: MacBinding) {
        let rawBefore = rawStoredBindings() ?? []
        let previousStoredSecret = rawBefore.first(where: { $0.macID == binding.macID })?.secret ?? ""

        var list = all().filter { $0.macID != binding.macID }
        let rawAfterAll = rawStoredBindings() ?? []
        var preservedSecrets: [String: String] = [:]
        for item in rawAfterAll where item.macID != binding.macID && !item.secret.isEmpty {
            preservedSecrets[item.macID] = item.secret
        }

        let secret = binding.secret.trimmingCharacters(in: .whitespacesAndNewlines)
        if secret.isEmpty || secret == "(pending-handshake)" {
            if case .transientError = credentialStore.loadResult(
                service: KeychainServiceNames.remoteBindings,
                account: binding.macID
            ), secret.isEmpty {
                // 钥匙串处于瞬态读取失败时不盲目删除既有凭证。
            } else {
                credentialStore.delete(
                    service: KeychainServiceNames.remoteBindings,
                    account: binding.macID
                )
            }
        } else {
            let saved = credentialStore.save(
                secret,
                service: KeychainServiceNames.remoteBindings,
                account: binding.macID
            )
            if !saved && !previousStoredSecret.isEmpty {
                preservedSecrets[binding.macID] = previousStoredSecret
            }
        }
        list.append(binding)
        persist(list, preservingPlaintextFor: preservedSecrets)
    }

    public func remove(macID: String) {
        let remaining = all().filter { $0.macID != macID }
        let rawRemaining = rawStoredBindings() ?? []
        var preservedSecrets: [String: String] = [:]
        for item in rawRemaining where item.macID != macID && !item.secret.isEmpty {
            preservedSecrets[item.macID] = item.secret
        }
        credentialStore.delete(
            service: KeychainServiceNames.remoteBindings,
            account: macID
        )
        persist(remaining, preservingPlaintextFor: preservedSecrets)
    }

    private func rawStoredBindings() -> [MacBinding]? {
        guard let data = defaults.data(forKey: Self.defaultsKey),
              let list = try? JSONDecoder().decode([MacBinding].self, from: data) else {
            return nil
        }
        return list
    }

    private func persist(_ list: [MacBinding], preservingPlaintextFor unmigratedSecrets: [String: String] = [:]) {
        let scrubbed = list.map { binding -> MacBinding in
            var copy = binding
            copy.secret = unmigratedSecrets[binding.macID] ?? ""
            return copy
        }
        if let data = try? JSONEncoder().encode(scrubbed) {
            defaults.set(data, forKey: Self.defaultsKey)
        }
    }
}
