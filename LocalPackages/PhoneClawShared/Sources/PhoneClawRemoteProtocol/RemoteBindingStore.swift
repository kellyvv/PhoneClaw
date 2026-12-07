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
    public static let pendingHandshakeSentinel = "(pending-handshake)"
    private let defaults: UserDefaults
    private let credentialStore: any CredentialStoring
    private let operationLock = NSLock()
    /// 记录最近一次读取因锁屏等瞬态错误未能水合密钥的 macID，防止解锁瞬间回写空 secret 触发 TOCTOU 误删。
    private var transientlyUnavailableMacIDs: Set<String> = []

    public init(
        defaults: UserDefaults = .standard,
        credentialStore: any CredentialStoring = SystemKeychainCredentialStore()
    ) {
        self.defaults = defaults
        self.credentialStore = credentialStore
    }

    public func all() -> [MacBinding] {
        operationLock.lock()
        defer { operationLock.unlock() }
        return allUnlocked()
    }

    private func allUnlocked() -> [MacBinding] {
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
            switch loadStatus {
            case .value(let secret) where !secret.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty:
                let cleanSecret = secret.trimmingCharacters(in: .whitespacesAndNewlines)
                binding.secret = cleanSecret
                transientlyUnavailableMacIDs.remove(binding.macID)
                if !stored.secret.isEmpty {
                    needsScrub = true
                }

            case .transientError:
                let legacySecret = stored.secret.trimmingCharacters(in: .whitespacesAndNewlines)
                if !legacySecret.isEmpty && legacySecret != Self.pendingHandshakeSentinel {
                    let saved = credentialStore.save(
                        legacySecret,
                        service: KeychainServiceNames.remoteBindings,
                        account: binding.macID
                    )
                    binding.secret = legacySecret
                    if saved {
                        transientlyUnavailableMacIDs.remove(binding.macID)
                        needsScrub = true
                    } else {
                        unmigratedSecrets[binding.macID] = stored.secret
                    }
                } else {
                    binding.secret = stored.secret == Self.pendingHandshakeSentinel ? Self.pendingHandshakeSentinel : ""
                    transientlyUnavailableMacIDs.insert(binding.macID)
                }

            case .itemNotFound, .value:
                transientlyUnavailableMacIDs.remove(binding.macID)
                let legacySecret = stored.secret.trimmingCharacters(in: .whitespacesAndNewlines)
                if !legacySecret.isEmpty && legacySecret != Self.pendingHandshakeSentinel {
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
                } else if !stored.secret.isEmpty && stored.secret != Self.pendingHandshakeSentinel {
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
        operationLock.lock()
        defer { operationLock.unlock() }
        return allUnlocked().first { $0.macID == macID }
    }

    public func save(_ binding: MacBinding) {
        operationLock.lock()
        defer { operationLock.unlock() }

        let rawBefore = rawStoredBindings() ?? []
        let previousStoredSecret = rawBefore.first(where: { $0.macID == binding.macID })?.secret ?? ""
        let wasTransientBeforeSave = transientlyUnavailableMacIDs.contains(binding.macID)

        var list = allUnlocked().filter { $0.macID != binding.macID }
        let rawAfterAll = rawStoredBindings() ?? []
        var preservedSecrets: [String: String] = [:]
        for item in rawAfterAll where item.macID != binding.macID && !item.secret.isEmpty {
            preservedSecrets[item.macID] = item.secret
        }

        let secret = binding.secret.trimmingCharacters(in: .whitespacesAndNewlines)
        if secret == Self.pendingHandshakeSentinel {
            // 握手挂起态仅保存占位标记，绝不触碰或误删钥匙串中可能已存在的正式凭证。
            preservedSecrets[binding.macID] = Self.pendingHandshakeSentinel
        } else if secret.isEmpty {
            let isStillTransient = transientlyUnavailableMacIDs.contains(binding.macID)
            if wasTransientBeforeSave || isStillTransient {
                // 锁屏期间读出的空 secret 回写（含解锁瞬间及并发局域网端点自愈的连续多次回写）：
                // 严禁删除钥匙串真实凭证，且在操作级互斥锁内原子恢复瞬态保护标记，杜绝并发自愈回写误删。
                transientlyUnavailableMacIDs.insert(binding.macID)
            } else if case .transientError = credentialStore.loadResult(
                service: KeychainServiceNames.remoteBindings,
                account: binding.macID
            ) {
                // 当前钥匙串瞬态不可达时不盲目删除，并记入瞬态保护集合。
                transientlyUnavailableMacIDs.insert(binding.macID)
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
            if saved {
                transientlyUnavailableMacIDs.remove(binding.macID)
            } else {
                // 无论是新配对首次写入失败还是历史明文迁移失败，均保底暂存非空令牌防止静默丢失。
                preservedSecrets[binding.macID] = !secret.isEmpty ? secret : previousStoredSecret
            }
        }
        list.append(binding)
        persist(list, preservingPlaintextFor: preservedSecrets)
    }

    public func remove(macID: String) {
        operationLock.lock()
        defer { operationLock.unlock() }

        transientlyUnavailableMacIDs.remove(macID)
        let remaining = allUnlocked().filter { $0.macID != macID }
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
