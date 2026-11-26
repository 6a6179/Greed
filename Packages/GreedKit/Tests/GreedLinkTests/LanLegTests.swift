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
        @Test func authenticatesAndRelaysATcpConnection() async throws {
            let phone = try await LanPhone.start()
            defer { Task { await phone.stop() } }
            let origin = try await LocalOrigin.start(.http)
            defer { origin.stop() }

            let forwarder = LinkForwarder(dialer: .lan(candidate: phone.candidate(), pairing: phone.pairing))
            let port = try await forwarder.start(preferredPort: 0)
            defer { forwarder.stop() }
            let result = try await curlThroughSocks(proxyPort: port, url: "http://127.0.0.1:\(origin.port)/hello")
            #expect(result.exitCode == 0)
            #expect(forwarder.snapshot().bytesDown > 0)
        }

        @Test func probeReturnsTheStatusOfTheRightPhone() async throws {
            let phone = try await LanPhone.start()
            defer { Task { await phone.stop() } }
            let result = await LanProber(pairing: phone.pairing).probe(phone.candidate())
            guard case .authenticated(let status) = result.outcome else {
                Issue.record("expected authenticated, got \(result.outcome.summary)")
                return
            }
            #expect(status.instanceID == phone.instanceID)
            #expect(status.lanAccess == .authenticated)
        }

        @Test func aWrongTokenIsRefused() async throws {
            let phone = try await LanPhone.start()
            defer { Task { await phone.stop() } }
            var wrong = phone.pairing
            wrong.token = AuthToken.generate().base64URL
            let result = await LanProber(pairing: wrong).probe(phone.candidate())
            guard case .rejected = result.outcome else {
                Issue.record("expected rejected, got \(result.outcome.summary)")
                return
            }
        }

        @Test func aWrongInstanceIDIsRefusedBecauseItIsInsideTheMac() async throws {
            let phone = try await LanPhone.start()
            defer { Task { await phone.stop() } }
            var other = phone.pairing
            other.instanceID = "some-other-phone"
            let result = await LanProber(pairing: other).probe(phone.candidate())
            guard case .rejected = result.outcome else {
                Issue.record("expected rejected, got \(result.outcome.summary)")
                return
            }
        }

        @Test func aReplayedResponseIsRefused() async throws {
            let phone = try await LanPhone.start()
            defer { Task { await phone.stop() } }

            // Connection A: take a valid answer to A's nonce.
            let a = try await rawConnect(host: "::1", port: phone.port)
            let greetingA = try await a.receiveExactly(Wire.Auth.magic.count + Wire.Auth.nonceLength)
            let nonceA = Array(greetingA.suffix(Wire.Auth.nonceLength))
            let validForA = LANAuth.response(token: phone.token, nonce: nonceA, instanceID: phone.instanceID)
            a.cancel()

            // Connection B has a fresh nonce, so A's answer must not work there.
            let b = try await rawConnect(host: "::1", port: phone.port)
            defer { b.cancel() }
            let greetingB = try await b.receiveExactly(Wire.Auth.magic.count + Wire.Auth.nonceLength)
            let nonceB = Array(greetingB.suffix(Wire.Auth.nonceLength))
            #expect(nonceA != nonceB)
            try await b.sendAll(validForA + statusRequest)
            let reply = try? await withDeadline(3, onExpire: { b.cancel() }) { try await b.receiveSome(max: 4096) }
            #expect(reply == nil, "the phone must close without answering")

            // Control: the right answer for B's own nonce is accepted.
            let c = try await rawConnect(host: "::1", port: phone.port)
            defer { c.cancel() }
            let greetingC = try await c.receiveExactly(Wire.Auth.magic.count + Wire.Auth.nonceLength)
            let nonceC = Array(greetingC.suffix(Wire.Auth.nonceLength))
            try await c.sendAll(LANAuth.response(token: phone.token, nonce: nonceC, instanceID: phone.instanceID) + statusRequest)
            let good = try await withDeadline(3, onExpire: { c.cancel() }) { try await c.receiveSome(max: 4096) }
            #expect(String(decoding: good ?? [], as: UTF8.self).hasPrefix("HTTP/1.1 200"))
        }

        @Test func thePhoneCutsASilentLanClientAfterTwoSeconds() async throws {
            let phone = try await LanPhone.start()
            defer { Task { await phone.stop() } }
            let connection = try await rawConnect(host: "::1", port: phone.port)
            defer { connection.cancel() }
            _ = try await connection.receiveExactly(Wire.Auth.magic.count + Wire.Auth.nonceLength)
            let started = ContinuousClock.now
            let rest = try? await withDeadline(8, onExpire: { connection.cancel() }) { try await connection.receiveSome(max: 16) }
            let elapsed = started.duration(to: .now)
            let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
            #expect(rest == nil, "the phone closes without sending anything more")
            #expect(seconds > 1.5 && seconds < 4.5, "closed after \(seconds) s")
        }

        @Test func lanAccessOffClosesBeforeAnyChallenge() async throws {
            let phone = try await LanPhone.start(lanAccess: .off)
            defer { Task { await phone.stop() } }
            await #expect(throws: TCPLinkError.closedBeforeChallenge) {
                _ = try await TCPLink.connect(
                    to: phone.candidate(), token: phone.token, instanceID: phone.instanceID, queue: DispatchQueue(label: "t"), authDeadline: 2
                )
            }
        }

        @Test func theClientGivesUpWhenNoChallengeArrives() async throws {
            let server = try await GreetingServer(.silent)
            defer { server.stop() }
            let started = Date()
            await #expect(throws: TCPLinkError.challengeTimeout) {
                _ = try await TCPLink.connect(
                    to: LinkCandidate(host: "127.0.0.1", interface: "lo0", origin: .manual, port: server.port), token: .generate(), instanceID: "x",
                    queue: DispatchQueue(label: "t"), authDeadline: 0.4
                )
            }
            #expect(Date().timeIntervalSince(started) < 2)
        }

        @Test func aGreetingThatIsNotAChallengeIsRefusedAndNothingIsSent() async throws {
            let server = try await GreetingServer(.garbage)
            defer { server.stop() }
            await #expect(throws: TCPLinkError.notAChallenge) {
                _ = try await TCPLink.connect(
                    to: LinkCandidate(host: "127.0.0.1", interface: "lo0", origin: .manual, port: server.port), token: .generate(), instanceID: "x",
                    queue: DispatchQueue(label: "t"), authDeadline: 1
                )
            }
        }

        @Test func aPeerThatHangsUpIsReportedAsClosedBeforeTheChallenge() async throws {
            let server = try await GreetingServer(.closeAtOnce)
            defer { server.stop() }
            await #expect(throws: TCPLinkError.closedBeforeChallenge) {
                _ = try await TCPLink.connect(
                    to: LinkCandidate(host: "127.0.0.1", interface: "lo0", origin: .manual, port: server.port), token: .generate(), instanceID: "x",
                    queue: DispatchQueue(label: "t"), authDeadline: 1
                )
            }
        }

        @Test func anInterfaceTheSystemDoesNotOfferIsNeverReplacedByUnboundRouting() async throws {
            let phone = try await LanPhone.start()
            defer { Task { await phone.stop() } }
            await #expect(throws: TCPLinkError.interfaceUnavailable("en77")) {
                _ = try await TCPLink.connect(
                    to: phone.candidate(interface: "en77"), token: phone.token, instanceID: phone.instanceID, resolver: NoInterfaces(),
                    queue: DispatchQueue(label: "t")
                )
            }
            // And the phone never saw a connection.
            #expect(await phone.engine.snapshot().sessions.total == 0)
        }

        @Test func theLoopbackInterfaceNameBindsByTypeBecauseLo0IsNotAPathInterface() async throws {
            let phone = try await LanPhone.start()
            defer { Task { await phone.stop() } }
            let result = await LanProber(pairing: phone.pairing, resolver: NoInterfaces()).probe(phone.candidate(interface: "lo0"))
            #expect(result.outcome.isUsable, "\(result.outcome.summary)")
        }

        @Test func aProbeOfAnAddressWithNothingListeningIsUnreachable() async throws {
            let phone = try await LanPhone.start()
            await phone.stop()
            let result = await LanProber(pairing: phone.pairing, connectTimeout: 1).probe(phone.candidate())
            guard case .unreachable = result.outcome else {
                Issue.record("expected unreachable, got \(result.outcome.summary)")
                return
            }
        }
    }
}
