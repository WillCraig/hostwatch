import Foundation

public struct JSONLReadResult: Equatable, Sendable {
    public var events: [Event]
    public var corruptLines: Int
    public var totalLines: Int
    public init(events: [Event] = [], corruptLines: Int = 0, totalLines: Int = 0) {
        self.events = events
        self.corruptLines = corruptLines
        self.totalLines = totalLines
    }
}

/// Tolerant JSONL reader: corrupt or truncated lines are counted and skipped, never fatal.
public enum JSONLReader {
    public static let activeName = "events.jsonl"

    public static func parse(_ data: Data) -> JSONLReadResult {
        var result = JSONLReadResult()
        let decoder = JSONCoding.decoder(snakeCase: false)
        for slice in data.split(separator: 0x0A, omittingEmptySubsequences: true) {
            result.totalLines += 1
            let line = Data(slice)
            if let event = try? decoder.decode(Event.self, from: line) {
                result.events.append(event)
            } else {
                result.corruptLines += 1
            }
        }
        return result
    }

    /// Log files in write order: rotated files (oldest first) and then the active file.
    public static func logFiles(in dir: URL) -> [URL] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        return
            names
            .filter { $0.hasPrefix("events") && $0.hasSuffix(".jsonl") }
            .sorted()
            .map { dir.appendingPathComponent($0) }
    }

    public static func read(dir: URL, since: Date? = nil, until: Date? = nil) -> JSONLReadResult {
        var all = JSONLReadResult()
        for file in logFiles(in: dir) {
            if let since,
                let mtime = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
                mtime < since
            {
                continue
            }
            guard let data = try? Data(contentsOf: file) else { continue }
            let r = parse(data)
            all.events += r.events
            all.corruptLines += r.corruptLines
            all.totalLines += r.totalLines
        }
        if let since { all.events = all.events.filter { $0.ts >= since } }
        if let until { all.events = all.events.filter { $0.ts <= until } }
        all.events = sortedStable(all.events)
        return all
    }

    public static func sortedStable(_ events: [Event]) -> [Event] {
        events.enumerated()
            .sorted { a, b in a.element.ts != b.element.ts ? a.element.ts < b.element.ts : a.offset < b.offset }
            .map(\.element)
    }

    /// The newest `count` events, reading as few files as necessary.
    public static func readLast(dir: URL, count: Int) -> [Event] {
        var collected: [Event] = []
        for file in logFiles(in: dir).reversed() {
            guard let data = try? Data(contentsOf: file) else { continue }
            collected = parse(data).events + collected
            if collected.count >= count { break }
        }
        // Newest by position in the log, not by timestamp: records are appended in the order they happened, and a
        // record can carry an earlier timestamp than one written before it (events reported late by the OS).
        return Array(collected.suffix(max(0, count)))
    }
}

public protocol EventWriter: Sendable {
    func append(_ event: Event)
}

/// Collects events in memory. Handy for tests and dry runs.
public final class MemoryEventWriter: EventWriter, @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [Event] = []
    public init() {}
    public func append(_ event: Event) { lock.withLock { stored.append(event) } }
    public var events: [Event] { lock.withLock { stored } }
}

/// Appends JSONL to events.jsonl, rotating at maxFileBytes and pruning rotated files beyond maxTotalBytes.
public final class JSONLWriter: EventWriter, @unchecked Sendable {
    public struct Limits: Equatable, Sendable {
        public var maxFileBytes: Int
        public var maxTotalBytes: Int
        public init(maxFileBytes: Int = 4 * 1024 * 1024, maxTotalBytes: Int = 40 * 1024 * 1024) {
            self.maxFileBytes = maxFileBytes
            self.maxTotalBytes = maxTotalBytes
        }
    }

    public let dir: URL
    public let limits: Limits
    private let lock = NSLock()
    private let encoder: JSONEncoder
    private var handle: FileHandle?
    private var size = 0
    private var failures = 0
    private var rotations = 0

    public init(dir: URL, limits: Limits = Limits(), timeZone: TimeZone = .current) {
        self.dir = dir
        self.limits = limits
        self.encoder = JSONCoding.encoder(timeZone: timeZone, snakeCase: false)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        lock.withLock { openActive() }
    }

    deinit { try? handle?.close() }

    public var writeFailures: Int { lock.withLock { failures } }
    public var rotationCount: Int { lock.withLock { rotations } }
    public var activeURL: URL { dir.appendingPathComponent(JSONLReader.activeName) }

    public func append(_ event: Event) {
        guard var line = try? encoder.encode(event) else {
            lock.withLock { failures += 1 }
            return
        }
        line.append(0x0A)
        lock.withLock {
            if handle == nil { openActive() }
            if size > 0 && size + line.count > limits.maxFileBytes { rotate() }
            do {
                try handle?.write(contentsOf: line)
                size += line.count
            } catch {
                failures += 1
            }
        }
    }

    private func openActive() {
        let fm = FileManager.default
        if !fm.fileExists(atPath: activeURL.path) {
            fm.createFile(atPath: activeURL.path, contents: nil)
        }
        handle = try? FileHandle(forWritingTo: activeURL)
        if let handle {
            size = Int((try? handle.seekToEnd()) ?? 0)
        } else {
            size = 0
        }
    }

    private func rotate() {
        try? handle?.close()
        handle = nil
        let fm = FileManager.default
        var stamp = Int(Date().timeIntervalSince1970 * 1000)
        var target = dir.appendingPathComponent(String(format: "events-%013d.jsonl", stamp))
        while fm.fileExists(atPath: target.path) {
            stamp += 1
            target = dir.appendingPathComponent(String(format: "events-%013d.jsonl", stamp))
        }
        try? fm.moveItem(at: activeURL, to: target)
        rotations += 1
        prune()
        openActive()
    }

    private func prune() {
        let fm = FileManager.default
        let files = JSONLReader.logFiles(in: dir).filter { $0.lastPathComponent != JSONLReader.activeName }
        func fileSize(_ u: URL) -> Int {
            ((try? fm.attributesOfItem(atPath: u.path)[.size]) as? NSNumber)?.intValue ?? 0
        }
        var total = fileSize(activeURL) + files.reduce(0) { $0 + fileSize($1) }
        for file in files where total > limits.maxTotalBytes {
            total -= fileSize(file)
            try? fm.removeItem(at: file)
        }
    }
}
