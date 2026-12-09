import Foundation
import Testing

@testable import HostwatchCore

// MARK: - Probes

@Suite struct ProbeCollectorTests {
    @Test func emitsOneRoundWithClassCountsAndOrderedProbes() async {
        let box = EventBox()
        let c = ProbeCollector(probes: [
            FakeProbe(name: "gateway_ping", role: .gateway, ok: true, ms: 2),
            FakeProbe(name: "tcp", role: .internet, ok: false, error: "timeout"),
            FakeProbe(name: "https", role: .https, ok: false, error: "timeout"),
        ])
        await c.sample(sink: sink(box))
        let e = try! #require(box.events.first)
        #expect(box.events.count == 1)
        #expect(e.kind == "probe_round")
        #expect(e.source == "probes")
        #expect(e["class"] == "wan_down")
        #expect(e["ok_count"] == 1)
        #expect(e["fail_count"] == 2)
        #expect(e["probes"]?.arrayValue?.compactMap { $0["name"]?.stringValue } == ["gateway_ping", "tcp", "https"])
        #expect(e["probes"]?.arrayValue?[1]["error"] == "timeout")
    }

    @Test func fakeProbeFollowsItsScript() async {
        let p = FakeProbe(
            name: "x", role: .dns,
            script: [ProbeResult(name: "x", role: .dns, ok: false, error: "e1"), ProbeResult(name: "x", role: .dns, ok: true, ms: 1)])
        #expect(await p.run().ok == false)
        #expect(await p.run().ok == true)
        #expect(await p.run().ok == true)
    }

    @Test func probeResultJSONOmitsErrorWhenOk() {
        let j = ProbeResult(name: "a", role: .https, ok: true, ms: 12.34, detail: ["status": 200]).json
        #expect(j["error"] == nil)
        #expect(j["status"] == 200)
        #expect(j["role"] == "https")
        #expect(j["ms"] == .double(12.3))
    }
}

@Suite struct GatewayPingProbeTests {
    let route =
        "   route to: default\ndestination: default\n       mask: default\n    gateway: 192.0.2.1\n  interface: en0\n      flags: <UP>\n"

    @Test func parsesRouteAndPing() {
        let r = NetParse.defaultRoute(route)
        #expect(r.gateway == "192.0.2.1")
        #expect(r.interface == "en0")
        #expect(NetParse.pingMs("64 bytes from 192.0.2.1: icmp_seq=0 ttl=64 time=3.456 ms") == 3.456)
        #expect(NetParse.pingMs("Request timeout for icmp_seq 0") == nil)
    }

    @Test func successReportsLatencyAndInterface() async {
        let runner = FakeCommandRunner([
            "/sbin/route -n get default": CommandResult(status: 0, stdout: route),
            "/sbin/ping": CommandResult(status: 0, stdout: "64 bytes from 192.0.2.1: icmp_seq=0 ttl=64 time=4.5 ms\n"),
        ])
        let r = await GatewayPingProbe(runner: runner).run()
        #expect(r.ok)
        #expect(r.ms == 4.5)
        #expect(r.detail["iface"] == "en0")
        #expect(runner.calls.last == "/sbin/ping -c 1 -W 2000 -t 3 192.0.2.1")
    }

    @Test func missingDefaultRouteIsReported() async {
        let runner = FakeCommandRunner(["/sbin/route": CommandResult(status: 1, stderr: "not in table")])
        let r = await GatewayPingProbe(runner: runner).run()
        #expect(!r.ok)
        #expect(r.error == "no_default_route")
    }

    @Test func routeWithoutGatewayAddress() async {
        let runner = FakeCommandRunner(["/sbin/route": CommandResult(status: 0, stdout: "  interface: utun4\n")])
        let r = await GatewayPingProbe(runner: runner).run()
        #expect(r.error == "no_gateway_address")
        #expect(r.detail["iface"] == "utun4")
    }

