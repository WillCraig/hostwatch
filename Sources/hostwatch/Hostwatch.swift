import ArgumentParser
import Foundation
import HostwatchCore

/// Exit codes are part of the CLI contract (see AGENTS.md).
enum Exit {
    static let ok: Int32 = 0
    static let failure: Int32 = 1
    static let usage: Int32 = 64
    static let alreadyRunning: Int32 = 3
    static let notRunning: Int32 = 4
    static let noData: Int32 = 5
}

struct ErrorBody: Codable {
    var code: String
    var message: String
}

struct ErrorEnvelope: Codable {
    var ok = false
    var error: ErrorBody
}

struct GlobalOptions: ParsableArguments {
    @Flag(name: .long, help: "Print stable machine-readable JSON.")
    var json = false

    @Option(name: .long, help: "Data root override (logs in <root>/logs, state in <root>/state). Also HOSTWATCH_HOME.")
    var home: String?

    var paths: HostwatchPaths { HostwatchPaths.resolve(override: home) }
}

enum Output {
    static func json<T: Encodable>(_ value: T) {
        print(JSONCoding.string(value))
    }

    static func fail(_ code: String, _ message: String, json: Bool, exit status: Int32 = Exit.failure) -> ExitCode {
        if json {
            Output.json(ErrorEnvelope(error: ErrorBody(code: code, message: message)))
        } else {
            FileHandle.standardError.write(Data("hostwatch: \(message)\n".utf8))
        }
        return ExitCode(status)
    }

    static func fail(_ e: ControlError, json: Bool) -> ExitCode {
        let status: Int32
        switch e {
        case .alreadyRunning: status = Exit.alreadyRunning
        case .notRunning: status = Exit.notRunning
        default: status = Exit.failure
        }
        return fail(e.code, e.message, json: json, exit: status)
    }

    static func duration(_ s: Double) -> String {
        let t = Int(s.rounded())
        if t >= 86400 { return "\(t / 86400)d \((t % 86400) / 3600)h" }
        if t >= 3600 { return "\(t / 3600)h \((t % 3600) / 60)m" }
        if t >= 60 { return "\(t / 60)m \(t % 60)s" }
        return "\(t)s"
    }

    static func statusText(_ s: StatusReport) -> String {
        guard s.running else {
            var t = "stopped"
            if s.stale { t += " (stale state: the recorder exited without a clean stop)" }
            if let d = s.lastDropAt { t += "\nlast drop: \(Timestamp.format(d))" }
            return t + "\nlogs: \(s.logDir)"
        }
        var lines = ["running (pid \(s.pid.map(String.init) ?? "?"), up \(duration(s.uptimeSeconds ?? 0)), every \(Int(s.interval ?? 0))s)"]
        if let r = s.lastProbeRound {
            lines.append("last probes: \(r.classification) (\(r.okCount) ok, \(r.failCount) failed)")
        }
        if s.outage.active {
            lines.append(
                "OUTAGE: \(s.outage.kind ?? "unknown") for \(duration(s.outage.durationSeconds ?? 0)); preceded by \(s.outage.causes.joined(separator: ", "))"
            )
        } else {
            lines.append("outage: none")
        }
        lines.append("drops today: \(s.todayDrops)")
        lines.append("logs: \(s.logDir)")
        return lines.joined(separator: "\n")
    }
}

func parseSince(_ text: String) throws -> Date {
    guard let seconds = DurationParser.parse(text), seconds > 0 else {
        throw ValidationError("invalid duration '\(text)'; use forms like 90s, 30m, 24h, 2d, 1w")
    }
    return Date().addingTimeInterval(-seconds)
}

struct Hostwatch: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "hostwatch",
        abstract: "Record why this Mac drops its connection.",
        discussion: """
            Exit codes: 0 ok, 1 error, 3 already running (start), 4 not running (stop, status), \
            5 no data (summary, export), 64 usage error.
            Every subcommand accepts --json for stable machine-readable output.
            """,
        version: HostwatchInfo.version,
        subcommands: [Start.self, Stop.self, Status.self, Summary.self, Tail.self, Snapshot.self, Collectors.self, Export.self, Run.self]
    )
}
