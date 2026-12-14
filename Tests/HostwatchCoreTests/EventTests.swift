import Foundation
import Testing

@testable import HostwatchCore

@Suite struct EventSchemaTests {
    @Test func encodesFlatWithSchemaFields() throws {
        let e = Event(ts: at(0.5), kind: "probe_round", source: "probes", fields: ["class": "ok", "n": 3])
        let data = try JSONCoding.encoder(timeZone: utc, snakeCase: false).encode(e)
        let obj = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(obj["v"] as? Int == 1)
        #expect(obj["kind"] as? String == "probe_round")
        #expect(obj["src"] as? String == "probes")
        #expect(obj["class"] as? String == "ok")
        #expect(obj["n"] as? Int == 3)
        #expect(obj["ts"] as? String == "2026-01-01T12:00:00.500Z")
    }

    @Test func timestampCarriesLocalOffset() {
        let ny = TimeZone(identifier: "America/New_York")!
        #expect(Timestamp.format(at(0), timeZone: ny) == "2026-01-01T07:00:00.000-05:00")
        let pattern = #"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{3}([+-]\d{2}:\d{2}|Z)$"#
        #expect(Timestamp.format(Date()).range(of: pattern, options: .regularExpression) != nil)
    }

    @Test func timestampRoundTripsWithAndWithoutFraction() throws {
        let d = try #require(Timestamp.parse("2026-01-01T07:00:00.250-05:00"))
        #expect(abs(d.timeIntervalSince(at(0.25))) < 0.001)
        let plain = try #require(Timestamp.parse("2026-01-01T12:00:00Z"))
        #expect(plain == at(0))
        #expect(Timestamp.parse("not a date") == nil)
    }

    @Test func roundTripPreservesFields() throws {
        let e = Event(
            ts: at(12.345), kind: "snapshot", source: "context",
            fields: ["list": [1, 2, 3], "nested": ["a": "b", "c": nil], "flag": true, "x": 1.5, "s": "text"])
        let data = try JSONCoding.encoder(snakeCase: false).encode(e)
        let back = try JSONCoding.decoder(snakeCase: false).decode(Event.self, from: data)
        #expect(back.kind == e.kind)
        #expect(back.source == e.source)
        #expect(back["list"] == [1, 2, 3])
        #expect(back["nested"]?["a"] == "b")
        #expect(back["flag"]?.boolValue == true)
        #expect(back["x"]?.doubleValue == 1.5)
        #expect(abs(back.ts.timeIntervalSince(e.ts)) < 0.001)
    }

    @Test func reservedKeysCannotBeOverwrittenByFields() throws {
        let e = Event(ts: at(0), kind: "k", source: "s", fields: ["kind": "evil", "v": 99, "ts": "x", "src": "evil"])
        let data = try JSONCoding.encoder(timeZone: utc, snakeCase: false).encode(e)
        let obj = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(obj["kind"] as? String == "k")
        #expect(obj["v"] as? Int == 1)
        #expect(obj["src"] as? String == "s")
    }

    @Test(arguments: [
        #"{"ts":"2026-01-01T12:00:00Z","kind":"x"}"#,
        #"{"v":1,"kind":"x"}"#,
        #"{"v":1,"ts":"2026-01-01T12:00:00Z"}"#,
        #"{"v":1,"ts":"yesterday","kind":"x"}"#,
        #"{"v":0,"ts":"2026-01-01T12:00:00Z","kind":"x"}"#,
        #"[1,2,3]"#,
        #"not json"#,
        "",
    ])
    func rejectsInvalidLines(_ line: String) {
        #expect(throws: (any Error).self) {
            _ = try JSONCoding.decoder(snakeCase: false).decode(Event.self, from: Data(line.utf8))
        }
    }

    @Test func acceptsFutureSchemaVersionsAndUnknownFields() throws {
        let line = #"{"v":7,"ts":"2026-01-01T12:00:00Z","kind":"future","brand_new":{"x":1}}"#
        let e = try JSONCoding.decoder(snakeCase: false).decode(Event.self, from: Data(line.utf8))
        #expect(e.kind == "future")
        #expect(e["brand_new"]?["x"]?.intValue == 1)
    }
}

