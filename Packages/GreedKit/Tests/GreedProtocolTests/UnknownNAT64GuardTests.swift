import GreedProtocol
import Testing

@Suite("Target guard on an IPv6-only path with no known NAT64 prefix")
struct UnknownNAT64GuardTests {
    private func verdict(_ text: String, suspect: Bool) -> TargetGuard.Verdict {
        TargetGuard(suspectUnknownNAT64: suspect).evaluate(address: .v6(IPv6Address(string: text)!))
    }

    @Test func aCarrierSynthesisOfAPrivateAddressIsRefusedOnceTheGuardIsSuspicious() {
        for text in ["2600:1::a00:1", "2600:1::7f00:1", "2600:1::c0a8:1", "2600:1::a9fe:1", "2600:1::6440:1", "2600:1::c612:1"] {
            #expect(verdict(text, suspect: false) == .allow, "\(text): without suspicion this is just a global address")
            #expect(!verdict(text, suspect: true).isAllowed, "\(text) embeds a private IPv4 address")
        }
    }

    @Test func anOrdinaryGlobalAddressStillPasses() {
        #expect(verdict("2606:4700::6812:1a2b", suspect: true) == .allow)
        #expect(verdict("2a00:1450:4001:81b::200e", suspect: true) == .allow)
    }
}