    @Test func pingTimeoutAndFailure() async {
        let timeout = FakeCommandRunner([
            "/sbin/route": CommandResult(status: 0, stdout: route),
            "/sbin/ping": CommandResult(status: 2, stdout: "1 packets transmitted, 0 packets received, 100.0% packet loss"),
        ])
        #expect(await GatewayPingProbe(runner: timeout).run().error == "timeout")
        let hung = FakeCommandRunner([
            "/sbin/route": CommandResult(status: 0, stdout: route),
            "/sbin/ping": CommandResult(status: 124, timedOut: true),
        ])
        #expect(await GatewayPingProbe(runner: hung).run().error == "timeout")
        let other = FakeCommandRunner([
            "/sbin/route": CommandResult(status: 0, stdout: route),
            "/sbin/ping": CommandResult(status: 68, stderr: "unknown host"),
        ])
        #expect(await GatewayPingProbe(runner: other).run().error == "ping_failed")
    }
}

// MARK: - Path

@Suite struct PathCollectorTests {
    @Test func emitsInitialThenOnlyRealChanges() async {
        let box = EventBox()
        let wifi = PathSnapshot(status: "satisfied", interfaces: ["wifi"], primary: "wifi", primaryName: "en0")
        let c = PathCollector(
            source: FakePathSource([
                wifi, wifi,
                PathSnapshot(status: "unsatisfied", interfaces: [], primary: nil, primaryName: nil),
                PathSnapshot(status: "satisfied", interfaces: ["wired"], primary: "wired", primaryName: "en5"),
                PathSnapshot(status: "satisfied", interfaces: ["wired"], primary: "wired", primaryName: "en5", expensive: true),
            ]))
        await c.start(sink: sink(box))
        await c.finished()
        let changes = box.events.map { $0["change"]?.arrayValue?.compactMap(\.stringValue) ?? [] }
        #expect(changes == [["initial"], ["status", "interfaces", "primary"], ["status", "interfaces", "primary"], ["cost"]])
        #expect(box.events[1]["status"] == "unsatisfied")
        #expect(box.events[0]["primary_name"] == "en0")
        #expect(box.events.allSatisfy { $0.kind == "path" && $0.source == "path" })
    }

    @Test func snapshotEmitsCurrentPath() async {
        let box = EventBox()
        let c = PathCollector(source: FakePathSource([PathSnapshot(status: "satisfied", interfaces: ["wifi"], primary: "wifi")]))
        await c.snapshot(sink: sink(box), reason: "manual")
        #expect(box.events.first?["change"] == ["snapshot"])
    }

    @Test func stopCancelsObservation() async {
        let c = PathCollector(source: FakePathSource([]))
        await c.start(sink: sink(EventBox()))
        await c.stop()
        await c.stop()
    }

    @Test func detectorSeesPathEventsAsCauses() async {
        let box = EventBox()
        let a = PathSnapshot(status: "satisfied", interfaces: ["wifi"], primary: "wifi")
        let b = PathSnapshot(status: "satisfied", interfaces: ["wired"], primary: "wired")
        let c = PathCollector(source: FakePathSource([a, b]))
        await c.start(sink: sink(box))
        await c.finished()
        #expect(OutageDetector.cause(for: box.events[1]) == "interface_change")
    }
}

// MARK: - Wi-Fi

@Suite struct WifiCollectorTests {
    func snap(_ bssid: String?, channel: Int = 36, rssi: Int = -55, power: Bool = true, associated: Bool = true) -> WifiSnapshot {
        WifiSnapshot(
            powerOn: power, associated: associated, rssi: rssi, noise: -92, txRateMbps: 866, channel: channel, band: "5GHz", bssid: bssid,
            interface: "en0")
    }

    @Test func reportsLinkQualityWithoutRawBSSID() async {
        let box = EventBox()
        let c = WifiCollector(source: FakeWifiSource([snap("aa:bb:cc:dd:ee:01")]))
        await c.sample(sink: sink(box))
        let e = box.events[0]
        #expect(e["rssi"] == -55)
        #expect(e["noise"] == -92)
        #expect(e["snr"] == 37)
        #expect(e["tx_rate"] == 866)
        #expect(e["channel"] == 36)
        #expect(e["band"] == "5GHz")
        #expect(e["bssid_hash"]?.stringValue?.count == 8)
        #expect(e["bssid_visible"] == true)
        let raw = String(decoding: try! JSONEncoder().encode(e.fields), as: UTF8.self)
        #expect(!raw.contains("aa:bb:cc"))
    }

