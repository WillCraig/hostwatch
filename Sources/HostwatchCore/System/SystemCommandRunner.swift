import Foundation

private final class DataBox: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    func fill(from handle: FileHandle, cap: Int) {
        while true {
            guard let chunk = try? handle.read(upToCount: 65536), !chunk.isEmpty else { break }
            lock.withLock { if data.count < cap { data.append(chunk.prefix(cap - data.count)) } }
        }
    }
    var string: String { lock.withLock { String(decoding: data, as: UTF8.self) } }
}

/// Real command runner: timeouts, bounded output, no shell.
public struct SystemCommandRunner: CommandRunner {
    public var maxBytes: Int
    public init(maxBytes: Int = 4 * 1024 * 1024) { self.maxBytes = maxBytes }

    public func run(_ path: String, _ args: [String], timeout: TimeInterval) async -> CommandResult {
        let cap = maxBytes
        return await withCheckedContinuation { (cont: CheckedContinuation<CommandResult, Never>) in
            DispatchQueue.global(qos: .utility).async {
                cont.resume(returning: Self.runSync(path, args, timeout: timeout, cap: cap))
            }
        }
    }

    static func runSync(_ path: String, _ args: [String], timeout: TimeInterval, cap: Int) -> CommandResult {
        let started = DispatchTime.now()
        func elapsed() -> Double { Double(DispatchTime.now().uptimeNanoseconds - started.uptimeNanoseconds) / 1e6 }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = args
        let out = Pipe()
        let err = Pipe()
        process.standardOutput = out
        process.standardError = err
        process.standardInput = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return CommandResult(status: 127, stderr: "launch failed: \(error.localizedDescription)", durationMs: elapsed())
        }
        let outBox = DataBox()
        let errBox = DataBox()
        let group = DispatchGroup()
        for (pipe, box) in [(out, outBox), (err, errBox)] {
            group.enter()
            DispatchQueue.global(qos: .utility).async {
                box.fill(from: pipe.fileHandleForReading, cap: cap)
                group.leave()
            }
        }
        let deadline = Date().addingTimeInterval(timeout)
        var timedOut = false
        while process.isRunning {
            if Date() > deadline {
                timedOut = true
                process.terminate()
                let killBy = Date().addingTimeInterval(1)
                while process.isRunning && Date() < killBy { usleep(10_000) }
                if process.isRunning { kill(process.processIdentifier, SIGKILL) }
                break
            }
            usleep(5_000)
        }
        process.waitUntilExit()
        _ = group.wait(timeout: .now() + 2)
        return CommandResult(
            status: timedOut ? 124 : process.terminationStatus, stdout: outBox.string,
            stderr: errBox.string, timedOut: timedOut, durationMs: elapsed())
    }
}
