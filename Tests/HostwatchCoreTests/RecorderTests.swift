import Foundation
import Testing

@testable import HostwatchCore

@Suite struct RecorderTests {
    func makeRecorder(
        pattern: [String], dir: URL, writer: EventWriter? = nil, interval: TimeInterval = 0.02, now: @escaping Now = { Date() }
    ) -> (Recorder, MemoryEventWriter, StateStore) {
        let memory = MemoryEventWriter()
        let store = StateStore(url: dir.appendingPathComponent("state.json"))
        let recorder = Recorder(
            collectors: [FakeCollector(pattern: pattern)], writer: writer ?? memory, stateStore: store,
            logDir: dir.appendingPathComponent("logs"), config: RecorderConfig(interval: interval, failThreshold: 2), pid: 4242, now: now)
        return (recorder, memory, store)
    }

    @Test func recordsAnOutageEndToEndWithOneSnapshot() async {
        let dir = tempDir("rec")
        defer { try? FileManager.default.removeItem(at: dir) }
        let (recorder, memory, store) = makeRecorder(pattern: ["ok", "ok", "wan_down", "wan_down", "wan_down", "ok", "ok"], dir: dir)
        let task = Task { await recorder.run() }
        let sawEnd = await waitUntil { memory.events.contains { $0.kind == "outage" && $0["phase"] == "end" } }
        #expect(sawEnd)
        let live = store.read()
        #expect(live?.running == true)
        #expect(live?.pid == 4242)
        recorder.requestStop()
        await task.value

        let kinds = memory.events.map(\.kind)
        #expect(kinds.first == "recorder_started")
        #expect(kinds.last == "recorder_stopped")
        #expect(kinds.filter { $0 == "snapshot" }.count == 1, "snapshot once per outage")
        let outageEvents = memory.events.filter { $0.kind == "outage" }
        #expect(outageEvents.map { $0["phase"]?.stringValue ?? "" } == ["start", "end"])
        #expect(outageEvents[0]["outage_kind"] == "wan_down")
        #expect(memory.events.first?["interval"]?.doubleValue == 0.02)

        let final = try! #require(store.read())
        #expect(!final.running)
        #expect(final.stoppedAt != nil)
        #expect(final.todayDrops == 1)
        #expect(final.lastDropAt != nil)
        #expect(final.lastDropDurationSeconds != nil)
        #expect(final.lastProbeRound != nil)
        #expect(!final.outage.active)
        #expect(final.collectors == ["fake"])
    }

    @Test func stateReflectsAnOutageInProgress() async {
        let dir = tempDir("rec-live")
        defer { try? FileManager.default.removeItem(at: dir) }
        let (recorder, _, store) = makeRecorder(pattern: ["wan_down"], dir: dir)
        let task = Task { await recorder.run() }
        let active = await waitUntil { store.read()?.outage.active == true }
        #expect(active)
        let s = store.read()
        #expect(s?.outage.kind == "wan_down")
        #expect(s?.todayDrops == 1)
        let status = StatusReport.make(state: s, lockHeld: true, paths: HostwatchPaths(logsDir: dir, stateDir: dir), now: Date())
        #expect(status.outage.active)
        recorder.requestStop()
        await task.value
    }

    @Test func writesToTheJSONLFileWithRotationLimits() async {
        let dir = tempDir("rec-file")
        defer { try? FileManager.default.removeItem(at: dir) }
        let logs = dir.appendingPathComponent("logs")
        let writer = JSONLWriter(dir: logs, limits: .init(maxFileBytes: 3000, maxTotalBytes: 12_000))
        let (recorder, _, _) = makeRecorder(pattern: ["ok"], dir: dir, writer: writer, interval: 0.005)
        let task = Task { await recorder.run() }
        _ = await waitUntil { writer.rotationCount >= 2 }
        recorder.requestStop()
        await task.value
        #expect(writer.rotationCount >= 2)
        let total = JSONLReader.logFiles(in: logs).reduce(0) {
            $0 + ((try? FileManager.default.attributesOfItem(atPath: $1.path)[.size] as? Int) ?? 0)
        }
        #expect(total <= 12_000 + 3000)
        #expect(JSONLReader.read(dir: logs).corruptLines == 0)
    }

