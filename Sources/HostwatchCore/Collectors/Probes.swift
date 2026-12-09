import Foundation

public enum ProbeRole: String, Codable, Sendable {
    case gateway, dns, internet, https, tunnel
}

public struct ProbeResult: Equatable, Sendable {
    public var name: String
    public var role: ProbeRole
    public var ok: Bool
    public var ms: Double?
    public var error: String?
    public var detail: [String: JSONValue]

    public init(
        name: String, role: ProbeRole, ok: Bool, ms: Double? = nil, error: String? = nil,
        detail: [String: JSONValue] = [:]
    ) {
        self.name = name
        self.role = role
        self.ok = ok
        self.ms = ms
        self.error = error
        self.detail = detail
    }

    public var json: JSONValue {
        var o: [String: JSONValue] = detail
        o["name"] = .string(name)
        o["role"] = .string(role.rawValue)
        o["ok"] = .bool(ok)
        o["ms"] = .number(ms)
        if let error { o["error"] = .string(error) }
        return .object(o)
    }
}

public protocol Probe: Sendable {
    var name: String { get }
    var role: ProbeRole { get }
    func run() async -> ProbeResult
}

/// A scripted probe for tests.
public final class FakeProbe: Probe, @unchecked Sendable {
    public let name: String
    public let role: ProbeRole
    private let lock = NSLock()
    private var script: [ProbeResult]
    private var index = 0

    public init(name: String, role: ProbeRole, script: [ProbeResult]) {
        self.name = name
        self.role = role
        self.script = script
    }

    public convenience init(name: String, role: ProbeRole, ok: Bool, ms: Double = 5, error: String? = nil) {
        self.init(
            name: name, role: role,
            script: [ProbeResult(name: name, role: role, ok: ok, ms: ok ? ms : nil, error: ok ? nil : (error ?? "failed"))])
    }

    public func run() async -> ProbeResult {
        lock.withLock {
            let r = script[min(index, script.count - 1)]
            index += 1
            return r
        }
    }
}

public enum ProbeClassifier {
    /// Round classes that count as a connectivity problem.
    public static let outageClasses: Set<String> = ["lan_down", "wan_down", "tunnel_only", "dns_only"]
    public static let severity: [String: Int] = ["dns_only": 1, "tunnel_only": 2, "wan_down": 3, "lan_down": 4]

    /// ok, lan_down (gateway and internet failing), wan_down (internet failing),
    /// dns_only (name lookups failing while raw TCP works), tunnel_only, or degraded.
    public static func classify(_ results: [ProbeResult]) -> String {
        if results.allSatisfy(\.ok) { return "ok" }
        func group(_ roles: [ProbeRole]) -> [ProbeResult] { results.filter { roles.contains($0.role) } }
        func allFailed(_ g: [ProbeResult]) -> Bool { !g.isEmpty && g.allSatisfy { !$0.ok } }
        let gatewayFailed = allFailed(group([.gateway]))
        let internetFailed = allFailed(group([.internet, .https]))
        if gatewayFailed && internetFailed { return "lan_down" }
        if internetFailed { return "wan_down" }
        if allFailed(group([.dns])) && group([.internet]).contains(where: \.ok) { return "dns_only" }
        let failed = results.filter { !$0.ok }
        if failed.allSatisfy({ $0.role == .tunnel }) { return "tunnel_only" }
        return "degraded"
    }
}

/// Runs a set of probes every interval and emits one probe_round event.
public struct ProbeCollector: Collector {
    public let id = "probes"
    public let summary = "Reachability probes: gateway ping, TCP to 1.1.1.1, DNS timing, HTTPS HEAD, Cloudflare tunnel edge"
    public let mode = CollectorMode.periodic
    private let probes: [Probe]

    public init(probes: [Probe]) { self.probes = probes }

    public func sample(sink: EventSink) async {
        let results = await withTaskGroup(of: (Int, ProbeResult).self) { group -> [ProbeResult] in
            for (i, p) in probes.enumerated() {
                group.addTask { (i, await p.run()) }
            }
            var collected: [(Int, ProbeResult)] = []
            for await r in group { collected.append(r) }
            return collected.sorted { $0.0 < $1.0 }.map(\.1)
        }
        let cls = ProbeClassifier.classify(results)
        sink.emit(
            "probe_round", source: id,
            [
                "class": .string(cls),
                "ok_count": .int(results.filter(\.ok).count),
                "fail_count": .int(results.filter { !$0.ok }.count),
                "probes": .array(results.map(\.json)),
            ])
    }
}

/// Parsers for gateway discovery and ping output.
public enum NetParse {
    public struct Route: Equatable, Sendable {
        public var gateway: String?
        public var interface: String?
    }

    public static func defaultRoute(_ text: String) -> Route {
        var r = Route()
        for line in text.split(separator: "\n") {
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("gateway:") { r.gateway = t.dropFirst("gateway:".count).trimmingCharacters(in: .whitespaces) }
            if t.hasPrefix("interface:") { r.interface = t.dropFirst("interface:".count).trimmingCharacters(in: .whitespaces) }
        }
        return r
    }

    public static func pingMs(_ text: String) -> Double? {
        guard let range = text.range(of: "time=") ?? text.range(of: "time<") else { return nil }
        let rest = text[range.upperBound...]
        let number = rest.prefix { $0.isNumber || $0 == "." }
        return Double(number)
    }
}

/// ICMP ping to the default gateway, found with route -n get default.
public struct GatewayPingProbe: Probe {
    public let name = "gateway_ping"
    public let role = ProbeRole.gateway
    private let runner: CommandRunner

    public init(runner: CommandRunner) { self.runner = runner }

    public func run() async -> ProbeResult {
        let route = await runner.run("/sbin/route", ["-n", "get", "default"], timeout: 3)
        guard route.ok else {
            return ProbeResult(name: name, role: role, ok: false, error: "no_default_route")
        }
        let parsed = NetParse.defaultRoute(route.stdout)
        var detail: [String: JSONValue] = [:]
        if let i = parsed.interface { detail["iface"] = .string(i) }
        guard let gateway = parsed.gateway else {
            return ProbeResult(name: name, role: role, ok: false, error: "no_gateway_address", detail: detail)
        }
        let ping = await runner.run("/sbin/ping", ["-c", "1", "-W", "2000", "-t", "3", gateway], timeout: 5)
        if let ms = NetParse.pingMs(ping.stdout), ping.ok {
            return ProbeResult(name: name, role: role, ok: true, ms: ms, detail: detail)
        }
        let reason = ping.timedOut ? "timeout" : (ping.stdout.contains("100.0% packet loss") ? "timeout" : "ping_failed")
        return ProbeResult(name: name, role: role, ok: false, error: reason, detail: detail)
    }
}
