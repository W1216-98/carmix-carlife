import Foundation

/// Navigation diagnostics are always complete. Only unrelated high-frequency feedback is
/// sampled; the detailed switch expands that other traffic, never gates navigation evidence.
struct CarLifeDiagnosticPolicy {
    var detailed = false
    private var lastByCategory: [String: Double] = [:]
    mutating func accepts(_ line: String, at time: Double) -> Bool {
        if detailed || Self.isNavigation(line) { return true }
        if line.contains("_error") || line.contains("_failed") || line.contains("tx_refused") { return true }
        let noisy = ["carplay_rtsp POST /feedback", "id=65590", "discovery_probe",
                     "discovery_unreachable", "transport_selected", "wifi_gateway_updated"]
        guard let category = noisy.first(where: { line.contains($0) }) else { return true }
        if let last = lastByCategory[category], time - last < 60 { return false }
        lastByCategory[category] = time
        return true
    }
    static func isNavigation(_ line: String) -> Bool {
        if ["navi_", "navigation_", "maneuver_", "路线", "机动", "车道", "0x520"].contains(where: line.contains) { return true }
        // HUD / assistant / module state / subscription ACK + receiver request/start/stop.
        return [65584, 65607, 65574, 65604, 98371, 98373, 98374].contains { id in
            line.contains("id=\(id) ") || line.hasSuffix("id=\(id)")
        }
    }
}
