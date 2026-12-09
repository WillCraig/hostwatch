import Foundation

/// Deterministic collector for tests and demos. Cycles through a pattern of round classes,
/// for example ["ok", "ok", "wan_down", "wan_down"].
public final class FakeCollector: Collector, @unchecked Sendable {
    public let id = "fake"
    public let summary = "Deterministic synthetic probe rounds (tests and demos)"
    public let mode = CollectorMode.both
    private let pattern: [String]
    private let lock = NSLock()
    private var index = 0

    public init(pattern: [String] = ["ok"]) { self.pattern = pattern.isEmpty ? ["ok"] : pattern }

    public static func results(for cls: String) -> [ProbeResult] {
        func p(_ n: String, _ r: ProbeRole, _ ok: Bool, _ ms: Double, _ err: String) -> ProbeResult {
            ProbeResult(name: n, role: r, ok: ok, ms: ok ? ms : nil, error: ok ? nil : err)
        }
        let gw = cls != "lan_down"
        let net = cls != "lan_down" && cls != "wan_down"
        let dns = net && cls != "dns_only"
        return [
            p("gateway_ping", .gateway, gw, 3, "timeout"),
            p("tcp_1.1.1.1", .internet, net, 20, "timeout"),
            p("dns_lookup", .dns, dns, 15, "dns_failed"),
            p("https_example", .https, dns, 80, "timeout"),
            p("tunnel_edge", .tunnel, dns && cls != "tunnel_only", 30, "timeout"),
        ]
    }

    public func start(sink: EventSink) async {
        sink.emit(
            "path", source: id,
            [
                "status": "satisfied", "interfaces": ["wifi"], "primary": "wifi", "primary_name": "en0",
                "expensive": false, "constrained": false, "change": ["initial"],
            ])
    }

    public func sample(sink: EventSink) async {
        let cls = lock.withLock { () -> String in
            defer { index += 1 }
            return pattern[index % pattern.count]
        }
        let results = Self.results(for: cls)
        sink.emit(
            "probe_round", source: id,
            [
                "class": .string(ProbeClassifier.classify(results)),
                "ok_count": .int(results.filter(\.ok).count),
                "fail_count": .int(results.filter { !$0.ok }.count),
                "probes": .array(results.map(\.json)),
            ])
    }

    public func snapshot(sink: EventSink, reason: String) async {
        sink.emit("snapshot", source: id, ["reason": .string(reason), "synthetic": true])
    }
}

public enum CollectorSets {
    public static func live(runner: CommandRunner = SystemCommandRunner()) -> [Collector] {
        let probes: [Probe] = [
            GatewayPingProbe(runner: runner),
            TCPProbe(name: "tcp_1.1.1.1", role: .internet, host: "1.1.1.1", port: 443),
            DNSProbe(name: "dns_lookup", host: "www.apple.com"),
            HTTPSProbe(name: "https_apple", url: URL(string: "https://www.apple.com")!),
            HTTPSProbe(name: "https_github", url: URL(string: "https://api.github.com")!),
            TCPProbe(name: "tunnel_edge", role: .tunnel, host: "region1.v2.argotunnel.com", port: 7844),
        ]
        return [
            PathCollector(source: NWPathSource()),
            WifiCollector(source: CoreWLANSource()),
            ProbeCollector(probes: probes),
            PowerCollector(runner: runner, events: WorkspacePowerSource()),
            SystemStateCollector(runner: runner, info: ProcessInfoSystem()),
            ProcessCollector(runner: runner),
            ContextCollector(runner: runner),
        ]
    }

    public static func fake(pattern: [String]) -> [Collector] { [FakeCollector(pattern: pattern)] }

    /// "live" (default) or "fake"; the fake pattern comes from HOSTWATCH_FAKE_PATTERN (comma separated).
    public static func named(_ name: String, env: [String: String] = ProcessInfo.processInfo.environment) -> [Collector]? {
        switch name {
        case "live": return live()
        case "fake":
            let pattern = (env["HOSTWATCH_FAKE_PATTERN"] ?? "ok").split(separator: ",").map {
                String($0).trimmingCharacters(in: .whitespaces)
            }
            return fake(pattern: pattern)
        default: return nil
        }
    }
}
