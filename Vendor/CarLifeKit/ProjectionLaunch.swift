import Foundation

/// Commands accepted from `xingge-carlife://…`, App Intents and the in-app buttons.
enum CarLifeProjectionCommand: String, CaseIterable, Equatable {
    case start
    case stop
    case diagnostics
}

/// Parses the small URL surface used by Shortcuts and other apps.
///
/// Accepted forms:
///   carmix://start
///   carmix:///start
///   carmix:start
///
/// `xingge-carlife` is still accepted so shortcuts built against older builds keep working;
/// `carmix` is the scheme declared in Info.plist and the one shown in the settings page.
enum CarLifeProjectionURL {
    static let scheme = "carmix"
    static let legacySchemes = ["xingge-carlife"]
    static var acceptedSchemes: [String] { [scheme] + legacySchemes }

    static func parse(_ url: URL) -> CarLifeProjectionCommand? {
        guard let raw = url.scheme?.lowercased(), acceptedSchemes.contains(raw) else { return nil }
        let opaque = url.absoluteString
            .split(separator: ":", maxSplits: 1)
            .last
            .map(String.init)?
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let candidates = [
            url.host,
            url.path.split(separator: "/").first.map(String.init),
            opaque,
        ]
        for candidate in candidates {
            guard let raw = candidate?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased(), !raw.isEmpty else { continue }
            if let command = CarLifeProjectionCommand(rawValue: raw) { return command }
        }
        return nil
    }
}

/// Where an automatic start came from. The value is written to the diagnostic log so a
/// drive log can distinguish a launch, a USB accessory wake and a Shortcut.
enum CarLifeProjectionTrigger: String {
    case launch
    case accessory
    case url
    case intent
    case manual
    /// v2.2.6（用户收口单）：连上已知车机 Wi-Fi 后由档案命中自动起，不再等手动点。
    case wifi
}

/// Pure launch rules. Keeping them out of ProbeModel makes the "start once" behaviour
/// testable without an iPhone, a CarPlay receiver or a head unit.
enum CarLifeLaunchPolicy {
    /// Eight one-second waits cover the gap between process launch and the Wi-Fi stack
    /// returning an IPv4 address. The source itself also retries after a roam.
    static let maxWiFiWaitAttempts = 8
    static let wifiWaitInterval: TimeInterval = 1

    static func shouldAutoStartOnLaunch(enabled: Bool, alreadyRunning: Bool, hasSavedWiFi: Bool) -> Bool {
        enabled && !alreadyRunning && hasSavedWiFi
    }

    static func shouldAutoStartOnAccessory(
        enabled: Bool,
        alreadyRunning: Bool,
        hasSavedWiFi: Bool,
        matchedProtocols: [String]
    ) -> Bool {
        enabled && !alreadyRunning && hasSavedWiFi && !matchedProtocols.isEmpty
    }

    static func shouldWaitForWiFi(attempt: Int, hasWiFiAddress: Bool) -> Bool {
        !hasWiFiAddress && attempt < maxWiFiWaitAttempts
    }
}

/// A cold-launched App Intent can run before ProbeView subscribes to notifications, so the
/// command is also parked in UserDefaults and consumed once by the first visible view.
enum CarLifePendingProjectionCommand {
    static let key = "projection.pendingCommand"

    static func store(_ command: CarLifeProjectionCommand, defaults: UserDefaults = .standard) {
        defaults.set(command.rawValue, forKey: key)
    }

    static func take(defaults: UserDefaults = .standard) -> CarLifeProjectionCommand? {
        guard let raw = defaults.string(forKey: key) else { return nil }
        defaults.removeObject(forKey: key)
        return CarLifeProjectionCommand(rawValue: raw)
    }
}
