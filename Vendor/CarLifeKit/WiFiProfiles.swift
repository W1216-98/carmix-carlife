import Foundation

/// Non-secret configuration only. Passwords remain in WiFiCredentials/Keychain, keyed by SSID.
struct CarLifeWiFiProfile: Codable, Equatable, Identifiable {
    let id: UUID
    var ssid: String
    var channel: UInt8
    /// v2.0.5r25：网络指纹。iOS 不给第三方 App 读当前 SSID（要 wifi-info entitlement，
    /// 未签名侧载带不上），所以用「上次连这条 Wi-Fi 时的网关 + 自己 IP 的前三段」认网络：
    /// 一打开 App 看到 iPhone 在哪个网里，就自动选中对应的预设并自动连 CarLife。
    var gateway: String?
    var localPrefix: String?
    /// v2.3.4（补充单 P0-2）：网络类型。nil 视同 "wifi"，旧档案不用迁移。
    /// "hotspot" = iPhone 自己开个人热点、车机连 iPhone 那种（172.20.10.x / 网关 172.20.10.1），
    /// 它的网关和网段跟普通 Wi-Fi 完全不同，不能套用 CMCC-4444 那套档案。
    var kind: String?
    /// v2.2.8（最终清单 P0-2a）：这条网络下最后一次成功连上的车机 IP。
    /// 冷启动 / auto_resume 先拿它发单目标探测，别一上来扫 253 个地址（2.2.7 实测首连等了 16 秒）。
    var peer: String?
}

enum CarLifeWiFiProfileError: Error, LocalizedError {
    case invalidName, invalidChannel, duplicateName
    var errorDescription: String? {
        switch self {
        case .invalidName: return "请输入 1～32 字节的 Wi-Fi 名称。"
        case .invalidChannel: return "请输入有效信道，例如 36。"
        case .duplicateName: return "该 Wi-Fi 已保存，请先选择已有配置。"
        }
    }
}

/// Single-record persistence keeps profile list and selection consistent across relaunches.
final class CarLifeWiFiProfileStore {
    private struct Record: Codable { var profiles: [CarLifeWiFiProfile]; var selectedID: UUID? }
    private let defaults: UserDefaults
    private let key = ["xingge", "saved", "wirelessProfiles", "v1"].joined(separator: ".")
    private(set) var profiles: [CarLifeWiFiProfile] = []
    private(set) var selectedID: UUID?
    var selected: CarLifeWiFiProfile? { profiles.first { $0.id == selectedID } }

    init(defaults: UserDefaults) {
        self.defaults = defaults
        if let data = defaults.data(forKey: key), let record = try? JSONDecoder().decode(Record.self, from: data) {
            var ids = Set<UUID>(), names = Set<String>()
            profiles = record.profiles.filter {
                Self.validName($0.ssid) && $0.channel > 0 && ids.insert($0.id).inserted && names.insert($0.ssid).inserted
            }
            selectedID = profiles.contains { $0.id == record.selectedID } ? record.selectedID : profiles.first?.id
        }
    }
    private static func validName(_ name: String) -> Bool {
        !name.isEmpty && name.utf8.count <= 32 && !name.contains("\n") && !name.contains("\r")
    }
    func prepare(id: UUID? = nil, ssid: String, channel: UInt8) throws -> CarLifeWiFiProfile {
        let name = ssid.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.validName(name) else { throw CarLifeWiFiProfileError.invalidName }
        guard channel > 0 else { throw CarLifeWiFiProfileError.invalidChannel }
        let existing = profiles.first { $0.ssid == name }
        if let id, let existing, existing.id != id { throw CarLifeWiFiProfileError.duplicateName }
        return CarLifeWiFiProfile(id: id ?? existing?.id ?? UUID(), ssid: name, channel: channel)
    }
    func commit(_ profile: CarLifeWiFiProfile) {
        if let index = profiles.firstIndex(where: { $0.id == profile.id }) { profiles[index] = profile }
        else { profiles.append(profile) }
        selectedID = profile.id; persist()
    }
    /// 记下这条预设对应的网络指纹（网关 + 本机 IP 前三段）。
    func learnNetwork(id: UUID, gateway: String, prefix: String) {
        guard let index = profiles.firstIndex(where: { $0.id == id }) else { return }
        profiles[index].gateway = gateway
        profiles[index].localPrefix = prefix
        persist()
    }
    /// v2.2.8（最终清单 P0-2a）：把这条网络下车机的 IP 记进档案，冷启动才有单目标可探。
    func learnPeer(id: UUID, peer: String) {
        guard let index = profiles.firstIndex(where: { $0.id == id }) else { return }
        guard profiles[index].peer != peer else { return }
        profiles[index].peer = peer
        persist()
    }
    /// v2.3.0：用户手动删掉某个历史网关时，档案里记着的同值也要清掉，
    /// 否则「探测降级用它兜底」这条路径还会继续打那个地址。返回清掉的档案数。
    @discardableResult func forgetGateway(_ value: String) -> Int {
        let target = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty else { return 0 }
        var cleared = 0
        for index in profiles.indices where profiles[index].gateway == target {
            profiles[index].gateway = nil
            cleared += 1
        }
        if cleared > 0 { persist() }
        return cleared
    }

