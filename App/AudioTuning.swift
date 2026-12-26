import SwiftUI

/// v1.9.0：分类音量。对齐 OpenXPlay 的「音乐 / 导航播报 / 音量倍数」，
/// 全部直接乘在送到车机的那条 PCM 上，不依赖车机任何接口，所以是真生效的。
/// 语音助手没有独立通道（现在和导航共用一条 alert 缓冲），所以这里不给假开关。
final class AudioTuning: ObservableObject {
    static let shared = AudioTuning()

    private enum Keys {
        static let music = "carmix.volume.music"
        static let navi = "carmix.volume.navi"
        static let master = "carmix.volume.master"
    }

    /// 0…200，100 = 原音量
    @Published var music: Double = 100 { didSet { push() } }
    /// 0…200，100 = 原音量
    @Published var navi: Double = 100 { didSet { push() } }

    private init() {
        let d = UserDefaults.standard
        if d.object(forKey: Keys.music) != nil { music = d.double(forKey: Keys.music) }
        if d.object(forKey: Keys.navi) != nil { navi = d.double(forKey: Keys.navi) }
        if d.object(forKey: Keys.master) != nil {
            let saved = d.double(forKey: Keys.master)
            if [1.0, 1.5, 2.0].contains(saved) { master = saved }
        }
        push()
    }

    /// 1× / 1.5× / 2×
    @Published var master: Double = 1 { didSet { push() } }

    var masterText: String {
        master == 1 ? "1×" : (master == 1.5 ? "1.5×" : "2×")
    }

    private func push() {
        let d = UserDefaults.standard
        d.set(music, forKey: Keys.music)
        d.set(navi, forKey: Keys.navi)
        d.set(master, forKey: Keys.master)
        CarLifeUSBAudioBridge.musicGain = Float(max(0, min(200, music)) / 100)
        CarLifeUSBAudioBridge.naviGain = Float(max(0, min(200, navi)) / 100)
        CarLifeUSBAudioBridge.masterGain = Float(max(1, min(2, master)))
    }

    func reset() {
        music = 100
        navi = 100
        master = 1
    }
}
