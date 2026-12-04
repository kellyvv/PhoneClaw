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
        guard let data = defaults.data(forKey: Self.defaultsKey),
              let list = try? JSONDecoder().decode([MacBinding].self, from: data) else {
            return []
        }

        var needsScrub = false
        let hydrated = list.map { stored -> MacBinding in
            var binding = stored
            if let secret = credentialStore.load(
                service: KeychainServiceNames.remoteBindings,
                account: binding.macID
            ), !secret.isEmpty {
                binding.secret = secret
            } else {
                let legacySecret = binding.secret.trimmingCharacters(in: .whitespacesAndNewlines)
                if !legacySecret.isEmpty && legacySecret != "(pending-handshake)" {
                    credentialStore.save(
                        legacySecret,
                        service: KeychainServiceNames.remoteBindings,
                        account: binding.macID
                    )
                    binding.secret = legacySecret
                    needsScrub = true
                }
            }
            if !stored.secret.isEmpty {
                needsScrub = true
            }
            return binding
        }
        if needsScrub {
            persist(hydrated)
        }
        return hydrated
    }

    public func binding(macID: String) -> MacBinding? {
        all().first { $0.macID == macID }
    }

    public func save(_ binding: MacBinding) {
        let secret = binding.secret.trimmingCharacters(in: .whitespacesAndNewlines)
        if secret.isEmpty || secret == "(pending-handshake)" {
            credentialStore.delete(
                service: KeychainServiceNames.remoteBindings,
                account: binding.macID
            )
        } else {
            credentialStore.save(
                secret,
                service: KeychainServiceNames.remoteBindings,
                account: binding.macID
            )
        }
        var list = all().filter { $0.macID != binding.macID }
        list.append(binding)
        persist(list)
    }

    public func remove(macID: String) {
        let remaining = all().filter { $0.macID != macID }
        credentialStore.delete(
            service: KeychainServiceNames.remoteBindings,
            account: macID
        )
        persist(remaining)
    }

    private func persist(_ list: [MacBinding]) {
        let scrubbed = list.map { binding -> MacBinding in
            var copy = binding
            copy.secret = ""
            return copy
        }
        if let data = try? JSONEncoder().encode(scrubbed) {
            defaults.set(data, forKey: Self.defaultsKey)
        }
    }
}
