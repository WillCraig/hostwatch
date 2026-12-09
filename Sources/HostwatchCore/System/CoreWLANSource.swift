import CoreWLAN
import Foundation

/// Live Wi-Fi readings. SSID and BSSID come back nil without Location permission; we never ask for it.
public struct CoreWLANSource: WifiSource {
    public init() {}

    public func read() -> WifiSnapshot? {
        guard let iface = CWWiFiClient.shared().interface() else { return nil }
        let power = iface.powerOn()
        let channel = iface.wlanChannel()
        let band: String?
        switch channel?.channelBand {
        case .band2GHz: band = "2.4GHz"
        case .band5GHz: band = "5GHz"
        case .band6GHz: band = "6GHz"
        default: band = nil
        }
        let rssi = iface.rssiValue()
        let associated = power && rssi != 0
        return WifiSnapshot(
            powerOn: power, associated: associated, rssi: associated ? rssi : nil,
            noise: associated ? iface.noiseMeasurement() : nil,
            txRateMbps: associated ? iface.transmitRate() : nil,
            channel: associated ? channel?.channelNumber : nil, band: associated ? band : nil,
            bssid: iface.bssid(), interface: iface.interfaceName)
    }
}
