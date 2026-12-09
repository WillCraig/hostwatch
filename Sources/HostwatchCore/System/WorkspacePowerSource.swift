import AppKit
import Foundation

private final class ObserverBag: @unchecked Sendable {
    let tokens: [NSObjectProtocol]
    let center: NotificationCenter
    init(tokens: [NSObjectProtocol], center: NotificationCenter) {
        self.tokens = tokens
        self.center = center
    }
    func removeAll() { tokens.forEach { center.removeObserver($0) } }
}

/// Sleep, wake, screen and session events from NSWorkspace. Needs the main run loop to be running.
public struct WorkspacePowerSource: PowerEventSource {
    public init() {}

    public func events() -> AsyncStream<PowerEvent> {
        AsyncStream { continuation in
            let center = NSWorkspace.shared.notificationCenter
            let pairs: [(Notification.Name, String)] = [
                (NSWorkspace.willSleepNotification, "will_sleep"),
                (NSWorkspace.didWakeNotification, "did_wake"),
                (NSWorkspace.screensDidSleepNotification, "screens_sleep"),
                (NSWorkspace.screensDidWakeNotification, "screens_wake"),
                (NSWorkspace.sessionDidResignActiveNotification, "session_resign"),
                (NSWorkspace.sessionDidBecomeActiveNotification, "session_active"),
                (NSWorkspace.willPowerOffNotification, "will_power_off"),
            ]
            let tokens = pairs.map { pair in
                center.addObserver(forName: pair.0, object: nil, queue: nil) { _ in
                    continuation.yield(PowerEvent(name: pair.1, at: Date()))
                }
            }
            let bag = ObserverBag(tokens: tokens, center: center)
            continuation.onTermination = { _ in bag.removeAll() }
        }
    }
}