    @Test func roamIsDetectedWhenBSSIDChanges() async {
        let box = EventBox()
        let c = WifiCollector(source: FakeWifiSource([snap("aa:bb:cc:dd:ee:01"), snap("aa:bb:cc:dd:ee:01"), snap("aa:bb:cc:dd:ee:02")]))
        for _ in 0..<3 { await c.sample(sink: sink(box)) }
        let roams = box.events.filter { $0.kind == "roam" }
        #expect(roams.count == 1)
        #expect(roams[0]["basis"] == "bssid")
        #expect(roams[0]["from"] != roams[0]["to"])
    }

    @Test func roamIsInferredFromChannelWhenBSSIDIsHidden() async {
        let box = EventBox()
        let c = WifiCollector(source: FakeWifiSource([snap(nil, channel: 36), snap(nil, channel: 149)]))
        for _ in 0..<2 { await c.sample(sink: sink(box)) }
        let roam = box.events.first { $0.kind == "roam" }
        #expect(roam?["basis"] == "channel")
        #expect(roam?["from"] == "ch36")
        #expect(roam?["to"] == "ch149")
        #expect(box.events[0]["bssid_visible"] == false)
    }

    @Test func powerChangeIsAnEvent() async {
        let box = EventBox()
        let off = WifiSnapshot(powerOn: false, associated: false, interface: "en0")
        let c = WifiCollector(source: FakeWifiSource([snap("aa:bb:cc:dd:ee:01"), off]))
        for _ in 0..<2 { await c.sample(sink: sink(box)) }
        #expect(box.events.contains { $0.kind == "wifi_power" && $0["on"] == false })
        #expect(OutageDetector.cause(for: box.events.first { $0.kind == "wifi_power" }!) == "wifi_off")
    }

    @Test func missingInterfaceIsReportedOnce() async {
        let box = EventBox()
        let c = WifiCollector(source: FakeWifiSource([nil]))
        for _ in 0..<3 { await c.sample(sink: sink(box)) }
        #expect(box.events.count == 1)
        #expect(box.events[0]["available"] == false)
        let a = await c.availability()
        #expect(!a.available)
    }

    @Test func availabilityNotesHiddenBSSID() async {
        let hidden = await WifiCollector(source: FakeWifiSource([snap(nil)])).availability()
        #expect(hidden.available)
        #expect(hidden.note?.contains("Location") == true)
        let visible = await WifiCollector(source: FakeWifiSource([snap("aa:bb:cc:dd:ee:01")])).availability()
        #expect(visible.note == nil)
    }

    @Test func bssidHashIsStableAndCaseInsensitive() {
        #expect(BSSIDHash.short("AA:BB:CC:DD:EE:01") == BSSIDHash.short("aa:bb:cc:dd:ee:01"))
        #expect(BSSIDHash.short("aa:bb:cc:dd:ee:01") != BSSIDHash.short("aa:bb:cc:dd:ee:02"))
    }
}

// MARK: - Power

let pmsetLogFixture = [
    "2026-01-01 09:00:00 +0000 Wake                \tWake from Normal Sleep [CDNVA] : due to Old Entry Using AC (Charge:100%)",
    "2026-01-01 11:55:00 +0000 Sleep               \tEntering Sleep state due to 'Clamshell Sleep':TCPKeepAlive=active Using AC (Charge:80%) 5 secs",
    "2026-01-01 11:55:01 +0000 Wake Requests       \t[process=mDNSResponder request=Maintenance deltaSecs=2263]",
    "2026-01-01 11:56:00 +0000 Wake                \tWake from Normal Sleep [CDNVA] : due to EC.LidOpen/Lid Open Using AC (Charge:80%)",
    "2026-01-01 11:57:10 +0000 DarkWake            \tDarkWake from Normal Sleep [CDNVA] : due to NUB Using AC (Charge:80%)",
    "2026-01-01 11:58:00 +0000 Kernel Client Acks  \tDelays to Wake notifications: [Example driver is slow]",
    "2026-01-01 11:58:30 +0000 Maintenance         \tMaintenance wake ended",
    "Sleep/Wakes since boot:12   Dark Wake Count in this sleep cycle:3",
    "",
].joined(separator: "\n")

let assertionsFixture = """
    2026-01-01 12:00:00 +0000
    Assertion status system-wide:
       BackgroundTask                 0
       PreventUserIdleDisplaySleep    0
       PreventSystemSleep             0
       PreventUserIdleSystemSleep     2
       NetworkClientActive            1
    Listed by owning process:
       pid 101(ExampleApp): [0x0001] 01:29:37 NoIdleSleepAssertion named: "Electron"
       pid 202(example-daemon): [0x0002] 00:45:35 PreventUserIdleSystemSleep named: "example"
    \tDetails: something
    Kernel Assertions: 0x100=MAGICWAKE
    """