    /// v2.3.4（补充单 P0-2）：热点档案专用。热点没有 SSID 可读、信道也不由用户填，
    /// 所以只在第一次识别到热点拓扑时建一条，之后按网段复用。
    @discardableResult
    func ensureHotspotProfile(gateway: String, prefix: String) -> CarLifeWiFiProfile? {
        guard !gateway.isEmpty || !prefix.isEmpty else { return nil }
        if let existing = profiles.first(where: { ($0.kind ?? "wifi") == "hotspot" }) {
            var updated = existing
            var changed = false
            if updated.gateway != gateway, !gateway.isEmpty { updated.gateway = gateway; changed = true }
            if updated.localPrefix != prefix, !prefix.isEmpty { updated.localPrefix = prefix; changed = true }
            if changed, let index = profiles.firstIndex(where: { $0.id == existing.id }) {
                profiles[index] = updated
                persist()
            }
            return updated
        }
        var profile = CarLifeWiFiProfile(id: UUID(), ssid: "iPhone 个人热点", channel: 36,
                                         gateway: gateway.isEmpty ? nil : gateway,
                                         localPrefix: prefix.isEmpty ? nil : prefix)
        profile.kind = "hotspot"
        profiles.append(profile)
        // 不在这里抢选中：交给 autoMatch 的 select 分支，避免选中态和 hotspotSSID/信道不一致。
        persist()
        return profile
    }

    /// 按网络类型 + 网关 + 网段找对应预设；找不到返回 nil。
    /// v2.3.4（补充单 P0-2）：先按 kind 分流，热点档案不会被普通 Wi-Fi 顶掉，反过来也一样。
    func match(gateway: String, prefix: String, kind: String) -> CarLifeWiFiProfile? {
        let sameKind = profiles.filter { ($0.kind ?? "wifi") == kind }
        if !gateway.isEmpty, let exact = sameKind.first(where: { $0.gateway == gateway }) { return exact }
        if !prefix.isEmpty, let byPrefix = sameKind.first(where: { $0.localPrefix == prefix }) { return byPrefix }
        return nil
    }

    /// 按网关 / IP 网段找对应预设；找不到返回 nil。
    func match(gateway: String, prefix: String) -> CarLifeWiFiProfile? {
        guard !gateway.isEmpty else { return nil }
        if let exact = profiles.first(where: { $0.gateway == gateway }) { return exact }
        if !prefix.isEmpty, let byPrefix = profiles.first(where: { $0.localPrefix == prefix }) { return byPrefix }
        return nil
    }
    @discardableResult func select(_ id: UUID) -> Bool {
        guard profiles.contains(where: { $0.id == id }) else { return false }
        selectedID = id; persist(); return true
    }
    @discardableResult func remove(_ id: UUID) -> CarLifeWiFiProfile? {
        guard let index = profiles.firstIndex(where: { $0.id == id }) else { return nil }
        let removed = profiles.remove(at: index)
        if selectedID == id { selectedID = profiles.first?.id }
        persist(); return removed
    }
    private func persist() {
        if let data = try? JSONEncoder().encode(Record(profiles: profiles, selectedID: selectedID)) { defaults.set(data, forKey: key) }
    }
}
