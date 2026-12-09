import Foundation
import Testing

@testable import HostwatchCore

/// A synthetic 30-minute timeline: a sleep-related wan drop, a roam-related drop, a dns-only drop, and a nap gap.
func syntheticTimeline() -> [Event] {
    ordered(
        [started(0, interval: 15), event(0, "wifi", ["rssi": -50, "channel": 36, "available": true], src: "wifi")],
        rounds(15, 300),
        [event(285, "power", ["event": "will_sleep"]), event(292, "power", ["event": "did_wake"])],
        rounds(300, 360, "wan_down"),
        rounds(360, 600),
        [event(598, "roam", ["from": "aaaa1111", "to": "bbbb2222", "basis": "bssid"])],
        rounds(600, 645, "wan_down"),
        rounds(645, 900),
        rounds(900, 960, "dns_only"),
        rounds(960, 1200),
        rounds(1800, 1860),
        [stopped(1865)])
}

@Suite struct SummaryTests {
    @Test func countsDropsDurationsAndUptime() {
        let s = SummaryBuilder.build(events: syntheticTimeline())
        #expect(s.dropCount == 3)
        #expect(s.outages.map(\.kind) == ["wan_down", "wan_down", "dns_only"])
        #expect(s.outages.map(\.durationSeconds) == [60, 45, 60])
        #expect(s.outageSeconds == 165)
        #expect(s.gapCount == 1)
        #expect(s.sessions == 1)
        #expect(s.causeCounts["sleep"] == 1)
        #expect(s.causeCounts["wake"] == 1)
        #expect(s.causeCounts["roam"] == 1)
        #expect(s.causeCounts["dns_only"] == 1)
        #expect(s.kindCounts == ["wan_down": 2, "dns_only": 1])
        let uptime = try! #require(s.uptimePercent)
        #expect(uptime > 80 && uptime < 100)
    }

    @Test func probeStatistics() {
        let s = SummaryBuilder.build(events: syntheticTimeline())
        let gw = try! #require(s.probes.first { $0.name == "gateway_ping" })
        #expect(gw.samples > 0)
        #expect(gw.p50Ms == 3)
        let tcp = try! #require(s.probes.first { $0.name == "tcp_1.1.1.1" })
        #expect(tcp.failures > 0)
        #expect(tcp.errors["timeout"] == tcp.failures)
        #expect(tcp.failurePercent > 0)
    }

    @Test func emptyTimelineHasNoUptime() {
        let s = SummaryBuilder.build(events: [])
        #expect(s.uptimePercent == nil)
        #expect(s.dropCount == 0)
        #expect(s.from == nil)
        #expect(s.renderText().contains("n/a"))
    }

    @Test func ongoingOutageIsReportedUpToTheLastEvent() {
        let s = SummaryBuilder.build(events: ordered([started()], rounds(15, 60), rounds(60, 135, "wan_down")))
        #expect(s.outages.count == 1)
        #expect(s.outages[0].ongoing)
        #expect(s.outages[0].end == nil)
        #expect(s.outages[0].durationSeconds == 60)
    }

    @Test func corruptLineCountIsCarriedThrough() {
        let s = SummaryBuilder.build(events: [started(), rd(15)], corruptLines: 3)
        #expect(s.corruptLines == 3)
        #expect(s.renderText().contains("3 unreadable"))
    }

    @Test func percentileUsesNearestRank() {
        #expect(SummaryBuilder.percentile([1, 2, 3, 4], 0.5) == 2)
        #expect(SummaryBuilder.percentile([1, 2, 3, 4], 0.95) == 4)
        #expect(SummaryBuilder.percentile([], 0.5) == nil)
        #expect(SummaryBuilder.percentile([9], 0.95) == 9)
    }

    @Test func goldenSummaryJSON() {
        let s = SummaryBuilder.build(events: syntheticTimeline())
        Golden.check(JSONCoding.string(s, timeZone: utc, pretty: true), "summary.golden.json")
    }

    @Test func goldenSummaryText() {
        let s = SummaryBuilder.build(events: syntheticTimeline())
        Golden.check(s.renderText(timeZone: utc), "summary.golden.txt")
    }

    @Test func goldenEmptySummaryJSON() {
        Golden.check(JSONCoding.string(SummaryBuilder.build(events: []), timeZone: utc, pretty: true), "summary-empty.golden.json")
    }

    @Test func summaryRoundTripsThroughJSON() throws {
        let s = SummaryBuilder.build(events: syntheticTimeline())
        let data = try JSONCoding.encoder(timeZone: utc).encode(s)
        let back = try JSONCoding.decoder().decode(Summary.self, from: data)
        #expect(back.dropCount == s.dropCount)
        #expect(back.outages.count == s.outages.count)
        #expect(back.uptimePercent == s.uptimePercent)
    }

