import Foundation

public enum CollectorMode: String, Codable, Sendable {
    case periodic, event, both
}

public struct CollectorAvailability: Codable, Equatable, Sendable {
    public var available: Bool
    public var note: String?
    public init(available: Bool, note: String? = nil) {
        self.available = available
        self.note = note
    }
}

public struct CollectorInfo: Codable, Equatable, Sendable {
    public var id: String
    public var summary: String
    public var mode: CollectorMode
    public var available: Bool
    public var note: String?
}

/// Receives events from collectors.
public struct EventSink: Sendable {
    private let handler: @Sendable (Event) -> Void
    private let now: Now

    public init(now: @escaping Now = { Date() }, handler: @escaping @Sendable (Event) -> Void) {
        self.now = now
        self.handler = handler
    }

    public func emit(
        _ kind: String, source: String, at: Date? = nil, _ fields: [String: JSONValue] = [:]
    ) {
        handler(Event(ts: at ?? now(), kind: kind, source: source, fields: fields))
    }
}

/// A source of log events. This is the seam where new collectors plug in.
public protocol Collector: Sendable {
    var id: String { get }
    var summary: String { get }
    var mode: CollectorMode { get }
    func availability() async -> CollectorAvailability
    /// Begin any event-driven observation. Called once when recording starts.
    func start(sink: EventSink) async
    /// Take one periodic sample. Called every interval.
    func sample(sink: EventSink) async
    /// Capture extra context once (for example when an outage starts, or on demand).
    func snapshot(sink: EventSink, reason: String) async
    /// Stop observing. Called once when recording ends.
    func stop() async
}

extension Collector {
    public func availability() async -> CollectorAvailability { CollectorAvailability(available: true) }
    public func start(sink: EventSink) async {}
    public func sample(sink: EventSink) async {}
    public func snapshot(sink: EventSink, reason: String) async {}
    public func stop() async {}

    public func info() async -> CollectorInfo {
        let a = await availability()
        return CollectorInfo(id: id, summary: summary, mode: mode, available: a.available, note: a.note)
    }
}

/// Thread-safe event accumulator used by one-off captures.
public final class EventBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [Event] = []
    public init() {}
    public func add(_ e: Event) { lock.withLock { stored.append(e) } }
    public var events: [Event] { lock.withLock { stored } }
}

/// Runs one-off captures over a collector set.
public enum Capture {
    public static func run(collectors: [Collector], reason: String, now: @escaping Now = { Date() }) async -> [Event] {
        let box = EventBox()
        let sink = EventSink(now: now) { box.add($0) }
        for c in collectors {
            await c.sample(sink: sink)
            await c.snapshot(sink: sink, reason: reason)
        }
        return JSONLReader.sortedStable(box.events)
    }
}
