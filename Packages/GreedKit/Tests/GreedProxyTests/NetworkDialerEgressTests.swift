import Dispatch
import Foundation
import GreedProtocol
import GreedProxy
import GreedSupport
import GreedTestSupport
import Network
import Testing

/// The real `NetworkDialer` against a loopback listener. Fake dialers cannot catch a change to the code that keeps
/// traffic off the wrong interface, which is what the app exists to prevent.
extension ProxyTests {
    @Suite struct NetworkDialerEgress {
        private func dial(port: UInt16, egress: EgressPolicy, verify: Bool) async -> (outcome: DialOutcome, seconds: Double) {
            let queue = DispatchSerialQueue(label: "app.greed.test-dialer")
            let request = DialRequest(
                target: Target(host: .ip(.v4(GreedProtocol.IPv4Address(127, 0, 0, 1))), port: port),
                attempts: [DialAttempt(host: .ipv4(.loopback), label: "direct")],
                egress: egress, verifyCellularOnReady: verify, connectTimeout: 5
            )
            let started = ContinuousClock.now
            let outcome: DialOutcome = await withCheckedContinuation { continuation in
                _ = NetworkDialer().dial(request, queue: queue) { continuation.resume(returning: $0) }
            }
            let elapsed = started.duration(to: .now).totalSeconds
            if case .connected(let connection, _) = outcome { connection.cancel() }
            return (outcome, elapsed)
        }

        @Test func verifyOnReadyRejectsAPathThatIsNotCellular() async throws {
            let origin = try await LocalOrigin.start(.echo)
            defer { origin.stop() }
            let result = await dial(port: origin.port, egress: .systemDefault, verify: true)
            guard case .failed(let failure, let detail) = result.outcome else {
                Issue.record("a loopback path must not pass the cellular check")
                return
            }
            #expect(failure == .cellularUnavailable)
            #expect(detail == "path is not cellular")
        }

        @Test func withoutVerificationTheSameDialConnects() async throws {
            let origin = try await LocalOrigin.start(.echo)
            defer { origin.stop() }
            let result = await dial(port: origin.port, egress: .systemDefault, verify: false)
            guard case .connected(_, let info) = result.outcome else {
                Issue.record("expected a connection, got \(result.outcome)")
                return
            }
            #expect(info.remoteAddress == .v4(GreedProtocol.IPv4Address(127, 0, 0, 1)))
        }

        @Test func aPinnedPolicyWithNoMatchingInterfaceFailsFastInsteadOfWaiting() async throws {
            let origin = try await LocalOrigin.start(.echo)
            defer { origin.stop() }
            for policy in [EgressPolicy.cellularRequired, .wifiProhibited] {
                let result = await dial(port: origin.port, egress: policy, verify: policy == .cellularRequired)
                guard case .failed(_, let detail) = result.outcome else {
                    Issue.record("\(policy) must not connect over a loopback path on a Mac")
                    continue
                }
                #expect(detail == "waiting", "\(policy) should fail as soon as the path is unsatisfied")
                #expect(result.seconds < 3, "\(policy) took \(result.seconds) s")
            }
        }
    }
}
