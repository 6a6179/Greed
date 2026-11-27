import Foundation
import GreedProtocol
import GreedTestSupport
import Network
import Synchronization
import Testing

@testable import GreedProxy

extension ProxyTests {
    /// A listener in this process has accepted a connection from port B and the connection is finished. Clients that
    /// then dial 127.0.0.1:B must still connect (see `LeftoverFlow`).
    @Suite struct LeftoverFlowTests {
        private static func expectSystemStillRefuses(_ port: UInt16) async {
            let refused = await LeftoverFlow.loopbackTypeConnectIsRefused(port: port)
            withKnownIssue("the system refuses a connection that requires the loopback type with \"address in use\"", isIntermittent: true) {
                #expect(refused)
            }
        }

        @Test func aTestClientConnectsToAPortAnEarlierListenerAcceptedFrom() async throws {
            let flow = try await LeftoverFlow.build()
            defer { flow.finish() }
            await Self.expectSystemStillRefuses(flow.port)

            let held = Mutex<[NWConnection]>([])
            let listener = try NWListener(using: .tcp, on: NWEndpoint.Port(rawValue: flow.port)!)
            listener.newConnectionHandler = { connection in
                connection.start(queue: .global())
                held.withLock { $0.append(connection) }
            }
            listener.start(queue: .global())
            for _ in 0..<500 {
                if listener.state == .ready { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            try #require(listener.state == .ready)
            defer {
                listener.cancel()
                held.withLock { for c in $0 { c.cancel() } }
            }

            let client = try await RawClient.connect(port: flow.port)
            defer { client.connection.cancel() }
            #expect(client.connection.state == .ready)
        }

        @Test func theSelfProbeRequiresNoInterfaceType() {
            let parameters = ProxyEngine.probeParameters()
            #expect(parameters.requiredInterfaceType == NWParameters.tcp.requiredInterfaceType)
            #expect(parameters.preferNoProxies)
        }

        @Test func theEngineOnAPortAnEarlierListenerAcceptedFromPassesItsSelfProbe() async throws {
            let flow = try await LeftoverFlow.build()
            defer { flow.finish() }
            await Self.expectSystemStillRefuses(flow.port)

            let engine = ProxyEngine(cellular: SilentCellularSource())
            try await engine.start(ProxyConfiguration(port: flow.port, lab: .simulatorDefault, security: .simulatorDefault, instanceID: "leftover", limits: .fast))
            for _ in 0..<500 {
                if await engine.snapshot().listener.state == .ready { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            await engine.noteAppBecameActive()
            try await Task.sleep(for: .milliseconds(600))
            let snap = await engine.snapshot()
            #expect(snap.listener.port == flow.port)
            #expect(snap.listener.state == .ready)
            #expect(snap.listener.restarts == 0)
            await engine.stop()
        }
    }
}
