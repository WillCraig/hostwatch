import Foundation

/// Incremental outage detection over a time-ordered event stream.
/// Used live by the recorder and in batch by summaries, so both always agree.
public struct OutageDetector: Sendable {
    public struct Config: Equatable, Sendable {
        public var failThreshold: Int
        public var gapFactor: Double
        public var gapSlack: TimeInterval
        public var defaultInterval: TimeInterval
        public var causeLookback: TimeInterval
        public var causeLookahead: TimeInterval
        public init(
            failThreshold: Int = 2, gapFactor: Double = 3, gapSlack: TimeInterval = 5,
            defaultInterval: TimeInterval = 15, causeLookback: TimeInterval = 60, causeLookahead: TimeInterval = 30
        ) {
            self.failThreshold = failThreshold
            self.gapFactor = gapFactor
            self.gapSlack = gapSlack
            self.defaultInterval = defaultInterval
            self.causeLookback = causeLookback
            self.causeLookahead = causeLookahead
        }
    }

    public struct Outage: Equatable, Sendable {
        public var start: Date
        public var end: Date?
        public var kind: String
        public var causes: [String]
        public var endedBy: String?
    }

    public struct Gap: Equatable, Sendable {
        public var start: Date
        public var end: Date
        public var duration: TimeInterval { end.timeIntervalSince(start) }
    }

    public enum Transition: Equatable, Sendable {
        case started(Outage)
        case ended(Outage)
    }

    public let config: Config
    public private(set) var completed: [Outage] = []
    public private(set) var current: Outage?
    public private(set) var gaps: [Gap] = []
    public private(set) var firstEventAt: Date?
    public private(set) var lastEventAt: Date?
    public private(set) var eventCount = 0
    public private(set) var sessions = 0
    public private(set) var interval: TimeInterval

    private var observedClosed: TimeInterval = 0
    private var sessionStart: Date?
    private var lastRoundAt: Date?
    private var failStreak = 0
    private var streakStart: Date?
    private var streakClass: String?
    private var pathDown = false
    private var context: [(at: Date, cause: String)] = []

    public init(config: Config = Config()) {
        self.config = config
        self.interval = config.defaultInterval
    }

    public var gapSeconds: TimeInterval { gaps.reduce(0) { $0 + $1.duration } }

    /// Seconds the recorder was watching, excluding gaps where it was asleep or paused.
    public var observedSeconds: TimeInterval {
        var total = observedClosed
        if let s = sessionStart, let l = lastEventAt, l > s { total += l.timeIntervalSince(s) }
        return max(0, total - gapSeconds)
    }

    /// What kind of context an event represents, if any.
    public static func cause(for e: Event) -> String? {
        switch e.kind {
        case "power":
            switch e["event"]?.stringValue {
            case "will_sleep": return "sleep"
            case "did_wake": return "wake"
            default: return nil
            }
        case "pmset":
            switch e["type"]?.stringValue {
            case "Sleep", "Clamshell Sleep": return "sleep"
            case "Wake", "DarkWake": return "wake"
            default: return nil
            }
        case "roam": return "roam"
        case "wifi_power": return e["on"]?.boolValue == false ? "wifi_off" : nil
        case "path":
            let changes = e["change"]?.arrayValue?.compactMap(\.stringValue) ?? []
            if changes.contains("interfaces") || changes.contains("primary") { return "interface_change" }
            return nil
        case "process":
            let change = e["change"]?.stringValue
            if change == "exited" || change == "restarted", let n = e["name"]?.stringValue { return "process_exit:\(n)" }
            return nil
        default: return nil
        }
    }

