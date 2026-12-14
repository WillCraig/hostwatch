import Darwin
import Foundation

public struct ProbeBrief: Codable, Equatable, Sendable {
    public var name: String
    public var ok: Bool
    public var ms: Double?
    public var error: String?
}

public struct ProbeRoundSummary: Codable, Equatable, Sendable {
    public var at: Date
    public var classification: String
    public var okCount: Int
    public var failCount: Int
    public var probes: [ProbeBrief]

    public init(event e: Event) {
        at = e.ts
        classification = e["class"]?.stringValue ?? "ok"
        okCount = e["ok_count"]?.intValue ?? 0
        failCount = e["fail_count"]?.intValue ?? 0
        probes = (e["probes"]?.arrayValue ?? []).compactMap { p in
            guard let name = p["name"]?.stringValue else { return nil }
            return ProbeBrief(name: name, ok: p["ok"]?.boolValue ?? false, ms: p["ms"]?.doubleValue, error: p["error"]?.stringValue)
        }
    }

    public init(at: Date, classification: String, okCount: Int, failCount: Int, probes: [ProbeBrief]) {
        self.at = at
        self.classification = classification
        self.okCount = okCount
        self.failCount = failCount
        self.probes = probes
    }
}

public struct OutageState: Codable, Equatable, Sendable {
    public var active: Bool
    public var since: Date?
    public var kind: String?
    public var causes: [String]
    public static let none = OutageState(active: false, since: nil, kind: nil, causes: [])
}

/// The recorder's shared state file, the source of truth for the CLI and the menu bar app.
public struct RecorderState: Codable, Equatable, Sendable {
    public var schema: Int = 1
    public var running: Bool
    public var pid: Int32?
    public var startedAt: Date?
    public var stoppedAt: Date?
    public var interval: Double
    public var logDir: String
    public var version: String
    public var collectors: [String]
    public var lastTickAt: Date?
    public var lastProbeRound: ProbeRoundSummary?
    public var outage: OutageState
    public var todayDrops: Int
    public var todayDate: String
    public var lastDropAt: Date?
    public var lastDropDurationSeconds: Double?
    public var writeFailures: Int

    public static func dayKey(_ d: Date, calendar: Calendar = .current) -> String {
        let c = calendar.dateComponents([.year, .month, .day], from: d)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }
}

public struct StateStore: Sendable {
    public let url: URL
    public init(url: URL) { self.url = url }

    public func read() -> RecorderState? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONCoding.decoder().decode(RecorderState.self, from: data)
    }

    public func write(_ state: RecorderState) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = try JSONCoding.encoder(pretty: true).encode(state)
        try data.write(to: url, options: .atomic)
    }
}

/// Exclusive recorder lock. Whoever holds the flock is the recorder; this prevents two recorders.
public final class RecorderLock: @unchecked Sendable {
    private var fd: Int32

    private init(fd: Int32) { self.fd = fd }

    public static func acquire(at url: URL) -> RecorderLock? {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let fd = open(url.path, O_CREAT | O_RDWR, 0o600)
        guard fd >= 0 else { return nil }
        if flock(fd, LOCK_EX | LOCK_NB) != 0 {
            close(fd)
            return nil
        }
        return RecorderLock(fd: fd)
    }

    public static func isHeld(at url: URL) -> Bool {
        let fd = open(url.path, O_RDONLY)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        if flock(fd, LOCK_EX | LOCK_NB) == 0 {
            flock(fd, LOCK_UN)
            return false
        }
        return true
    }

    public func release() {
        guard fd >= 0 else { return }
        flock(fd, LOCK_UN)
        close(fd)
        fd = -1
    }

    deinit { release() }
}

public struct StatusReport: Codable, Equatable, Sendable {
    public struct OutageStatus: Codable, Equatable, Sendable {
        public var active: Bool
        public var since: Date?
        public var kind: String?
        public var causes: [String]
        public var durationSeconds: Double?
    }

    public var schema: Int
    public var running: Bool
    public var stale: Bool
    public var pid: Int32?
    public var startedAt: Date?
    public var uptimeSeconds: Double?
    public var interval: Double?
    public var version: String
    public var logDir: String
    public var stateFile: String
    public var collectors: [String]
    public var lastTickAt: Date?
    public var lastTickAgeSeconds: Double?
    public var lastProbeRound: ProbeRoundSummary?
    public var outage: OutageStatus
    public var todayDrops: Int
    public var lastDropAt: Date?
    public var lastDropDurationSeconds: Double?
    public var now: Date

    public static func make(state: RecorderState?, lockHeld: Bool, paths: HostwatchPaths, now: Date) -> StatusReport {
        let running = lockHeld
        let live = running ? state : nil
        let outageActive = running && (state?.outage.active ?? false)
        let since = outageActive ? state?.outage.since : nil
        return StatusReport(
            schema: 1, running: running, stale: !running && (state?.running ?? false),
            pid: running ? state?.pid : nil, startedAt: live?.startedAt,
            uptimeSeconds: live?.startedAt.map { SummaryBuilder.round(max(0, now.timeIntervalSince($0))) },
            interval: state?.interval, version: HostwatchInfo.version, logDir: paths.logsDir.path,
            stateFile: paths.stateFile.path, collectors: state?.collectors ?? [],
            lastTickAt: state?.lastTickAt,
            lastTickAgeSeconds: state?.lastTickAt.map { SummaryBuilder.round(max(0, now.timeIntervalSince($0))) },
            lastProbeRound: state?.lastProbeRound,
            outage: OutageStatus(
                active: outageActive, since: since, kind: outageActive ? state?.outage.kind : nil,
                causes: outageActive ? (state?.outage.causes ?? []) : [],
                durationSeconds: since.map { SummaryBuilder.round(max(0, now.timeIntervalSince($0))) }),
            todayDrops: state?.todayDate == RecorderState.dayKey(now) ? (state?.todayDrops ?? 0) : 0,
            lastDropAt: state?.lastDropAt, lastDropDurationSeconds: state?.lastDropDurationSeconds, now: now)
    }

    public static func current(paths: HostwatchPaths, now: Date = Date()) -> StatusReport {
        make(state: StateStore(url: paths.stateFile).read(), lockHeld: RecorderLock.isHeld(at: paths.lockFile), paths: paths, now: now)
    }
}
