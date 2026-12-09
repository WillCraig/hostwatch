import Foundation
import Testing

@testable import HostwatchCore

let utc = TimeZone(identifier: "UTC")!
/// 2026-01-01T12:00:00Z. Every synthetic timeline is relative to this instant.
let t0 = Date(timeIntervalSince1970: 1_767_268_800)

func at(_ seconds: Double) -> Date { t0.addingTimeInterval(seconds) }

func tempDir(_ name: String = "t") -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("hostwatch-tests-\(name)-\(UUID().uuidString)")
    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

func event(_ seconds: Double, _ kind: String, _ fields: [String: JSONValue] = [:], src: String? = nil) -> Event {
    Event(ts: at(seconds), kind: kind, source: src, fields: fields)
}

func started(_ seconds: Double = 0, interval: Double = 15) -> Event {
    event(seconds, "recorder_started", ["interval": .double(interval)], src: "recorder")
}

func stopped(_ seconds: Double) -> Event { event(seconds, "recorder_stopped", [:], src: "recorder") }

func rd(_ seconds: Double, _ cls: String = "ok") -> Event {
    let results = FakeCollector.results(for: cls)
    return event(
        seconds, "probe_round",
        [
            "class": .string(ProbeClassifier.classify(results)),
            "ok_count": .int(results.filter(\.ok).count),
            "fail_count": .int(results.filter { !$0.ok }.count),
            "probes": .array(results.map(\.json)),
        ], src: "probes")
}

/// Rounds at a fixed cadence: round class cls from start (inclusive) to end (exclusive).
func rounds(_ start: Double, _ end: Double, step: Double = 15, _ cls: String = "ok") -> [Event] {
    stride(from: start, to: end, by: step).map { rd($0, cls) }
}

func ordered(_ lists: [Event]...) -> [Event] { JSONLReader.sortedStable(lists.flatMap { $0 }) }

func detect(_ events: [Event], config: OutageDetector.Config = .init()) -> OutageDetector {
    var d = OutageDetector(config: config)
    for e in JSONLReader.sortedStable(events) { d.ingest(e) }
    return d
}

func detect(_ lists: [[Event]], config: OutageDetector.Config = .init()) -> OutageDetector {
    detect(lists.flatMap { $0 }, config: config)
}

func sink(_ box: EventBox, now: @escaping Now = { t0 }) -> EventSink {
    EventSink(now: now) { box.add($0) }
}

func waitUntil(timeout: TimeInterval = 8, _ condition: @Sendable () -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if condition() { return true }
        try? await Task.sleep(nanoseconds: 10_000_000)
    }
    return condition()
}

final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    func next() -> Int {
        lock.withLock {
            defer { n += 1 }; return n
        }
    }
}

final class DateBox: @unchecked Sendable {
    private let lock = NSLock()
    private var d: Date
    init(_ d: Date) { self.d = d }
    var value: Date {
        get { lock.withLock { d } }
        set { lock.withLock { d = newValue } }
    }
}

/// Golden-file comparison. Run with UPDATE_GOLDEN=1 to rewrite the fixtures.
enum Golden {
    static func check(_ actual: String, _ name: String, file: String = #filePath) {
        let source = URL(fileURLWithPath: file).deletingLastPathComponent().appendingPathComponent("Fixtures")
        if ProcessInfo.processInfo.environment["UPDATE_GOLDEN"] == "1" {
            try? actual.write(to: source.appendingPathComponent(name), atomically: true, encoding: .utf8)
            return
        }
        guard let url = Bundle.module.url(forResource: name, withExtension: nil, subdirectory: "Fixtures"),
            let expected = try? String(contentsOf: url, encoding: .utf8)
        else {
            Issue.record("missing golden file \(name); run with UPDATE_GOLDEN=1")
            return
        }
        #expect(actual == expected, "golden mismatch for \(name)")
    }
}
