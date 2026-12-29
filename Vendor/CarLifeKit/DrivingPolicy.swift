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

/// 「自动」的**车机输出**尺寸决策（v2.0.5r18 重写）。
///
/// 车机在握手时上报一块画布（`video_negotiated requested=WxH`）。真实车机报自己的屏幕；
/// 拿安卓手机装车机版 CarLife 测试时，报的是那台手机的分辨率（竖着，例如 1080×2264）。
///
/// 用户 2026-12-29 明确要求：
/// 1) **iPhone 自己那一侧永远横屏**，不许因为车机报竖屏就把 iPhone 的 CarPlay 渲染成竖条；
/// 2) 车机那边按它自己的屏幕等比适配，**不许拉伸**（以前竖屏上报被横过来再塞回去，
///    车机一拉就成了「扁扁的」）。
///
/// 所以这里统一把「对端画布」归一到横屏：报竖屏就旋转 90° 当横屏用（2264×1080），
/// 再按上限等比缩到偶数尺寸。真正的竖屏车机由车机自己把这块横画面等比显示在中间，
/// 加黑边而不是变形。
enum CarLifeAutoScreen {
    struct Fit {
        let width: Int
        let height: Int
        /// 写进日志，说明这次为什么选了这个尺寸，避免看起来像写死的。
        let reason: String
    }

    static let fallback = (width: CarLifeDrivingPolicy.width, height: CarLifeDrivingPolicy.height)

    static func fit(requestedWidth: Int, requestedHeight: Int,
                    maxWidth: Int = 1920, maxHeight: Int = 2400) -> Fit {
        guard requestedWidth > 0, requestedHeight > 0 else {
            return Fit(width: fallback.width, height: fallback.height, reason: "no_peer_size")
        }
        let raw = "\(requestedWidth)x\(requestedHeight)"
        // 报竖屏就旋转成横屏：1080×2264 → 2264×1080。输出永远是横画面，比例不变、不拉伸。
        let rotated = requestedHeight > requestedWidth
        let w = rotated ? requestedHeight : requestedWidth
        let h = rotated ? requestedWidth : requestedHeight
        let note = rotated ? "peer_portrait_rotated" : "peer_landscape"
        let aspect = Double(w) / Double(h)
        // 小车机公告的 4:3（Honda CONNECT 3.0 报 1024×768，真实屏幕是 720p）按上游经验忽略。
        if !rotated, aspect < 1.4, w <= 1100 {
            return Fit(width: fallback.width, height: fallback.height,
                       reason: "small_4_3_ignored raw=\(raw)")
        }
        // 宽屏（带鱼屏 ~2.67:1）统一按 1920×720，这是这类车机的原生尺寸。
        if aspect >= 2.4 {
            return Fit(width: 1920, height: 720, reason: "ultrawide raw=\(raw) \(note)")
        }
        // 其余保持对端（横屏）比例，等比缩到上限内，并凑成偶数（编码器要求）。
        let scale = min(1, Double(maxWidth) / Double(w), Double(maxHeight) / Double(h))
        let fw = max(240, Int(Double(w) * scale) / 2 * 2)
        let fh = max(320, Int(Double(h) * scale) / 2 * 2)
        return Fit(width: fw, height: fh,
                   reason: "peer_fit \(note) raw=\(raw) aspect=\(String(format: "%.2f", aspect))")
    }
}
