import CryptoKit
import Foundation

public struct WifiSnapshot: Equatable, Sendable {
    public var powerOn: Bool
    public var associated: Bool
    public var rssi: Int?
    public var noise: Int?
    public var txRateMbps: Double?
    public var channel: Int?
    public var band: String?
    public var bssid: String?
    public var interface: String?

    public init(
        powerOn: Bool = true, associated: Bool = true, rssi: Int? = nil, noise: Int? = nil,
        txRateMbps: Double? = nil, channel: Int? = nil, band: String? = nil, bssid: String? = nil,
        interface: String? = nil
    ) {
        self.powerOn = powerOn
        self.associated = associated
        self.rssi = rssi
        self.noise = noise
        self.txRateMbps = txRateMbps
        self.channel = channel
        self.band = band
        self.bssid = bssid
        self.interface = interface
    }
}

public protocol WifiSource: Sendable {
    /// nil when there is no Wi-Fi interface.
    func read() -> WifiSnapshot?
}

/// Scripted Wi-Fi source for tests; repeats the last snapshot.
public final class FakeWifiSource: WifiSource, @unchecked Sendable {
    private let lock = NSLock()
    private var script: [WifiSnapshot?]
    private var index = 0
    public init(_ script: [WifiSnapshot?]) { self.script = script }
    public func read() -> WifiSnapshot? {
        lock.withLock {
            let v = script.isEmpty ? nil : script[min(index, script.count - 1)]
            index += 1
            return v
        }
    }
}

public enum BSSIDHash {
    /// BSSIDs are never logged; a short salted-free digest is enough to spot roams.
    public static func short(_ bssid: String) -> String {
        let digest = SHA256.hash(data: Data(bssid.lowercased().utf8))
        return digest.prefix(4).map { String(format: "%02x", $0) }.joined()
    }
}

/// Wi-Fi link quality and roam detection. Uses only data CoreWLAN returns without a permission prompt.
public final class WifiCollector: Collector, @unchecked Sendable {
    public let id = "wifi"
    public let summary = "Wi-Fi link: RSSI, noise, tx rate, channel and band, roams (BSSID hashed), radio power"
    public let mode = CollectorMode.periodic
    private let source: WifiSource
    private let lock = NSLock()
    private var lastIdentity: String?
    private var lastPower: Bool?
    private var reportedMissing = false

    public init(source: WifiSource) { self.source = source }

    public func availability() async -> CollectorAvailability {
        guard let s = source.read() else {
            return CollectorAvailability(available: false, note: "no Wi-Fi interface")
        }
        if s.bssid == nil {
            return CollectorAvailability(
                available: true,
                note: "BSSID/SSID hidden by macOS without Location permission; roams are inferred from channel changes")
        }
        return CollectorAvailability(available: true)
    }

    public func sample(sink: EventSink) async {
        guard let s = source.read() else {
            let first = lock.withLock { () -> Bool in
                defer { reportedMissing = true }
                return !reportedMissing
            }
            if first { sink.emit("wifi", source: id, ["available": false]) }
            return
        }
        let hash = s.bssid.map(BSSIDHash.short)
        let identity = hash ?? s.channel.map { "ch\($0)" }
        let (previous, powerChanged) = lock.withLock { () -> (String?, Bool) in
            reportedMissing = false
            let prev = lastIdentity
            let pc = lastPower != nil && lastPower != s.powerOn
            if s.associated { lastIdentity = identity }
            lastPower = s.powerOn
            return (prev, pc)
        }
        var fields: [String: JSONValue] = [
            "available": true,
            "power": .bool(s.powerOn),
            "associated": .bool(s.associated),
            "bssid_visible": .bool(s.bssid != nil),
        ]
        if let r = s.rssi { fields["rssi"] = .int(r) }
        if let n = s.noise { fields["noise"] = .int(n) }
        if let r = s.rssi, let n = s.noise { fields["snr"] = .int(r - n) }
        if let t = s.txRateMbps { fields["tx_rate"] = .int(Int(t.rounded())) }
        if let c = s.channel { fields["channel"] = .int(c) }
        if let b = s.band { fields["band"] = .string(b) }
        if let h = hash { fields["bssid_hash"] = .string(h) }
        if let i = s.interface { fields["interface"] = .string(i) }
        sink.emit("wifi", source: id, fields)
        if powerChanged { sink.emit("wifi_power", source: id, ["on": .bool(s.powerOn)]) }
        if s.associated, let previous, let identity, previous != identity {
            sink.emit(
                "roam", source: id,
                [
                    "from": .string(previous), "to": .string(identity),
                    "basis": .string(hash != nil ? "bssid" : "channel"),
                ])
        }
    }
}
