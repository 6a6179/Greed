import Foundation
import GreedProtocol
import Testing

@testable import GreedLink

/// What a lost LAN link means: the phone is silent on a network the Mac is still on, or the Mac has left that network.
extension LinkTests {
    @Suite struct LanOffNetwork {
        private let worked = LinkCandidate(host: "192.0.2.10", interface: "en0", origin: .usbLearned)
        private let other = LinkCandidate(host: "198.51.100.7", interface: "en0", origin: .defaultRouter)

        private func state() throws -> LanState {
            var options = LanOptions()
            options.store = PairingStore(directory: try temporaryDirectory("lan"))
            return LanState(options: options)
        }

        /// The phone answers at `candidate`, as a cycle that found it would record.
        private func work(_ lan: LanState, _ candidate: LinkCandidate) {
            let probe = LanProbeResult(candidate: candidate, outcome: .failed("test"), milliseconds: 0)
            lan.noteCycle(LanCycleResult(candidates: [candidate], chosen: probe, failures: []))
        }

        /// A cycle that found nothing usable among `candidates`, recorded and judged.
        private func miss(_ lan: LanState, _ candidates: [LinkCandidate], failures: [LanProbeResult] = []) -> ProbeOutcome {
            let result = LanCycleResult(candidates: candidates, chosen: nil, failures: failures)
            lan.noteCycle(result)
            return lan.missOutcome(result)
        }

        private func isOffNetwork(_ outcome: ProbeOutcome) -> Bool { if case .offNetwork = outcome { true } else { false } }
        private func isFailed(_ outcome: ProbeOutcome) -> Bool { if case .failed = outcome { true } else { false } }

        @Test func aLinkThatNeverWorkedIsNothingThereWhateverTheCandidates() throws {
            let lan = try state()
            #expect(miss(lan, []) == .noDevice)
            #expect(miss(lan, [other]) == .noDevice)
        }

        @Test func theSameAddressStillListedIsAPhoneThatIsSilent() throws {
            let lan = try state()
            work(lan, worked)
            // Another origin, interface and port: the address is what counts.
            var again = worked
            again.origin = .defaultRouter
            again.interface = "en1"
            again.port = 41081
            let outcome = miss(lan, [other, again])
            #expect(isFailed(outcome))
            #expect(outcome.detail?.hasPrefix("LAN link lost") == true)
        }

        @Test func noCandidatesAtAllIsOffTheNetwork() throws {
            let lan = try state()
            work(lan, worked)
            let outcome = miss(lan, [])
            #expect(isOffNetwork(outcome))
            #expect(outcome.detail?.contains("no LAN candidates") == true)
        }

        @Test func onlyAnotherAddressIsOffTheNetwork() throws {
            let lan = try state()
            work(lan, worked)
            #expect(isOffNetwork(miss(lan, [other])))
        }

        @Test func theAnswerSurvivesAMissInARow() throws {
            let lan = try state()
            work(lan, worked)
            // The first miss clears the active link; the second must still know where the phone was.
            #expect(isOffNetwork(miss(lan, [])))
            #expect(isFailed(miss(lan, [worked])))
            #expect(isOffNetwork(miss(lan, [other])))
        }

        @Test func theNewestAnswerIsTheOneRemembered() throws {
            let lan = try state()
            work(lan, worked)
            work(lan, other)
            #expect(isOffNetwork(miss(lan, [worked])))
            #expect(isFailed(miss(lan, [other])))
        }

        @Test func aPhoneAtItsLimitCountsAsAnAnswer() throws {
            let lan = try state()
            work(lan, worked)
            lan.noteAtCapacity(other)
            #expect(isOffNetwork(miss(lan, [worked])))
            #expect(isFailed(miss(lan, [other])))
        }

        @Test func aPhoneThatAnswersAsAnotherAtTheAddressIsStillOnItsNetwork() throws {
            let lan = try state()
            work(lan, worked)
            // A stale pairing gives this answer from the right phone, so it is not "off the network".
            let stranger = LanProbeResult(candidate: worked, outcome: .wrongPhone(expected: "a", found: "b"), milliseconds: 0)
            #expect(isFailed(miss(lan, [worked], failures: [stranger])))
        }

        @Test func aManualEntryNeverShowsThePhonesNetworkIsHere() throws {
            let lan = try state()
            work(lan, worked)
            var typed = worked
            typed.origin = .manual
            #expect(isOffNetwork(miss(lan, [typed])))
            #expect(isFailed(miss(lan, [typed, worked])))
        }

        @Test func aManualAddressThatWorkedCannotTellTheNetwork() throws {
            let lan = try state()
            var typed = worked
            typed.origin = .manual
            work(lan, typed)
            #expect(isFailed(miss(lan, [typed, other])))
            #expect(isOffNetwork(miss(lan, [])))
        }

        @Test func aLinkLocalAddressIsOfferedOnEveryNetworkSoItStaysSilent() throws {
            let lan = try state()
            let local = LinkCandidate(host: "fe80::1", interface: "en0", origin: .usbLearned)
            work(lan, local)
            // Another network's candidates: nothing to tell it apart, so it keeps the plain text.
            #expect(isFailed(miss(lan, [other])))
            // No candidates at all is still no network.
            #expect(isOffNetwork(miss(lan, [])))
        }

        @Test func anotherPhonePairedLaterForgetsTheOldAddress() throws {
            let lan = try state()
            lan.noteFetched(PairRecord(instanceID: "one", token: "t", port: 41080, addresses: []))
            work(lan, worked)
            lan.noteFetched(PairRecord(instanceID: "two", token: "t", port: 41080, addresses: []))
            #expect(lan.lastWorked == nil)
            // An unknown address falls back to the plain text, not to "off the network".
            #expect(isFailed(miss(lan, [other])))
        }
    }
}
