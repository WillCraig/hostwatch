import Foundation

public struct CommandResult: Equatable, Sendable {
    public var status: Int32
    public var stdout: String
    public var stderr: String
    public var timedOut: Bool
    public var durationMs: Double
    public var ok: Bool { status == 0 && !timedOut }

    public init(status: Int32, stdout: String = "", stderr: String = "", timedOut: Bool = false, durationMs: Double = 0) {
        self.status = status
        self.stdout = stdout
        self.stderr = stderr
        self.timedOut = timedOut
        self.durationMs = durationMs
    }
}

/// Runs read-only system commands. Tests inject a fake so CI never touches the real system.
public protocol CommandRunner: Sendable {
    func run(_ path: String, _ args: [String], timeout: TimeInterval) async -> CommandResult
}

/// Scripted runner for tests: matches on "path arg arg" prefixes.
public final class FakeCommandRunner: CommandRunner, @unchecked Sendable {
    private let lock = NSLock()
    private var responses: [(prefix: String, result: CommandResult)]
    private var log: [String] = []

    public init(_ responses: [String: CommandResult] = [:]) {
        self.responses = responses.map { ($0.key, $0.value) }.sorted { $0.0.count > $1.0.count }
    }

    public func set(_ prefix: String, _ result: CommandResult) {
        lock.withLock {
            responses.removeAll { $0.prefix == prefix }
            responses.append((prefix, result))
            responses.sort { $0.prefix.count > $1.prefix.count }
        }
    }

    public var calls: [String] { lock.withLock { log } }

    public func run(_ path: String, _ args: [String], timeout: TimeInterval) async -> CommandResult {
        let line = ([path] + args).joined(separator: " ")
        return lock.withLock {
            log.append(line)
            for r in responses where line.hasPrefix(r.prefix) { return r.result }
            return CommandResult(status: 127, stderr: "no fake response for: \(line)")
        }
    }
}
