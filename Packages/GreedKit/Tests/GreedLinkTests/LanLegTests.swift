import Foundation
import GreedProtocol
import GreedProxy
import GreedTestSupport
import Network
import Testing

@testable import GreedLink

extension LinkTests {
    /// The real engine with LAN access, reached over `::1` which the engine is told to treat as a LAN peer.
    @Suite struct LanLegTests {
        @Test func relaysATcpConnectionWithNoGreeting() async throws {
            let phone = try await LanPhone.start()
            defer { Task { await phone.stop() } }
            let origin = try await LocalOrigin.start(.http)
            defer { origin.stop() }

            let forwarder = LinkForwarder(dialer: .lan(candidate: phone.candidate()))
            let port = try await forwarder.start(preferredPort: 0)
            defer { forwarder.stop() }
            let result = try await curlThroughSocks(proxyPort: port, url: "http://127.0.0.1:\(origin.port)/hello")
            #expect(result.exitCode == 0)
            #expect(forwarder.snapshot().bytesDown > 0)
        }

        @Test func probeReturnsTheStatusOfThePhone() async throws {
            let phone = try await LanPhone.start()
            defer { Task { await phone.stop() } }
            let result = await LanProber().probe(phone.candidate())
            guard case .answered(let status) = result.outcome else {
                Issue.record("expected answered, got \(result.outcome.summary)")
                return
            }
            #expect(status.instanceID == phone.instanceID)
            #expect(status.lanAccess == .on)
        }

        @Test func aPhoneWithHotspotAccessOffClosesAndTheProbeCallsItRejected() async throws {
            let phone = try await LanPhone.start(lanAccess: .off)
            defer { Task { await phone.stop() } }
            let result = await LanProber().probe(phone.candidate())
            guard case .rejected(let why) = result.outcome else {
                Issue.record("expected rejected, got \(result.outcome.summary)")
                return
            }
            #expect(why.contains("Hotspot access is off on the iPhone"))
        }

        @Test func aPeerThatStaysSilentIsGivenUpOn() async throws {
            let server = try await OddPeer(.silent)
            defer { server.stop() }
            let started = Date()
            let result = await LanProber(requestDeadline: 0.4).probe(LinkCandidate(host: "127.0.0.1", interface: "lo0", origin: .manual, port: server.port))
            guard case .failed = result.outcome else {
                Issue.record("expected failed, got \(result.outcome.summary)")
                return
            }
            #expect(Date().timeIntervalSince(started) < 2)
        }

        @Test func aPeerThatSendsGarbageIsNotAPhone() async throws {
            let server = try await OddPeer(.garbage)
            defer { server.stop() }
            let result = await LanProber(requestDeadline: 0.6).probe(LinkCandidate(host: "127.0.0.1", interface: "lo0", origin: .manual, port: server.port))
            #expect(!result.outcome.isUsable, "\(result.outcome.summary)")
        }

        @Test func anInterfaceTheSystemDoesNotOfferIsNeverReplacedByUnboundRouting() async throws {
            let phone = try await LanPhone.start()
            defer { Task { await phone.stop() } }
            await #expect(throws: TCPLinkError.interfaceUnavailable("en77")) {
                _ = try await TCPLink.connect(to: phone.candidate(interface: "en77"), resolver: NoInterfaces(), queue: DispatchQueue(label: "t"))
            }
            // And the phone never saw a connection.
            #expect(await phone.engine.snapshot().sessions.total == 0)
        }

        @Test func theLoopbackInterfaceNameBindsByTypeBecauseLo0IsNotAPathInterface() async throws {
            let phone = try await LanPhone.start()
            defer { Task { await phone.stop() } }
            let result = await LanProber(resolver: NoInterfaces()).probe(phone.candidate(interface: "lo0"))
            #expect(result.outcome.isUsable, "\(result.outcome.summary)")
        }

        @Test func aProbeOfAnAddressWithNothingListeningIsUnreachable() async throws {
            // Not a phone that was just stopped: its listener can still take one connection while it is torn down.
            let port = try refusingPort(v6: true)
            let result = await LanProber(connectTimeout: 1).probe(LinkCandidate(host: "::1", interface: nil, origin: .manual, port: port))
            guard case .unreachable = result.outcome else {
                Issue.record("expected unreachable, got \(result.outcome.summary)")
                return
            }
        }
    }
}
