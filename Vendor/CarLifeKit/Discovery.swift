// UDP discovery probes: the head unit listens for one and then opens the TCP channels.

import Foundation

/// The probe the reference implementations send before the head unit connects.
///
/// The head unit never learns the phone's address on its own: the phone announces itself
/// with a one-byte datagram, and only then does the head unit connect to the seven TCP ports.
/// Without this the seven listeners sit idle forever.
enum CarLifeDiscovery {
    /// 7999 is what the OpenXPlay stream sends; 10010 is what the HiSilicon SDK documents.
    /// Both are sent because firmware generations disagree on the port.
    ///
    /// The Baidu vehicle app's USB path for an iPhone (`IphoneUsbTethering`) listens on the SAME
    /// 7999 as its Wi-Fi path (`CommonParams.BOARDCAST_WIFI_PORT`) and then dials the phone's
    /// TCP ports. `BOARDCAST_NCM_PORT` is 7998, declared in `CommonParams` but never bound by
    /// either connect manager, so it is sent only as a harmless extra candidate.
    static let ports: [UInt16] = [7999, 7998, 10010]
    /// The whole payload is a single 0x01 byte; the source address is the real message.
    static let probe: [UInt8] = [1]
    /// The reference sender repeats the probe every two seconds until it is authenticated.
    static let intervalSeconds: Double = 2

    /// Some receivers ignore the beacon and instead query the phone on 8999 themselves.
    static let queryPort: UInt16 = 8999
    /// A receiver's query has to carry this key before the phone answers.
    static let queryKey = "carlifehost"
    /// The phone's own name, so a receiver can tell which implementation answered.
    static let hostName = "carlife"
    /// The status a ready phone reports.
    static let readyStatus = "ready"
    /// The reply body, byte for byte.
    static let readyReply = "{\"carlifehost\":\"carlife\",\"status\":\"ready\"}"

    /// True when a received datagram is a receiver asking the phone to identify itself.
    static func isQuery(_ payload: Data) -> Bool {
        guard let text = String(data: payload, encoding: .utf8) else { return false }
        guard text.contains(queryKey) else { return false }
        // Two phone-side implementations must not bounce ready replies at each other.
        guard let json = try? JSONSerialization.jsonObject(with: payload) as? [String: Any] else {
            return true
        }
        return json["status"] as? String != readyStatus
    }

    /// The reply for a query, or nil when the datagram is not a query at all.
    static func reply(to payload: Data) -> Data? {
        guard isQuery(payload) else { return nil }
        return Data(readyReply.utf8)
    }

    /// Legacy small candidate helper. The live server uses CarLifeDiscoveryPlan instead:
    /// the router and the CarLife receiver need not be the same address.
    static func hostAddresses(own: [String]) -> [String] {
        var result: [String] = []
        var seen = Set<String>()
        func add(_ address: String) {
            guard !address.isEmpty, !own.contains(address), !seen.contains(address) else { return }
            seen.insert(address)
            result.append(address)
        }
        for entry in networkProvider() {
            // The access point conventionally sits at the first usable address.
            if let first = entry.hosts.first { add(first) }
            for host in entry.hosts.prefix(8) { add(host) }
        }
        return result
    }

    /// A fallback candidate, NOT a measured gateway. The actual gateway is supplied by
    /// NWPath.gateways through CarLifeWiFiPathMonitor; discovery must not pin itself to .1.
    static func firstCandidateAddress() -> String {
        networks().first?.hosts.first ?? ""
    }

    /// The sweep is derived from `networks`, which an injectable provider can replace in tests.
    nonisolated(unsafe) static var networkProvider: () -> [(broadcast: String, hosts: [String])] = {
        CarLifeDiscovery.networks()
    }

    /// Kept for the small legacy target helper. The live server uses the rotating plan.
    static func networks() -> [(broadcast: String, hosts: [String])] {
        attachedNetworks().map { ($0.broadcast, $0.discoveryHosts) }
    }

    nonisolated(unsafe) static var attachedNetworkProvider: () -> [CarLifeIPv4Network] = {
        CarLifeDiscovery.attachedNetworks()
    }

