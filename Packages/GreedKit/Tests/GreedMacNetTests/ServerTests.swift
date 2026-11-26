import Darwin
import Foundation
import GreedHelperProtocol
import Testing

@testable import GreedMacNet

/// A real helper socket on a temp path, served by the real server code over fakes and a real clock.
final class ServerRig: @unchecked Sendable {
    let dir: String
    let path: String
    let fakes: FakeBackendSet
    let service: HelperService
    let server: HelperSocketServer
    let queue = DispatchQueue(label: "test.helper")
    private let listenFD: Int32

    init(pingTimeout: Double = 60) throws {
        dir = try makeTempDirectory()
        path = dir + "/h.sock"
        fakes = FakeBackendSet()
        fakes.store.seedPrimaryService()
        var backends = fakes.backends
        backends.clock = RealClock(queue: queue)
        let counter = Guarded<Int>(0)
        service = HelperService(
            config: HelperConfig(allowedUID: getuid(), pingTimeout: pingTimeout, idleExit: nil), backends: backends,
            identity: HelperIdentity(bootID: "BOOT-S", pid: getpid(), makeServiceID: { counter.with { $0 += 1; return "SVC-S\($0)" } }), log: { _ in })
        service.executor = { [queue] work in queue.async(execute: work) }
        listenFD = try ListenSocket.bindUnix(path: path)
        server = HelperSocketServer(listenFD: listenFD, queue: queue, service: service, credentials: RealPeerCredentialReader(), log: { _ in })
        queue.sync { server.start() }
    }

    func client(timeout: TimeInterval = 5) throws -> HelperSocketClient { try HelperSocketClient(socketPath: path, timeout: timeout) }

    func stop() {
        // The listener is closed once the server's accept source has let go of it, not while it still watches it.
        let fd = listenFD
        queue.sync { server.stop(listenerReleased: { close(fd) }) }
        try? FileManager.default.removeItem(atPath: dir)
    }
}

extension MacNetTests {
    @Suite struct ServerTests {
        func hello(_ c: HelperSocketClient) throws {
            let r = try c.send(.hello(clientVersion: HelperProtocolInfo.version))
            #expect(r.ok)
        }

        @Test func everyVerbOverARealSocket() throws {
            let rig = try ServerRig()
            defer { rig.stop() }
            let c = try rig.client()
            try hello(c)
            #expect(try c.send(.status).result?.state?.mode == .off)
            #expect(try c.send(.ping).ok)
            #expect(try c.send(.proxyEnable(try ProxyParams(socksPort: 47080, extraBypass: ["corp.example"]))).result?.state?.mode == .proxy)
            #expect(try c.send(.proxyDisable).result?.restore?.proxyRestored.count == 2)
            #expect(try c.send(.tunnelUp(try TunnelParams(socksPort: 47080))).result?.state?.tunnelInterface == "utun9")
            #expect(try c.send(.tunnelDown).result?.state?.mode == .off)
            #expect(try c.send(.restore).ok)
            let uninstall = try c.send(.uninstall)
            #expect(uninstall.ok)
            // The reply goes out, then the connection closes and the files go.
            #expect(try c.readResponse() == nil)
            #expect(waitUntil { rig.fakes.log.entries.contains("cmd /bin/launchctl bootout system/app.greed.helper") })
            #expect(rig.fakes.log.entries.contains("uninstall.removeFiles"))
        }

        @Test func repliesEchoTheRequestID() throws {
            let rig = try ServerRig()
            defer { rig.stop() }
            let c = try rig.client()
            try c.sendRaw(try HelperEnvelope(id: 4242, request: .ping).encodedFrame())
            #expect(try c.readResponse()?.id == 4242)
        }

        @Test func closingTheSocketMidSessionRestoresEverything() throws {
            let rig = try ServerRig()
            defer { rig.stop() }
            let c = try rig.client()
            try hello(c)
            _ = try c.send(.tunnelUp(try TunnelParams(socksPort: 47080)))
            #expect(rig.fakes.world.has("utun9"))
            c.close()
            #expect(waitUntil { !rig.fakes.world.has("utun9") })
            #expect(rig.fakes.store.allKeys == ["State:/Network/Global/IPv4"])
            let again = try rig.client()
            #expect(try again.send(.status).result?.state?.lastRestore?.reason == .clientDisconnected)
        }

        @Test func aSecondClientIsToldTheHelperIsBusy() throws {
            let rig = try ServerRig()
            defer { rig.stop() }
            let first = try rig.client()
            try hello(first)
            let second = try rig.client()
            let response = try second.readResponse()
            #expect(response?.error?.code == .busy)
            #expect(try second.readResponse() == nil, "and the connection is closed")
            #expect(try first.send(.ping).ok, "the first client is undisturbed")
        }

        @Test func anOversizeFrameIsRefusedAndTheConnectionDropped() throws {
            let rig = try ServerRig()
            defer { rig.stop() }
            let c = try rig.client()
            try hello(c)
            _ = try c.send(.tunnelUp(try TunnelParams(socksPort: 47080)))
            let length = UInt32(HelperProtocolInfo.maxFrameBytes + 1)
            try c.sendRaw(Data([UInt8(length >> 24), UInt8((length >> 16) & 0xff), UInt8((length >> 8) & 0xff), UInt8(length & 0xff)]))
            #expect(try c.readResponse()?.error?.code == .frameTooLarge)
            #expect(try c.readResponse() == nil)
            #expect(waitUntil { !rig.fakes.world.has("utun9") }, "a client that breaks framing loses its state")
        }

