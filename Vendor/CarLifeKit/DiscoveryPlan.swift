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
    private var cursor = 0
    private var key: [String] = []
    private var explicit: String?

    mutating func update(explicit: String?, gateway: String?, own: [String], networks: [CarLifeIPv4Network]) {
        let trimmed = explicit?.trimmingCharacters(in: .whitespacesAndNewlines)
        let manual = trimmed.flatMap { $0.isEmpty ? nil : $0 }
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
            if seen.insert(address).inserted { result.append(address) }
        }
        if let manual { add(manual) }
        else {
            if let actualGateway { add(actualGateway) }
            // Wi-Fi is first on iOS; macOS test hosts may have several attached en* LANs.
            for network in networks { for host in network.discoveryHosts { add(host) } }
        }
        targets = result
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
