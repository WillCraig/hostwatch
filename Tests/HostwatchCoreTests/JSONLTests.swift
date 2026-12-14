import Foundation
import Testing

@testable import HostwatchCore

/// Deterministic generator so fuzz failures reproduce.
struct SplitMix64: RandomNumberGenerator {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

@Suite struct JSONLWriterTests {
    @Test func appendsOneJSONObjectPerLine() throws {
        let dir = tempDir("w1")
        defer { try? FileManager.default.removeItem(at: dir) }
        let w = JSONLWriter(dir: dir, timeZone: utc)
        for i in 0..<5 { w.append(event(Double(i), "probe_round", ["i": .int(i)])) }
        let text = try String(contentsOf: w.activeURL, encoding: .utf8)
        let lines = text.split(separator: "\n")
        #expect(lines.count == 5)
        for line in lines {
            let obj = try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any]
            #expect(obj?["v"] as? Int == 1)
            #expect(obj?["kind"] as? String == "probe_round")
        }
        #expect(w.writeFailures == 0)
    }

    @Test func rotatesWhenActiveFileExceedsLimit() {
        let dir = tempDir("rot")
        defer { try? FileManager.default.removeItem(at: dir) }
        let w = JSONLWriter(dir: dir, limits: .init(maxFileBytes: 600, maxTotalBytes: 1_000_000), timeZone: utc)
        for i in 0..<40 { w.append(event(Double(i), "x", ["pad": .string(String(repeating: "a", count: 40))])) }
        let files = JSONLReader.logFiles(in: dir)
        #expect(files.count > 3)
        #expect(w.rotationCount == files.count - 1)
        #expect(files.last?.lastPathComponent == "events.jsonl")
        for f in files {
            let size = (try? FileManager.default.attributesOfItem(atPath: f.path)[.size] as? Int) ?? 0
            #expect(size <= 600, "\(f.lastPathComponent) is \(size) bytes")
        }
        #expect(JSONLReader.read(dir: dir).events.count == 40)
    }

    @Test func totalSizeCapDeletesOldestRotatedFiles() {
        let dir = tempDir("cap")
        defer { try? FileManager.default.removeItem(at: dir) }
        let w = JSONLWriter(dir: dir, limits: .init(maxFileBytes: 500, maxTotalBytes: 1500), timeZone: utc)
        for i in 0..<200 { w.append(event(Double(i), "x", ["i": .int(i), "pad": .string(String(repeating: "b", count: 30))])) }
        let files = JSONLReader.logFiles(in: dir)
        let total = files.reduce(0) { $0 + ((try? FileManager.default.attributesOfItem(atPath: $1.path)[.size] as? Int) ?? 0) }
        #expect(total <= 1500 + 500, "total \(total)")
        let events = JSONLReader.read(dir: dir).events
        #expect(events.count < 200)
        #expect(events.last?["i"] == 199, "newest events survive pruning")
        #expect(events.first.map { ($0["i"]?.intValue ?? 0) > 0 } == true, "oldest events are pruned")
    }

    @Test func reopensAndAppendsToExistingFile() {
        let dir = tempDir("reopen")
        defer { try? FileManager.default.removeItem(at: dir) }
        JSONLWriter(dir: dir, timeZone: utc).append(event(0, "a"))
        JSONLWriter(dir: dir, timeZone: utc).append(event(1, "b"))
        #expect(JSONLReader.read(dir: dir).events.map(\.kind) == ["a", "b"])
    }

    @Test func concurrentAppendsNeverCorruptLines() async {
        let dir = tempDir("conc")
        defer { try? FileManager.default.removeItem(at: dir) }
        let w = JSONLWriter(dir: dir, limits: .init(maxFileBytes: 4000, maxTotalBytes: 10_000_000), timeZone: utc)
        await withTaskGroup(of: Void.self) { group in
            for t in 0..<8 {
                group.addTask { for i in 0..<100 { w.append(event(Double(i), "c", ["t": .int(t), "i": .int(i)])) } }
            }
        }
        let r = JSONLReader.read(dir: dir)
        #expect(r.corruptLines == 0)
        #expect(r.events.count == 800)
    }
}

@Suite struct JSONLReaderTests {
    @Test func skipsCorruptLinesAndCountsThem() {
        let good = try! JSONCoding.encoder(timeZone: utc, snakeCase: false).encode(event(1, "ok"))
        var data = Data()
        data.append(good)
        data.append(0x0A)
        data.append(Data("{\"v\":1,\"ts\":\"oops\"".utf8))
        data.append(0x0A)
        data.append(Data("garbage".utf8))
        data.append(0x0A)
        data.append(good)
        let r = JSONLReader.parse(data)
        #expect(r.events.count == 2)
        #expect(r.corruptLines == 2)
        #expect(r.totalLines == 4)
    }

