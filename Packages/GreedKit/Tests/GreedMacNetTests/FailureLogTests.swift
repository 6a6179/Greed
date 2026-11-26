import Foundation
import GreedHelperProtocol
import Testing

@testable import GreedMacNet

extension MacNetTests {
    /// A failed start or a teardown leaves its reason in the helper log.
    @Suite struct FailureLogTests {
        static let foreignDefault = "Internet:\nDestination Gateway Flags Netif Expire\ndefault link#9 UCSg utun29\n"

        @Test func aFailedTunnelUpIsLoggedWithCodeAndStep() throws {
            let rig = Rig()
            let s = try rig.session()
            rig.fakes.dns.setAnswer(.failure(BackendError("no answer")))
            _ = try rig.tunnelUp(s)
            let lines = rig.lines.with { $0 }
            #expect(lines.contains("request tunnel.up failed: step failed: DNS readiness: backend-failure"))
            #expect(lines.contains("tunnel down (step failed: DNS readiness: backend-failure)"))
        }

        @Test func aVerificationFailureNamesTheCauseOfTheTeardown() throws {
            let rig = Rig()
            let s = try rig.session()
            // Every step succeeds; the first resolver stays somebody else's, so verification fails.
            rig.fakes.commands.setResponse(CommandPolicy.scutil, ["--dns"], CommandResult(stdout: """
                DNS configuration

                resolver #1
                  nameserver[0] : 100.100.100.100
                  if_index : 51 (utun29)
                  flags    : Request A records

                """))
            #expect(try rig.tunnelUp(s).error?.code == .verifyFailed)
            let lines = rig.lines.with { $0 }
            #expect(lines.contains("tunnel down (verification failed)"))
            #expect(lines.contains("request tunnel.up failed: verify-failed"))
        }

        @Test func aStepNameInTheLogIsFixedAndCarriesNoErrorText() throws {
            let rig = Rig()
            let s = try rig.session()
            rig.fakes.commands.setResponse(
                CommandPolicy.ifconfig, ["utun9", "inet", "198.18.0.1", "198.18.0.1", "netmask", "255.255.255.255", "mtu", "1500", "up"],
                CommandResult(status: 1, stderr: "Wi-Fi of Alice's iPhone"))
            _ = try rig.tunnelUp(s)
            let text = rig.lines.with { $0 }.joined(separator: "\n")
            #expect(text.contains("tunnel down (step failed: configure interface: backend-failure)"))
            #expect(!text.contains("Alice"))
        }

        @Test func aWrongDNSAnswerNamesTheStep() throws {
            let rig = Rig()
            let s = try rig.session()
            rig.fakes.dns.setAnswer(.success("93.184.216.34"))
            _ = try rig.tunnelUp(s)
            let lines = rig.lines.with { $0 }
            #expect(lines.contains("request tunnel.up failed: step failed: DNS readiness: backend-failure"))
            #expect(!lines.contains { $0.contains("93.184") })
        }

        @Test func gateRefusalsAreLogged() throws {
            let rig = Rig()
            let id = try rig.connect()
            _ = try rig.tunnelUp(id)
            #expect(rig.lines.with { $0 }.contains { $0.hasPrefix("request tunnel.up failed: hello-required") })
            _ = rig.send(id, .hello(clientVersion: HelperProtocolInfo.version))
            #expect(try rig.tunnelUp(id).ok)
            _ = try rig.tunnelUp(id)
            #expect(rig.lines.with { $0 }.contains { $0.hasPrefix("request tunnel.up failed: wrong-mode") })
        }

        @Test func aConflictBeforeStartIsLoggedWithoutATeardownLine() throws {
            let rig = Rig()
            let s = try rig.session()
            rig.fakes.commands.setResponse(CommandPolicy.netstat, ["-rn", "-f", "inet"], CommandResult(stdout: Self.foreignDefault))
            _ = try rig.tunnelUp(s)
            let lines = rig.lines.with { $0 }
            #expect(lines.contains("request tunnel.up failed: conflict (utun29)"))
            #expect(!lines.contains { $0.hasPrefix("tunnel down") })
        }

        @Test func successAndPollingAddNoFailureLine() throws {
            let rig = Rig()
            let s = try rig.session()
            _ = rig.send(s, .status)
            _ = rig.send(s, .ping)
            #expect(try rig.tunnelUp(s).ok)
            #expect(!rig.lines.with { $0 }.contains { $0.contains("failed") })
        }

        @Test func aRequestedTeardownSaysSo() throws {
            let rig = Rig()
            let s = try rig.session()
            #expect(try rig.tunnelUp(s).ok)
            _ = rig.send(s, .tunnelDown)
            #expect(rig.lines.with { $0 }.contains("tunnel down (requested)"))
        }

        @Test func aDisconnectTeardownNamesTheReason() throws {
            let rig = Rig()
            let s = try rig.session()
            #expect(try rig.tunnelUp(s).ok)
            rig.service.disconnect(session: s)
            #expect(rig.lines.with { $0 }.contains("tunnel down (client-disconnected)"))
        }

        @Test func aFailureLineCarriesNoFreeText() {
            let line = HelperService.failureLine(verb: .proxyEnable, code: .backendFailure)
            #expect(line == "request proxy.enable failed: backend-failure")
        }
    }

    /// The app asks about its own tunnel without knowing the interface; the marker in the store tells them apart.
    @Suite struct OwnTunnelConflictTests {
        static func route(_ interface: String) -> String { "Internet:\nDestination Gateway Flags Netif Expire\ndefault link#9 UCSg \(interface)\n" }
        static let marked: PlistValue = .dict(["InterfaceName": .string("utun30"), DynamicStoreKeys.markerField: .string("m")])

        static func detector(_ rig: Rig, routes: [String]) -> ConflictDetector {
            let lines = routes.map { "default link#9 UCSg \($0)" }.joined(separator: "\n")
            rig.fakes.commands.setResponse(CommandPolicy.netstat, ["-rn", "-f", "inet"], CommandResult(stdout: "Internet:\nDestination Gateway Flags Netif Expire\n\(lines)\n"))
            return ConflictDetector(commands: rig.fakes.commands, store: rig.fakes.store)
        }

        @Test func greedsOwnInterfaceIsNotAForeignVPN() {
            let rig = Rig()
            rig.fakes.store.seed("State:/Network/Service/SVC/IPv4", Self.marked)
            #expect(Self.detector(rig, routes: ["utun30"]).detect(ourInterface: nil).isEmpty)
        }

        @Test func aForeignVPNIsStillReportedWhileGreedIsUp() {
            let rig = Rig()
            rig.fakes.store.seed("State:/Network/Service/SVC/IPv4", Self.marked)
            let found = Self.detector(rig, routes: ["utun30", "utun29"]).detect(ourInterface: nil)
            #expect(found.map(\.interface) == ["utun29"])
        }

        @Test func withoutTheMarkerTheInterfaceIsForeign() {
            let rig = Rig()
            rig.fakes.store.seed("State:/Network/Service/SVC/IPv4", .dict(["InterfaceName": .string("utun9"), "Addresses": .array([.string("198.18.0.1")])]))
            #expect(Self.detector(rig, routes: ["utun9"]).detect(ourInterface: nil).map(\.interface) == ["utun9"])
        }

        @Test func aMarkerOnAnotherInterfaceExcusesNothingElse() {
            let rig = Rig()
            rig.fakes.store.seed("State:/Network/Service/SVC/IPv4", Self.marked)
            #expect(Self.detector(rig, routes: ["utun31"]).detect(ourInterface: nil).map(\.interface) == ["utun31"])
        }
    }
}
