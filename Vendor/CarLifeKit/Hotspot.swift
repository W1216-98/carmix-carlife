// Joins the head unit's own Wi-Fi access point so the phone and the car share a network.

import Foundation
#if os(iOS)
import NetworkExtension
import ObjectiveC
#endif

enum CarLifeHotspotError: Error, Equatable {
    case unavailable
    case rejected(String)
    /// The build has no hotspot-configuration entitlement, which is the normal case for a
    /// free Apple ID. The phone can still reach the head unit after joining it by hand.
    case needsManualJoin(String)

    var message: String {
        switch self {
        case .unavailable:
            return "此平台不支持自动加入热点"
        case .rejected(let reason):
            return "加入失败：\(reason)"
        case .needsManualJoin(let reason):
            return "当前签名没有热点权限（\(reason)）。请到 设置 → 无线局域网 手动加入车机热点，然后回到这里启动。"
        }
    }

    var isEntitlementProblem: Bool {
        if case .needsManualJoin = self { return true }
        return false
    }
}

/// The head unit can open its own access point; the phone then joins it as a station.
///
/// This is the topology that works when the head unit cannot itself join a Wi-Fi network:
/// the car is the access point, the phone is the client, and the protocol roles do not change
/// at all — the phone still listens on the seven ports and the head unit still connects.
///
/// `NEHotspotConfigurationManager` needs the hotspot-configuration entitlement. A free Apple ID
/// cannot carry it, so a failure here is reported as `needsManualJoin` and the driver joins the
/// access point in Settings instead. Everything after that is unchanged.
enum CarLifeHotspot {
    enum Band: String, CaseIterable {
        case any = "自动"
        case band24 = "2.4G"
        case band5 = "5G"
    }

    /// Applies the configuration and waits for the system to finish joining.
    static func join(ssid: String, password: String, band: Band = .any) async throws {
        guard !ssid.isEmpty else { throw CarLifeHotspotError.rejected("empty_ssid") }
        #if os(iOS)
        let configuration = NEHotspotConfiguration(ssid: ssid, passphrase: password, isWEP: false)
        configuration.joinOnce = false
        // `preferredBand` only exists from iOS 18.4, and the 18.2 SDK does not declare it at all,
        // so a direct reference would not compile. Set it through the Objective-C runtime instead;
        // on older systems the property is absent and the access point's own band wins.
        if band != .any {
            let name = band == .band24 ? "band24" : "band5"
            let selector = NSSelectorFromString("setPreferredBand:")
            if configuration.responds(to: selector),
               let enumClass = NSClassFromString("NEHotspotConfigurationBand") as AnyObject?,
               let value = enumClass.value(forKey: name) as AnyObject? {
                _ = configuration.perform(selector, with: value)
            }
        }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            NEHotspotConfigurationManager.shared.apply(configuration) { error in
                guard let error else {
                    continuation.resume()
                    return
                }
                continuation.resume(throwing: CarLifeHotspot.mapError(error))
            }
        }
        #else
        throw CarLifeHotspotError.unavailable
        #endif
    }

    /// Turns a configuration-manager error into the message the driver needs to see.
    ///
    /// A missing entitlement surfaces as a generic internal/system error, so those codes are
    /// routed to the manual-join path instead of being shown as an opaque failure.
    static func mapError(_ error: Error) -> CarLifeHotspotError {
        let ns = error as NSError
        guard ns.domain == "NEHotspotConfigurationErrorDomain" else {
            return .rejected(ns.localizedDescription)
        }
        switch ns.code {
        case 7:
            return .rejected("用户拒绝")
        case 8, 10, 11, 12:
            return .needsManualJoin("NEHotspotConfigurationError \(ns.code)")
        default:
            return .rejected(ns.localizedDescription)
        }
    }

    /// Drops the configuration for one SSID so the phone returns to its previous network.
    static func disconnect(ssid: String) {
        #if os(iOS)
        guard !ssid.isEmpty else { return }
        NEHotspotConfigurationManager.shared.removeConfiguration(forSSID: ssid)
        #endif
    }
}