    @Test func seedsTodaysDropsFromEarlierLogs() async {
        let dir = tempDir("rec-seed")
        defer { try? FileManager.default.removeItem(at: dir) }
        let logs = dir.appendingPathComponent("logs")
        let cal = Calendar.current
        let noon = cal.date(bySettingHour: 12, minute: 0, second: 0, of: Date())!
        let writer = JSONLWriter(dir: logs)
        func ev(_ s: Double, _ kind: String, _ f: [String: JSONValue] = [:]) -> Event {
            Event(ts: noon.addingTimeInterval(s), kind: kind, fields: f)
        }
        writer.append(ev(-600, "recorder_started", ["interval": 15]))
        for i in 0..<4 { writer.append(ev(-585 + Double(i) * 15, "probe_round", ["class": "wan_down"])) }
        writer.append(ev(-500, "probe_round", ["class": "ok"]))
        for i in 0..<5 { writer.append(ev(-300 + Double(i) * 15, "probe_round", ["class": "dns_only"])) }
        writer.append(ev(-225, "probe_round", ["class": "ok"]))
        writer.append(ev(-220, "recorder_stopped"))
        let (recorder, _, store) = makeRecorder(pattern: ["ok"], dir: dir, interval: 0.02, now: { noon })
        let task = Task { await recorder.run() }
        _ = await waitUntil { store.read() != nil }
        #expect(store.read()?.todayDrops == 2)
        #expect(store.read()?.lastDropDurationSeconds == 75)
        recorder.requestStop()
        await task.value
    }

    @Test func dayRolloverResetsTheCounter() async {
        let dir = tempDir("rec-day")
        defer { try? FileManager.default.removeItem(at: dir) }
        let clock = DateBox(Date())
        let (recorder, _, _) = makeRecorder(pattern: ["wan_down"], dir: dir, now: { clock.value })
        let task = Task { await recorder.run() }
        _ = await waitUntil { recorder.currentState.todayDrops == 1 }
        clock.value = clock.value.addingTimeInterval(86_400)
        _ = await waitUntil { recorder.currentState.todayDate != RecorderState.dayKey(Date()) }
        #expect(recorder.currentState.todayDate == RecorderState.dayKey(clock.value))
        recorder.requestStop()
        await task.value
    }

    @Test func slowCollectorsDoNotBlockEachOther() async {
        struct Slow: Collector {
            let id = "slow"
            let summary = "slow"
            let mode = CollectorMode.periodic
            func sample(sink: EventSink) async {
                try? await Task.sleep(nanoseconds: 150_000_000)
                sink.emit("slow", source: id)
            }
        }
        let dir = tempDir("rec-slow")
        defer { try? FileManager.default.removeItem(at: dir) }
        let memory = MemoryEventWriter()
        let recorder = Recorder(
            collectors: [Slow(), FakeCollector()], writer: memory, stateStore: StateStore(url: dir.appendingPathComponent("s.json")),
            logDir: dir, config: RecorderConfig(interval: 0.01))
        let task = Task { await recorder.run() }
        _ = await waitUntil { memory.events.contains { $0.kind == "slow" } }
        recorder.requestStop()
        await task.value
        let order = memory.events.map(\.kind)
        #expect(order.firstIndex(of: "probe_round")! < order.firstIndex(of: "slow")!)
    }
}

@Suite struct RecorderLockTests {
    @Test func onlyOneHolderAtATime() {
        let dir = tempDir("lock")
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("hostwatch.lock")
        #expect(!RecorderLock.isHeld(at: url))
        let first = RecorderLock.acquire(at: url)
        #expect(first != nil)
        #expect(RecorderLock.isHeld(at: url))
        #expect(RecorderLock.acquire(at: url) == nil, "second recorder must be refused")
        first?.release()
        #expect(!RecorderLock.isHeld(at: url))
        let again = RecorderLock.acquire(at: url)
        #expect(again != nil)
        again?.release()
    }

    @Test func lockReleasesWhenTheHolderIsDeallocated() {
        let dir = tempDir("lock2")
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("l")
        var lock: RecorderLock? = RecorderLock.acquire(at: url)
        #expect(RecorderLock.isHeld(at: url))
        lock = nil
        #expect(!RecorderLock.isHeld(at: url))
        _ = lock
    }
}

@Suite struct RecorderControlTests {
    @Test func startOptionsBuildTheRunArguments() {
        var o = StartOptions()
        o.interval = 5
        o.collectors = "fake"
        let args = o.arguments(home: "/tmp/x")
        #expect(args.first == "run")
        #expect(args.contains("--interval") && args.contains("5.0"))
        #expect(args.suffix(2) == ["--home", "/tmp/x"])
        #expect(!StartOptions().arguments(home: nil).contains("--home"))
    }

    @Test func stopWhenNothingRunsThrowsNotRunning() {
        let dir = tempDir("ctl")
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = HostwatchPaths(logsDir: dir.appendingPathComponent("l"), stateDir: dir.appendingPathComponent("s"))
        #expect(throws: ControlError.notRunning) { _ = try RecorderControl.stop(paths: paths) }
        #expect(!RecorderControl.isRunning(paths: paths))
    }

