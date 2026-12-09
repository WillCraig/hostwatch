import Foundation

public enum ContextParse {
    public static func ifconfig(_ text: String) -> [JSONValue] {
        var out: [[String: JSONValue]] = []
        var current: [String: JSONValue]?
        var inet = 0
        var inet6 = 0
        func flush() {
            if var c = current {
                c["inet"] = .int(inet)
                c["inet6"] = .int(inet6)
                out.append(c)
            }
        }
        for raw in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(raw)
            if let first = line.first, !first.isWhitespace, let colon = line.firstIndex(of: ":") {
                flush()
                inet = 0
                inet6 = 0
                let name = String(line[line.startIndex..<colon])
                var flags: [JSONValue] = []
                if let lt = line.firstIndex(of: "<"), let gt = line.firstIndex(of: ">"), lt < gt {
                    flags = line[line.index(after: lt)..<gt].split(separator: ",").map { .string(String($0)) }
                }
                current = ["name": .string(name), "flags": .array(flags)]
                continue
            }
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("status:") { current?["status"] = .string(String(t.dropFirst(7)).trimmingCharacters(in: .whitespaces)) }
            if t.hasPrefix("inet6 ") { inet6 += 1 } else if t.hasPrefix("inet ") { inet += 1 }
        }
        flush()
        let keep = ["en", "utun", "bridge", "awdl", "llw", "ipsec", "ppp"]
        return out.filter { o in
            guard let n = o["name"]?.stringValue else { return false }
            return keep.contains { n.hasPrefix($0) }
        }.prefix(16).map { .object($0) }
    }

    public static func dns(_ text: String) -> JSONValue {
        var resolvers: [[String: JSONValue]] = []
        var current: [String: JSONValue]?
        var servers: [JSONValue] = []
        func flush() {
            if var c = current {
                c["nameservers"] = .array(servers)
                resolvers.append(c)
            }
        }
        for raw in text.split(separator: "\n") {
            let t = raw.trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("resolver #") {
                flush()
                servers = []
                current = ["n": .int(Int(t.dropFirst("resolver #".count)) ?? 0)]
            } else if t.hasPrefix("nameserver[") {
                if let colon = t.firstIndex(of: ":") {
                    servers.append(.string(t[t.index(after: colon)...].trimmingCharacters(in: .whitespaces)))
                }
            } else if t.hasPrefix("if_index") {
                if let open = t.firstIndex(of: "("), let close = t.firstIndex(of: ")"), open < close {
                    current?["iface"] = .string(String(t[t.index(after: open)..<close]))
                }
            } else if t.hasPrefix("reach") {
                if let open = t.firstIndex(of: "("), let close = t.lastIndex(of: ")"), open < close {
                    current?["reach"] = .string(String(t[t.index(after: open)..<close]))
                }
            }
        }
        flush()
        return .object(["resolver_count": .int(resolvers.count), "resolvers": .array(resolvers.prefix(8).map { .object($0) })])
    }

    public static func defaultRoutes(_ text: String) -> [JSONValue] {
        var out: [JSONValue] = []
        for raw in text.split(separator: "\n") where raw.hasPrefix("default") {
            let cols = raw.split(separator: " ", omittingEmptySubsequences: true)
            guard cols.count >= 4 else { continue }
            out.append(
                .object(["gateway": .string(String(cols[1])), "flags": .string(String(cols[2])), "iface": .string(String(cols[3]))]))
            if out.count >= 8 { break }
        }
        return out
    }

    public static func logTail(_ text: String, keep: Int = 40, width: Int = 240) -> JSONValue {
        let lines = text.split(separator: "\n").map(String.init).filter {
            !$0.hasPrefix("Filtering the log data") && !$0.hasPrefix("Timestamp")
        }
        return .object([
            "lines": .int(lines.count),
            "tail": .array(lines.suffix(keep).map { .string(String($0.prefix(width))) }),
        ])
    }
}

/// Extra network context captured once when an outage starts, or on demand. Output is bounded.
public struct ContextCollector: Collector {
    public let id = "context"
    public let summary = "On outage or on demand: ifconfig, scutil --dns, default routes, recent network log lines"
    public let mode = CollectorMode.event
    private let runner: CommandRunner

    public static let logPredicate =
        "subsystem == \"com.apple.wifi\" OR process == \"airportd\" OR process == \"configd\" OR process == \"mDNSResponder\""

    public init(runner: CommandRunner) { self.runner = runner }

    public func snapshot(sink: EventSink, reason: String) async {
        async let ifc = runner.run("/sbin/ifconfig", [], timeout: 5)
        async let dns = runner.run("/usr/sbin/scutil", ["--dns"], timeout: 5)
        async let routes = runner.run("/usr/sbin/netstat", ["-rn"], timeout: 5)
        async let log = runner.run(
            "/usr/bin/log", ["show", "--last", "2m", "--style", "compact", "--predicate", Self.logPredicate], timeout: 25)
        let (i, d, r, l) = await (ifc, dns, routes, log)
        var fields: [String: JSONValue] = ["reason": .string(reason)]
        var errors: [String: JSONValue] = [:]
        func note(_ name: String, _ result: CommandResult) {
            if !result.ok { errors[name] = .string(result.timedOut ? "timeout" : "failed") }
        }
        note("ifconfig", i)
        note("dns", d)
        note("routes", r)
        note("log", l)
        if i.ok { fields["ifconfig"] = .array(ContextParse.ifconfig(i.stdout)) }
        if d.ok { fields["dns"] = ContextParse.dns(d.stdout) }
        if r.ok { fields["routes"] = .array(ContextParse.defaultRoutes(r.stdout)) }
        if l.ok { fields["log"] = ContextParse.logTail(l.stdout) }
        if !errors.isEmpty { fields["errors"] = .object(errors) }
        sink.emit("snapshot", source: id, fields)
    }
}
