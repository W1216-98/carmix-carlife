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

/// 「自动」的尺寸决策（v2.0.5r20 重写：车机上报多少就用多少，铺满，不旋转不缩放）。
///
/// 用户 2026-12-29 半夜连着骂了两轮：
/// 1) r18 把竖屏上报旋转成横屏（1080×2264 → 1920×914），车机竖着显示这块横画面，
///    上下大半是黑的 ——「怎么还得一半没一半的，把车机铺满屏啊」；
/// 2) 结论：**「适配车机分辨率」= 用它的真实分辨率，1:1 铺满**，不是等比缩进一块画布里补黑边。
///
/// 所以这里不再旋转、不再套 4:3/带鱼屏特例、不再按上限缩：对端报多少就是多少，
/// 只做三件事——取偶（H.264 要求）、不低于 240 高、不超过物理上限（3840×2400）。
/// iPhone 侧 CarPlay 画布同样用这个尺寸，于是 iPhone 小画面和车机画面同比例，两边都铺满。
enum CarLifeAutoScreen {
    struct Fit {
        let width: Int
        let height: Int
        /// 写进日志，说明这次为什么选了这个尺寸，避免看起来像写死的。
        let reason: String
    }

    static let fallback = (width: CarLifeDrivingPolicy.width, height: CarLifeDrivingPolicy.height)

    static func fit(requestedWidth: Int, requestedHeight: Int,
                    maxWidth: Int = 3840, maxHeight: Int = 2400) -> Fit {
        guard requestedWidth > 0, requestedHeight > 0 else {
            return Fit(width: fallback.width, height: fallback.height, reason: "no_peer_size")
        }
        let raw = "\(requestedWidth)x\(requestedHeight)"
        var w = requestedWidth
        var h = requestedHeight
        var clamped = ""
        if w > maxWidth { w = maxWidth; clamped += " w→\(maxWidth)" }
        if h > maxHeight { h = maxHeight; clamped += " h→\(maxHeight)" }
        // 取偶：H.264 只吃偶数尺寸；不足 240 高按 240（车机不会报这么小，只是兜底）。
        w = max(240, w / 2 * 2)
        h = max(240, h / 2 * 2)
        return Fit(width: w, height: h,
                   reason: "peer_exact_fill raw=\(raw)\(clamped.isEmpty ? "" : clamped) \(h > w ? "竖屏" : "横屏")")
    }
}
