import Foundation

public enum EventFormatter {
    /// One compact human-readable line for tail output.
    public static func line(_ e: Event, timeZone: TimeZone = .current) -> String {
        let full = Timestamp.format(e.ts, timeZone: timeZone)
        let time = full.count >= 23 ? String(full.dropFirst(11).prefix(12)) : full
        var detail: String
        switch e.kind {
        case "probe_round":
            let probes = (e["probes"]?.arrayValue ?? []).map { p -> String in
                let name = p["name"]?.stringValue ?? "?"
                if p["ok"]?.boolValue == true { return "\(name)=\(p["ms"]?.doubleValue.map { String(format: "%.0fms", $0) } ?? "ok")" }
                return "\(name)=FAIL(\(p["error"]?.stringValue ?? "?"))"
            }
            detail = "class=\(e["class"]?.stringValue ?? "?") " + probes.joined(separator: " ")
        default:
            let keys = e.fields.keys.sorted()
            let parts = keys.map { k -> String in
                let v = e.fields[k]!
                let text = v.stringValue ?? String(decoding: (try? JSONCoding.encoder(snakeCase: false).encode(v)) ?? Data(), as: UTF8.self)
                return "\(k)=\(text.prefix(60))"
            }
            detail = parts.joined(separator: " ")
        }
        if detail.count > 200 { detail = String(detail.prefix(200)) + "..." }
        return "\(time) \(e.kind) \(detail)"
    }
}