    @Test func startRefusesWhenTheLockIsHeld() throws {
        let dir = tempDir("ctl2")
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = HostwatchPaths(logsDir: dir.appendingPathComponent("l"), stateDir: dir.appendingPathComponent("s"))
        try paths.createDirectories()
        let lock = try #require(RecorderLock.acquire(at: paths.lockFile))
        defer { lock.release() }
        #expect(throws: ControlError.self) {
            _ = try RecorderControl.start(executable: URL(fileURLWithPath: "/usr/bin/true"), paths: paths)
        }
    }

    @Test func startFailureReportsTheDaemonOutput() throws {
        let dir = tempDir("ctl3")
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = HostwatchPaths(logsDir: dir.appendingPathComponent("l"), stateDir: dir.appendingPathComponent("s"))
        do {
            _ = try RecorderControl.start(executable: URL(fileURLWithPath: "/usr/bin/true"), paths: paths, wait: 0.5)
            Issue.record("expected a start failure")
        } catch let e as ControlError {
            #expect(e.code == "start_failed")
            #expect(e.message.contains("did not report running"))
        }
    }

    @Test func controlErrorCodesAndMessages() {
        #expect(ControlError.alreadyRunning(pid: 7).message.contains("pid 7"))
        #expect(ControlError.alreadyRunning(pid: nil).code == "already_running")
        #expect(ControlError.notRunning.code == "not_running")
        #expect(ControlError.spawnFailed("x").code == "spawn_failed")
        #expect(ControlError.stopFailed("x").message == "x")
    }

    @Test func recordedPIDPrefersThePIDFile() throws {
        let dir = tempDir("ctl4")
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = HostwatchPaths(logsDir: dir.appendingPathComponent("l"), stateDir: dir.appendingPathComponent("s"))
        try paths.createDirectories()
        #expect(RecorderControl.recordedPID(paths: paths) == nil)
        try "123\n".write(to: paths.pidFile, atomically: true, encoding: .utf8)
        #expect(RecorderControl.recordedPID(paths: paths) == 123)
    }
}

@Suite struct ExportTests {
    @Test func redactorMasksAddressesPathsAndHostnames() {
        let input =
            #"gw 192.0.2.1 mac aa:bb:cc:dd:ee:ff v6 fe80::1%en0 and 2001:db8:85a3:0:0:8a2e:370:7334 path /Users/someone/Library host my-mac.local ts 2026-01-01T12:00:00.000-05:00"#
        let out = Redactor.redact(input)
        #expect(!out.contains("192.0.2.1"))
        #expect(!out.contains("aa:bb"))
        #expect(!out.contains("fe80"))
        #expect(!out.contains("2001:db8"))
        #expect(!out.contains("someone"))
        #expect(!out.contains("my-mac"))
        #expect(out.contains("2026-01-01T12:00:00.000-05:00"), "timestamps survive")
        #expect(out.contains("/Users/<user>"))
    }

    @Test func exportsABundleWithManifestAndSummary() throws {
        let dir = tempDir("export")
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = HostwatchPaths(logsDir: dir.appendingPathComponent("logs"), stateDir: dir.appendingPathComponent("state"))
        let writer = JSONLWriter(dir: paths.logsDir)
        let now = Date()
        writer.append(Event(ts: now.addingTimeInterval(-60), kind: "recorder_started", fields: ["interval": 15]))
        writer.append(
            Event(
                ts: now.addingTimeInterval(-50), kind: "snapshot",
                fields: ["note": "gateway 198.51.100.7 at /Users/someone/x"]))
        let out = dir.appendingPathComponent("bundle/out.tar.gz")
        let result = try LogExporter.export(paths: paths, since: now.addingTimeInterval(-3600), out: out)
        #expect(result.events == 2)
        #expect(result.redacted)
        #expect(result.bytes > 0)
        let extract = dir.appendingPathComponent("extract")
        try FileManager.default.createDirectory(at: extract, withIntermediateDirectories: true)
        let tar = Process()
        tar.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        tar.arguments = ["-xzf", out.path, "-C", extract.path]
        try tar.run()
        tar.waitUntilExit()
        #expect(tar.terminationStatus == 0)
        let events = try String(contentsOf: extract.appendingPathComponent("events.jsonl"), encoding: .utf8)
        #expect(!events.contains("198.51.100.7"))
        #expect(!events.contains("someone"))
        let manifest = try String(contentsOf: extract.appendingPathComponent("MANIFEST.json"), encoding: .utf8)
        #expect(manifest.contains("\"redacted\" : true"))
        #expect(FileManager.default.fileExists(atPath: extract.appendingPathComponent("summary.json").path))

        let raw = try LogExporter.export(paths: paths, since: now.addingTimeInterval(-3600), out: out, redact: false)
        #expect(!raw.redacted)
    }

    @Test func exportWithNoEventsThrows() {
        let dir = tempDir("export2")
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = HostwatchPaths(logsDir: dir.appendingPathComponent("logs"), stateDir: dir)
        #expect(throws: ExportError.noEvents) {
            _ = try LogExporter.export(paths: paths, since: Date().addingTimeInterval(-60), out: dir.appendingPathComponent("o.tgz"))
        }
    }
}