    @Test func mergesFilesAndSortsByTimestamp() throws {
        let dir = tempDir("merge")
        defer { try? FileManager.default.removeItem(at: dir) }
        let enc = JSONCoding.encoder(timeZone: utc, snakeCase: false)
        func write(_ name: String, _ es: [Event]) throws {
            var d = Data()
            for e in es { d.append(try enc.encode(e)); d.append(0x0A) }
            try d.write(to: dir.appendingPathComponent(name))
        }
        try write("events-0000000000002.jsonl", [event(10, "a"), event(20, "b")])
        try write("events.jsonl", [event(30, "c"), event(40, "d")])
        try write("notes.txt", [])
        let r = JSONLReader.read(dir: dir)
        #expect(r.events.map(\.kind) == ["a", "b", "c", "d"])
        #expect(JSONLReader.read(dir: dir, since: at(25)).events.map(\.kind) == ["c", "d"])
        #expect(JSONLReader.read(dir: dir, until: at(25)).events.map(\.kind) == ["a", "b"])
        #expect(JSONLReader.readLast(dir: dir, count: 2).map(\.kind) == ["c", "d"])
        #expect(JSONLReader.readLast(dir: dir, count: 99).count == 4)
        #expect(JSONLReader.readLast(dir: dir, count: 0).isEmpty)
    }

    @Test func missingDirectoryYieldsNothing() {
        let r = JSONLReader.read(dir: URL(fileURLWithPath: "/nonexistent/hostwatch/xyz"))
        #expect(r.events.isEmpty)
        #expect(JSONLReader.readLast(dir: URL(fileURLWithPath: "/nonexistent/hostwatch/xyz"), count: 3).isEmpty)
    }

    @Test func sortIsStableForEqualTimestamps() {
        let es = (0..<20).map { Event(ts: at(1), kind: "k\($0)") }
        #expect(JSONLReader.sortedStable(es.reversed().reversed()).map(\.kind) == es.map(\.kind))
    }

    /// Property: truncating the stream anywhere, or splicing in garbage lines, never loses a complete valid line
    /// and never crashes.
    @Test(arguments: [1, 2, 3, 42, 2026, 31337])
    func truncationAndGarbageNeverLoseCompleteLines(seed: UInt64) {
        var rng = SplitMix64(seed: seed)
        let enc = JSONCoding.encoder(timeZone: utc, snakeCase: false)
        let originals = (0..<60).map { i in
            event(
                Double(i), ["probe_round", "path", "wifi", "process"].randomElement(using: &rng)!,
                ["i": .int(i), "text": .string(String(repeating: "x", count: Int.random(in: 0...40, using: &rng)))])
        }
        var lines = originals.map { try! enc.encode($0) }
        for _ in 0..<10 {
            let junk = Data((0..<Int.random(in: 1...30, using: &rng)).map { _ in UInt8.random(in: 33...126, using: &rng) })
            lines.insert(junk, at: Int.random(in: 0...lines.count, using: &rng))
        }
        var stream = Data()
        for l in lines { stream.append(l); stream.append(0x0A) }
        let cut = Int.random(in: 0...stream.count, using: &rng)
        let truncated = stream.prefix(cut)
        let result = JSONLReader.parse(Data(truncated))
        let completeLines = truncated.split(separator: 0x0A, omittingEmptySubsequences: true)
        #expect(result.totalLines == completeLines.count)
        #expect(result.events.count + result.corruptLines == result.totalLines)
        let fullyPresent = originals.filter { o in
            let encoded = try! enc.encode(o)
            return completeLines.contains { Data($0) == encoded }
        }
        let got = Set(result.events.compactMap { $0["i"]?.intValue })
        for o in fullyPresent { #expect(got.contains(o["i"]!.intValue!), "lost event \(o["i"]!)") }
    }

    /// Property: flipping random bytes yields only well-formed events, never a crash.
    @Test(arguments: [7, 8, 9, 10, 11])
    func byteFlipsNeverCrash(seed: UInt64) {
        var rng = SplitMix64(seed: seed)
        let enc = JSONCoding.encoder(timeZone: utc, snakeCase: false)
        var stream = Data()
        for i in 0..<40 { stream.append(try! enc.encode(event(Double(i), "k", ["i": .int(i)]))); stream.append(0x0A) }
        for _ in 0..<60 {
            let idx = Int.random(in: 0..<stream.count, using: &rng)
            stream[idx] = UInt8.random(in: 0...255, using: &rng)
        }
        let r = JSONLReader.parse(stream)
        #expect(r.events.count + r.corruptLines == r.totalLines)
        #expect(r.events.count <= 40)
        for e in r.events { #expect(!e.kind.isEmpty) }
    }

    @Test func emptyAndWhitespaceOnlyInputs() {
        #expect(JSONLReader.parse(Data()).totalLines == 0)
        #expect(JSONLReader.parse(Data("\n\n\n".utf8)).totalLines == 0)
    }
}

@Suite struct MemoryWriterTests {
    @Test func storesInOrder() {
        let w = MemoryEventWriter()
        w.append(event(0, "a"))
        w.append(event(1, "b"))
        #expect(w.events.map(\.kind) == ["a", "b"])
    }
}
