import Foundation
import GreedMacNet
import GreedProtocol
import GreedSupport
import Testing

@testable import GreedLink

private func router(_ host: String, _ interface: String?, _ origin: LinkCandidate.Origin = .defaultRouter) -> LinkCandidate {
    LinkCandidate(host: host, interface: interface, origin: origin)
}

extension LinkTests {
    @Suite struct LanDiscoveryTests {
        // MARK: Default routers from the dynamic store

        @Test func routersComeFromTheDynamicStorePrimaryFirstAndNeverFromTunnels() async throws {
            let store = FakeDynamicStore(log: OperationLog())
            store.seed("State:/Network/Global/IPv4", .dict(["PrimaryService": .string("B")]))
            store.seed("State:/Network/Service/A/IPv4", .dict(["Router": .string("10.0.0.1"), "InterfaceName": .string("en0")]))
            store.seed("State:/Network/Service/B/IPv4", .dict(["Router": .string("172.20.10.1"), "InterfaceName": .string("en5")]))
            store.seed("State:/Network/Service/B/IPv6", .dict(["Router": .string("fe80::1c3d:1"), "InterfaceName": .string("en5")]))
            store.seed("State:/Network/Service/V/IPv4", .dict(["Router": .string("10.8.0.1"), "InterfaceName": .string("utun3")]))
            store.seed("State:/Network/Service/C/IPv4", .dict(["Addresses": .array([.string("10.9.9.9")]), "InterfaceName": .string("en7")]))
            let found = await RouterCandidateSource(store: store).candidates()
            #expect(found.map(\.host) == ["172.20.10.1", "fe80::1c3d:1", "10.0.0.1"])
            #expect(found.map(\.interface) == ["en5", "en5", "en0"])
            #expect(found.allSatisfy { $0.origin == .defaultRouter })
        }

        @Test func discoveryNeverWritesToTheStore() async throws {
            let log = OperationLog()
            let store = FakeDynamicStore(log: log)
            store.seed("State:/Network/Service/A/IPv4", .dict(["Router": .string("10.0.0.1"), "InterfaceName": .string("en0")]))
            _ = await RouterCandidateSource(store: store).candidates()
            #expect(!log.entries.isEmpty)
            #expect(log.mutations.isEmpty)
            #expect(log.entries.allSatisfy { $0.hasPrefix("store.keys") || $0.hasPrefix("store.get") })
        }

        // MARK: Learned over USB

        @Test func usbLearnedAddressesAreMatchedToTheMacInterfaceOnTheSameSubnet() async throws {
            let table = StaticTable(list: [
                makeInterface("en0", addresses: [("192.168.1.20", 24), ("fe80::1", 64)]),
                makeInterface("en5", addresses: [("172.20.10.2", 28)]),
                makeInterface("utun3", addresses: [("100.64.0.9", 10)], type: .other),
            ])
            let phone = [
                PhoneAddress(interface: "en0", family: "ipv4", address: "192.168.1.50"),
                PhoneAddress(interface: "bridge100", family: "ipv4", address: "172.20.10.1"),
                PhoneAddress(interface: "en9", family: "ipv4", address: "10.77.0.4"),
                PhoneAddress(interface: "en0", family: "ipv6", address: "fe80::abcd%en0"),
            ]
            let found = await UsbLearnedCandidateSource(addresses: phone, table: table).candidates()
            #expect(found.map(\.host) == ["172.20.10.1"], "the phone's own Wi-Fi (en0) and the unmatched en9 give nothing to dial")
            #expect(found.map(\.interface) == ["en5"])
            #expect(found.allSatisfy { $0.origin == .usbLearned })
        }

        @Test func anAddressOnThePhonesJoinedWifiIsNotACandidateButABridgeAddressIs() async throws {
            let table = StaticTable(list: [
                makeInterface("en0", addresses: [("192.168.1.20", 24), ("fe80::1", 64)]),
                makeInterface("en5", addresses: [("172.20.10.2", 28), ("fe80::2", 64)], type: .wired),
            ])
            let phone = [
                PhoneAddress(interface: "en0", family: "ipv4", address: "192.168.1.50"),
                PhoneAddress(interface: "en0", family: "ipv6", address: "fe80::abcd%en0"),
                PhoneAddress(interface: "bridge100", family: "ipv4", address: "172.20.10.1"),
                PhoneAddress(interface: "bridge100", family: "ipv6", address: "fe80::beef%bridge100"),
            ]
            let found = await UsbLearnedCandidateSource(addresses: phone, table: table).candidates()
            #expect(found.map(\.host) == ["172.20.10.1", "fe80::beef", "fe80::beef"])
            #expect(!found.contains { $0.host == "192.168.1.50" || $0.host == "fe80::abcd" })
        }

