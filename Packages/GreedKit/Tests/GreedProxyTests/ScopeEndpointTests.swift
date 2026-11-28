import Foundation
import Network
import Testing

@testable import GreedProxy

/// The real extraction of a link-local peer's scope from an endpoint. Only constructed endpoints on macOS are covered;
/// what Network.framework reports for an accepted connection on an iPhone is not checked.
@Suite struct ScopeEndpointTests {
    @Test func aScopedLinkLocalEndpointNamesItsInterface() throws {
        let a = try #require(IPv6Address("fe80::1%lo0"))
        #expect(NWEndpoint.hostPort(host: .ipv6(a), port: 80).ipv6ScopeInterfaceName == "lo0")
    }

    @Test func anUnscopedLinkLocalEndpointNamesNone() throws {
        let a = try #require(IPv6Address("fe80::1"))
        #expect(NWEndpoint.hostPort(host: .ipv6(a), port: 80).ipv6ScopeInterfaceName == nil)
    }

    @Test func v4AndNameHostsNameNone() throws {
        let v4 = try #require(IPv4Address("192.0.2.1"))
        #expect(NWEndpoint.hostPort(host: .ipv4(v4), port: 80).ipv6ScopeInterfaceName == nil)
        #expect(NWEndpoint.hostPort(host: .name("example.invalid", nil), port: 80).ipv6ScopeInterfaceName == nil)
    }
}
