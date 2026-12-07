import Foundation
import Security

/// 全仓统一的钥匙串服务标识常量。
public enum KeychainServiceNames: Sendable {
    public static let remoteBindings = "ai.phoneclaw.remote.bindings"
    public static let gatewayPairedDevices = "ai.phoneclaw.gateway.pairedDevices"
    public static let gatewayProviders = "ai.phoneclaw.gateway.providers"
}

/// 钥匙串精确读取状态，区分“条目不存在”与“锁屏/权限拒绝等瞬态读取失败”。
public enum KeychainLoadResult: Equatable, Sendable {
    case value(String)
    case itemNotFound
    case transientError(OSStatus)
}

/// 跨平台凭证存储抽象协议，用于隔离生产钥匙串与内存测试替身。
public protocol CredentialStoring: Sendable {
    func load(service: String, account: String) -> String?
    func loadResult(service: String, account: String) -> KeychainLoadResult
    @discardableResult
    func save(_ value: String, service: String, account: String) -> Bool
    @discardableResult
    func delete(service: String, account: String) -> Bool
}

public extension CredentialStoring {
    func loadResult(service: String, account: String) -> KeychainLoadResult {
        if let value = load(service: service, account: account) {
            return .value(value)
        }
        return .itemNotFound
    }
}

public struct SystemKeychainCredentialStore: CredentialStoring {
    public init() {}

    public func load(service: String, account: String) -> String? {
        KeychainCredentialStore.load(service: service, account: account)
    }

    public func loadResult(service: String, account: String) -> KeychainLoadResult {
        KeychainCredentialStore.loadResult(service: service, account: account)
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
    private var _simulatedLoadError: OSStatus?
    private var _simulatedSaveSuccess: Bool = true
    private var _simulatedDeleteSuccess: Bool = true

    public init() {}

    /// 供测试注入模拟钥匙串瞬态读取错误（如 errSecInteractionNotAllowed）。
    public var simulatedLoadError: OSStatus? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _simulatedLoadError
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            _simulatedLoadError = newValue
        }
    }

    /// 供测试注入模拟钥匙串写入失败。
    public var simulatedSaveSuccess: Bool {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _simulatedSaveSuccess
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            _simulatedSaveSuccess = newValue
        }
    }

    /// 供测试注入模拟钥匙串删除失败。
    public var simulatedDeleteSuccess: Bool {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _simulatedDeleteSuccess
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            _simulatedDeleteSuccess = newValue
        }
    }

    private func key(service: String, account: String) -> String {
        "\(service)::\(account)"
    }

    public func loadResult(service: String, account: String) -> KeychainLoadResult {
        lock.lock()
        defer { lock.unlock() }
        if let error = _simulatedLoadError {
            return .transientError(error)
        }
        if let value = storage[key(service: service, account: account)] {
            return .value(value)
        }
        return .itemNotFound
    }

    public func load(service: String, account: String) -> String? {
        if case .value(let value) = loadResult(service: service, account: account) {
            return value
        }
        return nil
    }

    @discardableResult
    public func save(_ value: String, service: String, account: String) -> Bool {
        let clean = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return delete(service: service, account: account) }
        lock.lock()
        defer { lock.unlock() }
        guard _simulatedSaveSuccess else { return false }
        storage[key(service: service, account: account)] = clean
        return true
    }

    @discardableResult
    public func delete(service: String, account: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard _simulatedDeleteSuccess else { return false }
        storage.removeValue(forKey: key(service: service, account: account))
        return true
    }
}

/// 参数化通用钥匙串凭证存储，供手机客户端与网关服务端共用。
public enum KeychainCredentialStore: Sendable {
    /// 测试钩子集合，支持注入瞬态错误与读写替身进行对抗单测。
    public struct Hooks: Sendable {
        public var loadResult: @Sendable (_ service: String, _ account: String) -> KeychainLoadResult
        public var save: @Sendable (_ value: String, _ service: String, _ account: String) -> Bool
        public var delete: @Sendable (_ service: String, _ account: String) -> Bool

        public init(
            loadResult: @escaping @Sendable (_ service: String, _ account: String) -> KeychainLoadResult,
            save: @escaping @Sendable (_ value: String, _ service: String, _ account: String) -> Bool,
            delete: @escaping @Sendable (_ service: String, _ account: String) -> Bool
        ) {
            self.loadResult = loadResult
            self.save = save
            self.delete = delete
        }
    }

    private final class TestingOverrideBox: @unchecked Sendable {
        private let lock = NSLock()
        private var hooks: Hooks?

        func currentHooks() -> Hooks? {
            lock.lock()
            defer { lock.unlock() }
            return hooks
        }

        func setHooks(_ newHooks: Hooks?) {
            lock.lock()
            defer { lock.unlock() }
            hooks = newHooks
        }
    }

    private static let testingOverride = TestingOverrideBox()

    /// 注入或清除自定义测试读写钩子（传 nil 恢复系统钥匙串）。
    public static func setTestingHooks(_ hooks: Hooks?) {
        testingOverride.setHooks(hooks)
    }

    /// 注入或清除内存凭证后端替身（传 nil 恢复系统钥匙串）。
    public static func setTestingBackend(_ store: (any CredentialStoring)?) {
        guard let store else {
            testingOverride.setHooks(nil)
            return
        }
        testingOverride.setHooks(Hooks(
            loadResult: { service, account in
                store.loadResult(service: service, account: account)
            },
            save: { value, service, account in
                store.save(value, service: service, account: account)
            },
            delete: { service, account in
                store.delete(service: service, account: account)
            }
        ))
    }

    /// 在指定测试后端作用域内执行同步操作并自动恢复原后端。
    public static func withTestingBackend<T>(
        _ store: any CredentialStoring,
        operation: () throws -> T
    ) rethrows -> T {
        let previous = testingOverride.currentHooks()
        setTestingBackend(store)
        defer { testingOverride.setHooks(previous) }
        return try operation()
    }

    /// 在指定测试后端作用域内执行异步操作并自动恢复原后端。
    public static func withTestingBackend<T>(
        _ store: any CredentialStoring,
        operation: () async throws -> T
    ) async rethrows -> T {
        let previous = testingOverride.currentHooks()
        setTestingBackend(store)
        defer { testingOverride.setHooks(previous) }
        return try await operation()
    }

    public static func loadResult(service: String, account: String) -> KeychainLoadResult {
        if let hooks = testingOverride.currentHooks() {
            return hooks.loadResult(service, account)
        }
        var result: CFTypeRef?
        let status = SecItemCopyMatching(
            baseQuery(service: service, account: account, returningData: true) as CFDictionary,
            &result
        )
        switch status {
        case errSecSuccess:
            guard let data = result as? Data,
                  let string = String(data: data, encoding: .utf8) else {
                return .transientError(errSecDecode)
            }
            return .value(string)
        case errSecItemNotFound:
            return .itemNotFound
        default:
            return .transientError(status)
        }
    }

    public static func load(service: String, account: String) -> String? {
        if case .value(let value) = loadResult(service: service, account: account) {
            return value
        }
        return nil
    }

    @discardableResult
    public static func save(_ value: String, service: String, account: String) -> Bool {
        if let hooks = testingOverride.currentHooks() {
            return hooks.save(value, service, account)
        }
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
        if let hooks = testingOverride.currentHooks() {
            return hooks.delete(service, account)
        }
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