@Suite struct PowerCollectorTests {
    @Test func parsesInterestingPmsetLogLinesOnly() {
        let entries = PmsetParser.parseLog(pmsetLogFixture)
        #expect(entries.map(\.type) == ["Wake", "Sleep", "Wake", "DarkWake", "Maintenance"])
        #expect(entries[1].message.hasPrefix("Entering Sleep state due to 'Clamshell Sleep'"))
        #expect(entries[1].date == Timestamp.parse("2026-01-01T11:55:00Z"))
        #expect(PmsetParser.parseLog("garbage\n\tonly tab\n").isEmpty)
    }

    @Test func parsesAssertions() {
        let a = PmsetParser.parseAssertions(assertionsFixture)
        #expect(a.counts == ["PreventUserIdleSystemSleep": 2, "NetworkClientActive": 1])
        #expect(a.holders == ["ExampleApp:NoIdleSleepAssertion", "example-daemon:PreventUserIdleSystemSleep"])
    }

    @Test func firstScrapeKeepsOnlyRecentEntriesThenOnlyNewOnes() async {
        let runner = FakeCommandRunner([
            "/usr/bin/pmset -g log": CommandResult(status: 0, stdout: pmsetLogFixture),
            "/usr/bin/pmset -g assertions": CommandResult(status: 0, stdout: assertionsFixture),
        ])
        let clock = DateBox(t0)
        let c = PowerCollector(runner: runner, events: nil, now: { clock.value }, scrapeInterval: 300)
        let box = EventBox()
        await c.sample(sink: sink(box, now: { clock.value }))
        let pm = box.events.filter { $0.kind == "pmset" }
        #expect(pm.map { $0["type"]?.stringValue ?? "" } == ["Sleep", "Wake", "DarkWake", "Maintenance"])
        #expect(pm[0].ts == Timestamp.parse("2026-01-01T11:55:00Z"))
        #expect(box.events.contains { $0.kind == "assertions" && $0["counts"]?["PreventUserIdleSystemSleep"] == 2 })

        await c.sample(sink: sink(box, now: { clock.value }))
        #expect(box.events.filter { $0.kind == "pmset" }.count == 4, "not due yet")

        clock.value = t0.addingTimeInterval(301)
        await c.sample(sink: sink(box, now: { clock.value }))
        #expect(box.events.filter { $0.kind == "pmset" }.count == 4, "no duplicate entries")
        #expect(box.events.filter { $0.kind == "assertions" }.count == 2)
    }

    @Test func pmsetFailureIsRecordedNotFatal() async {
        let runner = FakeCommandRunner(["/usr/bin/pmset": CommandResult(status: 124, timedOut: true)])
        let box = EventBox()
        await PowerCollector(runner: runner, events: nil).snapshot(sink: sink(box), reason: "t")
        #expect(box.events.first?.kind == "pmset_error")
        #expect(box.events.first?["error"] == "timeout")
    }

    @Test func workspaceEventsAreForwardedWithTheirOwnTimestamps() async {
        let box = EventBox()
        let c = PowerCollector(
            runner: FakeCommandRunner(),
            events: FakePowerEventSource([PowerEvent(name: "will_sleep", at: at(1)), PowerEvent(name: "did_wake", at: at(9))]))
        await c.start(sink: sink(box))
        await c.finished()
        #expect(box.events.map { $0["event"]?.stringValue ?? "" } == ["will_sleep", "did_wake"])
        #expect(box.events.map(\.ts) == [at(1), at(9)])
        #expect(box.events.allSatisfy { $0.kind == "power" })
        await c.stop()
    }
}

// MARK: - System state and processes

