import Foundation
import GreedMacNet

/// A network service whose proxy settings still point at a port Greed listens on.
nonisolated struct StaleProxy: Equatable, Sendable {
    var serviceID: String
    var serviceName: String
    /// "HTTP", "HTTPS" and "SOCKS", whichever point at Greed.
    var protocols: [String]
    var port: Int
}

nonisolated enum StaleProxyDetector {
    /// Ports the forwarder may have bound: its preferred port and the fallbacks it tries.
    static let greedPorts: ClosedRange<Int> = 47080...47095

    /// Finds enabled HTTP, HTTPS or SOCKS proxies set to 127.0.0.1 on a Greed port. Greed only ever writes those three,
    /// always to 127.0.0.1, so a match is either Greed's leftover or something the user pointed at the same address.
    static func find(in services: [(id: String, name: String?, proxies: [String: PlistValue])], ports: ClosedRange<Int> = greedPorts) -> [StaleProxy] {
        var found: [StaleProxy] = []
        for service in services {
            var hits: [String] = []
            var port = 0
            for (label, key) in [("HTTP", "HTTP"), ("HTTPS", "HTTPS"), ("SOCKS", "SOCKS")] {
                guard isOn(service.proxies["\(key)Enable"]),
                      service.proxies["\(key)Proxy"]?.stringValue == "127.0.0.1",
                      case .int(let p)? = service.proxies["\(key)Port"], ports.contains(p)
                else { continue }
                hits.append(label)
                port = p
            }
            if !hits.isEmpty {
                found.append(StaleProxy(serviceID: service.id, serviceName: service.name ?? service.id, protocols: hits, port: port))
            }
        }
        return found.sorted { $0.serviceName < $1.serviceName }
    }

    private static func isOn(_ value: PlistValue?) -> Bool {
        switch value {
        case .int(let v)?: v != 0
        case .bool(let v)?: v
        default: false
        }
    }
}
