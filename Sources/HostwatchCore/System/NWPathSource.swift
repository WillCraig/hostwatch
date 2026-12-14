import Foundation
import Network

/// Live path updates from NWPathMonitor.
public struct NWPathSource: PathSource {
    public init() {}

    public func updates() -> AsyncStream<PathSnapshot> {
        AsyncStream { continuation in
            let monitor = NWPathMonitor()
            monitor.pathUpdateHandler = { path in
                continuation.yield(Self.snapshot(path))
            }
            continuation.onTermination = { _ in monitor.cancel() }
            monitor.start(queue: DispatchQueue(label: "hostwatch.nwpath"))
        }
    }

    static func name(_ t: NWInterface.InterfaceType) -> String {
        switch t {
        case .wifi: return "wifi"
        case .wiredEthernet: return "wired"
        case .cellular: return "cellular"
        case .loopback: return "loopback"
        case .other: return "other"
        @unknown default: return "unknown"
        }
    }

    static func snapshot(_ path: NWPath) -> PathSnapshot {
        let status: String
        switch path.status {
        case .satisfied: status = "satisfied"
        case .unsatisfied: status = "unsatisfied"
        case .requiresConnection: status = "requires_connection"
        @unknown default: status = "unknown"
        }
        let types: [NWInterface.InterfaceType] = [.wifi, .wiredEthernet, .cellular, .loopback, .other]
        let used = types.filter { path.usesInterfaceType($0) }.map(name)
        let first = path.availableInterfaces.first
        return PathSnapshot(
            status: status, interfaces: used, primary: first.map { name($0.type) }, primaryName: first?.name,
            expensive: path.isExpensive, constrained: path.isConstrained,
            ipv4: path.supportsIPv4, ipv6: path.supportsIPv6, dns: path.supportsDNS)
    }
}
