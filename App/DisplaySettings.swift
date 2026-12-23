import SwiftUI

/// 画质参数：帧率、分辨率、方向、画面尺寸。
/// 每种都能选「自动」（完全听车机的）或「手动/自定义」（用这里填的）。
struct DisplayProfile: Codable, Equatable {
    enum Mode: String, Codable, CaseIterable, Identifiable {
        case auto
        case manual
        var id: String { rawValue }
        var title: String { self == .auto ? "自动" : "手动" }
    }

    var fpsMode: Mode = .auto
    var fps: Int = 30
    var resolutionMode: Mode = .auto
    var width: Int = 1280
    var height: Int = 720
    /// 自动 / 横屏 / 竖屏
    var orientation: String = "auto"
    /// 自动 / 铺满 / 原始
    var canvas: String = "auto"

    var resolutionText: String {
        resolutionMode == .auto ? "自动" : "\(width) × \(height)"
    }
    var fpsText: String {
        fpsMode == .auto ? "自动" : "\(fps) fps"
    }
    var orientationText: String {
        switch orientation {
        case "landscape": return "横屏"
        case "portrait": return "竖屏"
        default: return "自动"
        }
    }
    var canvasText: String {
        switch canvas {
        case "fill": return "铺满"
        case "native": return "原始比例"
        default: return "自动"
        }
    }

    /// 交给引擎的覆盖值；0 表示这一项跟随车机。
    var engineWidth: Int { resolutionMode == .auto ? 0 : width }
    var engineHeight: Int { resolutionMode == .auto ? 0 : height }
    var engineFPS: Int { fpsMode == .auto ? 0 : fps }
}

final class DisplayStore: ObservableObject {
    private static let key = "carmix.display.profile"

    @Published var profile: DisplayProfile {
        didSet { save() }
    }

    init() {
        if let data = UserDefaults.standard.data(forKey: DisplayStore.key),
           let saved = try? JSONDecoder().decode(DisplayProfile.self, from: data) {
            profile = saved
        } else {
            profile = DisplayProfile()
        }
    }

    func apply(_ new: DisplayProfile) {
        profile = new
    }

    private func save() {
        if let data = try? JSONEncoder().encode(profile) {
            UserDefaults.standard.set(data, forKey: DisplayStore.key)
        }
    }
}

// MARK: - 车型库

struct VehicleModel: Codable, Equatable, Identifiable, Hashable {
    var id = UUID()
    var brand: String
    var name: String
    var width: Int
    var height: Int
    var fps: Int
    var isCustom = false

    var display: String { name }
    var sizeText: String { "\(width) × \(height) · \(fps) fps" }
}

enum VehicleCatalog {
    static let builtin: [(String, [(String, Int, Int, Int)])] = [
        ("无", []),
        ("小鹏", [("G6", 1280, 720, 30), ("G9", 1920, 720, 30), ("P7i", 1280, 720, 30), ("X9", 1920, 1080, 30)]),
        ("特斯拉", [("Model 3", 1920, 720, 30), ("Model Y", 1920, 720, 30), ("Model S", 1920, 720, 30), ("Model X", 1920, 720, 30)]),
        ("极氪", [("001", 1920, 720, 30), ("007", 1280, 720, 30), ("X", 1280, 720, 30), ("009", 1920, 720, 30)]),
        ("蔚来", [("ET5", 1280, 720, 30), ("ET7", 1280, 720, 30), ("ES6", 1280, 720, 30), ("EC6", 1280, 720, 30)]),
        ("零跑", [("C10", 1280, 720, 30), ("C11", 1280, 720, 30), ("T03", 1024, 600, 30)]),
        ("名爵", [("MG4", 1280, 720, 30), ("MG5", 1024, 600, 30), ("MG7", 1280, 720, 30), ("ZS", 1024, 600, 30)]),
        ("长城", [("哈弗 M6 Plus", 1920, 720, 30), ("哈弗 H6", 1280, 720, 30), ("坦克 300", 1280, 720, 30), ("欧拉好猫", 1024, 600, 30)]),
        ("飞凡", [("F7", 1280, 720, 30), ("R7", 1280, 720, 30)]),
        ("东风日产", [("轩逸", 1024, 600, 30), ("天籁", 1280, 720, 30), ("逍客", 1024, 600, 30)]),
        ("智己", [("L6", 1280, 720, 30), ("LS6", 1280, 720, 30), ("LS7", 1920, 720, 30)]),
        ("荣威", [("RX5", 1024, 600, 30), ("i5", 1024, 600, 30), ("D7", 1280, 720, 30)]),
        ("广汽本田", [("雅阁", 1280, 720, 30), ("型格", 1280, 720, 30), ("皓影", 1280, 720, 30)]),
        ("东风本田", [("思域", 1280, 720, 30), ("CR-V", 1280, 720, 30)]),
        ("吉利", [("星瑞", 1920, 720, 30), ("星越 L", 1920, 720, 30), ("博越", 1280, 720, 30)]),
        ("比亚迪", [("秦 Plus", 1280, 720, 30), ("宋 Plus", 1280, 720, 30), ("汉", 1920, 720, 30)])
    ]

    static var brands: [String] { builtin.map(\.0) }

    static func models(of brand: String) -> [VehicleModel] {
        guard let entry = builtin.first(where: { $0.0 == brand }) else { return [] }
        return entry.1.map { VehicleModel(brand: brand, name: $0.0, width: $0.1, height: $0.2, fps: $0.3) }
    }

    static func allBuiltin() -> [VehicleModel] {
        builtin.flatMap { brand, list in
            list.map { VehicleModel(brand: brand, name: $0.0, width: $0.1, height: $0.2, fps: $0.3) }
        }
    }
}

final class VehicleStore: ObservableObject {
    private static let key = "carmix.vehicles.custom"
    private static let selectedKey = "carmix.vehicles.selected"

    @Published var custom: [VehicleModel] = [] {
        didSet { save() }
    }
    /// 当前选中的车型名（用于列表打勾）。
    @Published var selectedName: String? {
        didSet { UserDefaults.standard.set(selectedName, forKey: VehicleStore.selectedKey) }
    }

    init() {
        selectedName = UserDefaults.standard.string(forKey: VehicleStore.selectedKey)
        if let data = UserDefaults.standard.data(forKey: VehicleStore.key),
           let saved = try? JSONDecoder().decode([VehicleModel].self, from: data) {
            custom = saved
        }
    }

    func add(_ model: VehicleModel) {
        var copy = model
        copy.isCustom = true
        custom.append(copy)
        save()
    }

    func remove(_ model: VehicleModel) {
        custom.removeAll { $0.id == model.id }
        if selectedName == model.name { selectedName = nil }
    }

    func search(_ text: String) -> [VehicleModel] {
        let key = text.trimmingCharacters(in: .whitespaces)
        guard !key.isEmpty else { return [] }
        let pool = VehicleCatalog.allBuiltin() + custom
        return pool.filter { $0.name.localizedCaseInsensitiveContains(key) || $0.brand.localizedCaseInsensitiveContains(key) }
    }

    private func save() {
        if let data = try? JSONEncoder().encode(custom) {
            UserDefaults.standard.set(data, forKey: VehicleStore.key)
        }
    }
}
