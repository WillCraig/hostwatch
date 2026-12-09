import ArgumentParser
import Darwin
import Foundation
import HostwatchCore

final class ResultBox<T>: @unchecked Sendable {
    var value: T?
}

/// Runs async work to completion from synchronous command code.
func blocking<T: Sendable>(_ operation: @escaping @Sendable () async -> T) -> T {
    let box = ResultBox<T>()
    let done = DispatchSemaphore(value: 0)
    Task.detached {
        box.value = await operation()
        done.signal()
    }
    done.wait()
    return box.value!
}

var executableURL: URL {
    Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
}

struct Start: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Start the background recorder (exit 3 if one is already running).")
    @OptionGroup var g: GlobalOptions
    @Option(name: .long, help: "Seconds between probe rounds.") var interval: Double = 15
    @Option(name: .long, help: "Collector set: live or fake (fake is for tests).") var collectors = "live"
    @Option(name: .long, help: "Consecutive failing rounds before an outage is declared.") var failThreshold = 2
    @Option(name: .long, help: "Rotate the active log at this size in MB.") var maxFileMB = 4
    @Option(name: .long, help: "Delete the oldest rotated logs beyond this total size in MB.") var maxTotalMB = 40

    func validate() throws {
        guard interval >= 0.05 else { throw ValidationError("--interval must be at least 0.05 seconds") }
        guard failThreshold >= 1 else { throw ValidationError("--fail-threshold must be at least 1") }
        guard ["live", "fake"].contains(collectors) else { throw ValidationError("--collectors must be live or fake") }
    }

    func run() throws {
        var options = StartOptions()
        options.interval = interval
        options.collectors = collectors
        options.failThreshold = failThreshold
        options.maxFileMB = maxFileMB
        options.maxTotalMB = maxTotalMB
        do {
            let status = try RecorderControl.start(executable: executableURL, paths: g.paths, options: options, homeOverride: g.home)
            if g.json { Output.json(status) } else { print(Output.statusText(status)) }
        } catch let e as ControlError {
            throw Output.fail(e, json: g.json)
        }
    }
}

struct Stop: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Stop the background recorder (exit 4 if none is running).")
    @OptionGroup var g: GlobalOptions

    func run() throws {
        do {
            let outcome = try RecorderControl.stop(paths: g.paths)
            if g.json {
                Output.json(outcome)
            } else {
                print("stopped recorder (pid \(outcome.pid))\(outcome.forced ? " with SIGKILL" : "")")
            }
        } catch let e as ControlError {
            throw Output.fail(e, json: g.json)
        }
    }
}

struct Status: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Show recorder status (exit 0 running, 4 stopped).")
    @OptionGroup var g: GlobalOptions

    func run() throws {
        let status = StatusReport.current(paths: g.paths)
        if g.json { Output.json(status) } else { print(Output.statusText(status)) }
        if !status.running { throw ExitCode(Exit.notRunning) }
    }
}

struct Summary: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Outage report: drops, durations, what preceded each, uptime (exit 5 if no data).")
    @OptionGroup var g: GlobalOptions
    @Option(name: .long, help: "Window, for example 90s, 30m, 24h, 2d, 1w.") var since = "24h"

    func run() throws {
        let from = try parseSince(since)
        let read = JSONLReader.read(dir: g.paths.logsDir, since: from)
        guard !read.events.isEmpty else {
            throw Output.fail(
                "no_data", "no log events in the last \(since) under \(g.paths.logsDir.path)", json: g.json, exit: Exit.noData)
        }
        let summary = SummaryBuilder.build(events: read.events, corruptLines: read.corruptLines)
        if g.json { Output.json(summary) } else { print(summary.renderText()) }
    }
}

