import Foundation

public struct OutageRecord: Codable, Equatable, Sendable {
    public var start: Date
    public var end: Date?
    public var ongoing: Bool
    public var durationSeconds: Double
    public var kind: String
    public var causes: [String]
    public var endedBy: String?
}

public struct ProbeStat: Codable, Equatable, Sendable {
    public var name: String
    public var samples: Int
    public var failures: Int
    public var failurePercent: Double
    public var p50Ms: Double?
    public var p95Ms: Double?
    public var errors: [String: Int]
}

public struct Summary: Codable, Equatable, Sendable {
    public var schema: Int
    public var from: Date?
    public var to: Date?
    public var events: Int
    public var corruptLines: Int
    public var sessions: Int
    public var observedSeconds: Double
    public var gapCount: Int
    public var gapSeconds: Double
    public var outageSeconds: Double
    public var uptimePercent: Double?
    public var dropCount: Int
    public var outages: [OutageRecord]
    public var causeCounts: [String: Int]
    public var kindCounts: [String: Int]
    public var probes: [ProbeStat]

    public static func compute(from events: [Event], corruptLines: Int = 0, config: OutageDetector.Config = .init()) -> Summary {
        SummaryBuilder.build(events: events, corruptLines: corruptLines, config: config)
    }
}

public enum SummaryBuilder {
    static func round(_ v: Double, _ places: Int = 1) -> Double {
        let s = pow(10.0, Double(places))
        return (v * s).rounded() / s
    }

    static func percentile(_ sorted: [Double], _ p: Double) -> Double? {
        guard !sorted.isEmpty else { return nil }
        let rank = Int((p * Double(sorted.count)).rounded(.up))
        return sorted[min(max(rank, 1), sorted.count) - 1]
    }

    public static func build(events: [Event], corruptLines: Int = 0, config: OutageDetector.Config = .init()) -> Summary {
        var detector = OutageDetector(config: config)
        for e in events { detector.ingest(e) }
        let end = detector.lastEventAt
        var all = detector.completed
        if let c = detector.current { all.append(c) }
        let records = all.sorted { $0.start < $1.start }.map { o -> OutageRecord in
            let until = o.end ?? end ?? o.start
            return OutageRecord(
                start: o.start, end: o.end, ongoing: o.end == nil,
                durationSeconds: round(max(0, until.timeIntervalSince(o.start))), kind: o.kind,
                causes: o.causes.isEmpty ? ["unknown"] : o.causes, endedBy: o.endedBy)
        }
        let outageSeconds = records.reduce(0) { $0 + $1.durationSeconds }
        let observed = detector.observedSeconds
        var causeCounts: [String: Int] = [:]
        var kindCounts: [String: Int] = [:]
        for r in records {
            kindCounts[r.kind, default: 0] += 1
            for c in r.causes { causeCounts[c, default: 0] += 1 }
        }

        var samples: [String: (n: Int, fail: Int, ms: [Double], errors: [String: Int])] = [:]
        for e in events where e.kind == "probe_round" {
            for p in e["probes"]?.arrayValue ?? [] {
                guard let name = p["name"]?.stringValue else { continue }
                var s = samples[name] ?? (0, 0, [], [:])
                s.n += 1
                if p["ok"]?.boolValue == true {
                    if let ms = p["ms"]?.doubleValue { s.ms.append(ms) }
                } else {
                    s.fail += 1
                    s.errors[p["error"]?.stringValue ?? "unknown", default: 0] += 1
                }
                samples[name] = s
            }
        }
        let stats = samples.keys.sorted().map { name -> ProbeStat in
            let s = samples[name]!
            let sorted = s.ms.sorted()
            return ProbeStat(
                name: name, samples: s.n, failures: s.fail,
                failurePercent: round(Double(s.fail) * 100 / Double(max(s.n, 1)), 2),
                p50Ms: percentile(sorted, 0.5).map { round($0) }, p95Ms: percentile(sorted, 0.95).map { round($0) },
                errors: s.errors)
        }
        return Summary(
            schema: 1, from: detector.firstEventAt, to: detector.lastEventAt, events: events.count,
            corruptLines: corruptLines, sessions: detector.sessions, observedSeconds: round(observed),
            gapCount: detector.gaps.count, gapSeconds: round(detector.gapSeconds),
            outageSeconds: round(outageSeconds),
            uptimePercent: observed > 0 ? round(max(0, min(100, 100 * (1 - outageSeconds / observed))), 2) : nil,
            dropCount: records.count, outages: records, causeCounts: causeCounts, kindCounts: kindCounts, probes: stats)
    }
}

extension Summary {
    static func duration(_ s: Double) -> String {
        let t = Int(s.rounded())
        if t >= 3600 { return "\(t / 3600)h \((t % 3600) / 60)m" }
        if t >= 60 { return "\(t / 60)m \(t % 60)s" }
        return "\(t)s"
    }

    /// Human-readable outage report.
    public func renderText(timeZone: TimeZone = .current) -> String {
        func time(_ d: Date?) -> String { d.map { Timestamp.format($0, timeZone: timeZone) } ?? "n/a" }
        var lines: [String] = []
        lines.append("hostwatch summary")
        lines.append("window:   \(time(from)) to \(time(to))")
        lines.append(
            "observed: \(Self.duration(observedSeconds)) (\(sessions) recording session\(sessions == 1 ? "" : "s"), \(gapCount) gap\(gapCount == 1 ? "" : "s") of sleep or pause excluded)"
        )
        lines.append("uptime:   \(uptimePercent.map { String(format: "%.2f%%", $0) } ?? "n/a")")
        lines.append("drops:    \(dropCount) totalling \(Self.duration(outageSeconds))")
        if corruptLines > 0 { lines.append("skipped:  \(corruptLines) unreadable log line(s)") }
        if !outages.isEmpty {
            lines.append("")
            lines.append("outages:")
            for (i, o) in outages.enumerated() {
                let state = o.ongoing ? "ongoing" : "ended by \(o.endedBy ?? "unknown")"
                lines.append("  \(i + 1). \(time(o.start))  \(Self.duration(o.durationSeconds))  \(o.kind)  [\(state)]")
                lines.append("     preceded by: \(o.causes.joined(separator: ", "))")
            }
        }
        if !causeCounts.isEmpty {
            lines.append("")
            lines.append("causes: " + causeCounts.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: ", "))
        }
        if !probes.isEmpty {
            lines.append("")
            lines.append("probes:")
            for p in probes {
                let p50 = p.p50Ms.map { String(format: "%.0fms", $0) } ?? "-"
                let p95 = p.p95Ms.map { String(format: "%.0fms", $0) } ?? "-"
                lines.append(
                    "  \(p.name): \(p.samples) samples, \(p.failures) failed (\(String(format: "%.1f", p.failurePercent))%), p50 \(p50), p95 \(p95)"
                )
            }
        }
        return lines.joined(separator: "\n")
    }
}
