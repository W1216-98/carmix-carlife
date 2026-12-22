import Foundation

enum CarLifeRoutingError: Error, Equatable { case invalidLocalAddress }

/// Minimal exclusions: never bypass all of 10/8, 172.16/12 or 192.168/16, which may carry company traffic.
struct CarLifeLocalRouting: Equatable {
    let phoneAddress: String
    let headUnitAddress: String?
    var addresses: [String] {
        var result = [phoneAddress]
        if let headUnitAddress, !result.contains(headUnitAddress) { result.append(headUnitAddress) }
        return result
    }
    var excludedRoutes: [String] {
        addresses.map { $0 + "/32" } + ["127.0.0.1/32", "224.0.0.251/32", "::1/128", "ff02::fb/128"]
    }
    var ruleLines: [String] {
        addresses.map { "IP-CIDR,\($0)/32,DIRECT,no-resolve" } + [
            "IP-CIDR,127.0.0.1/32,DIRECT,no-resolve", "IP-CIDR,224.0.0.251/32,DIRECT,no-resolve",
            "IP-CIDR6,::1/128,DIRECT,no-resolve", "IP-CIDR6,ff02::fb/128,DIRECT,no-resolve"]
    }
    init(phoneAddress: String, headUnitAddress: String? = nil) throws {
        guard Self.isPrivateIPv4(phoneAddress) else { throw CarLifeRoutingError.invalidLocalAddress }
        if let headUnitAddress, !Self.isPrivateIPv4(headUnitAddress) { throw CarLifeRoutingError.invalidLocalAddress }
        self.phoneAddress = phoneAddress; self.headUnitAddress = headUnitAddress
    }
    static func isPrivateIPv4(_ value: String) -> Bool {
        let pieces = value.split(separator: ".", omittingEmptySubsequences: false)
        guard pieces.count == 4 else { return false }
        let octets = pieces.compactMap { part -> UInt8? in
            guard !part.isEmpty, part.allSatisfy({ $0.isASCII && $0.isNumber }), part.count == 1 || part.first != "0" else { return nil }
            return UInt8(part)
        }
        guard octets.count == 4 else { return false }
        return octets[0] == 10 || (octets[0] == 172 && (16...31).contains(octets[1])) || (octets[0] == 192 && octets[1] == 168)
    }
    /// A merge fragment, deliberately not a complete profile: no nodes, DNS, FINAL rule or subscription.
    var fragment: String {
        """
        # 型格 CarLife — 只合并到现有配置，不作为完整配置替换公司配置
        # 在 Shadowrocket 使用“配置”路由模式；合并后需要断开再连接一次。
        # Wi-Fi / 手机 IP 改变后重新生成。公司节点、DNS、代理规则和 FINAL 不改。
        # 将下列路由追加到现有 [General] 的 tun-excluded-routes；不要覆盖原有值。
        [General]
        tun-excluded-routes = \(excludedRoutes.joined(separator: ", "))

        # 将下列精确地址规则放到 [Rule] 的广泛匹配规则之前；保留原有公司规则。
        [Rule]
        \(ruleLines.joined(separator: "\n"))
        """ + "\n"
    }
}
