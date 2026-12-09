import AppKit
import HostwatchCore
import SwiftUI

enum IconState: Equatable {
    case healthy, outage, stopped
}

enum MenuIcon {
    /// Colored status glyphs. They are deliberately not template images so the color survives in the menu bar.
    static func image(for state: IconState) -> NSImage {
        let (name, color, label): (String, NSColor, String)
        switch state {
        case .healthy: (name, color, label) = ("dot.radiowaves.left.and.right", .systemGreen, "hostwatch recording, healthy")
        case .outage: (name, color, label) = ("exclamationmark.triangle.fill", .systemRed, "hostwatch recording, outage in progress")
        case .stopped: (name, color, label) = ("stop.circle", .systemGray, "hostwatch stopped")
        }
        let config = NSImage.SymbolConfiguration(pointSize: 14, weight: .semibold).applying(.init(paletteColors: [color]))
        if let symbol = NSImage(systemSymbolName: name, accessibilityDescription: label)?.withSymbolConfiguration(config) {
            symbol.isTemplate = false
            return symbol
        }
        let fallback = NSImage(size: NSSize(width: 16, height: 16), flipped: false) { rect in
            color.setFill()
            NSBezierPath(ovalIn: rect.insetBy(dx: 3, dy: 3)).fill()
            return true
        }
        fallback.isTemplate = false
        return fallback
    }
}

@MainActor
final class BarModel: ObservableObject {
    @Published private(set) var status: StatusReport
    @Published private(set) var busy = false
    @Published private(set) var message: String?

    private let paths = HostwatchPaths.resolve()

    init() {
        status = StatusReport.current(paths: HostwatchPaths.resolve())
        Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
    }

    var iconState: IconState {
        if !status.running { return .stopped }
        return status.outage.active ? .outage : .healthy
    }

    var statusLine: String {
        guard status.running else { return "Stopped. Not recording." }
        if status.outage.active {
            let since = status.outage.since.map { $0.formatted(date: .omitted, time: .shortened) } ?? "?"
            return "Recording. Outage since \(since) (\(status.outage.kind ?? "unknown"))"
        }
        return "Recording. Connection healthy."
    }

    var lastDropLine: String {
        guard let d = status.lastDropAt else { return "No drops recorded." }
        var s = "Last drop: " + d.formatted(date: .abbreviated, time: .shortened)
        if let dur = status.lastDropDurationSeconds { s += " (\(Int(dur))s)" }
        return s
    }

    var dropsTodayLine: String { "Drops today: \(status.todayDrops)" }

    func refresh() { status = StatusReport.current(paths: paths) }

    /// The CLI bundled in the app, or one found next to it or on the usual paths.
    nonisolated static func cliURL() -> URL? {
        let fm = FileManager.default
        var candidates: [URL] = []
        if let env = ProcessInfo.processInfo.environment["HOSTWATCH_CLI"] { candidates.append(URL(fileURLWithPath: env)) }
        if let bundled = Bundle.main.url(forResource: "hostwatch", withExtension: nil) { candidates.append(bundled) }
        if let exe = Bundle.main.executableURL { candidates.append(exe.deletingLastPathComponent().appendingPathComponent("hostwatch")) }
        candidates.append(fm.homeDirectoryForCurrentUser.appendingPathComponent("Developer/hostwatch/bin/hostwatch"))
        candidates += ["/opt/homebrew/bin/hostwatch", "/usr/local/bin/hostwatch"].map { URL(fileURLWithPath: $0) }
        return candidates.first { fm.isExecutableFile(atPath: $0.path) }
    }

    func toggleRecording() {
        guard !busy else { return }
        busy = true
        message = nil
        let running = status.running
        let paths = self.paths
        Task.detached {
            var note: String?
            do {
                if running {
                    _ = try RecorderControl.stop(paths: paths)
                } else if let cli = BarModel.cliURL() {
                    _ = try RecorderControl.start(executable: cli, paths: paths)
                } else {
                    note = "hostwatch CLI not found"
                }
            } catch let e as ControlError {
                note = e.message
            } catch {
                note = error.localizedDescription
            }
            let finalNote = note
            await MainActor.run {
                self.message = finalNote
                self.busy = false
                self.refresh()
            }
        }
    }

    func openLogs() {
        try? FileManager.default.createDirectory(at: paths.logsDir, withIntermediateDirectories: true)
        NSWorkspace.shared.open(paths.logsDir)
    }

    func copySummary() {
        let dir = paths.logsDir
        Task.detached {
            let read = JSONLReader.read(dir: dir, since: Date().addingTimeInterval(-86400))
            let text =
                read.events.isEmpty
                ? "hostwatch: no log events in the last 24h"
                : SummaryBuilder.build(events: read.events, corruptLines: read.corruptLines).renderText()
            await MainActor.run {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
                self.message = "Summary copied"
            }
        }
    }
}