@Suite struct JSONValueTests {
    @Test func accessors() {
        #expect(JSONValue.int(3).doubleValue == 3)
        #expect(JSONValue.double(3).intValue == 3)
        #expect(JSONValue.double(3.5).intValue == nil)
        #expect(JSONValue.string("a").stringValue == "a")
        #expect(JSONValue.bool(true).boolValue == true)
        #expect(JSONValue.string("a").boolValue == nil)
        #expect(JSONValue.array([1]).arrayValue?.count == 1)
        #expect(JSONValue.object(["a": 1])["a"] == 1)
        #expect(JSONValue.null["a"] == nil)
    }

    @Test func numberRoundingAndNull() {
        #expect(JSONValue.number(1.2345, places: 2) == .double(1.23))
        #expect(JSONValue.number(nil) == .null)
        #expect(JSONValue.number(.infinity) == .null)
        #expect(JSONValue.optional(nil) == .null)
        #expect(JSONValue.optional("x") == "x")
    }

    @Test func decodesEveryShape() throws {
        let json = #"{"a":null,"b":true,"c":1,"d":1.5,"e":"s","f":[1,"x"],"g":{"h":2}}"#
        let v = try JSONDecoder().decode(JSONValue.self, from: Data(json.utf8))
        #expect(v["a"] == .null)
        #expect(v["b"] == true)
        #expect(v["c"] == 1)
        #expect(v["d"] == 1.5)
        #expect(v["e"] == "s")
        #expect(v["f"]?.arrayValue?.count == 2)
        #expect(v["g"]?["h"] == 2)
        let again = try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(v))
        #expect(again == v)
    }
}

@Suite struct DurationParserTests {
    @Test(arguments: [
        ("90s", 90.0), ("15m", 900.0), ("24h", 86400.0), ("2d", 172_800.0), ("1w", 604_800.0), ("1.5h", 5400.0), ("45", 45.0),
        (" 10M ", 600.0),
    ])
    func parses(_ text: String, _ seconds: Double) {
        #expect(DurationParser.parse(text) == seconds)
    }

    @Test(arguments: ["", "h", "abc", "-5m", "1x", "nanh", "5 m 3"])
    func rejects(_ text: String) {
        #expect(DurationParser.parse(text) == nil)
    }
}

@Suite struct PathsTests {
    @Test func overrideAndEnvironmentWin() {
        let p = HostwatchPaths.resolve(override: "/tmp/hw-override", env: ["HOSTWATCH_HOME": "/tmp/ignored"])
        #expect(p.logsDir.path == "/tmp/hw-override/logs")
        #expect(p.stateDir.path == "/tmp/hw-override/state")
        let e = HostwatchPaths.resolve(env: ["HOSTWATCH_HOME": "/tmp/hw-env"])
        #expect(e.stateFile.path == "/tmp/hw-env/state/state.json")
        #expect(e.pidFile.lastPathComponent == "hostwatch.pid")
        #expect(e.snapshotsDir.path == "/tmp/hw-env/logs/snapshots")
    }

    @Test func defaultsUseLibraryFolders() {
        let home = URL(fileURLWithPath: "/Users/example", isDirectory: true)
        let p = HostwatchPaths.resolve(env: [:], home: home)
        #expect(p.logsDir.path == "/Users/example/Library/Logs/hostwatch")
        #expect(p.stateDir.path == "/Users/example/Library/Application Support/hostwatch")
    }

    @Test func createsDirectories() throws {
        let root = tempDir("paths")
        defer { try? FileManager.default.removeItem(at: root) }
        let p = HostwatchPaths.resolve(override: root.appendingPathComponent("x").path)
        try p.createDirectories()
        var isDir: ObjCBool = false
        #expect(FileManager.default.fileExists(atPath: p.logsDir.path, isDirectory: &isDir) && isDir.boolValue)
        #expect(FileManager.default.fileExists(atPath: p.stateDir.path))
    }
}
