import Foundation
import Testing

@testable import HostwatchCore

@Suite struct OutageDetectorTests {
    @Test func cleanTimelineHasNoOutages() {
        let d = detect([[started()], rounds(15, 300)])
        #expect(d.completed.isEmpty)
        #expect(d.current == nil)
        #expect(d.sessions == 1)
        #expect(d.observedSeconds == 285)
    }

    @Test func singleFailedRoundIsNotAnOutage() {
        let d = detect([[started()], rounds(15, 90), [rd(90, "wan_down")], rounds(105, 200)])
        #expect(d.completed.isEmpty)
    }

    @Test func flappingBelowThresholdIsIgnored() {
        var es: [Event] = [started()]
        for i in 0..<10 { es.append(rd(15 + Double(i) * 15, i % 2 == 0 ? "wan_down" : "ok")) }
        #expect(detect(es).completed.isEmpty)
    }

    @Test func twoFailingRoundsStartAnOutageAtTheFirstFailure() {
        let d = detect([[started()], rounds(15, 105), rounds(105, 150, "wan_down"), rounds(150, 240)])
        #expect(d.completed.count == 1)
        let o = d.completed[0]
        #expect(o.start == at(105))
        #expect(o.end == at(150))
        #expect(o.kind == "wan_down")
        #expect(o.endedBy == "recovered")
        #expect(o.causes == ["unknown"])
    }

    @Test func thresholdIsConfigurable() {
        let es = [[started()], rounds(15, 105), [rd(105, "wan_down")], rounds(120, 200)]
        #expect(detect(es, config: .init(failThreshold: 1)).completed.count == 1)
        #expect(detect(es, config: .init(failThreshold: 2)).completed.isEmpty)
    }

    @Test func sleepAndWakeBeforeTheDropAreReportedAsCauses() {
        let d = detect([
            [started()], rounds(15, 105),
            [event(90, "power", ["event": "will_sleep"]), event(100, "power", ["event": "did_wake"])],
            rounds(105, 150, "wan_down"), rounds(150, 200),
        ])
        #expect(d.completed.first?.causes == ["sleep", "wake"])
    }

    @Test func roamInterfaceChangeAndProcessDeathAreCauses() {
        let d = detect([
            [started()], rounds(15, 105),
            [
                event(98, "roam", ["from": "aaaa", "to": "bbbb"]),
                event(99, "path", ["status": "satisfied", "change": ["interfaces"]]),
                event(100, "process", ["name": "cloudflared", "change": "exited"]),
            ],
            rounds(105, 150, "wan_down"), rounds(150, 200),
        ])
        #expect(d.completed.first?.causes == ["roam", "interface_change", "process_exit:cloudflared"])
    }

    @Test func causesFromTheMomentJustAfterStartAreAttached() {
        let d = detect([
            [started()], rounds(15, 105), rounds(105, 150, "wan_down"),
            [event(112, "power", ["event": "did_wake"])], rounds(150, 200),
        ])
        #expect(d.completed.first?.causes.contains("wake") == true)
    }

    @Test func oldEventsOutsideTheLookbackAreIgnored() {
        let d = detect([
            [started(), event(5, "roam", [:])], rounds(15, 300), rounds(300, 345, "wan_down"), rounds(345, 400),
        ])
        #expect(d.completed.first?.causes == ["unknown"])
    }

    @Test func dnsOnlyFailureIsClassifiedAndExplained() {
        let d = detect([[started()], rounds(15, 105), rounds(105, 150, "dns_only"), rounds(150, 200)])
        #expect(d.completed.first?.kind == "dns_only")
        #expect(d.completed.first?.causes == ["dns_only"])
    }

    @Test func tunnelOnlyFailureIsAnOutage() {
        let d = detect([[started()], rounds(15, 105), rounds(105, 150, "tunnel_only"), rounds(150, 200)])
        #expect(d.completed.first?.kind == "tunnel_only")
    }

    @Test func degradedRoundsAreNotOutages() {
        let es = [[started()], rounds(15, 200, "ok")] + [[rd(200, "ok")]]
        #expect(detect(es).completed.isEmpty)
        var degraded = rd(30)
        degraded.fields["class"] = "degraded"
        #expect(detect([started(), rd(15), degraded, degraded, degraded, rd(75)]).completed.isEmpty)
    }

