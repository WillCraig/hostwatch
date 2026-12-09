import Foundation

public struct ProcessWatch: Sendable {
    public var name: String
    public var matches: @Sendable (String) -> Bool
    public var trackPIDs: Bool

    public init(name: String, trackPIDs: Bool = true, matches: @escaping @Sendable (String) -> Bool) {
        self.name = name
        self.trackPIDs = trackPIDs
        self.matches = matches
    }

    /// Processes that carry the remote connections Will's agents depend on.
    public static let defaults: [ProcessWatch] = [
        ProcessWatch(name: "cloudflared") { ($0 as NSString).lastPathComponent == "cloudflared" },
        ProcessWatch(name: "t3code") {
            $0.hasSuffix("/Contents/MacOS/T3 Code (Nightly)") || $0.hasSuffix("/Contents/MacOS/T3 Code")
        },
        ProcessWatch(name: "grokbot") { $0.hasSuffix("/Grok Bot.app/Contents/MacOS/Grok Bot") },
        ProcessWatch(name: "cursor") { $0.hasSuffix("/Cursor.app/Contents/MacOS/Cursor") },
        ProcessWatch(name: "cursor_agent_worker", trackPIDs: false) {
            ($0 as NSString).lastPathComponent == "cursor-agent" && $0.contains("cursor-agent-worker")
        },
        ProcessWatch(name: "tailscaled") { ($0 as NSString).lastPathComponent == "tailscaled" },
    ]
}

public struct PSEntry: Equatable, Sendable {
    public var pid: Int
    public var command: String
}

public enum PSParse {
    /// Parses output of `ps -axo pid=,etime=,comm=`.
    public static func parse(_ text: String) -> [PSEntry] {
        var out: [PSEntry] = []
        for line in text.split(separator: "\n") {
            let parts = line.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
            guard parts.count == 3, let pid = Int(parts[0]) else { continue }
            out.append(PSEntry(pid: pid, command: String(parts[2])))
        }
        return out
    }
}

/// Watches whether key processes are alive and flags PID changes (restarts).
public final class ProcessCollector: Collector, @unchecked Sendable {
    public let id = "processes"
    public let summary = "Liveness and PID changes for cloudflared, T3 Code, Grok Bot, Cursor and tailscaled"
    public let mode = CollectorMode.periodic
    private let runner: CommandRunner
    private let watches: [ProcessWatch]
    private let now: Now
    private let heartbeat: TimeInterval
    private let lock = NSLock()
    private var previous: [String: Set<Int>]?
    private var lastState: Date?

    public init(
        runner: CommandRunner, watches: [ProcessWatch] = ProcessWatch.defaults, now: @escaping Now = { Date() },
        heartbeat: TimeInterval = 60
    ) {
        self.runner = runner
        self.watches = watches
        self.now = now
        self.heartbeat = heartbeat
    }

    public func availability() async -> CollectorAvailability {
        let r = await runner.run("/bin/ps", ["-axo", "pid=,etime=,comm="], timeout: 5)
        return CollectorAvailability(available: r.ok, note: r.ok ? nil : "ps failed")
    }

    public func sample(sink: EventSink) async {
        let r = await runner.run("/bin/ps", ["-axo", "pid=,etime=,comm="], timeout: 5)
        guard r.ok else {
            sink.emit("process_error", source: id, ["error": .string(r.timedOut ? "timeout" : "ps_failed")])
            return
        }
        let entries = PSParse.parse(r.stdout)
        var current: [String: Set<Int>] = [:]
        for w in watches { current[w.name] = Set(entries.filter { w.matches($0.command) }.map(\.pid)) }
        let t = now()
        let (prev, stateDue) = lock.withLock { () -> ([String: Set<Int>]?, Bool) in
            let p = previous
            previous = current
            let due = lastState.map { t.timeIntervalSince($0) >= heartbeat } ?? true
            if due { lastState = t }
            return (p, due)
        }
        if let prev {
            for w in watches {
                let old = prev[w.name] ?? []
                let new = current[w.name] ?? []
                var change: String?
                if w.trackPIDs {
                    let gone = old.subtracting(new)
                    let added = new.subtracting(old)
                    if !gone.isEmpty && !added.isEmpty {
                        change = "restarted"
                    } else if !gone.isEmpty {
                        change = "exited"
                    } else if !added.isEmpty {
                        change = "started"
                    }
                } else if old.isEmpty != new.isEmpty {
                    change = new.isEmpty ? "exited" : "started"
                }
                if let change {
                    sink.emit(
                        "process", source: id,
                        [
                            "name": .string(w.name), "change": .string(change),
                            "old_pids": .array(old.sorted().prefix(5).map { .int($0) }),
                            "new_pids": .array(new.sorted().prefix(5).map { .int($0) }),
                        ])
                }
            }
        }
        if stateDue {
            var o: [String: JSONValue] = [:]
            for w in watches {
                let pids = (current[w.name] ?? []).sorted()
                var item: [String: JSONValue] = ["alive": .bool(!pids.isEmpty), "count": .int(pids.count)]
                if w.trackPIDs, let first = pids.first { item["pid"] = .int(first) }
                o[w.name] = .object(item)
            }
            sink.emit("process_state", source: id, ["processes": .object(o)])
        }
    }
}