    /// Current Wi-Fi IPv4 *and netmask*. No cellular, VPN or iPhone-hotspot bridge sweep.
    static func attachedNetworks() -> [CarLifeIPv4Network] {
        var found: [CarLifeIPv4Network] = []
        var interfaces: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&interfaces) == 0, let first = interfaces else { return found }
        defer { freeifaddrs(interfaces) }
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let current = cursor {
            defer { cursor = current.pointee.ifa_next }
            let flags = Int32(current.pointee.ifa_flags)
            let name = String(cString: current.pointee.ifa_name)
            #if os(iOS)
            guard name == "en0" || name.hasPrefix("bridge100") else { continue }
            #else
            guard name.hasPrefix("en") || name.hasPrefix("bridge100") else { continue }
            #endif
            guard flags & IFF_UP == IFF_UP, flags & IFF_LOOPBACK == 0,
                  let address = current.pointee.ifa_addr, address.pointee.sa_family == UInt8(AF_INET),
                  let mask = current.pointee.ifa_netmask else { continue }
            let ip = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                UInt32(bigEndian: $0.pointee.sin_addr.s_addr)
            }
            let netmask = mask.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                UInt32(bigEndian: $0.pointee.sin_addr.s_addr)
            }
            func text(_ value: UInt32) -> String {
                "\(value >> 24).\((value >> 16) & 255).\((value >> 8) & 255).\(value & 255)"
            }
            if let network = CarLifeIPv4Network(interfaceName: name, address: text(ip), netmask: text(netmask)) {
                found.append(network)
            }
        }
        return found
    }

    /// Legacy target-list adapter. The live server never supplies broadcast targets and
    /// uses the rotating plan, not this helper's short first-host list.
    static func targets(explicit: String?, broadcasts: [String]) -> [String] {
        if let explicit, !explicit.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return [explicit]
        }
        var seen = Set<String>()
        var ordered: [String] = []
        // An explicit broadcast list is still honoured when a caller supplies one, because a
        // build signed with the multicast entitlement can use it.
        for address in broadcasts where !seen.contains(address) {
            seen.insert(address)
            ordered.append(address)
        }
        for address in hostAddresses(own: []) where !seen.contains(address) {
            seen.insert(address)
            ordered.append(address)
        }
        return ordered
    }

    /// IPv4 broadcast addresses of every interface that is up and not a loopback.
    ///
    /// Darwin keeps the broadcast address in `ifa_dstaddr` and only fills it when the
    /// interface carries `IFF_BROADCAST`.
    static func broadcastAddresses() -> [String] {
        var addresses: [String] = []
        var interfaces: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&interfaces) == 0, let first = interfaces else { return addresses }
        defer { freeifaddrs(interfaces) }
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let current = cursor {
            let flags = Int32(current.pointee.ifa_flags)
            let family = current.pointee.ifa_addr?.pointee.sa_family
            if flags & IFF_UP == IFF_UP, flags & IFF_LOOPBACK == 0,
               flags & IFF_BROADCAST == IFF_BROADCAST, family == UInt8(AF_INET),
               let broad = current.pointee.ifa_dstaddr {
                var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                let result = getnameinfo(
                    broad, socklen_t(broad.pointee.sa_len),
                    &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST
                )
                if result == 0 { addresses.append(String(cString: host)) }
            }
            cursor = current.pointee.ifa_next
        }
        return addresses
    }

    /// IPv4 addresses of every interface that is up and not a loopback, with their names.
    static func interfaceAddresses() -> [(name: String, address: String)] {
        var found: [(String, String)] = []
        var interfaces: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&interfaces) == 0, let first = interfaces else { return found }
        defer { freeifaddrs(interfaces) }
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let current = cursor {
            let flags = Int32(current.pointee.ifa_flags)
            let family = current.pointee.ifa_addr?.pointee.sa_family
            if flags & IFF_UP == IFF_UP, flags & IFF_LOOPBACK == 0, family == UInt8(AF_INET),
               let addr = current.pointee.ifa_addr {
                var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(
                    addr, socklen_t(addr.pointee.sa_len),
                    &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST
                ) == 0 {
                    found.append((String(cString: current.pointee.ifa_name), String(cString: host)))
                }
            }
            cursor = current.pointee.ifa_next
        }
        return found
    }
}

enum CarLifeProberError: Error, Equatable {
    case socketFailed(Int32)
}

/// One UDP socket that repeats the discovery probe to a target list.
final class CarLifeProber {
    private var handle: Int32 = -1
    private let lock = NSLock()

    init() throws {
        let created = socket(AF_INET, SOCK_DGRAM, 0)
        guard created >= 0 else { throw CarLifeProberError.socketFailed(errno) }
        var yes: Int32 = 1
        setsockopt(created, SOL_SOCKET, SO_BROADCAST, &yes, socklen_t(MemoryLayout<Int32>.size))
        handle = created
    }

    deinit { close() }