    @discardableResult
    public mutating func ingest(_ e: Event) -> [Transition] {
        var out: [Transition] = []
        let previous = lastEventAt
        if e.kind != "pmset" {
            if firstEventAt == nil { firstEventAt = e.ts }
            if sessionStart == nil { sessionStart = e.ts }
            lastEventAt = e.ts
        }
        eventCount += 1

        switch e.kind {
        case "recorder_started":
            sessions += 1
            if let s = sessionStart, let p = previous, p > s { observedClosed += p.timeIntervalSince(s) }
            sessionStart = e.ts
            if let i = e["interval"]?.doubleValue, i > 0 { interval = i }
            out += close(at: previous ?? e.ts, by: "recorder_restart")
            resetStreak()
            lastRoundAt = nil
            pathDown = false
        case "recorder_stopped":
            out += close(at: e.ts, by: "recorder_stop")
            if let s = sessionStart, e.ts > s { observedClosed += e.ts.timeIntervalSince(s) }
            sessionStart = nil
            resetStreak()
            lastRoundAt = nil
            pathDown = false
        case "path":
            noteCause(e)
            let status = e["status"]?.stringValue
            if let status, status != "satisfied" {
                pathDown = true
                if current == nil {
                    let o = Outage(start: e.ts, end: nil, kind: "path_unsatisfied", causes: causes(start: e.ts, upTo: e.ts), endedBy: nil)
                    current = o
                    out.append(.started(o))
                }
            } else if status == "satisfied" {
                pathDown = false
                if let c = current, c.kind == "path_unsatisfied", failStreak == 0 {
                    out += close(at: e.ts, by: "path_restored")
                }
            }
        case "probe_round":
            out += ingestRound(e)
        default:
            noteCause(e)
        }
        return out
    }

    private mutating func ingestRound(_ e: Event) -> [Transition] {
        var out: [Transition] = []
        let cls = e["class"]?.stringValue ?? "ok"
        if let last = lastRoundAt, e.ts.timeIntervalSince(last) > config.gapFactor * interval + config.gapSlack {
            gaps.append(Gap(start: last, end: e.ts))
            out += close(at: last, by: "gap")
            resetStreak()
        }
        lastRoundAt = e.ts
        if ProbeClassifier.outageClasses.contains(cls) {
            failStreak += 1
            if streakStart == nil { streakStart = e.ts }
            let worse = (ProbeClassifier.severity[cls] ?? 0) > (ProbeClassifier.severity[streakClass ?? ""] ?? 0)
            if streakClass == nil || worse { streakClass = cls }
            if current == nil, failStreak >= config.failThreshold, let start = streakStart, let kind = streakClass {
                var c = causes(start: start, upTo: e.ts)
                if kind == "dns_only" { c.append("dns_only") }
                let o = Outage(start: start, end: nil, kind: kind, causes: c, endedBy: nil)
                current = o
                out.append(.started(o))
            } else if var c = current, c.kind != "path_unsatisfied", let k = streakClass,
                (ProbeClassifier.severity[k] ?? 0) > (ProbeClassifier.severity[c.kind] ?? 0)
            {
                c.kind = k
                current = c
            }
        } else {
            resetStreak()
            if current != nil && !pathDown { out += close(at: e.ts, by: "recovered") }
        }
        return out
    }

    private mutating func resetStreak() {
        failStreak = 0
        streakStart = nil
        streakClass = nil
    }

    private mutating func close(at: Date, by: String) -> [Transition] {
        guard var c = current else { return [] }
        c.end = max(at, c.start)
        c.endedBy = by
        if c.causes.isEmpty { c.causes = ["unknown"] }
        completed.append(c)
        current = nil
        return [.ended(c)]
    }

    private mutating func noteCause(_ e: Event) {
        guard let cause = Self.cause(for: e) else { return }
        context.append((e.ts, cause))
        if context.count > 200 { context.removeFirst(context.count - 200) }
        if var c = current, e.ts.timeIntervalSince(c.start) <= config.causeLookahead, !c.causes.contains(cause) {
            c.causes.append(cause)
            current = c
        }
    }

    /// Context from the lookback window before the outage started up to the moment it was declared.
    private func causes(start: Date, upTo declared: Date) -> [String] {
        var seen: [String] = []
        for item in context where item.at <= declared && start.timeIntervalSince(item.at) <= config.causeLookback {
            if !seen.contains(item.cause) { seen.append(item.cause) }
        }
        return seen
    }
}