    @Test func outageKindEscalatesToTheMostSevere() {
        let d = detect([
            [started()], rounds(15, 105), rounds(105, 135, "dns_only"), rounds(135, 165, "wan_down"), rounds(165, 220),
        ])
        #expect(d.completed.count == 1)
        #expect(d.completed[0].kind == "wan_down")
        let lan = detect([[started()], rounds(15, 60), rounds(60, 120, "lan_down"), rounds(120, 150)])
        #expect(lan.completed.first?.kind == "lan_down")
    }

    @Test func pathUnsatisfiedStartsImmediatelyAndEndsWhenRestored() {
        let d = detect([
            [started()], rounds(15, 100),
            [
                event(100, "path", ["status": "unsatisfied", "change": ["status"]]),
                event(130, "path", ["status": "satisfied", "change": ["status"]]),
            ],
            rounds(130, 200),
        ])
        #expect(d.completed.count == 1)
        #expect(d.completed[0].kind == "path_unsatisfied")
        #expect(d.completed[0].start == at(100))
        #expect(d.completed[0].end == at(130))
        #expect(d.completed[0].endedBy == "path_restored")
    }

    @Test func pathStaysDownUntilProbesRecoverToo() {
        let d = detect([
            [started()], rounds(15, 100),
            [event(100, "path", ["status": "unsatisfied"]), event(110, "path", ["status": "satisfied"])],
            rounds(100, 160, "wan_down"), rounds(160, 220),
        ])
        #expect(d.completed.count == 1)
        #expect(d.completed[0].end == at(160))
    }

    @Test func gapsExcludeSleepFromObservedTimeAndDoNotCountAsOutages() {
        let d = detect([[started()], rounds(15, 90), rounds(600, 700)])
        #expect(d.gaps.count == 1)
        #expect(d.gaps[0].start == at(75))
        #expect(d.gaps[0].end == at(600))
        #expect(d.completed.isEmpty)
        #expect(d.observedSeconds == 690 - 525)
    }

    @Test func outageInterruptedByGapEndsAtLastFailingRound() {
        let d = detect([[started()], rounds(15, 60), rounds(60, 105, "wan_down"), rounds(900, 960)])
        #expect(d.completed.count == 1)
        #expect(d.completed[0].endedBy == "gap")
        #expect(d.completed[0].end == at(90))
    }

    @Test func ongoingOutageStaysOpen() {
        let d = detect([[started()], rounds(15, 60), rounds(60, 150, "wan_down")])
        #expect(d.completed.isEmpty)
        #expect(d.current?.start == at(60))
        #expect(d.current?.end == nil)
    }

    @Test func stoppingTheRecorderClosesAnOngoingOutage() {
        let d = detect([[started()], rounds(15, 60), rounds(60, 120, "wan_down"), [stopped(125)]])
        #expect(d.current == nil)
        #expect(d.completed.first?.endedBy == "recorder_stop")
    }

    @Test func restartingTheRecorderClosesAnOngoingOutageAndStartsANewSession() {
        let d = detect([[started()], rounds(15, 60), rounds(60, 120, "wan_down"), [started(1000)], rounds(1015, 1100)])
        #expect(d.sessions == 2)
        #expect(d.completed.first?.endedBy == "recorder_restart")
        #expect(d.observedSeconds == 105 + 90)
    }

    @Test func intervalFromRecorderStartDrivesGapDetection() {
        let slow = detect([[started(0, interval: 120)], rounds(120, 600, step: 120)])
        #expect(slow.gaps.isEmpty)
        let fast = detect([[started(0, interval: 15)], rounds(120, 600, step: 120)])
        #expect(fast.gaps.count == 3)
    }

    @Test func historicalPmsetEventsDoNotDistortObservedTime() {
        let d = detect([[event(-3600, "pmset", ["type": "Sleep"]), started()], rounds(15, 100)])
        #expect(d.observedSeconds == 90)
        #expect(d.firstEventAt == at(0))
    }