        @Test func aLinkLocalPhoneAddressIsTriedOnEveryMacInterfaceThatHasOne() async throws {
            let table = StaticTable(list: [
                makeInterface("en0", addresses: [("fe80::1", 64)]),
                makeInterface("en1", addresses: [("fe80::2", 64)], type: .wired),
                makeInterface("en2", addresses: [("192.168.4.4", 24)]),
                makeInterface("awdl0", addresses: [("fe80::3", 64)], type: .awdl),
                makeInterface("llw0", addresses: [("fe80::4", 64)], type: .awdl),
                makeInterface("utun1", addresses: [("fe80::5", 64)], type: .other),
            ])
            let found = await UsbLearnedCandidateSource(addresses: [PhoneAddress(interface: "bridge100", family: "ipv6", address: "fe80::9%bridge100")], table: table).candidates()
            #expect(found.map(\.interface) == ["en0", "en1"])
        }

        // MARK: Manual

        @Test func manualEntriesParseInTheirFormsAndBadOnesAreDropped() async throws {
            #expect(ManualCandidateSource.parse("192.168.1.5")?.port == Wire.phoneProxyPort)
            #expect(ManualCandidateSource.parse("192.168.1.5:5000")?.port == 5000)
            let ll = ManualCandidateSource.parse("fe80::1%en0")
            #expect(ll?.host == "fe80::1" && ll?.interface == "en0")
            let bracket = ManualCandidateSource.parse("[fe80::1%en7]:4242")
            #expect(bracket?.host == "fe80::1" && bracket?.interface == "en7" && bracket?.port == 4242)
            #expect(ManualCandidateSource.parse("[::1]:41999")?.port == 41999)
            for bad in ["", "example.com", "192.168.1.5:0", "192.168.1.5:abc", "[::1", "1.2.3.4%", "999.1.1.1"] {
                #expect(ManualCandidateSource.parse(bad) == nil, "\(bad)")
            }
        }

        @Test func aManualEntryWithoutAnInterfaceGetsTheObviousOne() async throws {
            let table = StaticTable(list: [makeInterface("en0", addresses: [("192.168.1.20", 24)])])
            let found = await ManualCandidateSource(entries: ["192.168.1.99", "10.0.0.9"], table: table).candidates()
            #expect(found.map(\.interface) == ["en0", nil])
        }

        // MARK: Ordering and filtering

        @Test func contractOrderIsRoutersThenUsbThenManualWithDuplicatesAndOwnAddressesRemoved() async throws {
            let table = StaticTable(list: [makeInterface("en0", addresses: [("192.168.1.20", 24)])])
            let discovery = LanDiscovery(
                sources: [
                    StaticSource(list: [router("192.168.1.1", "en0"), router("8.8.8.8", "en0"), router("192.168.1.20", "en0")]),
                    StaticSource(list: [router("192.168.1.50", "en0", .usbLearned), router("192.168.1.1", "en0", .usbLearned)]),
                    StaticSource(list: [router("10.1.2.3", nil, .manual), router("100.64.1.1", nil, .manual)]),
                ],
                table: table
            )
            let found = await discovery.candidates()
            #expect(found.map(\.host) == ["192.168.1.1", "192.168.1.50", "10.1.2.3"])
            #expect(found.map(\.origin) == [.defaultRouter, .usbLearned, .manual])
        }

        @Test func nothingBecomesACandidateThatThePhoneWouldRefuseToAdmit() async throws {
            let discovery = LanDiscovery(
                sources: [StaticSource(list: ["8.8.8.8", "198.18.0.1", "100.100.1.1", "169.254.1.1", "fd00::5", "2001:4860::1", "127.0.0.1"].map { router($0, "en0") })],
                table: StaticTable(list: [])
            )
            #expect(await discovery.candidates().map(\.host) == ["169.254.1.1", "fd00::5"])
        }

        @Test func loopbackIsAllowedOnlyWhenAsked() async throws {
            let list = [router("::1", "lo0", .manual)]
            #expect(await LanDiscovery(sources: [StaticSource(list: list)], table: StaticTable(list: [])).candidates().isEmpty)
            #expect(await LanDiscovery(sources: [StaticSource(list: list)], table: StaticTable(list: []), allowLoopback: true).candidates().count == 1)
        }

        @Test func theListIsCapped() async throws {
            let many = (1...20).map { router("192.168.1.\($0)", "en0") }
            let found = await LanDiscovery(sources: [StaticSource(list: many)], table: StaticTable(list: []), maximum: 5).candidates()
            #expect(found.count == 5)
        }

        @Test func noAddressIsEverBakedIn() throws {
            // The hotspot subnet is the phone's choice; discovery must find it, not assume it.
            let sources = try String(contentsOfFile: #filePath.replacingOccurrences(of: "Tests/GreedLinkTests/LanDiscoveryTests.swift", with: "Sources/GreedLink/LanDiscovery.swift"), encoding: .utf8)
            #expect(!sources.contains("172.20.10"))
        }
    }
}