@Suite struct SystemStateCollectorTests {
    @Test func parsesBatteryAndBootTime() {
        let ac = SystemParse.battery("Now drawing from 'AC Power'\n -InternalBattery-0 (id=1)\t100%; charged; 0:00 remaining present: true")
        #expect(ac == BatteryReading(source: "ac", percent: 100, charging: true))
        let batt = SystemParse.battery("Now drawing from 'Battery Power'\n -InternalBattery-0\t42%; discharging; 3:10 remaining")
        #expect(batt == BatteryReading(source: "battery", percent: 42, charging: false))
        #expect(SystemParse.battery("").source == "unknown")
        #expect(
            SystemParse.bootTime("{ sec = 1767225600, usec = 12 } Thu Jan  1 00:00:00 2026") == Date(timeIntervalSince1970: 1_767_225_600))
        #expect(SystemParse.bootTime("nonsense") == nil)
    }

    @Test func emitsOnChangeAndOnHeartbeat() async {
        let runner = FakeCommandRunner([
            "/usr/bin/pmset -g batt": CommandResult(status: 0, stdout: "Now drawing from 'AC Power'\n 90%; charging"),
            "/usr/sbin/sysctl": CommandResult(status: 0, stdout: "{ sec = 1767225600, usec = 0 }"),
        ])
        let clock = DateBox(t0)
        let c = SystemStateCollector(runner: runner, info: FixedSystemInfo(), now: { clock.value }, heartbeat: 60)
        let box = EventBox()
        let s = sink(box, now: { clock.value })
        await c.sample(sink: s)
        #expect(box.events.count == 1)
        #expect(box.events[0]["power_source"] == "ac")
        #expect(box.events[0]["battery_pct"] == 90)
        #expect(box.events[0]["uptime_s"] == 43200)
        #expect(box.events[0]["thermal"] == "nominal")
        await c.sample(sink: s)
        #expect(box.events.count == 1)
        clock.value = t0.addingTimeInterval(61)
        await c.sample(sink: s)
        #expect(box.events.count == 2)
    }

    @Test func changeInThermalStateEmitsImmediately() async {
        let runner = FakeCommandRunner([
            "/usr/bin/pmset": CommandResult(status: 0, stdout: "Now drawing from 'Battery Power'\n50%; discharging")
        ])
        let box = EventBox()
        let s = sink(box)
        await SystemStateCollector(runner: runner, info: FixedSystemInfo(thermalState: "nominal")).sample(sink: s)
        let hot = SystemStateCollector(runner: runner, info: FixedSystemInfo(thermalState: "serious", lowPowerMode: true))
        await hot.sample(sink: s)
        #expect(box.events.last?["thermal"] == "serious")
        #expect(box.events.last?["low_power"] == true)
        #expect(box.events.last?["power_source"] == "battery")
    }
}

let psFixture = """
      101 01-02:03:04 /Applications/T3 Code (Nightly).app/Contents/MacOS/T3 Code (Nightly)
      202 05:00 /Users/example/.t3/tools/cloudflared/1.0/darwin-arm64/cloudflared
      303 10:00 /Applications/Grok Bot.app/Contents/MacOS/Grok Bot
      404 10:00 /Applications/Cursor.app/Contents/MacOS/Cursor
      505 10:00 /Users/example/Library/Application Support/Cursor/User/globalStorage/anysphere.cursor-agent-worker/agent-cli/.local/bin/cursor-agent
      506 10:00 /Users/example/Library/Application Support/Cursor/User/globalStorage/anysphere.cursor-agent-worker/agent-cli/.local/bin/cursor-agent
      606 10:00 /usr/sbin/cfprefsd
      not a line
    """

@Suite struct ProcessCollectorTests {
    func ps(_ text: String) -> FakeCommandRunner {
        FakeCommandRunner(["/bin/ps": CommandResult(status: 0, stdout: text)])
    }

    @Test func parsesPS() {
        let entries = PSParse.parse(psFixture)
        #expect(entries.count == 7)
        #expect(entries[0].pid == 101)
        #expect(entries[0].command.hasSuffix("T3 Code (Nightly)"))
    }

    @Test func firstSampleIsABaselineStateEvent() async {
        let box = EventBox()
        await ProcessCollector(runner: ps(psFixture)).sample(sink: sink(box))
        #expect(box.events.map(\.kind) == ["process_state"])
        let procs = box.events[0]["processes"]
        #expect(procs?["cloudflared"]?["alive"] == true)
        #expect(procs?["cloudflared"]?["pid"] == 202)
        #expect(procs?["t3code"]?["pid"] == 101)
        #expect(procs?["cursor_agent_worker"]?["count"] == 2)
        #expect(procs?["tailscaled"]?["alive"] == false)
    }

