import Foundation
import Network

/// Public NWPath gateway enumeration; never infers a router by changing the last IP octet.
final class CarLifeWiFiPathMonitor {
    private let monitor = NWPathMonitor(requiredInterfaceType: .wifi)
    private let queue = DispatchQueue(label: "xingge.wifi.path")
    private var started = false
    var onGateway: ((String?) -> Void)?
    static func privateIPv4Gateway(in endpoints: [NWEndpoint]) -> String? {
        for endpoint in endpoints {
            guard case .hostPort(let host, _) = endpoint, case .ipv4(let address) = host else { continue }
            let value = address.rawValue.map(String.init).joined(separator: ".")
            if CarLifeLocalRouting.isPrivateIPv4(value) { return value }
        }
        return nil
    }
    func start() {
        guard !started else { return }; started = true
        monitor.pathUpdateHandler = { [weak self] path in
            self?.onGateway?(path.status == .satisfied ? Self.privateIPv4Gateway(in: path.gateways) : nil)
        }
        monitor.start(queue: queue)
    }
    deinit { monitor.cancel() }
}
