import Foundation
import Security

/// 全仓统一的钥匙串服务标识常量。
public enum KeychainServiceNames: Sendable {
    public static let remoteBindings = "ai.phoneclaw.remote.bindings"
    public static let gatewayPairedDevices = "ai.phoneclaw.gateway.pairedDevices"
    public static let gatewayProviders = "ai.phoneclaw.gateway.providers"
}

/// 跨平台凭证存储抽象协议，用于隔离生产钥匙串与内存测试替身。
public protocol CredentialStoring: Sendable {
    func load(service: String, account: String) -> String?
    @discardableResult
    func save(_ value: String, service: String, account: String) -> Bool
    @discardableResult
    func delete(service: String, account: String) -> Bool
}

public struct SystemKeychainCredentialStore: CredentialStoring {
    public init() {}

    public func load(service: String, account: String) -> String? {
        KeychainCredentialStore.load(service: service, account: account)
    }

    @discardableResult
    public func save(_ value: String, service: String, account: String) -> Bool {
        KeychainCredentialStore.save(value, service: service, account: account)
    }

    @discardableResult
    public func delete(service: String, account: String) -> Bool {
        KeychainCredentialStore.delete(service: service, account: account)
    }
}

public final class InMemoryCredentialStore: CredentialStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String: String] = [:]

    public init() {}

    private func key(service: String, account: String) -> String {
        "\(service)::\(account)"
    }

    public func load(service: String, account: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return storage[key(service: service, account: account)]
    }

    @discardableResult
    public func save(_ value: String, service: String, account: String) -> Bool {
        let clean = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return delete(service: service, account: account) }
        lock.lock()
        defer { lock.unlock() }
        storage[key(service: service, account: account)] = clean
        return true
    }

    @discardableResult
    public func delete(service: String, account: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        storage.removeValue(forKey: key(service: service, account: account))
        return true
    }
}

/// 参数化通用钥匙串凭证存储，供手机客户端与网关服务端共用。
public enum KeychainCredentialStore: Sendable {
    public static func load(service: String, account: String) -> String? {
        var result: CFTypeRef?
        let status = SecItemCopyMatching(
            baseQuery(service: service, account: account, returningData: true) as CFDictionary,
            &result
        )
        guard status == errSecSuccess, let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    @discardableResult
    public static func save(_ value: String, service: String, account: String) -> Bool {
        let clean = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return delete(service: service, account: account) }
        let data = Data(clean.utf8)
        let query = baseQuery(service: service, account: account, returningData: false)
        let updateStatus = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if updateStatus == errSecSuccess { return true }
        guard updateStatus == errSecItemNotFound else { return false }

        var addQuery = query
        addQuery[kSecValueData as String] = data
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(addQuery as CFDictionary, nil) == errSecSuccess
    }

    @discardableResult
    public static func delete(service: String, account: String) -> Bool {
        let status = SecItemDelete(baseQuery(service: service, account: account, returningData: false) as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }

    public static func randomToken(byteCount: Int = 32) -> String {
        var bytes = [UInt8](repeating: 0, count: byteCount)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        if status == errSecSuccess {
            return Data(bytes).base64EncodedString()
        }
        return UUID().uuidString + "." + UUID().uuidString
    }

    private static func baseQuery(service: String, account: String, returningData: Bool) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        if returningData {
            query[kSecReturnData as String] = true
            query[kSecMatchLimit as String] = kSecMatchLimitOne
        }
        return query
    }
}