    /// Sends the probe to every target and port; returns the targets that could not be sent to.
    @discardableResult
    func send(targets: [String], ports: [UInt16] = CarLifeDiscovery.ports) -> [String] {
        lock.lock()
        defer { lock.unlock() }
        guard handle >= 0 else { return targets }
        var failed: [String] = []
        for target in targets {
            var destination = sockaddr_in()
            destination.sin_family = sa_family_t(AF_INET)
            destination.sin_addr.s_addr = inet_addr(target)
            guard destination.sin_addr.s_addr != INADDR_NONE else { failed.append(target); continue }
            var reached = false
            for port in ports {
                destination.sin_port = port.bigEndian
                let sent = withUnsafePointer(to: &destination) { pointer in
                    pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sock in
                        sendto(
                            handle, CarLifeDiscovery.probe, CarLifeDiscovery.probe.count, 0,
                            sock, socklen_t(MemoryLayout<sockaddr_in>.size)
                        )
                    }
                }
                if sent == CarLifeDiscovery.probe.count { reached = true }
            }
            if !reached { failed.append(target) }
        }
        return failed
    }

    /// v2.2.9（追加单 P0-1c）：把探测 socket 钉在 Wi-Fi 接口上。
    /// 手机同时开着 VPN 时默认路由不在 en0，sendto 会直接 ENETUNREACH ——
    /// 日志里的 discovery_unreachable 不是「发出去没人应答」，是根本发不出去。
    /// 绑定后包一定从 en0 出去，targets 才真正抵达车机。
    private(set) var boundInterface: String?
    func bind(interface name: String?) {
        lock.lock()
        defer { lock.unlock() }
        guard handle >= 0, let name, !name.isEmpty else { return }
        let index = if_nametoindex(name)
        guard index != 0 else { return }
        var value = index
        let result = setsockopt(handle, IPPROTO_IP, IP_BOUND_IF, &value,
                                socklen_t(MemoryLayout<UInt32>.size))
        boundInterface = result == 0 ? name : nil
    }

    func close() {
        lock.lock()
        defer { lock.unlock() }
        guard handle >= 0 else { return }
        Darwin.close(handle)
        handle = -1
    }
}

/// Answers receivers that query the phone on 8999 instead of waiting for the beacon.
final class CarLifeQueryResponder {
    private var handle: Int32 = -1
    private let lock = NSLock()
    private(set) var replies = 0
    private(set) var boundPort: UInt16 = 0

    init(port: UInt16 = CarLifeDiscovery.queryPort) throws {
        let created = socket(AF_INET, SOCK_DGRAM, 0)
        guard created >= 0 else { throw CarLifeProberError.socketFailed(errno) }
        var reuse: Int32 = 1
        setsockopt(created, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
        var bound = sockaddr_in()
        bound.sin_family = sa_family_t(AF_INET)
        bound.sin_addr.s_addr = INADDR_ANY
        bound.sin_port = port.bigEndian
        let result = withUnsafePointer(to: &bound) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(created, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard result == 0 else {
            Darwin.close(created)
            throw CarLifeProberError.socketFailed(errno)
        }
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        withUnsafeMutablePointer(to: &bound) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                _ = getsockname(created, $0, &length)
            }
        }
        boundPort = UInt16(bigEndian: bound.sin_port)
        var flags = fcntl(created, F_GETFL, 0)
        flags |= O_NONBLOCK
        _ = fcntl(created, F_SETFL, flags)
        handle = created
    }

    deinit { close() }

    /// True when `peer` is on one of the phone's own networks, or is the configured target.
    func accepts(peer: String, target: String?, own: [String]) -> Bool {
        guard !own.contains(peer) else { return false }
        if let target, !target.isEmpty { return target == peer }
        return CarLifeDiscovery.attachedNetworkProvider().contains { $0.contains(peer: peer) }
    }

    /// Drains up to `limit` datagrams; returns one entry per query answered.
    @discardableResult
    func drain(limit: Int = 32, target: String? = nil, own: [String] = []) -> [(peer: String, port: UInt16)] {
        lock.lock()
        defer { lock.unlock() }
        guard handle >= 0 else { return [] }
        var answered: [(String, UInt16)] = []
        for _ in 0..<limit {
            var address = sockaddr_in()
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            var buffer = [UInt8](repeating: 0, count: 2048)
            let count = withUnsafeMutablePointer(to: &address) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    recvfrom(handle, &buffer, buffer.count, 0, $0, &length)
                }
            }
            guard count > 0 else { return answered }
            guard let host = inet_ntoa(address.sin_addr) else { continue }
            let peer = String(cString: host)
            guard accepts(peer: peer, target: target, own: own) else { continue }
            guard let reply = CarLifeDiscovery.reply(to: Data(buffer.prefix(count))) else { continue }
            let sent = reply.withUnsafeBytes { bytes in
                withUnsafePointer(to: &address) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        sendto(handle, bytes.baseAddress, bytes.count, 0, $0, length)
                    }
                }
            }
            if sent == reply.count {
                replies += 1
                answered.append((peer, UInt16(bigEndian: address.sin_port)))
            }
        }
        return answered
    }

    func close() {
        lock.lock()
        defer { lock.unlock() }
        guard handle >= 0 else { return }
        Darwin.close(handle)
        handle = -1
    }
}
