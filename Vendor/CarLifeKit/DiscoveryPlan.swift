import Foundation

/// A validated attached LAN, not the default (possibly VPN/cellular) route.
struct CarLifeIPv4Network: Equatable {
    let interfaceName: String
    let address: String
    let netmask: String
    private let ip: UInt32
    private let mask: UInt32

    init?(interfaceName: String, address: String, netmask: String) {
        guard interfaceName.hasPrefix("en") || interfaceName.hasPrefix("bridge100"),
              CarLifeLocalRouting.isPrivateIPv4(address),
              let ip = Self.number(address), let mask = Self.number(netmask),
              mask >= 0xFFFF_0000, mask <= 0xFFFF_FFFC,
              (~mask & (~mask &+ 1)) == 0 else { return nil }
        let base = ip & mask, broadcast = base | ~mask
        guard ip > base, ip < broadcast else { return nil }
        self.interfaceName = interfaceName; self.address = address; self.netmask = netmask
        self.ip = ip; self.mask = mask
    }

    var broadcast: String { Self.text((ip & mask) | ~mask) }
    var signature: String { "\(interfaceName):\(address)/\(netmask)" }

    func contains(peer: String) -> Bool {
        guard let value = Self.number(peer) else { return false }
        let base = ip & mask
        return value != ip && value > base && value < (base | ~mask)
    }

    /// At most one /24 per interface. Wider LANs still admit the *real* gateway, even if it
    /// is outside this window; they must not expand into a 65,534-address sweep.
    var discoveryHosts: [String] {
        let windowMask = max(mask, 0xFFFF_FF00)
        let base = ip & windowMask, end = base | ~windowMask
        return ((base + 1)..<end).filter { $0 != ip }.map(Self.text)
    }

    private static func number(_ value: String) -> UInt32? {
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        var result: UInt32 = 0
        for part in parts {
            guard !part.isEmpty, part.count == 1 || part.first != "0",
                  part.allSatisfy({ $0.isASCII && $0.isNumber }), let byte = UInt8(part) else { return nil }
            result = (result << 8) | UInt32(byte)
        }
        return result
    }
    private static func text(_ value: UInt32) -> String {
        "\(value >> 24).\((value >> 16) & 255).\((value >> 8) & 255).\(value & 255)"
    }
}

struct CarLifeDiscoveryProgress: Equatable {
    var gateway: String?
    var attempted: Int
    var total: Int
    var round: Int
    var manual: Bool

    var summary: String {
        if manual { return "手动地址 · 等待车机回连" }
        guard total > 0 else { return "等待加入车机热点，无需填写 IP" }
        let prefix = gateway.map { "网关 \($0) 优先" } ?? "网关未报告，自动寻找"
        return "\(prefix) · 本轮 \(attempted)/\(total) · 第 \(round) 轮（探测不代表已连接）"
    }
}

/// A gateway is a preference, NEVER an explicit target. Each two-second tick sends no more
/// than 32 candidates plus the gateway; a late (.254) receiver is reached without manual IP.
struct CarLifeDiscoveryPlan {
    static let batchSize = 32
    private(set) var targets: [String] = []
    private(set) var preferredGateway: String?
    private(set) var round = 1
    /// v2.2.7（用户修正单 P1）：targets 的来源与被过滤掉的地址，供 target_pool_validation 落盘。
    private(set) var lastSource = "none"
    private(set) var lastRejected: [String] = []
    private var cursor = 0
    private var key: [String] = []
    private var explicit: String?

    /// v2.2.7（用户修正单 P0）：回环 / 未指定 / 非 IPv4 一律不能进目标池。
    /// 2.2.6 实测 targets=["127.0.0.1"] 就是这条没把住 —— 探测「发了」，发给本机，
    /// 车机收不到任何单播邀请，只能等它自己周期性来连，于是时好时坏。
    static func isLoopbackOrUnspecified(_ address: String) -> Bool {
        if address.isEmpty || address == "0.0.0.0" || address == "::1" { return true }
        if address.hasPrefix("127.") { return true }
        let parts = address.split(separator: ".")
        guard parts.count == 4, parts.allSatisfy({ UInt8($0) != nil }) else { return true }
        return false
    }

    mutating func update(explicit: String?, gateway: String?, own: [String], networks: [CarLifeIPv4Network]) {
        let trimmed = explicit?.trimmingCharacters(in: .whitespacesAndNewlines)
        var rejected: [String] = []
        var manual = trimmed.flatMap { $0.isEmpty ? nil : $0 }
        if let value = manual, Self.isLoopbackOrUnspecified(value) {
            // 脏的显式目标不静默兜底成 127，直接退回自动扫描（有 attached LAN 就扫网段）。
            rejected.append(value)
            manual = nil
        }
        let actualGateway = gateway.flatMap { candidate in
            !own.contains(candidate) && networks.contains(where: { $0.contains(peer: candidate) }) ? candidate : nil
        }
        let newKey = [manual ?? "", actualGateway ?? ""] + own.sorted() + networks.map(\.signature).sorted()
        guard newKey != key else { return }
        key = newKey; cursor = 0; round = 1; self.explicit = manual
        preferredGateway = manual == nil ? actualGateway : nil
        var seen = Set(own)
        var result: [String] = []
        func add(_ address: String) {
            if Self.isLoopbackOrUnspecified(address) { rejected.append(address); return }
            if seen.insert(address).inserted { result.append(address) }
        }
        if let manual {
            add(manual)
            lastSource = "explicit"
        } else {
            if let actualGateway { add(actualGateway); lastSource = "gateway+subnet" }
            else { lastSource = "subnet_scan" }
            // Wi-Fi is first on iOS; macOS test hosts may have several attached en* LANs.
            for network in networks { for host in network.discoveryHosts { add(host) } }
        }
        targets = result
        // 最后一道硬断言：池里绝不允许残留回环，空了也宁可空着（下一轮重算），不拿 127 占位。
        targets.removeAll { Self.isLoopbackOrUnspecified($0) }
        lastRejected = Array(Set(rejected)).sorted()
    }

    mutating func nextBatch() -> [String] {
        guard !targets.isEmpty else { return [] }
        if explicit != nil { cursor = targets.count; return targets }
        if cursor == targets.count { cursor = 0; round += 1 }
        let end = min(cursor + Self.batchSize, targets.count)
        var batch = Array(targets[cursor..<end]); cursor = end
        if let preferredGateway, !batch.contains(preferredGateway) { batch.insert(preferredGateway, at: 0) }
        return batch
    }

    var progress: CarLifeDiscoveryProgress {
        CarLifeDiscoveryProgress(gateway: preferredGateway, attempted: cursor, total: targets.count,
                                 round: round, manual: explicit != nil)
    }
}
