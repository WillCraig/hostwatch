import AppKit
import HostwatchCore
import SwiftUI

@main
struct HostwatchBarApp: App {
    @StateObject private var model = BarModel()

    var body: some Scene {
        MenuBarExtra {
            MenuContent(model: model)
        } label: {
            Image(nsImage: MenuIcon.image(for: model.iconState))
        }
        .menuBarExtraStyle(.menu)
    }
}

struct MenuContent: View {
    @ObservedObject var model: BarModel

    var body: some View {
        Text(model.statusLine)
        Text(model.lastDropLine)
        Text(model.dropsTodayLine)
        Divider()
        Button(model.status.running ? "Stop recording" : "Start recording") { model.toggleRecording() }
            .disabled(model.busy)
        Button("Open logs folder") { model.openLogs() }
        Button("Copy summary") { model.copySummary() }
        if let m = model.message { Text(m) }
        Divider()
        Button("Quit") { NSApplication.shared.terminate(nil) }
            .keyboardShortcut("q")
    }
}
