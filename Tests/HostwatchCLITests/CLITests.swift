import Foundation
import XCTest

/// Runs the built hostwatch binary against a temporary data root, with the fake collector set.
/// Nothing here touches the real Wi-Fi, pmset or the network.
final class CLITests: XCTestCase {
    var home: URL!
    var binary: URL!

    struct Result {
        var code: Int32
        var out: String
        var err: String
        var json: [String: Any]? {
            (try? JSONSerialization.jsonObject(with: Data(out.utf8))) as? [String: Any]
        }
    }

    override func setUpWithError() throws {
        home = FileManager.default.temporaryDirectory.appendingPathComponent("hostwatch-cli-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let products = Bundle(for: CLITests.self).bundleURL.deletingLastPathComponent()
        binary = products.appendingPathComponent("hostwatch")
        guard FileManager.default.isExecutableFile(atPath: binary.path) else {
            throw XCTSkip("hostwatch binary not found at \(binary.path)")
        }
    }

    override func tearDown() {
        if binary != nil, home != nil {
            _ = try? run(["stop", "--json"])
            try? FileManager.default.removeItem(at: home)
        }
    }

    @discardableResult
    func run(_ args: [String], timeout: TimeInterval = 60) throws -> Result {
        let p = Process()
        p.executableURL = binary
        p.arguments = args
        var env = ProcessInfo.processInfo.environment
        env["HOSTWATCH_HOME"] = home.path
        env["HOSTWATCH_FAKE_PATTERN"] = "ok,ok,wan_down,wan_down,ok,ok"
        p.environment = env
        let out = Pipe()
        let err = Pipe()
        p.standardOutput = out
        p.standardError = err
        try p.run()
        let deadline = Date().addingTimeInterval(timeout)
        while p.isRunning && Date() < deadline { usleep(10_000) }
        if p.isRunning { p.terminate() }
        p.waitUntilExit()
        let o = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        let e = String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        return Result(code: p.terminationStatus, out: o, err: e)
    }

    func waitFor(timeout: TimeInterval = 20, _ condition: () throws -> Bool) rethrows -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if try condition() { return true }
            usleep(100_000)
        }
        return try condition()
    }

    func testStatusWhenNothingIsRunning() throws {
        let r = try run(["status", "--json"])
        XCTAssertEqual(r.code, 4)
        XCTAssertEqual(r.json?["running"] as? Bool, false)
        XCTAssertEqual(r.json?["schema"] as? Int, 1)
        XCTAssertNotNil(r.json?["log_dir"] as? String)
        let text = try run(["status"])
        XCTAssertEqual(text.code, 4)
        XCTAssertTrue(text.out.hasPrefix("stopped"))
    }

    func testStopWhenNothingIsRunning() throws {
        let r = try run(["stop", "--json"])
        XCTAssertEqual(r.code, 4)
        XCTAssertEqual((r.json?["error"] as? [String: Any])?["code"] as? String, "not_running")
        XCTAssertEqual(r.json?["ok"] as? Bool, false)
    }

    func testSummaryAndExportAndTailWithNoDataExitFive() throws {
        let summary = try run(["summary", "--json"])
        XCTAssertEqual(summary.code, 5)
        XCTAssertEqual((summary.json?["error"] as? [String: Any])?["code"] as? String, "no_data")
        XCTAssertEqual(try run(["tail"]).code, 5)
        XCTAssertEqual(try run(["export", "--out", home.appendingPathComponent("x.tgz").path]).code, 5)
    }

    func testBadArgumentsAreUsageErrors() throws {
        XCTAssertEqual(try run(["summary", "--since", "bogus"]).code, 64)
        XCTAssertEqual(try run(["start", "--interval", "0"]).code, 64)
        XCTAssertEqual(try run(["start", "--collectors", "nope"]).code, 64)
        XCTAssertNotEqual(try run(["frobnicate"]).code, 0)
    }

    func testCollectorsListJSON() throws {
        let r = try run(["collectors", "list", "--set", "fake", "--json"])
        XCTAssertEqual(r.code, 0)
        let list = r.json?["collectors"] as? [[String: Any]]
        XCTAssertEqual(list?.first?["id"] as? String, "fake")
        XCTAssertEqual(list?.first?["available"] as? Bool, true)
        let defaultList = try run(["collectors", "--set", "fake"])
        XCTAssertEqual(defaultList.code, 0)
        XCTAssertTrue(defaultList.out.contains("fake"))
        XCTAssertEqual(try run(["collectors", "list", "--set", "bogus"]).code, 64)
    }

    func testVersionAndHelp() throws {
        XCTAssertEqual(try run(["--version"]).out.trimmingCharacters(in: .whitespacesAndNewlines), "0.1.0")
        let help = try run(["--help"])
        XCTAssertEqual(help.code, 0)
        for sub in ["start", "stop", "status", "summary", "tail", "snapshot", "collectors", "export"] {
            XCTAssertTrue(help.out.contains(sub), "help should list \(sub)")
        }
    }

    func testFullRecorderLifecycle() throws {
        let start = try run(["start", "--collectors", "fake", "--interval", "0.1", "--json"])
        XCTAssertEqual(start.code, 0, start.out + start.err)
        XCTAssertEqual(start.json?["running"] as? Bool, true)
        let pid = start.json?["pid"] as? Int
        XCTAssertNotNil(pid)

        // A second start must be refused and must not disturb the first.
        let again = try run(["start", "--collectors", "fake", "--interval", "0.1", "--json"])
        XCTAssertEqual(again.code, 3)
        XCTAssertEqual((again.json?["error"] as? [String: Any])?["code"] as? String, "already_running")

        let status = try run(["status", "--json"])
        XCTAssertEqual(status.code, 0)
        XCTAssertEqual(status.json?["pid"] as? Int, pid)
        XCTAssertEqual(status.json?["running"] as? Bool, true)
        XCTAssertEqual(status.json?["collectors"] as? [String], ["fake"])

        // The fake pattern contains a two-round outage every six rounds.
        let sawDrop = try waitFor {
            let s = try run(["summary", "--json", "--since", "1h"])
            return s.code == 0 && (s.json?["drop_count"] as? Int ?? 0) >= 1
        }
        XCTAssertTrue(sawDrop, "expected the fake outage pattern to produce a drop")

        let tail = try run(["tail", "-n", "5", "--json"])
        XCTAssertEqual(tail.code, 0)
        let lines = tail.out.split(separator: "\n")
        XCTAssertEqual(lines.count, 5)
        for l in lines {
            let obj = try JSONSerialization.jsonObject(with: Data(l.utf8)) as? [String: Any]
            XCTAssertEqual(obj?["v"] as? Int, 1)
            XCTAssertNotNil(obj?["ts"] as? String)
            XCTAssertNotNil(obj?["kind"] as? String)
        }
        XCTAssertEqual(try run(["tail", "-n", "3"]).out.split(separator: "\n").count, 3)

        let snapshot = try run(["snapshot", "--collectors", "fake", "--json"])
        XCTAssertEqual(snapshot.code, 0)
        let snapshotEvents = snapshot.json?["events"] as? [[String: Any]]
        XCTAssertEqual(snapshotEvents?.contains { ($0["kind"] as? String) == "snapshot" }, true)
        let saved = snapshot.json?["saved_to"] as? String
        XCTAssertNotNil(saved)
        if let saved { XCTAssertTrue(FileManager.default.fileExists(atPath: saved)) }
        XCTAssertNil(try run(["snapshot", "--collectors", "fake", "--json", "--no-save"]).json?["saved_to"])

        let bundle = home.appendingPathComponent("share/logs.tar.gz")
        let export = try run(["export", "--since", "1h", "--out", bundle.path, "--json"])
        XCTAssertEqual(export.code, 0, export.out + export.err)
        XCTAssertEqual(export.json?["redacted"] as? Bool, true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: bundle.path))
        let listing = Process()
        listing.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        listing.arguments = ["-tzf", bundle.path]
        let pipe = Pipe()
        listing.standardOutput = pipe
        try listing.run()
        listing.waitUntilExit()
        let names = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        XCTAssertTrue(names.contains("events.jsonl"))
        XCTAssertTrue(names.contains("MANIFEST.json"))

        let summaryText = try run(["summary"])
        XCTAssertTrue(summaryText.out.contains("hostwatch summary"))
        XCTAssertTrue(summaryText.out.contains("wan_down"))

        let stop = try run(["stop", "--json"])
        XCTAssertEqual(stop.code, 0, stop.out + stop.err)
        XCTAssertEqual(stop.json?["stopped"] as? Bool, true)
        XCTAssertEqual(stop.json?["pid"] as? Int, pid)

        let after = try run(["status", "--json"])
        XCTAssertEqual(after.code, 4)
        XCTAssertEqual(after.json?["running"] as? Bool, false)
        XCTAssertEqual(try run(["stop", "--json"]).code, 4)
        if let pid { XCTAssertNotEqual(kill(Int32(pid), 0), 0, "recorder process should be gone") }

        // A clean stop leaves a closing record in the log.
        let last = try run(["tail", "-n", "1", "--json"])
        XCTAssertEqual(stop.json?["forced"] as? Bool, false, "stop should be graceful, not SIGKILL")
        XCTAssertTrue(last.out.contains("recorder_stopped"), "last event should be recorder_stopped, got: \(last.out)")
    }

    func testRestartAfterStopWorks() throws {
        XCTAssertEqual(try run(["start", "--collectors", "fake", "--interval", "0.2", "--json"]).code, 0)
        XCTAssertEqual(try run(["stop", "--json"]).code, 0)
        let second = try run(["start", "--collectors", "fake", "--interval", "0.2", "--json"])
        XCTAssertEqual(second.code, 0, second.out + second.err)
        XCTAssertEqual(try run(["stop", "--json"]).code, 0)
        let summary = try run(["summary", "--json"])
        XCTAssertEqual(summary.json?["sessions"] as? Int, 2)
    }

    func testForegroundRunRefusesWhenARecorderIsActive() throws {
        XCTAssertEqual(try run(["start", "--collectors", "fake", "--interval", "0.2", "--json"]).code, 0)
        let r = try run(["run", "--collectors", "fake", "--interval", "0.2", "--json"])
        XCTAssertEqual(r.code, 3)
        XCTAssertEqual(try run(["stop"]).code, 0)
    }
}
