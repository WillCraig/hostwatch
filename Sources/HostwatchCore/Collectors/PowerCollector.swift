import Foundation

public struct PowerEvent: Equatable, Sendable {
    public var name: String
    public var at: Date
    public init(name: String, at: Date) {
        self.name = name
        self.at = at
    }
}

public protocol PowerEventSource: Sendable {
    func events() -> AsyncStream<PowerEvent>
}

public struct FakePowerEventSource: PowerEventSource {
    public var scripted: [PowerEvent]
    public init(_ scripted: [PowerEvent]) { self.scripted = scripted }
    public func events() -> AsyncStream<PowerEvent> {
        AsyncStream { c in
            for e in scripted { c.yield(e) }
            c.finish()
        }
    }
}

public struct PmsetLogEntry: Equatable, Sendable {
    public var date: Date
    public var type: String
    public var message: String
}

public struct AssertionSummary: Equatable, Sendable {
    public var counts: [String: Int]
    public var holders: [String]
}

public enum PmsetParser {
    public static let interesting: Set<String> = ["Sleep", "Wake", "DarkWake", "Maintenance", "Clamshell Sleep"]

    /// Parses lines like "2026-01-02 03:04:05 -0500 Sleep   <tab>Entering Sleep state due to ...".
    public static func parseLog(_ text: String) -> [PmsetLogEntry] {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss Z"
        var out: [PmsetLogEntry] = []
        for line in text.split(separator: "\n") {
            guard line.count > 27 else { continue }
            let stamp = String(line.prefix(25))
            let rest = line.dropFirst(26)
            guard let tab = rest.firstIndex(of: "\t") else { continue }
            let type = rest[rest.startIndex..<tab].trimmingCharacters(in: .whitespaces)
            guard interesting.contains(type), let date = formatter.date(from: stamp) else { continue }
            let message = rest[rest.index(after: tab)...].trimmingCharacters(in: .whitespaces)
            out.append(PmsetLogEntry(date: date, type: type, message: String(message.prefix(200))))
        }
        return out
    }

    public static func parseAssertions(_ text: String) -> AssertionSummary {
        var counts: [String: Int] = [:]
        var holders: [String] = []
        var inSystemWide = false
        for raw in text.split(separator: "\n") {
            let line = String(raw)
            if line.hasPrefix("Assertion status system-wide") { inSystemWide = true; continue }
            if line.hasPrefix("Listed by owning process") { inSystemWide = false; continue }
            if inSystemWide {
                let parts = line.split(separator: " ", omittingEmptySubsequences: true)
                if parts.count == 2, let n = Int(parts[1]), n > 0 { counts[String(parts[0])] = n }
            } else if line.trimmingCharacters(in: .whitespaces).hasPrefix("pid "),
                let open = line.firstIndex(of: "("), let close = line.firstIndex(of: ")")
            {
                let name = line[line.index(after: open)..<close]
                let afterBracket = line.split(separator: "]", maxSplits: 1).last ?? ""
                let type = afterBracket.split(separator: " ", omittingEmptySubsequences: true).dropFirst().first ?? ""
                if holders.count < 12 { holders.append("\(name):\(type)") }
            }
        }
        return AssertionSummary(counts: counts, holders: holders)
    }
}

/// Sleep and wake events plus a periodic read-only scrape of pmset history and assertions.
public final class PowerCollector: Collector, @unchecked Sendable {
    public let id = "power"
    public let summary = "Sleep/wake/screen/session events, pmset -g log history, pmset -g assertions"
    public let mode = CollectorMode.both
    private let runner: CommandRunner
    private let events: PowerEventSource?
    private let now: Now
    private let scrapeInterval: TimeInterval
    private let lock = NSLock()
    private var task: Task<Void, Never>?
    private var lastScrape: Date?
    private var lastEntry: Date?

    public init(
        runner: CommandRunner, events: PowerEventSource?, now: @escaping Now = { Date() },
        scrapeInterval: TimeInterval = 300
    ) {
        self.runner = runner
        self.events = events
        self.now = now
        self.scrapeInterval = scrapeInterval
    }

    public func start(sink: EventSink) async {
        guard let events else { return }
        let stream = events.events()
        let t = Task { [id] in
            for await e in stream { sink.emit("power", source: id, at: e.at, ["event": .string(e.name)]) }
        }
        lock.withLock { task = t }
    }

    public func finished() async {
        let t = lock.withLock { task }
        await t?.value
    }

    public func stop() async {
        let t = lock.withLock { () -> Task<Void, Never>? in
            let t = task
            task = nil
            return t
        }
        t?.cancel()
    }

    public func sample(sink: EventSink) async {
        let t = now()
        let due = lock.withLock { () -> Bool in
            if let last = lastScrape, t.timeIntervalSince(last) < scrapeInterval { return false }
            lastScrape = t
            return true
        }
        guard due else { return }
        await scrape(sink: sink, at: t)
    }

    public func snapshot(sink: EventSink, reason: String) async {
        await scrape(sink: sink, at: now())
    }

    func scrape(sink: EventSink, at t: Date) async {
        async let logResult = runner.run("/usr/bin/pmset", ["-g", "log"], timeout: 30)
        async let assertResult = runner.run("/usr/bin/pmset", ["-g", "assertions"], timeout: 10)
        let (log, assertions) = await (logResult, assertResult)
        if log.ok {
            let cutoff = lock.withLock { lastEntry } ?? t.addingTimeInterval(-2 * 3600)
            let fresh = PmsetParser.parseLog(log.stdout).filter { $0.date > cutoff }.suffix(25)
            if let newest = fresh.last?.date { lock.withLock { lastEntry = newest } }
            for e in fresh {
                sink.emit(
                    "pmset", source: id, at: e.date, ["type": .string(e.type), "message": .string(e.message)])
            }
        } else {
            sink.emit("pmset_error", source: id, ["error": .string(log.timedOut ? "timeout" : "failed")])
        }
        if assertions.ok {
            let a = PmsetParser.parseAssertions(assertions.stdout)
            sink.emit(
                "assertions", source: id,
                [
                    "counts": .object(a.counts.mapValues { .int($0) }),
                    "holders": .array(a.holders.map { .string($0) }),
                ])
        }
    }
}
