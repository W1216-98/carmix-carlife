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

/// 「自动（跟随 Android）」的屏幕尺寸决策。
///
/// 车机在握手时会上报自己的一块画布（`video_negotiated requested=WxH`）：
/// 真车机报的是它自己的屏幕，安卓手机装车机版 CarLife 时报的是手机分辨率（竖着）。
/// 自动档就以这块画布为目标，让 iOS 直接按它渲染，不再固定 1280×720 再缩放。
/// 有线（USB 配件 / USB 共享网络）和无线走的是同一套决策，没有例外。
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
        var w = requestedWidth
        var h = requestedHeight
        guard w > 0, h > 0 else {
            return Fit(width: fallback.width, height: fallback.height, reason: "no_peer_size")
        }
        let raw = "\(requestedWidth)x\(requestedHeight)"
        // v2.0.5r11：车机报竖屏（1080×2264 这种）就出竖屏，不再强行换成横屏画布。
        // 以前这里 swap 成横屏再压到 1140 高，得到 1920×914，车机把横画面拉进竖屏，
        // 用户看到的就是「竖屏画面偏的一批」。
        let portrait = h > w
        let swapped = false
        let aspect = Double(w) / Double(h)
        // 小车机公告的 4:3（Honda CONNECT 3.0 报 1024×768，真实屏幕是 720p）按上游经验忽略。
        // v2.0.5r12：竖屏 1080×2264 的宽高比是 0.48，也会掉进这个 4:3 分支被退回横屏 fallback，
        // 所以必须把竖屏排除在外，否则「竖屏偏的一批」还是修不掉。
        if !portrait, aspect < 1.4, w <= 1100 {
            return Fit(width: fallback.width, height: fallback.height,
                       reason: "small_4_3_ignored raw=\(raw)")
        }
        // 宽屏（带鱼屏 ~2.67:1）统一按 1920×720，这是这类车机的原生尺寸。
        if aspect >= 2.4 {
            return Fit(width: 1920, height: 720, reason: "ultrawide raw=\(raw)")
        }
        // 其余保持对端比例，等比缩到上限内，并凑成偶数（编码器要求）。
        // 竖屏的上限互换：竖屏高可以到 2400，宽保持 1920 以内。
        let limitW = portrait ? maxHeight : maxWidth
        let limitH = portrait ? maxWidth : maxHeight
        let scale = min(1, Double(limitW) / Double(w), Double(limitH) / Double(h))
        let fw = max(240, Int(Double(w) * scale) / 2 * 2)
        let fh = max(320, Int(Double(h) * scale) / 2 * 2)
        let note = portrait ? "peer_portrait" : "peer_landscape"
        return Fit(width: fw, height: fh, reason: "peer_fit \(note) raw=\(raw) aspect=\(String(format: "%.2f", aspect))")
    }
}
