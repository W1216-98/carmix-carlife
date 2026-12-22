import Foundation

/// Driving defaults are shared by the real model and the host regression tests.
enum CarLifeDrivingPolicy {
    static let width = 1280
    static let height = 720
    static let backgroundMigrationKey = "background.driving.v093"

    static func backgroundEnabled(in defaults: UserDefaults) -> Bool {
        // 0.9.2 persisted the old default false. Migrate it once rather than preserving the
        // known lock/background failure forever; later explicit choices remain respected.
        if !defaults.bool(forKey: backgroundMigrationKey) {
            defaults.set(true, forKey: "backgroundEnabled")
            defaults.set(true, forKey: backgroundMigrationKey)
        }
        return defaults.bool(forKey: "backgroundEnabled")
    }
}
