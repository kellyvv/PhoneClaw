import Foundation
import Network
import Observation

// MARK: - 局域网服务发现

public enum LANService: Sendable {
    public static let type = "_phoneclaw-llm._tcp"
    public static let txtKeyID = "id"
    public static let txtKeyVersion = "v"
    public static let version = "1"

    /// DNS-SD TXT（长度前缀键值编码），供广播器和网关共用。
    public static func txtData(macID: String) -> Data {
        var data = Data()
        for (k, v) in [(txtKeyID, macID), (txtKeyVersion, version)] {
            let bytes = Array("\(k)=\(v)".utf8.prefix(255))
            data.append(UInt8(bytes.count))
            data.append(contentsOf: bytes)
        }
        return data
    }
}

/// 局域网中发现到的 Mac 网关。
public struct DiscoveredMac: Identifiable, Hashable, Sendable {
    public let id: String            // 服务实例名（Bonjour 名称），作为列表稳定键
    public let name: String          // 友好显示名称
    public let macID: String?        // TXT 记录中的稳定标识，供绑定层使用
    public let endpoint: NWEndpoint  // 网络连接与地址解析端点

    public init(id: String, name: String, macID: String?, endpoint: NWEndpoint) {
        self.id = id
        self.name = name
        self.macID = macID
        self.endpoint = endpoint
    }

    public static func == (l: DiscoveredMac, r: DiscoveredMac) -> Bool {
        l.id == r.id && l.macID == r.macID
    }

    public func hash(into h: inout Hasher) {
        h.combine(id)
    }
}

// MARK: - 手机侧局域网发现服务

@Observable
public final class LANDiscoveryService {
    public private(set) var discovered: [DiscoveredMac] = []
    @ObservationIgnored private var browser: NWBrowser?

    public init() {}

    public func start() {
        guard browser == nil else { return }
        let params = NWParameters()
        // 必须使用 bonjourWithTXTRecord 才能将 TXT 记录携带至 result.metadata，绑定层依赖其中的 macID。
        let browser = NWBrowser(for: .bonjourWithTXTRecord(type: LANService.type, domain: nil), using: params)
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            guard let self else { return }
            let macs: [DiscoveredMac] = results.compactMap { result in
                guard case let .service(name, _, _, _) = result.endpoint else { return nil }
                var macID: String?
                if case let .bonjour(txt) = result.metadata {
                    macID = txt[LANService.txtKeyID]
                }
                return DiscoveredMac(id: name, name: name, macID: macID, endpoint: result.endpoint)
            }
            self.discovered = macs.sorted { $0.name < $1.name }
        }
        browser.start(queue: .main)
        self.browser = browser
    }

    public func stop() {
        browser?.cancel()
        browser = nil
        discovered = []
    }

    /// 将 Bonjour 端点解析为用于网络请求的主机与端口。
    public func resolve(_ endpoint: NWEndpoint, timeout: TimeInterval = 6) async -> (host: String, port: UInt16)? {
        await withCheckedContinuation { (cont: CheckedContinuation<(host: String, port: UInt16)?, Never>) in
            // 强制采用 IPv4：避免手机端解析成 IPv6 链路本地地址导致 URL 拼接异常。
            let params = NWParameters.tcp
            if let ip = params.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options {
                ip.version = .v4
            }
            let conn = NWConnection(to: endpoint, using: params)
            let once = LANOnceFlag()
            @Sendable func finish(_ value: (host: String, port: UInt16)?) {
                guard once.fire() else { return }
                conn.cancel()
                cont.resume(returning: value)
            }
            conn.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if case let .hostPort(host, port)? = conn.currentPath?.remoteEndpoint {
                        finish((LANDiscoveryService.hostString(host), port.rawValue))
                    } else {
                        finish(nil)
                    }
                case .failed, .cancelled:
                    finish(nil)
                default:
                    break
                }
            }
            conn.start(queue: .global())
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { finish(nil) }
        }
    }

    private static func hostString(_ host: NWEndpoint.Host) -> String {
        switch host {
        case .name(let n, _): return n
        case .ipv4(let a): return "\(a)"
        case .ipv6(let a): return "\(a)"
        @unknown default: return ""
        }
    }
}

/// 单次触发保护锁，防止连接解析回调重复唤醒续体。
public final class LANOnceFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false

    public init() {}

    public func fire() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if fired { return false }
        fired = true
        return true
    }
}