        @Test func aMaximumSizeFrameOfJunkGetsABadRequestAndTheSessionContinues() throws {
            let rig = try ServerRig()
            defer { rig.stop() }
            let c = try rig.client()
            try hello(c)
            try c.sendRaw(try HelperFraming.encode(Data(repeating: 0x20, count: HelperProtocolInfo.maxFrameBytes)))
            #expect(try c.readResponse()?.error?.code == .badRequest)
            #expect(try c.send(.ping).ok)
        }

        @Test func aBadBodyGetsAnErrorAndTheSessionContinues() throws {
            let rig = try ServerRig()
            defer { rig.stop() }
            let c = try rig.client()
            try hello(c)
            try c.sendRaw(try HelperFraming.encode(Data("not json".utf8)))
            #expect(try c.readResponse()?.error?.code == .badRequest)
            try c.sendRaw(try HelperFraming.encode(Data(#"{"id":9,"verb":"rm -rf"}"#.utf8)))
            let unknown = try c.readResponse()
            #expect(unknown?.error?.code == .unknownVerb)
            #expect(unknown?.id == 9)
            try c.sendRaw(try HelperFraming.encode(Data(#"{"id":10,"verb":"tunnel.up","params":{"socksPort":22}}"#.utf8)))
            #expect(try c.readResponse()?.error?.code == .badParams)
            #expect(try c.send(.ping).ok)
        }

        @Test func requestsSplitIntoSingleBytesStillWork() throws {
            let rig = try ServerRig()
            defer { rig.stop() }
            let c = try rig.client()
            let frame = try HelperEnvelope(id: 1, request: .hello(clientVersion: "1.0.0")).encodedFrame()
            for byte in frame {
                try c.sendRaw(Data([byte]))
                usleep(500)
            }
            #expect(try c.readResponse()?.ok == true)
        }

        @Test func pipelinedRequestsAreAnsweredInOrder() throws {
            let rig = try ServerRig()
            defer { rig.stop() }
            let c = try rig.client()
            var burst = Data()
            for id in 1...5 { burst += try HelperEnvelope(id: id, request: id == 1 ? .hello(clientVersion: "1.0.0") : .ping).encodedFrame() }
            try c.sendRaw(burst)
            for id in 1...5 { #expect(try c.readResponse()?.id == id) }
        }

        @Test func aTruncatedFrameThenEOFRestoresAndDoesNotCrash() throws {
            let rig = try ServerRig()
            defer { rig.stop() }
            let c = try rig.client()
            try hello(c)
            _ = try c.send(.tunnelUp(try TunnelParams(socksPort: 47080)))
            try c.sendRaw(Data([0, 0, 1, 0, 0x7B]))
            c.close()
            #expect(waitUntil { !rig.fakes.world.has("utun9") })
            let next = try rig.client()
            #expect(try next.send(.ping).ok)
        }

        @Test func aPingTimeoutClosesTheConnectionAndRestores() throws {
            let rig = try ServerRig(pingTimeout: 0.6)
            defer { rig.stop() }
            let c = try rig.client()
            try hello(c)
            _ = try c.send(.tunnelUp(try TunnelParams(socksPort: 47080)))
            #expect(try c.readResponse() == nil, "the helper hung up")
            #expect(!rig.fakes.world.has("utun9"))
            #expect(try rig.client().send(.status).result?.state?.lastRestore?.reason == .pingTimeout)
        }

        @Test func regularPingsKeepARealSessionAlive() throws {
            let rig = try ServerRig(pingTimeout: 0.8)
            defer { rig.stop() }
            let c = try rig.client()
            try hello(c)
            _ = try c.send(.tunnelUp(try TunnelParams(socksPort: 47080)))
            for _ in 0..<6 {
                Thread.sleep(forTimeInterval: 0.3)
                #expect(try c.send(.ping).ok)
            }
            #expect(rig.fakes.world.has("utun9"))
        }

        @Test func sigtermPathClosesTheConnectionAndRestores() throws {
            let rig = try ServerRig()
            defer { rig.stop() }
            let c = try rig.client()
            try hello(c)
            _ = try c.send(.proxyEnable(try ProxyParams(socksPort: 47080)))
            rig.queue.sync { rig.service.terminate() }
            #expect(try c.readResponse() == nil)
            #expect(rig.fakes.journal.stored == nil)
            #expect(rig.fakes.preferences.committed("SVC-WIFI") == nil)
        }

        @Test func aPortWeDoNotOwnIsRefusedOverTheSocket() throws {
            let rig = try ServerRig()
            defer { rig.stop() }
            rig.fakes.ports.denyAll()
            let c = try rig.client()
            try hello(c)
            let response = try c.send(.tunnelUp(try TunnelParams(socksPort: 47080)))
            #expect(response.error?.code == .portNotOwned)
            #expect(rig.fakes.log.mutations.isEmpty)
        }
    }
}
