import Foundation

public enum Redactor {
    private static let patterns: [(NSRegularExpression, String)] = {
        let specs: [(String, String)] = [
            (#"\b(?:[0-9a-fA-F]{2}:){5}[0-9a-fA-F]{2}\b"#, "xx:xx:xx:xx:xx:xx"),
            (#"\b(?:\d{1,3}\.){3}\d{1,3}\b"#, "x.x.x.x"),
            (#"(?:[0-9a-fA-F]{1,4}:){1,7}:(?:[0-9a-fA-F]{1,4}(?::[0-9a-fA-F]{1,4}){0,6})?(?:%[A-Za-z0-9]+)?"#, "x::x"),
            (#"\b(?:[0-9a-fA-F]{1,4}:){3,7}[0-9a-fA-F]{1,4}\b"#, "x:x:x:x"),
            (#"/Users/[^/\s"]+"#, "/Users/<user>"),
            (#"\b[A-Za-z0-9-]+\.local\b"#, "<host>.local"),
        ]
        var out: [(NSRegularExpression, String)] = []
        for (pattern, replacement) in specs {
            if let re = try? NSRegularExpression(pattern: pattern) { out.append((re, replacement)) }
        }
        return out
    }()

    /// Masks IP addresses, MAC addresses, home paths and .local hostnames.
    public static func redact(_ text: String) -> String {
        var s = text
        for (re, replacement) in patterns {
            s = re.stringByReplacingMatches(
                in: s, range: NSRange(s.startIndex..., in: s),
                withTemplate: NSRegularExpression.escapedTemplate(for: replacement))
        }
        return s
    }
}

public struct ExportResult: Codable, Equatable, Sendable {
    public var path: String
    public var events: Int
    public var bytes: Int
    public var redacted: Bool
    public var since: Date
}

public enum ExportError: Error, Equatable {
    case noEvents
    case tarFailed(String)
}

public enum LogExporter {
    /// Bundles events, a summary and a manifest into a tar.gz.
    public static func export(
        paths: HostwatchPaths, since: Date, out: URL, redact: Bool = true, now: Date = Date()
    ) throws -> ExportResult {
        let read = JSONLReader.read(dir: paths.logsDir, since: since)
        guard !read.events.isEmpty else { throw ExportError.noEvents }
        let fm = FileManager.default
        let staging = fm.temporaryDirectory.appendingPathComponent("hostwatch-export-\(UUID().uuidString)")
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: staging) }

        let encoder = JSONCoding.encoder(snakeCase: false)
        var body = Data()
        for e in read.events {
            guard var line = try? encoder.encode(e) else { continue }
            if redact { line = Data(Redactor.redact(String(decoding: line, as: UTF8.self)).utf8) }
            body.append(line)
            body.append(0x0A)
        }
        try body.write(to: staging.appendingPathComponent("events.jsonl"))

        let summary = SummaryBuilder.build(events: read.events, corruptLines: read.corruptLines)
        var summaryText = JSONCoding.string(summary, pretty: true)
        if redact { summaryText = Redactor.redact(summaryText) }
        try summaryText.write(to: staging.appendingPathComponent("summary.json"), atomically: true, encoding: .utf8)
        let manifest: [String: JSONValue] = [
            "tool": "hostwatch", "version": .string(HostwatchInfo.version), "events": .int(read.events.count),
            "redacted": .bool(redact), "since": .string(Timestamp.format(since)), "created": .string(Timestamp.format(now)),
        ]
        try JSONCoding.string(manifest, pretty: true).write(
            to: staging.appendingPathComponent("MANIFEST.json"), atomically: true, encoding: .utf8)

        try fm.createDirectory(at: out.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? fm.removeItem(at: out)
        let tar = Process()
        tar.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        tar.arguments = ["-czf", out.path, "-C", staging.path, "."]
        let err = Pipe()
        tar.standardError = err
        try tar.run()
        tar.waitUntilExit()
        guard tar.terminationStatus == 0 else {
            throw ExportError.tarFailed(String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self))
        }
        let size = ((try? fm.attributesOfItem(atPath: out.path)[.size]) as? NSNumber)?.intValue ?? 0
        return ExportResult(path: out.path, events: read.events.count, bytes: size, redacted: redact, since: since)
    }
}
