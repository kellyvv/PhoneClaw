import Foundation
import Network
import XCTest
@testable import PhoneClawRemoteProtocol

final class LANDiscoveryTests: XCTestCase {

    private func decodeTXTRecords(_ data: Data) -> [String] {
        var entries: [String] = []
        var offset = 0
        while offset < data.count {
            let length = Int(data[offset])
            offset += 1
            guard offset + length <= data.count else {
                XCTFail("Truncated DNS-SD TXT entry")
                break
            }
            let slice = data.subdata(in: offset..<(offset + length))
            entries.append(String(decoding: slice, as: UTF8.self))
            offset += length
        }
        return entries
    }

    func testTXTRecordEncodingContainsIDAndVersionAndClampsAt255Bytes() {
        let normal = LANService.txtData(macID: "mac-studio-01")
        XCTAssertEqual(decodeTXTRecords(normal), ["id=mac-studio-01", "v=1"])

        let oversizedID = String(repeating: "a", count: 400)
        let clamped = LANService.txtData(macID: oversizedID)
        let records = decodeTXTRecords(clamped)
        XCTAssertEqual(records.count, 2)
        XCTAssertEqual(records[0].utf8.count, 255)
        XCTAssertTrue(records[0].hasPrefix("id="))
        XCTAssertEqual(records[1], "v=1")
    }

    func testDiscoveredMacEqualityAndHashingContracts() {
        let ep1 = NWEndpoint.hostPort(host: "127.0.0.1", port: 8080)
        let ep2 = NWEndpoint.hostPort(host: "127.0.0.1", port: 9090)

        let a = DiscoveredMac(id: "MacA", name: "Display A", macID: "id-1", endpoint: ep1)
        let aRenamed = DiscoveredMac(id: "MacA", name: "Display A v2", macID: "id-1", endpoint: ep2)
        let aDifferentMacID = DiscoveredMac(id: "MacA", name: "Display A", macID: "id-2", endpoint: ep1)
        let b = DiscoveredMac(id: "MacB", name: "Display B", macID: "id-1", endpoint: ep1)

        XCTAssertEqual(a, aRenamed)
        XCTAssertNotEqual(a, aDifferentMacID)
        XCTAssertNotEqual(a, b)

        var set = Set<DiscoveredMac>()
        set.insert(a)
        set.insert(aRenamed)
        set.insert(b)
        XCTAssertEqual(set.count, 2)
    }

    func testLANOnceFlagAllowsExactlyOneWinnerUnderHighConcurrency() async {
        let flag = LANOnceFlag()
        let winners = await withTaskGroup(of: Int.self, returning: Int.self) { group in
            for _ in 0..<64 {
                group.addTask {
                    flag.fire() ? 1 : 0
                }
            }
            var total = 0
            for await hit in group {
                total += hit
            }
            return total
        }

        XCTAssertEqual(winners, 1)
        XCTAssertFalse(flag.fire())
    }

    func testLANDiscoveryServiceResolvesLoopbackListenerAndHandlesUnreachableTimeout() async throws {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let listener = try NWListener(using: params)

        let readyPort: UInt16 = try await withCheckedThrowingContinuation { continuation in
            let once = LANOnceFlag()
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if once.fire(), let port = listener.port?.rawValue {
                        continuation.resume(returning: port)
                    }
                case .failed(let error):
                    if once.fire() {
                        continuation.resume(throwing: error)
                    }
                default:
                    break
                }
            }
            listener.newConnectionHandler = { conn in
                conn.start(queue: .global())
            }
            listener.start(queue: .global())
        }
        defer { listener.cancel() }

        let service = LANDiscoveryService()
        let endpoint = NWEndpoint.hostPort(
            host: .ipv4(.loopback),
            port: NWEndpoint.Port(rawValue: readyPort)!
        )
        let resolved = await service.resolve(endpoint, timeout: 3.0)
        XCTAssertEqual(resolved?.host, "127.0.0.1")
        XCTAssertEqual(resolved?.port, readyPort)

        // 不可达端点在短超时后干净返回 nil，且不发生重复 resume
        let closedEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: 1)
        let failed = await service.resolve(closedEndpoint, timeout: 0.3)
        XCTAssertNil(failed)

        // start / stop 幂等且清空 discovered（在 MainActor 上调用以匹配 NWBrowser(queue: .main) 的主队列回调）
        await MainActor.run {
            service.start()
            service.start()
            service.stop()
            service.stop()
            XCTAssertTrue(service.discovered.isEmpty)
        }
    }
}
