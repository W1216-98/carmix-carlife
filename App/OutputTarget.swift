import SwiftUI

/// CarMix 自己的「当前输出」定义。
/// 这一层是 CarMix 的路由界面：决定画面往哪里送，以及某一种输出是否已经可用。
enum OutputTarget: String, CaseIterable, Identifiable {
    case local
    case browser
    case wireless
    case wired
    case airplay

    var id: String { rawValue }

    var title: String {
        switch self {
        case .local: return "本机投屏"
        case .browser: return "浏览器"
        case .wireless: return "无线 CarLife"
        case .wired: return "有线 CarLife"
        case .airplay: return "AirPlay 镜像"
        }
    }

    var subtitle: String {
        switch self {
        case .local: return "只在 iPhone 上显示 CarPlay 画面，不连车机"
        case .browser: return "同一 Wi-Fi 下用手机或电脑浏览器打开观看"
        case .wireless: return "车机开热点，或手机与车机在同一网络"
        case .wired: return "USB 数据线直连车机，走 CarLife 有线通道"
        case .airplay: return "实验性：通过隔空播放通道送出画面"
        }
    }

    var symbol: String {
        switch self {
        case .local: return "iphone"
        case .browser: return "safari"
        case .wireless: return "wifi"
        case .wired: return "cable.connector"
        case .airplay: return "airplayvideo"
        }
    }

    /// 已经接通的输出。其余条目在界面上保留并标注「即将接入」。
    var isReady: Bool {
        switch self {
        case .local, .wired, .wireless: return true
        case .browser, .airplay: return false
        }
    }
}

final class OutputStore: ObservableObject {
    private static let key = "carmix.output.target"

    @Published var target: OutputTarget {
        didSet { UserDefaults.standard.set(target.rawValue, forKey: OutputStore.key) }
    }

    init() {
        let saved = UserDefaults.standard.string(forKey: OutputStore.key).flatMap(OutputTarget.init(rawValue:))
        target = saved ?? .wired
    }
}