struct Tail: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Print the newest log events; --follow keeps streaming.")
    @OptionGroup var g: GlobalOptions
    @Option(name: [.short, .customLong("lines")], help: "Number of events.") var n = 20
    @Flag(name: [.short, .long], help: "Keep printing new events.") var follow = false

    func run() throws {
        let dir = g.paths.logsDir
        let events = JSONLReader.readLast(dir: dir, count: n)
        if events.isEmpty && !follow {
            throw Output.fail("no_data", "no log events under \(dir.path)", json: g.json, exit: Exit.noData)
        }
        let encoder = JSONCoding.encoder(snakeCase: false)
        func emit(_ e: Event) {
            if g.json, let d = try? encoder.encode(e) {
                print(String(decoding: d, as: UTF8.self))
            } else if !g.json {
                print(EventFormatter.line(e))
            }
        }
        events.forEach(emit)
        guard follow else { return }
        fflush(stdout)
        let active = dir.appendingPathComponent(JSONLReader.activeName)
        func size() -> Int { ((try? FileManager.default.attributesOfItem(atPath: active.path)[.size]) as? NSNumber)?.intValue ?? 0 }
        var offset = size()
        while true {
            Thread.sleep(forTimeInterval: 0.5)
            let current = size()
            if current < offset { offset = 0 }
            guard current > offset, let handle = try? FileHandle(forReadingFrom: active) else { continue }
            defer { try? handle.close() }
            try? handle.seek(toOffset: UInt64(offset))
            guard let data = try? handle.read(upToCount: current - offset), let lastNewline = data.lastIndex(of: 0x0A) else { continue }
            offset += lastNewline + 1
            JSONLReader.parse(data.prefix(lastNewline + 1)).events.forEach(emit)
            fflush(stdout)
        }
    }
}

struct SnapshotOutput: Encodable {
    var capturedAt: Date
    var savedTo: String?
    var events: [Event]
    enum CodingKeys: String, CodingKey {
        case capturedAt = "captured_at"
        case savedTo = "saved_to"
        case events
    }
}

struct Snapshot: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Capture full context right now (one sample from every collector plus network context).")
    @OptionGroup var g: GlobalOptions
    @Option(name: .long, help: "Collector set: live or fake.") var collectors = "live"
    @Flag(name: .long, inversion: .prefixedNo, help: "Save the capture under <logs>/snapshots.") var save = true

    func run() throws {
        guard let set = CollectorSets.named(collectors) else {
            throw Output.fail("bad_collectors", "unknown collector set '\(collectors)'", json: g.json, exit: Exit.usage)
        }
        let events = blocking { await Capture.run(collectors: set, reason: "manual") }
        let now = Date()
        var savedTo: String?
        let encoder = JSONCoding.encoder(snakeCase: false)
        if save {
            let dir = g.paths.snapshotsDir
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let stamp = Timestamp.format(now).replacingOccurrences(of: ":", with: "-")
            let file = dir.appendingPathComponent("snapshot-\(stamp).json")
            if let data = try? encoder.encode(SnapshotOutput(capturedAt: now, savedTo: nil, events: events)) {
                try? data.write(to: file)
                savedTo = file.path
            }
            let old = ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).filter { $0.hasPrefix("snapshot-") }.sorted()
            for name in old.dropLast(20) { try? FileManager.default.removeItem(at: dir.appendingPathComponent(name)) }
        }
        if g.json {
            let data = try encoder.encode(SnapshotOutput(capturedAt: now, savedTo: savedTo, events: events))
            print(String(decoding: data, as: UTF8.self))
        } else {
            print("captured \(events.count) events at \(Timestamp.format(now))")
            events.forEach { print("  " + EventFormatter.line($0)) }
            if let savedTo { print("saved: \(savedTo)") }
        }
    }
}

struct Collectors: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Inspect collectors.", subcommands: [List.self], defaultSubcommand: List.self)

    struct List: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "List collectors, their mode and whether they are available here.")
        @OptionGroup var g: GlobalOptions
        @Option(name: .long, help: "Collector set: live or fake.") var set = "live"

        struct Output: Encodable { var collectors: [CollectorInfo] }

        func run() throws {
            guard let collectors = CollectorSets.named(set) else {
                throw hostwatchFail("bad_collectors", "unknown collector set '\(set)'", json: g.json, exit: Exit.usage)
            }
            let infos = blocking { () async -> [CollectorInfo] in
                var all: [CollectorInfo] = []
                for c in collectors { all.append(await c.info()) }
                return all
            }
            if g.json {
                print(JSONCoding.string(Output(collectors: infos)))
            } else {
                for i in infos {
                    print(
                        "\(i.id.padding(toLength: 10, withPad: " ", startingAt: 0)) \(i.mode.rawValue.padding(toLength: 9, withPad: " ", startingAt: 0)) \(i.available ? "available  " : "unavailable") \(i.summary)"
                    )
                    if let n = i.note { print("           note: \(n)") }
                }
            }
        }
    }
}

