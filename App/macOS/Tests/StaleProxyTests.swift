import Foundation
import GreedMacNet
import Testing

@Suite struct StaleProxyTests {
    typealias Service = (id: String, name: String?, proxies: [String: PlistValue])

    static func service(_ id: String, _ name: String?, _ pairs: [String: PlistValue]) -> Service { (id, name, pairs) }

    static let greedProxies: [String: PlistValue] = [
        "HTTPEnable": .int(1), "HTTPProxy": .string("127.0.0.1"), "HTTPPort": .int(47080),
        "HTTPSEnable": .int(1), "HTTPSProxy": .string("127.0.0.1"), "HTTPSPort": .int(47080),
        "SOCKSEnable": .int(1), "SOCKSProxy": .string("127.0.0.1"), "SOCKSPort": .int(47080),
    ]

    @Test func findsAllThreeProtocols() {
        let found = StaleProxyDetector.find(in: [Self.service("A", "Wi-Fi", Self.greedProxies)])
        #expect(found == [StaleProxy(serviceID: "A", serviceName: "Wi-Fi", protocols: ["HTTP", "HTTPS", "SOCKS"], port: 47080)])
    }

    @Test func ignoresOtherProxiesAndDisabledOnes() {
        let other: [String: PlistValue] = ["HTTPEnable": .int(1), "HTTPProxy": .string("10.0.0.5"), "HTTPPort": .int(8080)]
        let wrongPort: [String: PlistValue] = ["SOCKSEnable": .int(1), "SOCKSProxy": .string("127.0.0.1"), "SOCKSPort": .int(1080)]
        var off = Self.greedProxies
        for key in ["HTTPEnable", "HTTPSEnable", "SOCKSEnable"] { off[key] = .int(0) }
        let found = StaleProxyDetector.find(in: [
            Self.service("A", "Other", other), Self.service("B", "Wrong port", wrongPort), Self.service("C", "Off", off), Self.service("D", "Empty", [:]),
        ])
        #expect(found.isEmpty)
    }

    @Test func fallbackPortsCountAndNamesFallBackToTheID() {
        var proxies = Self.greedProxies
        proxies["SOCKSPort"] = .int(47083)
        let found = StaleProxyDetector.find(in: [Self.service("ID-1", nil, ["SOCKSEnable": .int(1), "SOCKSProxy": .string("127.0.0.1"), "SOCKSPort": .int(47083)])])
        #expect(found.first?.serviceName == "ID-1")
        #expect(found.first?.protocols == ["SOCKS"])
        #expect(found.first?.port == 47083)
    }

    @Test func sortedByName() {
        let found = StaleProxyDetector.find(in: [Self.service("2", "Zed", Self.greedProxies), Self.service("1", "Alpha", Self.greedProxies)])
        #expect(found.map(\.serviceName) == ["Alpha", "Zed"])
    }
}
