import Darwin
import Foundation

public enum ControlError: Error, Equatable, Sendable {
    case alreadyRunning(pid: Int32?)
    case notRunning
    case spawnFailed(String)
    case startFailed(String)
    case stopFailed(String)

    public var code: String {
        switch self {
        case .alreadyRunning: return "already_running"
        case .notRunning: return "not_running"
        case .spawnFailed: return "spawn_failed"
        case .startFailed: return "start_failed"
        case .stopFailed: return "stop_failed"
        }
    }

    public var message: String {
        switch self {
        case .alreadyRunning(let pid): return "recorder is already running" + (pid.map { " (pid \($0))" } ?? "")
        case .notRunning: return "recorder is not running"
        case .spawnFailed(let m), .startFailed(let m), .stopFailed(let m): return m
        }
    }
}

public struct StartOptions: Equatable, Sendable {
    public var interval: Double = 15
    public var collectors: String = "live"
    public var failThreshold: Int = 2
    public var maxFileMB: Int = 4
    public var maxTotalMB: Int = 40
    public init() {}

    public func arguments(home: String?) -> [String] {
        var a = [
            "run", "--interval", String(interval), "--collectors", collectors, "--fail-threshold", String(failThreshold),
            "--max-file-mb", String(maxFileMB), "--max-total-mb", String(maxTotalMB),
        ]
        if let home { a += ["--home", home] }
        return a
    }
}

public struct StopOutcome: Codable, Equatable, Sendable {
    public var stopped: Bool
    public var pid: Int32
    public var forced: Bool
    public var waitedSeconds: Double
}

/// Starts and stops the one recorder. Shared by the CLI and the menu bar app.
public enum RecorderControl {
    public static func isRunning(paths: HostwatchPaths) -> Bool { RecorderLock.isHeld(at: paths.lockFile) }

    public static func recordedPID(paths: HostwatchPaths) -> Int32? {
        if let s = try? String(contentsOf: paths.pidFile, encoding: .utf8),
            let pid = Int32(s.trimmingCharacters(in: .whitespacesAndNewlines))
        {
            return pid
        }
        return StateStore(url: paths.stateFile).read()?.pid
    }

    /// Spawns the recorder detached (new session, output to daemon.out) and waits until it reports running.
    public static func start(
        executable: URL, paths: HostwatchPaths, options: StartOptions = StartOptions(), homeOverride: String? = nil,
        wait: TimeInterval = 10
    ) throws -> StatusReport {
        if isRunning(paths: paths) { throw ControlError.alreadyRunning(pid: recordedPID(paths: paths)) }
        try paths.createDirectories()
        let begun = Date()
        try spawnDetached(executable: executable, arguments: options.arguments(home: homeOverride), output: paths.daemonOutFile)
        let deadline = Date().addingTimeInterval(wait)
        while Date() < deadline {
            let status = StatusReport.current(paths: paths)
            if status.running, let started = status.startedAt, started >= begun.addingTimeInterval(-1), status.pid != nil {
                return status
            }
            usleep(100_000)
        }
        let tail = (try? String(contentsOf: paths.daemonOutFile, encoding: .utf8)).map { String($0.suffix(400)) } ?? ""
        throw ControlError.startFailed(
            "recorder did not report running within \(Int(wait))s. \(tail)".trimmingCharacters(in: .whitespacesAndNewlines))
    }

    public static func stop(paths: HostwatchPaths, timeout: TimeInterval = 10) throws -> StopOutcome {
        guard isRunning(paths: paths), let pid = recordedPID(paths: paths) else { throw ControlError.notRunning }
        let begun = Date()
        try? Data().write(to: paths.stopRequestFile)
        kill(pid, SIGTERM)
        var forced = false
        while isRunning(paths: paths) {
            if Date().timeIntervalSince(begun) > timeout {
                if forced { throw ControlError.stopFailed("recorder (pid \(pid)) did not exit after SIGKILL") }
                kill(pid, SIGKILL)
                forced = true
            }
            usleep(100_000)
        }
        if forced, var st = StateStore(url: paths.stateFile).read() {
            st.running = false
            st.stoppedAt = Date()
            try? StateStore(url: paths.stateFile).write(st)
        }
        try? FileManager.default.removeItem(at: paths.stopRequestFile)
        return StopOutcome(stopped: true, pid: pid, forced: forced, waitedSeconds: SummaryBuilder.round(Date().timeIntervalSince(begun)))
    }

    /// Spawns via /bin/sh so the recorder is re-parented to launchd and never becomes our zombie.
    static func spawnDetached(executable: URL, arguments: [String], output: URL) throws {
        var attr: posix_spawnattr_t?
        posix_spawnattr_init(&attr)
        defer { posix_spawnattr_destroy(&attr) }
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETSID))
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_addopen(&actions, 1, output.path, O_WRONLY | O_CREAT | O_APPEND, 0o600)
        posix_spawn_file_actions_adddup2(&actions, 1, 2)

        let script = "\"$0\" \"$@\" &"
        let argv: [String] = ["sh", "-c", script, executable.path] + arguments
        var cArgs: [UnsafeMutablePointer<CChar>?] = argv.map { strdup($0) }
        cArgs.append(nil)
        defer { cArgs.forEach { free($0) } }
        var pid: pid_t = 0
        let rc = posix_spawn(&pid, "/bin/sh", &actions, &attr, cArgs, environ)
        guard rc == 0 else { throw ControlError.spawnFailed("posix_spawn failed: \(String(cString: strerror(rc)))") }
        var status: Int32 = 0
        waitpid(pid, &status, 0)
    }
}