    @Test func durationFormatting() {
        #expect(Summary.duration(5) == "5s")
        #expect(Summary.duration(125) == "2m 5s")
        #expect(Summary.duration(3725) == "1h 2m")
    }
}

@Suite struct StatusTests {
    let paths = HostwatchPaths(
        logsDir: URL(fileURLWithPath: "/tmp/hostwatch-fixture/logs"), stateDir: URL(fileURLWithPath: "/tmp/hostwatch-fixture/state"))

    func state(outage: Bool) -> RecorderState {
        RecorderState(
            running: true, pid: 4242, startedAt: at(0), stoppedAt: nil, interval: 15, logDir: paths.logsDir.path,
            version: HostwatchInfo.version, collectors: ["path", "probes"], lastTickAt: at(590),
            lastProbeRound: ProbeRoundSummary(
                at: at(590), classification: outage ? "wan_down" : "ok", okCount: outage ? 1 : 3, failCount: outage ? 2 : 0,
                probes: [
                    ProbeBrief(name: "gateway_ping", ok: true, ms: 3.2, error: nil),
                    ProbeBrief(name: "tcp_1.1.1.1", ok: !outage, ms: outage ? nil : 21.5, error: outage ? "timeout" : nil),
                ]),
            outage: outage ? OutageState(active: true, since: at(560), kind: "wan_down", causes: ["wake"]) : .none,
            todayDrops: 2, todayDate: RecorderState.dayKey(at(600)), lastDropAt: at(300), lastDropDurationSeconds: 60,
            writeFailures: 0)
    }

    func status(_ s: RecorderState?, held: Bool) -> StatusReport {
        StatusReport.make(state: s, lockHeld: held, paths: paths, now: at(600))
    }

    @Test func runningHealthy() {
        let r = status(state(outage: false), held: true)
        #expect(r.running)
        #expect(!r.stale)
        #expect(r.pid == 4242)
        #expect(r.uptimeSeconds == 600)
        #expect(r.lastTickAgeSeconds == 10)
        #expect(!r.outage.active)
        #expect(r.todayDrops == 2)
    }

    @Test func runningWithOutage() {
        let r = status(state(outage: true), held: true)
        #expect(r.outage.active)
        #expect(r.outage.durationSeconds == 40)
        #expect(r.outage.kind == "wan_down")
    }

    @Test func staleStateWithoutLockMeansNotRunning() {
        let r = status(state(outage: true), held: false)
        #expect(!r.running)
        #expect(r.stale)
        #expect(r.pid == nil)
        #expect(!r.outage.active)
    }

    @Test func noStateFileMeansStopped() {
        let r = status(nil, held: false)
        #expect(!r.running)
        #expect(!r.stale)
        #expect(r.todayDrops == 0)
    }

    @Test func dropsFromAnotherDayDoNotCountAsToday() {
        var s = state(outage: false)
        s.todayDate = "2020-01-01"
        #expect(status(s, held: true).todayDrops == 0)
    }

    @Test func goldenStatusRunningHealthy() {
        Golden.check(JSONCoding.string(status(state(outage: false), held: true), timeZone: utc, pretty: true), "status-healthy.golden.json")
    }

    @Test func goldenStatusOutage() {
        Golden.check(JSONCoding.string(status(state(outage: true), held: true), timeZone: utc, pretty: true), "status-outage.golden.json")
    }

    @Test func goldenStatusStopped() {
        Golden.check(JSONCoding.string(status(nil, held: false), timeZone: utc, pretty: true), "status-stopped.golden.json")
    }

    @Test func stateStoreRoundTrip() throws {
        let dir = tempDir("state")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = StateStore(url: dir.appendingPathComponent("sub/state.json"))
        #expect(store.read() == nil)
        let s = state(outage: true)
        try store.write(s)
        #expect(store.read() == s)
    }

    @Test func probeRoundSummaryFromEvent() {
        let s = ProbeRoundSummary(event: rd(10, "wan_down"))
        #expect(s.classification == "wan_down")
        #expect(s.failCount > 0)
        #expect(s.probes.count == 5)
    }

    @Test func dayKeyFormat() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = utc
        #expect(RecorderState.dayKey(at(0), calendar: cal) == "2026-01-01")
    }
}

@Suite struct EventFormatterTests {
    @Test func probeRoundLine() {
        let line = EventFormatter.line(rd(5, "wan_down"), timeZone: utc)
        #expect(line.hasPrefix("12:00:05.000 probe_round class=wan_down"))
        #expect(line.contains("FAIL(timeout)"))
        #expect(line.contains("gateway_ping=3ms"))
    }

    @Test func genericLineIsBounded() {
        let e = event(0, "snapshot", ["blob": .string(String(repeating: "z", count: 500)), "n": 1])
        let line = EventFormatter.line(e, timeZone: utc)
        #expect(line.count < 300)
        #expect(line.contains("n=1"))
    }
}
