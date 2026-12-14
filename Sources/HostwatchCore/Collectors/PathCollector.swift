import Foundation

public struct PathSnapshot: Equatable, Sendable {
    public var status: String
    public var interfaces: [String]
    public var primary: String?
    public var primaryName: String?
    public var expensive: Bool
    public var constrained: Bool
    public var ipv4: Bool
    public var ipv6: Bool
    public var dns: Bool

    public init(
        status: String, interfaces: [String] = [], primary: String? = nil, primaryName: String? = nil,
        expensive: Bool = false, constrained: Bool = false, ipv4: Bool = true, ipv6: Bool = true, dns: Bool = true
    ) {
        self.status = status
        self.interfaces = interfaces
        self.primary = primary
        self.primaryName = primaryName
        self.expensive = expensive
        self.constrained = constrained
        self.ipv4 = ipv4
        self.ipv6 = ipv6
        self.dns = dns
    }
}

public protocol PathSource: Sendable {
    func updates() -> AsyncStream<PathSnapshot>
}

/// Replays scripted path snapshots, then finishes.
public struct FakePathSource: PathSource {
    public var snapshots: [PathSnapshot]
    public init(_ snapshots: [PathSnapshot]) { self.snapshots = snapshots }
    public func updates() -> AsyncStream<PathSnapshot> {
        AsyncStream { c in
            for s in snapshots { c.yield(s) }
            c.finish()
        }
    }
}

/// Network path changes (event driven).
public final class PathCollector: Collector, @unchecked Sendable {
    public let id = "path"
    public let summary = "Network path changes: status, interface types, expensive/constrained, primary interface"
    public let mode = CollectorMode.event
    private let source: PathSource
    private let lock = NSLock()
    private var task: Task<Void, Never>?
    private var last: PathSnapshot?

    public init(source: PathSource) { self.source = source }

    public func start(sink: EventSink) async {
        let stream = source.updates()
        let t = Task { [self] in
            for await snap in stream { handle(snap, sink: sink, reason: nil) }
        }
        lock.withLock { task = t }
    }

    /// Waits until a finite source (a fake) has been fully consumed.
    public func finished() async {
        let t = lock.withLock { task }
        await t?.value
    }

    public func stop() async {
        let t = lock.withLock { () -> Task<Void, Never>? in
            let t = task
            task = nil
            return t
        }
        t?.cancel()
    }

    public func snapshot(sink: EventSink, reason: String) async {
        let first = await withTaskGroup(of: PathSnapshot?.self) { group -> PathSnapshot? in
            let stream = source.updates()
            group.addTask {
                for await s in stream { return s }
                return nil
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                return nil
            }
            let r = await group.next() ?? nil
            group.cancelAll()
            return r
        }
        if let first { emit(first, changes: ["snapshot"], sink: sink) }
    }

    func handle(_ snap: PathSnapshot, sink: EventSink, reason: String?) {
        let changes: [String] = lock.withLock {
            defer { last = snap }
            guard let prev = last else { return ["initial"] }
            var c: [String] = []
            if prev.status != snap.status { c.append("status") }
            if prev.interfaces != snap.interfaces { c.append("interfaces") }
            if prev.primary != snap.primary || prev.primaryName != snap.primaryName { c.append("primary") }
            if prev.expensive != snap.expensive || prev.constrained != snap.constrained { c.append("cost") }
            return c
        }
        if !changes.isEmpty { emit(snap, changes: changes, sink: sink) }
    }

    private func emit(_ s: PathSnapshot, changes: [String], sink: EventSink) {
        sink.emit(
            "path", source: id,
            [
                "status": .string(s.status),
                "interfaces": .array(s.interfaces.map { .string($0) }),
                "primary": .optional(s.primary),
                "primary_name": .optional(s.primaryName),
                "expensive": .bool(s.expensive),
                "constrained": .bool(s.constrained),
                "ipv4": .bool(s.ipv4),
                "ipv6": .bool(s.ipv6),
                "dns": .bool(s.dns),
                "change": .array(changes.map { .string($0) }),
            ])
    }
}
