import ArgumentParser
import Foundation

// Entry point. The recorder needs the real main thread (NSWorkspace notifications arrive on the main run loop),
// so "run" is dispatched here instead of through the async command machinery.
if CommandLine.arguments.count > 1, CommandLine.arguments[1] == "run" {
    do {
        let run = try Run.parse(Array(CommandLine.arguments.dropFirst(2)))
        try run.runRecorder()
    } catch {
        Run.exit(withError: error)
    }
} else {
    Hostwatch.main()
}
