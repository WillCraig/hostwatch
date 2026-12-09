import Foundation

public protocol SystemInfo: Sendable {
    var thermalState: String { get }
    var lowPowerMode: Bool { get }
}

public struct FixedSystemInfo: SystemInfo {
    public var thermalState: String
    public var lowPowerMode: Bool
    public init(thermalState: String = "nominal", lowPowerMode: Bool = false) {
        self.thermalState = thermalState
        self.lowPowerMode = lowPowerMode
    }
}

public struct ProcessInfoSystem: SystemInfo {
    public init() {}
    public var thermalState: String {
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: return "nominal"
        case .fair: return "fair"
        case .serious: return "serious"
        case .critical: return "critical"
        @unknown default: return "unknown"
        }
    }
    public var lowPowerMode: Bool { ProcessInfo.processInfo.isLowPowerModeEnabled }
}

public struct BatteryReading: Equatable, Sendable {
    public var source: String
    public var percent: Int?
    public var charging: Bool?
}

public enum SystemParse {
    /// Parses `pmset -g batt` output.
    public static func battery(_ text: String) -> BatteryReading {
        var source = "unknown"
        if text.contains("'AC Power'") { source = "ac" }
        if text.contains("'Battery Power'") { source = "battery" }
        var percent: Int?
        var charging: Bool?
        if let pct = text.firstIndex(of: "%") {
            let digits = text[text.startIndex..<pct].reversed().prefix { $0.isNumber }.reversed()
            percent = Int(String(digits))
        }
        if text.contains("discharging") {
            charging = false
        } else if text.contains("charging") || text.contains("charged") {
            charging = true
        }
        return BatteryReading(source: source, percent: percent, charging: charging)
    }

    /// Parses `sysctl -n kern.boottime` output.
    public static func bootTime(_ text: String) -> Date? {
        guard let r = text.range(of: "sec = ") else { return nil }
        let digits = text[r.upperBound...].prefix { $0.isNumber }
        return Double(digits).map { Date(timeIntervalSince1970: $0) }
    }
}

/// Thermal state, low power mode, battery or AC, and uptime.
public final class SystemStateCollector: Collector, @unchecked Sendable {
    public let id = "system"
    public let summary = "Thermal state, low power mode, battery or AC, uptime"
    public let mode = CollectorMode.periodic
    private let runner: CommandRunner
    private let info: SystemInfo
    private let now: Now
    private let heartbeat: TimeInterval
    private let lock = NSLock()
    private var lastKey: String?
    private var lastEmit: Date?

    public init(runner: CommandRunner, info: SystemInfo, now: @escaping Now = { Date() }, heartbeat: TimeInterval = 60) {
        self.runner = runner
        self.info = info
        self.now = now
        self.heartbeat = heartbeat
    }

    public func sample(sink: EventSink) async {
        async let batt = runner.run("/usr/bin/pmset", ["-g", "batt"], timeout: 5)
        async let boot = runner.run("/usr/sbin/sysctl", ["-n", "kern.boottime"], timeout: 3)
        let (b, bt) = await (batt, boot)
        let reading = b.ok ? SystemParse.battery(b.stdout) : BatteryReading(source: "unknown", percent: nil, charging: nil)
        let t = now()
        let key = "\(info.thermalState)|\(info.lowPowerMode)|\(reading.source)"
        let due = lock.withLock { () -> Bool in
            let changed = key != lastKey
            let stale = lastEmit.map { t.timeIntervalSince($0) >= heartbeat } ?? true
            if changed || stale {
                lastKey = key
                lastEmit = t
                return true
            }
            return false
        }
        guard due else { return }
        var fields: [String: JSONValue] = [
            "thermal": .string(info.thermalState),
            "low_power": .bool(info.lowPowerMode),
            "power_source": .string(reading.source),
        ]
        if let p = reading.percent { fields["battery_pct"] = .int(p) }
        if let c = reading.charging { fields["charging"] = .bool(c) }
        if bt.ok, let boot = SystemParse.bootTime(bt.stdout) { fields["uptime_s"] = .int(Int(t.timeIntervalSince(boot))) }
        sink.emit("system", source: id, fields)
    }
}