    @Test func restartsExitsAndStartsAreDetected() async {
        let runner = ps(psFixture)
        let c = ProcessCollector(runner: runner, now: { t0 })
        let box = EventBox()
        await c.sample(sink: sink(box))
        runner.set("/bin/ps", CommandResult(status: 0, stdout: psFixture.replacingOccurrences(of: "202 05:00", with: "909 00:01")))
        await c.sample(sink: sink(box))
        let restart = box.events.first { $0.kind == "process" }
        #expect(restart?["name"] == "cloudflared")
        #expect(restart?["change"] == "restarted")
        #expect(restart?["old_pids"] == [202])
        #expect(restart?["new_pids"] == [909])
        #expect(OutageDetector.cause(for: restart!) == "process_exit:cloudflared")

        let without = psFixture.split(separator: "\n").filter { !$0.contains("cloudflared") && !$0.contains("Grok Bot") }.joined(
            separator: "\n")
        runner.set("/bin/ps", CommandResult(status: 0, stdout: without))
        await c.sample(sink: sink(box))
        let exits = box.events.filter { $0.kind == "process" && $0["change"] == "exited" }.compactMap { $0["name"]?.stringValue }
        #expect(Set(exits) == ["cloudflared", "grokbot"])

        runner.set("/bin/ps", CommandResult(status: 0, stdout: psFixture))
        await c.sample(sink: sink(box))
        #expect(box.events.filter { $0.kind == "process" && $0["change"] == "started" }.count == 2)
    }

    @Test func workerPoolChurnIsNotARestart() async {
        let runner = ps(psFixture)
        let c = ProcessCollector(runner: runner)
        let box = EventBox()
        await c.sample(sink: sink(box))
        runner.set("/bin/ps", CommandResult(status: 0, stdout: psFixture.replacingOccurrences(of: "505 10:00", with: "707 00:01")))
        await c.sample(sink: sink(box))
        #expect(!box.events.contains { $0.kind == "process" })
    }

    @Test func psFailureIsRecorded() async {
        let box = EventBox()
        await ProcessCollector(runner: FakeCommandRunner(["/bin/ps": CommandResult(status: 1)])).sample(sink: sink(box))
        #expect(box.events.first?.kind == "process_error")
        let a = await ProcessCollector(runner: FakeCommandRunner(["/bin/ps": CommandResult(status: 1)])).availability()
        #expect(!a.available)
    }
}

// MARK: - Context snapshot

let ifconfigFixture = """
    lo0: flags=8049<UP,LOOPBACK,RUNNING,MULTICAST> mtu 16384
    \tinet 127.0.0.1 netmask 0xff000000
    en0: flags=8863<UP,BROADCAST,SMART,RUNNING,SIMPLEX,MULTICAST> mtu 1500
    \tether 02:00:00:00:00:01
    \tinet6 fe80::1%en0 prefixlen 64 scopeid 0xe
    \tinet 192.0.2.10 netmask 0xffffff00 broadcast 192.0.2.255
    \tstatus: active
    gif0: flags=8010<POINTOPOINT,MULTICAST> mtu 1280
    utun3: flags=8051<UP,POINTOPOINT,RUNNING,MULTICAST> mtu 1380
    \tinet 198.51.100.7 --> 198.51.100.7 netmask 0xffffffff
    """

let scutilFixture = """
    DNS configuration

    resolver #1
      search domain[0] : example.test
      nameserver[0] : 192.0.2.1
      nameserver[1] : 2001:db8::1
      if_index : 14 (en0)
      flags    : Request A records
      reach    : 0x00020002 (Reachable,Directly Reachable Address)

    resolver #2
      domain   : local
      options  : mdns
    """

let netstatFixture = """
    Routing tables

    Internet:
    Destination        Gateway            Flags               Netif Expire
    default            192.0.2.1          UGScg                 en0
    127                127.0.0.1          UCS                   lo0
    default            link#20            UCSIg             utun3
    """

@Suite struct ContextCollectorTests {
    @Test func parsesIfconfigKeepingRelevantInterfaces() {
        let ifs = ContextParse.ifconfig(ifconfigFixture)
        #expect(ifs.compactMap { $0["name"]?.stringValue } == ["en0", "utun3"])
        #expect(ifs[0]["status"] == "active")
        #expect(ifs[0]["inet"] == 1)
        #expect(ifs[0]["inet6"] == 1)
        #expect(ifs[0]["flags"]?.arrayValue?.contains("RUNNING") == true)
    }