    @Test func liveAndBatchAgree() {
        let es = ordered([started()], rounds(15, 100), rounds(100, 160, "wan_down"), rounds(160, 260))
        var live = OutageDetector()
        var transitions: [OutageDetector.Transition] = []
        for e in es { transitions += live.ingest(e) }
        #expect(transitions.count == 2)
        #expect(live.completed == detect(es).completed)
    }

    @Test(arguments: [
        ("will_sleep", "sleep"), ("did_wake", "wake"),
    ])
    func powerCauseMapping(_ name: String, _ cause: String) {
        #expect(OutageDetector.cause(for: event(0, "power", ["event": .string(name)])) == cause)
    }

    @Test func causeMappingForOtherKinds() {
        #expect(OutageDetector.cause(for: event(0, "power", ["event": "screens_sleep"])) == nil)
        #expect(OutageDetector.cause(for: event(0, "pmset", ["type": "DarkWake"])) == "wake")
        #expect(OutageDetector.cause(for: event(0, "pmset", ["type": "Maintenance"])) == nil)
        #expect(OutageDetector.cause(for: event(0, "wifi_power", ["on": false])) == "wifi_off")
        #expect(OutageDetector.cause(for: event(0, "wifi_power", ["on": true])) == nil)
        #expect(OutageDetector.cause(for: event(0, "path", ["change": ["primary"]])) == "interface_change")
        #expect(OutageDetector.cause(for: event(0, "path", ["change": ["initial"]])) == nil)
        #expect(OutageDetector.cause(for: event(0, "process", ["name": "t3code", "change": "restarted"])) == "process_exit:t3code")
        #expect(OutageDetector.cause(for: event(0, "process", ["name": "t3code", "change": "started"])) == nil)
        #expect(OutageDetector.cause(for: event(0, "other")) == nil)
    }
}

@Suite struct ProbeClassifierTests {
    func r(_ name: String, _ role: ProbeRole, _ ok: Bool) -> ProbeResult {
        ProbeResult(name: name, role: role, ok: ok, ms: ok ? 1 : nil, error: ok ? nil : "x")
    }

    @Test func allOk() {
        #expect(ProbeClassifier.classify([r("g", .gateway, true), r("t", .internet, true)]) == "ok")
        #expect(ProbeClassifier.classify([]) == "ok")
    }

    @Test func gatewayAndInternetDownIsLanDown() {
        let rs = [r("g", .gateway, false), r("t", .internet, false), r("h", .https, false), r("d", .dns, false)]
        #expect(ProbeClassifier.classify(rs) == "lan_down")
    }

    @Test func internetDownWithGatewayUpIsWanDown() {
        let rs = [r("g", .gateway, true), r("t", .internet, false), r("h", .https, false)]
        #expect(ProbeClassifier.classify(rs) == "wan_down")
    }

    @Test func gatewayIcmpFailingAloneIsOnlyDegraded() {
        let rs = [r("g", .gateway, false), r("t", .internet, true), r("h", .https, true)]
        #expect(ProbeClassifier.classify(rs) == "degraded")
    }

    @Test func dnsFailingWhileTcpWorksIsDnsOnly() {
        let rs = [r("g", .gateway, true), r("t", .internet, true), r("d", .dns, false), r("h", .https, false), r("u", .tunnel, false)]
        #expect(ProbeClassifier.classify(rs) == "dns_only")
    }

    @Test func tunnelAloneIsTunnelOnly() {
        let rs = [r("g", .gateway, true), r("t", .internet, true), r("d", .dns, true), r("u", .tunnel, false)]
        #expect(ProbeClassifier.classify(rs) == "tunnel_only")
    }

    @Test func oneHttpsFailureIsDegraded() {
        let rs = [r("t", .internet, true), r("h1", .https, true), r("h2", .https, false)]
        #expect(ProbeClassifier.classify(rs) == "degraded")
    }

    @Test(arguments: ["ok", "lan_down", "wan_down", "dns_only", "tunnel_only"])
    func fakeProbeSetsClassifyBackToTheirClass(_ cls: String) {
        #expect(ProbeClassifier.classify(FakeCollector.results(for: cls)) == cls)
    }
}