func hostwatchFail(_ code: String, _ message: String, json: Bool, exit status: Int32) -> ExitCode {
    Output.fail(code, message, json: json, exit: status)
}

struct Export: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Bundle logs, a summary and a manifest into a tar.gz for sharing.")
    @OptionGroup var g: GlobalOptions
    @Option(name: .long, help: "Window, for example 24h.") var since = "24h"
    @Option(name: .long, help: "Output .tar.gz path.") var out: String
    @Flag(name: .long, inversion: .prefixedNo, help: "Mask IP and MAC addresses, home paths and .local hostnames.") var redact = true

    func run() throws {
        let from = try parseSince(since)
        let url = URL(fileURLWithPath: (out as NSString).expandingTildeInPath)
        do {
            let result = try LogExporter.export(paths: g.paths, since: from, out: url, redact: redact)
            if g.json {
                Output.json(result)
            } else {
                print("wrote \(result.path): \(result.events) events, \(result.bytes) bytes, redacted=\(result.redacted)")
            }
        } catch ExportError.noEvents {
            throw Output.fail("no_data", "no log events in the last \(since)", json: g.json, exit: Exit.noData)
        } catch ExportError.tarFailed(let m) {
            throw Output.fail("export_failed", "tar failed: \(m)", json: g.json)
        }
    }
}

/// The foreground recorder. `start` launches this detached; run it directly to watch in a terminal.
struct Run: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Run the recorder in the foreground (used by start).", shouldDisplay: false)
    @OptionGroup var g: GlobalOptions
    @Option(name: .long) var interval: Double = 15
    @Option(name: .long) var collectors = "live"
    @Option(name: .long) var failThreshold = 2
    @Option(name: .long) var maxFileMB = 4
    @Option(name: .long) var maxTotalMB = 40

    func run() throws {
        try runRecorder()
    }

    /// Must be called on the main thread: it blocks in the main run loop.
    func runRecorder() throws {
        let paths = g.paths
        try paths.createDirectories()
        guard let lock = RecorderLock.acquire(at: paths.lockFile) else {
            throw Output.fail("already_running", "recorder is already running", json: g.json, exit: Exit.alreadyRunning)
        }
        guard let set = CollectorSets.named(collectors) else {
            throw Output.fail("bad_collectors", "unknown collector set '\(collectors)'", json: g.json, exit: Exit.usage)
        }
        try "\(getpid())\n".write(to: paths.pidFile, atomically: true, encoding: .utf8)
        let limits = JSONLWriter.Limits(maxFileBytes: maxFileMB * 1024 * 1024, maxTotalBytes: maxTotalMB * 1024 * 1024)
        let recorder = Recorder(
            collectors: set, writer: JSONLWriter(dir: paths.logsDir, limits: limits), stateStore: StateStore(url: paths.stateFile),
            logDir: paths.logsDir, config: RecorderConfig(interval: interval, failThreshold: failThreshold))
        var sources: [DispatchSourceSignal] = []
        for sig in [SIGTERM, SIGINT] {
            signal(sig, SIG_IGN)
            let s = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            s.setEventHandler { recorder.requestStop() }
            s.resume()
            sources.append(s)
        }
        signal(SIGHUP, SIG_IGN)
        Task {
            await recorder.run()
            try? FileManager.default.removeItem(at: paths.pidFile)
            lock.release()
            Darwin.exit(0)
        }
        // NSWorkspace sleep/wake notifications need the main run loop. The timer keeps the loop alive.
        let keepAlive = Timer.scheduledTimer(withTimeInterval: 3600, repeats: true) { _ in }
        RunLoop.main.run()
        _ = (sources, keepAlive)
    }
}
