import Foundation

public enum HostwatchInfo {
    public static let version = "0.1.0"
}

public typealias Now = @Sendable () -> Date

extension CodingUserInfoKey {
    public static let hostwatchTimeZone = CodingUserInfoKey(rawValue: "hostwatch.timeZone")!
}

/// ISO-8601 timestamps with fractional seconds and a local UTC offset, e.g. 2026-01-02T03:04:05.678-05:00.
public enum Timestamp {
    public static func format(_ date: Date, timeZone: TimeZone = .current) -> String {
        date.formatted(
            Date.ISO8601FormatStyle(
                dateSeparator: .dash, dateTimeSeparator: .standard, timeSeparator: .colon,
                timeZoneSeparator: .colon, includingFractionalSeconds: true, timeZone: timeZone))
    }

    public static func parse(_ string: String) -> Date? {
        let withFraction = Date.ISO8601FormatStyle(
            timeZoneSeparator: .colon, includingFractionalSeconds: true)
        if let d = try? withFraction.parse(string) { return d }
        let plain = Date.ISO8601FormatStyle(timeZoneSeparator: .colon)
        return try? plain.parse(string)
    }
}

/// One log record. Encoded flat as a single JSON object:
/// {"v":1,"ts":"...","kind":"probe_round","src":"probes", ...fields}
public struct Event: Codable, Equatable, Sendable {
    public static let schemaVersion = 1
    public static let reservedKeys: Set<String> = ["v", "ts", "kind", "src"]

    public var ts: Date
    public var kind: String
    public var source: String?
    public var fields: [String: JSONValue]

    public init(ts: Date, kind: String, source: String? = nil, fields: [String: JSONValue] = [:]) {
        self.ts = ts
        self.kind = kind
        self.source = source
        self.fields = fields
    }

    struct Key: CodingKey {
        var stringValue: String
        var intValue: Int? { nil }
        init(_ s: String) { stringValue = s }
        init?(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: Key.self)
        let tz = (encoder.userInfo[.hostwatchTimeZone] as? TimeZone) ?? .current
        try c.encode(Event.schemaVersion, forKey: Key("v"))
        try c.encode(Timestamp.format(ts, timeZone: tz), forKey: Key("ts"))
        try c.encode(kind, forKey: Key("kind"))
        if let source { try c.encode(source, forKey: Key("src")) }
        for (k, v) in fields where !Event.reservedKeys.contains(k) {
            try c.encode(v, forKey: Key(k))
        }
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Key.self)
        let v = try c.decode(Int.self, forKey: Key("v"))
        guard v >= 1 else {
            throw DecodingError.dataCorruptedError(
                forKey: Key("v"), in: c, debugDescription: "bad schema version")
        }
        let tsString = try c.decode(String.self, forKey: Key("ts"))
        guard let date = Timestamp.parse(tsString) else {
            throw DecodingError.dataCorruptedError(
                forKey: Key("ts"), in: c, debugDescription: "bad timestamp")
        }
        ts = date
        kind = try c.decode(String.self, forKey: Key("kind"))
        source = try c.decodeIfPresent(String.self, forKey: Key("src"))
        var f: [String: JSONValue] = [:]
        for key in c.allKeys where !Event.reservedKeys.contains(key.stringValue) {
            f[key.stringValue] = try c.decode(JSONValue.self, forKey: key)
        }
        fields = f
    }

    public subscript(field: String) -> JSONValue? { fields[field] }
}

/// Shared JSON coders so every command and file uses the same formats.
public enum JSONCoding {
    public static func encoder(
        timeZone: TimeZone = .current, pretty: Bool = false, snakeCase: Bool = true
    ) -> JSONEncoder {
        let e = JSONEncoder()
        var formatting: JSONEncoder.OutputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        if pretty { formatting.insert(.prettyPrinted) }
        e.outputFormatting = formatting
        if snakeCase { e.keyEncodingStrategy = .convertToSnakeCase }
        e.userInfo[.hostwatchTimeZone] = timeZone
        e.dateEncodingStrategy = .custom { date, encoder in
            var c = encoder.singleValueContainer()
            let tz = (encoder.userInfo[.hostwatchTimeZone] as? TimeZone) ?? .current
            try c.encode(Timestamp.format(date, timeZone: tz))
        }
        return e
    }

    public static func decoder(snakeCase: Bool = true) -> JSONDecoder {
        let d = JSONDecoder()
        if snakeCase { d.keyDecodingStrategy = .convertFromSnakeCase }
        d.dateDecodingStrategy = .custom { decoder in
            let c = try decoder.singleValueContainer()
            let s = try c.decode(String.self)
            guard let date = Timestamp.parse(s) else {
                throw DecodingError.dataCorruptedError(in: c, debugDescription: "bad date")
            }
            return date
        }
        return d
    }

    public static func string<T: Encodable>(
        _ value: T, timeZone: TimeZone = .current, pretty: Bool = false
    ) -> String {
        guard let data = try? encoder(timeZone: timeZone, pretty: pretty).encode(value) else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }
}

public enum DurationParser {
    /// Parses "90s", "15m", "24h", "2d", "1w" or a bare number of seconds.
    public static func parse(_ text: String) -> TimeInterval? {
        let s = text.trimmingCharacters(in: .whitespaces).lowercased()
        guard !s.isEmpty else { return nil }
        let units: [Character: Double] = ["s": 1, "m": 60, "h": 3600, "d": 86400, "w": 604_800]
        var numberPart = s
        var multiplier = 1.0
        if let last = s.last, let m = units[last] {
            multiplier = m
            numberPart = String(s.dropLast())
        }
        guard let n = Double(numberPart), n >= 0, n.isFinite else { return nil }
        return n * multiplier
    }
}

public struct HostwatchPaths: Equatable, Sendable {
    public let logsDir: URL
    public let stateDir: URL

    public init(logsDir: URL, stateDir: URL) {
        self.logsDir = logsDir
        self.stateDir = stateDir
    }

    /// Resolution order: explicit override, then HOSTWATCH_HOME, then the standard macOS locations.
    public static func resolve(
        override: String? = nil, env: [String: String] = ProcessInfo.processInfo.environment,
        home: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> HostwatchPaths {
        if let root = override ?? env["HOSTWATCH_HOME"], !root.isEmpty {
            let r = URL(fileURLWithPath: (root as NSString).expandingTildeInPath, isDirectory: true)
            return HostwatchPaths(
                logsDir: r.appendingPathComponent("logs", isDirectory: true),
                stateDir: r.appendingPathComponent("state", isDirectory: true))
        }
        return HostwatchPaths(
            logsDir: home.appendingPathComponent("Library/Logs/hostwatch", isDirectory: true),
            stateDir: home.appendingPathComponent("Library/Application Support/hostwatch", isDirectory: true))
    }

    public var stateFile: URL { stateDir.appendingPathComponent("state.json") }
    public var pidFile: URL { stateDir.appendingPathComponent("hostwatch.pid") }
    public var lockFile: URL { stateDir.appendingPathComponent("hostwatch.lock") }
    public var daemonOutFile: URL { stateDir.appendingPathComponent("daemon.out") }
    /// Created by stop; the recorder polls for it, so stopping does not depend on signal delivery.
    public var stopRequestFile: URL { stateDir.appendingPathComponent("stop.request") }
    public var snapshotsDir: URL { logsDir.appendingPathComponent("snapshots", isDirectory: true) }

    public func createDirectories() throws {
        try FileManager.default.createDirectory(at: logsDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)
    }
}