    @Test func parsesDNSAndRoutes() {
        let dns = ContextParse.dns(scutilFixture)
        #expect(dns["resolver_count"] == 2)
        #expect(dns["resolvers"]?.arrayValue?[0]["nameservers"]?.arrayValue?.count == 2)
        #expect(dns["resolvers"]?.arrayValue?[0]["iface"] == "en0")
        #expect(dns["resolvers"]?.arrayValue?[0]["reach"] == "Reachable,Directly Reachable Address")
        let routes = ContextParse.defaultRoutes(netstatFixture)
        #expect(routes.count == 2)
        #expect(routes[0]["iface"] == "en0")
        #expect(routes[0]["gateway"] == "192.0.2.1")
    }

    @Test func logTailIsBounded() {
        let long = (0..<500).map { "line \($0) " + String(repeating: "x", count: 400) }.joined(separator: "\n")
        let tail = ContextParse.logTail("Filtering the log data using \"x\"\n" + long)
        #expect(tail["lines"] == 500)
        let lines = tail["tail"]?.arrayValue ?? []
        #expect(lines.count == 40)
        #expect(lines.allSatisfy { ($0.stringValue ?? "").count <= 240 })
        #expect(lines.last?.stringValue?.hasPrefix("line 499") == true)
    }

    @Test func snapshotCombinesEverythingAndNotesFailures() async {
        let runner = FakeCommandRunner([
            "/sbin/ifconfig": CommandResult(status: 0, stdout: ifconfigFixture),
            "/usr/sbin/scutil --dns": CommandResult(status: 0, stdout: scutilFixture),
            "/usr/sbin/netstat -rn": CommandResult(status: 0, stdout: netstatFixture),
            "/usr/bin/log show --last 2m": CommandResult(status: 124, timedOut: true),
        ])
        let box = EventBox()
        await ContextCollector(runner: runner).snapshot(sink: sink(box), reason: "outage_start:wan_down")
        let e = try! #require(box.events.first)
        #expect(e.kind == "snapshot")
        #expect(e["reason"] == "outage_start:wan_down")
        #expect(e["ifconfig"]?.arrayValue?.count == 2)
        #expect(e["dns"]?["resolver_count"] == 2)
        #expect(e["routes"]?.arrayValue?.count == 2)
        #expect(e["log"] == nil)
        #expect(e["errors"]?["log"] == "timeout")
        let predicate = runner.calls.first { $0.hasPrefix("/usr/bin/log") } ?? ""
        for name in ["com.apple.wifi", "airportd", "configd", "mDNSResponder"] { #expect(predicate.contains(name)) }
        let size = (try? JSONCoding.encoder(snakeCase: false).encode(e).count) ?? 0
        #expect(size < 20_000)
    }
}

// MARK: - Fake collector and collector sets

@Suite struct FakeCollectorTests {
    @Test func cyclesThroughItsPattern() async {
        let box = EventBox()
        let c = FakeCollector(pattern: ["ok", "wan_down"])
        for _ in 0..<4 { await c.sample(sink: sink(box)) }
        #expect(box.events.map { $0["class"]?.stringValue ?? "" } == ["ok", "wan_down", "ok", "wan_down"])
        await c.snapshot(sink: sink(box), reason: "r")
        #expect(box.events.last?.kind == "snapshot")
        await c.start(sink: sink(box))
        #expect(box.events.last?.kind == "path")
    }

    @Test func collectorSetsByName() {
        #expect(CollectorSets.named("fake", env: ["HOSTWATCH_FAKE_PATTERN": "ok, wan_down"])?.count == 1)
        #expect(CollectorSets.named("nonsense") == nil)
        #expect(CollectorSets.live().map(\.id) == ["path", "wifi", "probes", "power", "system", "processes", "context"])
    }

    @Test func infoReflectsAvailability() async {
        let info = await FakeCollector().info()
        #expect(info.id == "fake")
        #expect(info.available)
        #expect(info.mode == .both)
    }

    @Test func captureRunsSampleAndSnapshotForEachCollector() async {
        let events = await Capture.run(collectors: [FakeCollector(pattern: ["wan_down"])], reason: "manual", now: { t0 })
        #expect(events.map(\.kind) == ["probe_round", "snapshot"])
        #expect(events[1]["reason"] == "manual")
    }
}
