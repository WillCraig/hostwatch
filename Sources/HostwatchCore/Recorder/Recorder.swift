import Foundation

public struct RecorderConfig: Sendable {
    public var interval: TimeInterval
    public var failThreshold: Int
    public var snapshotCooldown: TimeInterval
    public init(interval: TimeInterval = 15, failThreshold: Int = 2, snapshotCooldown: TimeInterval = 60) {
        self.interval = interval
        self.failThreshold = failThreshold
        self.snapshotCooldown = snapshotCooldown
    }
}

/// Runs collectors on an interval, writes events, tracks outages, keeps the state file current.
public final class Recorder: @unchecked Sendable {
    private let collectors: [Collector]
    private let writer: EventWriter
    private let stateStore: StateStore
    private let logDir: URL
    private let stopRequestFile: URL?
    private let config: RecorderConfig
    private let now: Now
    private let pid: Int32
    private let lock = NSLock()
    private var detector: OutageDetector
    private var state: RecorderState
    private var stopRequested = false
    private var lastSnapshotAt: Date?
    private var snapshotTasks: [Task<Void, Never>] = []

    public init(
        collectors: [Collector], writer: EventWriter, stateStore: StateStore, logDir: URL,
        config: RecorderConfig = RecorderConfig(), pid: Int32 = getpid(), now: @escaping Now = { Date() },
        stopRequestFile: URL? = nil
    ) {
        self.collectors = collectors
        self.writer = writer
        self.stateStore = stateStore
        self.logDir = logDir
        self.stopRequestFile = stopRequestFile
        self.config = config
        self.now = now
        self.pid = pid
        self.detector = OutageDetector(config: .init(failThreshold: config.failThreshold, defaultInterval: config.interval))
        self.state = RecorderState(
            running: false, pid: pid, startedAt: nil, stoppedAt: nil, interval: config.interval,
            logDir: logDir.path, version: HostwatchInfo.version, collectors: collectors.map(\.id), lastTickAt: nil,
            lastProbeRound: nil, outage: .none, todayDrops: 0, todayDate: RecorderState.dayKey(now()),
            lastDropAt: nil, lastDropDurationSeconds: nil, writeFailures: 0)
    }

    public func requestStop() { lock.withLock { stopRequested = true } }
    private var shouldStop: Bool {
        if StopSignal.requested || lock.withLock({ stopRequested }) { return true }
        if let f = stopRequestFile, FileManager.default.fileExists(atPath: f.path) { return true }
        return false
    }

    public var currentState: RecorderState { lock.withLock { state } }

    private var sink: EventSink {
        EventSink(now: now) { [weak self] e in self?.handle(e) }
    }

    func handle(_ event: Event) {
        var snapshotReason: String?
        lock.withLock {
            // recorder_stopped must be the final line of the log. Seeing it makes the detector close an open
            // outage, and that derived "outage end" record is written just before it.
            if event.kind != "recorder_stopped" { writer.append(event) }
            rollDayIfNeeded()
            if event.kind == "probe_round" { state.lastProbeRound = ProbeRoundSummary(event: event) }
            for t in detector.ingest(event) {
                switch t {
                case .started(let o):
                    state.todayDrops += 1
                    state.lastDropAt = o.start
                    writer.append(
                        Event(
                            ts: now(), kind: "outage", source: "recorder",
                            fields: ["phase": "start", "outage_kind": .string(o.kind), "causes": .array(o.causes.map { .string($0) })]))
                    let t = now()
                    if lastSnapshotAt.map({ t.timeIntervalSince($0) >= config.snapshotCooldown }) ?? true {
                        lastSnapshotAt = t
                        snapshotReason = "outage_start:\(o.kind)"
                    }
                case .ended(let o):
                    state.lastDropDurationSeconds = SummaryBuilder.round(max(0, (o.end ?? o.start).timeIntervalSince(o.start)))
                    writer.append(
                        Event(
                            ts: now(), kind: "outage", source: "recorder",
                            fields: [
                                "phase": "end", "outage_kind": .string(o.kind),
                                "duration_s": .number(state.lastDropDurationSeconds),
                                "ended_by": .optional(o.endedBy),
                            ]))
                }
            }
            if let c = detector.current {
                state.outage = OutageState(active: true, since: c.start, kind: c.kind, causes: c.causes)
            } else {
                state.outage = .none
            }
            if event.kind == "recorder_stopped" { writer.append(event) }
        }
        if let reason = snapshotReason {
            let s = sink
            let task = Task { [collectors] in
                for c in collectors { await c.snapshot(sink: s, reason: reason) }
            }
            lock.withLock { snapshotTasks.append(task) }
        }
    }

    private func rollDayIfNeeded() {
        let key = RecorderState.dayKey(now())
        if key != state.todayDate {
            state.todayDate = key
            state.todayDrops = detector.current != nil ? 1 : 0
        }
    }

    private func persist() {
        let snapshot = lock.withLock { () -> RecorderState in
            if let w = writer as? JSONLWriter { state.writeFailures = w.writeFailures }
            return state
        }
        try? stateStore.write(snapshot)
    }

    /// Counts today's earlier drops so the menu bar shows a sensible number after a restart.
    private func seedToday() {
        let startOfDay = Calendar.current.startOfDay(for: now())
        let events = JSONLReader.read(dir: logDir, since: startOfDay).events
        var d = OutageDetector(config: .init(failThreshold: config.failThreshold, defaultInterval: config.interval))
        for e in events { d.ingest(e) }
        let all = d.completed + (d.current.map { [$0] } ?? [])
        lock.withLock {
            state.todayDrops = all.count
            if let last = all.last {
                state.lastDropAt = last.start
                if let end = last.end { state.lastDropDurationSeconds = SummaryBuilder.round(end.timeIntervalSince(last.start)) }
            }
        }
    }

    public func run() async {
        seedToday()
        var infos: [JSONValue] = []
        for c in collectors {
            let a = await c.availability()
            var o: [String: JSONValue] = ["id": .string(c.id), "available": .bool(a.available)]
            if let n = a.note { o["note"] = .string(n) }
            infos.append(.object(o))
        }
        lock.withLock {
            state.running = true
            state.startedAt = now()
            state.stoppedAt = nil
        }
        sink.emit(
            "recorder_started", source: "recorder",
            [
                "interval": .number(config.interval, places: 3), "pid": .int(Int(pid)),
                "version": .string(HostwatchInfo.version), "fail_threshold": .int(config.failThreshold),
                "os": .string(ProcessInfo.processInfo.operatingSystemVersionString), "collectors": .array(infos),
            ])
        for c in collectors { await c.start(sink: sink) }
        persist()
        while !shouldStop {
            let began = Date()
            await tick()
            let wake = began.addingTimeInterval(config.interval)
            while !shouldStop && Date() < wake {
                try? await Task.sleep(nanoseconds: UInt64(min(0.2, max(0.005, wake.timeIntervalSinceNow)) * 1e9))
            }
        }
        for c in collectors { await c.stop() }
        let tasks = lock.withLock { snapshotTasks }
        for t in tasks { await t.value }
        sink.emit("recorder_stopped", source: "recorder", ["reason": "requested"])
        lock.withLock {
            state.running = false
            state.stoppedAt = now()
        }
        persist()
    }

    func tick() async {
        let s = sink
        await withTaskGroup(of: Void.self) { group in
            for c in collectors { group.addTask { await c.sample(sink: s) } }
        }
        lock.withLock { state.lastTickAt = now() }
        persist()
    }
}
