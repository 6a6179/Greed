import Foundation
import GreedProtocol
import Network
import Testing

@testable import GreedLink

extension LinkTests {
    /// The LAN leg must not require the loopback interface type for a loopback destination (see `LeftoverFlow`). Its
    /// connection also sets `preferNoProxies`, which hides the refusal, so the rule is checked on the parameters
    /// themselves instead of by connecting.
    @Suite struct LeftoverFlowTests {
        private struct NoInterfaces: InterfaceResolver {
            func resolve(name: String) async -> NWInterface? { nil }
            func invalidate(name: String) {}
        }

        private func parameters(host: String) async throws -> NWParameters {
            let candidate = LinkCandidate(host: host, interface: "lo0", origin: .manual, port: 41080)
            return try await TCPLink.connectionParameters(for: candidate, resolver: NoInterfaces())
        }

        @Test func aLoopbackDestinationUnderLo0RequiresNoInterfaceType() async throws {
            let unrequired = NWParameters.tcp.requiredInterfaceType
            for host in ["127.0.0.1", "127.9.9.9", "::1", "::ffff:127.0.0.1"] {
                let p = try await parameters(host: host)
                #expect(p.requiredInterfaceType == unrequired, "\(host) must not require an interface type")
                #expect(p.preferNoProxies)
            }
        }

        @Test func aNonLoopbackDestinationUnderLo0StillRequiresTheLoopbackType() async throws {
            let p = try await parameters(host: "192.0.2.1")
            #expect(p.requiredInterfaceType == .loopback)
        }
    }
}
