import SwiftUI

/// CarMix 自己的「当前输出」定义：决定画面往哪里送，以及某种输出是否已经可用。
enum OutputTarget: String, CaseIterable, Identifiable {
    case local
    case browser
    case wireless
    case wired
    case airplay

    var id: String { rawValue }

    var title: String {
        switch self {
        case .local: return "手机镜像"
        case .browser: return "浏览器"
        case .wireless: return "无线 CarLife"
        case .wired: return "有线 CarLife"
        case .airplay: return "AirPlay 镜像"
        }
    }

    var subtitle: String {
        switch self {
        case .local: return "iPhone 上直接显示画面，可全屏，手指点按能反控"
        case .browser: return "同一 Wi-Fi 下用浏览器打开网页看画面、点画面反控"
        case .wireless: return "车机开热点，或手机与车机在同一网络"
        case .wired: return "USB 数据线直连车机，走 CarLife 有线通道"
        case .airplay: return "iOS 不开放 AirPlay 发送通道，做不了，用浏览器代替"
        }
    }

    var symbol: String {
        switch self {
        case .local: return "iphone.gen3"
        case .browser: return "safari"
        case .wireless: return "wifi"
        case .wired: return "cable.connector"
        case .airplay: return "airplayvideo"
        }
    }

    /// 已经接通的输出。
    var isReady: Bool {
        switch self {
        case .local, .browser, .wired, .wireless: return true
        case .airplay: return false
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
