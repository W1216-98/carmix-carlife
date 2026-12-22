import Foundation

/// Both transports are available, but only the user's selected transport runs.
enum CarLifeConnectionMode: String, CaseIterable {
    case wired, wireless

    var title: String { self == .wired ? "USB 有线" : "Wi-Fi 无线" }
    var symbol: String { self == .wired ? "cable.connector" : "wifi" }
}

/// A new generation invalidates callbacks/frames from a stopped or replaced connection.
struct CarLifeConnectionSelection: Equatable {
    private(set) var selectedMode: CarLifeConnectionMode
    private(set) var activeMode: CarLifeConnectionMode?
    private(set) var generation = 0

    init(mode: CarLifeConnectionMode = .wired) { selectedMode = mode }

    mutating func select(_ mode: CarLifeConnectionMode) {
        guard mode != selectedMode else { return }
        stop()
        selectedMode = mode
    }

    @discardableResult
    mutating func start() -> Int {
        generation += 1
        activeMode = selectedMode
        return generation
    }

    mutating func stop() {
        generation += 1
        activeMode = nil
    }

    func accepts(mode: CarLifeConnectionMode, generation: Int) -> Bool {
        activeMode == mode && self.generation == generation
    }
}

enum CarLifeAccessoryProtocols {
    /// Microchip MPLAB Connect Configurator User Guide, DS50002634D, figure 3-47.
    /// Case-sensitive. The older guessed names below are not aliases for this protocol.
    static let vehicleProtocol = "com.baidu.CarLifeVehicleProtocol"
    /// Exact matching only. An app bundle id is not evidence of an accessory protocol.
    ///
    /// The head unit may report several protocols at once, and another app on the phone can
    /// declare the same generic ones. The order returned here is the order `EASession` is
    /// attempted in. This order affects sessions opened by THIS app, not which app iOS
    /// launches on insertion. A prompt naming Baidu is not authorization for this app.
    static func matching(declared: [String], reported: [String]) -> [String] {
        prioritised(declared.filter { reported.contains($0) })
    }

    /// Documented CarLife protocol first; keep old candidates as exact-match fallbacks.
    static func prioritised(_ protocols: [String]) -> [String] {
        func rank(_ name: String) -> Int {
            if name == vehicleProtocol { return 0 }
            if name.contains("honda") { return 1 }
            if name.hasSuffix(".iphone") || name.hasSuffix(".ios") { return 2 }
            return 3
        }
        var seen = Set<String>()
        return protocols
            .enumerated()
            .sorted { lhs, rhs in
                let left = rank(lhs.element), right = rank(rhs.element)
                // Stable within a rank so the declared order still decides ties.
                return left == right ? lhs.offset < rhs.offset : left < right
            }
            .map(\.element)
            .filter { seen.insert($0).inserted }
    }
}

enum CarLifeWiredDiagnostics {
    static func waitingReason(accessoryCount: Int, hasMatch: Bool, elapsed: Double) -> String {
        if accessoryCount == 0 {
            return elapsed < 10 ? "等待 iOS 提供 USB 配件，请插入车机 CarLife 数据口"
                : "iOS 尚未提供可通信的 USB 配件。若刚打开百度 CarLife+，请返回型格CarLife，重新插拔并保持本 App 前台。"
        }
        if !hasMatch { return "USB 配件可见，但通信协议尚未匹配；等待认证，详情已记录到日志" }
        return "USB 配件可见，等待本 App 打开通信会话；若百度 App 已连接，请先断开后重新插拔"
    }
}

enum CarLifeHandshakePhase {
    static func title(_ phase: String) -> String {
        switch phase {
        case "awaiting_version": return "等待车机版本"
        case "version_matched": return "版本已匹配"
        case "device_sent": return "已报设备信息"
        case "auth_answered": return "已回答挑战"
        case "auth_accepted": return "认证已响应"
        case "phone_verified": return "车机已接受手机校验"
        case "established": return "已建立会话"
        case "video_negotiated": return "已协商画面"
        case "video_requested": return "车机已请求画面"
        case "streaming": return "正在发送测试画面"
        case "video_stopped": return "车机已暂停画面"
        default: return "握手中"
        }
    }

    static func parse(_ diagnostic: String) -> String? {
        guard diagnostic.contains("phase_changed"),
              let range = diagnostic.range(of: "phase=", options: .backwards) else { return nil }
        return diagnostic[range.upperBound...].split(separator: " ").first.map(String.init)
    }
}
