import Darwin
import Foundation
import GreedHelperProtocol
import GreedMacShims
import Network
import Testing

@testable import GreedMacNet

/// A BSD TCP listener for the test.
private struct Listener {
    var fd: Int32
    var port: UInt16

    static func make(family: Int32 = AF_INET, bind address: String) throws -> Listener {
        let fd = socket(family, SOCK_STREAM, 0)
        guard fd >= 0 else { throw TestFailure("socket") }
        if family == AF_INET {
            var a = sockaddr_in()
            a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            a.sin_family = sa_family_t(AF_INET)
            inet_pton(AF_INET, address, &a.sin_addr)
            let rc = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
            guard rc == 0 else { throw TestFailure("bind \(errno)") }
        } else {
            var a = sockaddr_in6()
            a.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            a.sin6_family = sa_family_t(AF_INET6)
            inet_pton(AF_INET6, address, &a.sin6_addr)
            let rc = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size)) } }
            guard rc == 0 else { throw TestFailure("bind6 \(errno)") }
        }
        guard listen(fd, 4) == 0 else { throw TestFailure("listen") }
        var storage = sockaddr_storage()
        var length = socklen_t(MemoryLayout<sockaddr_storage>.size)
        _ = withUnsafeMutablePointer(to: &storage) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) } }
        let port: UInt16 = withUnsafePointer(to: &storage) {
            $0.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt16(bigEndian: $0.pointee.sin_port) }
        }
        return Listener(fd: fd, port: port)
    }

    func close() { Darwin.close(fd) }
}

extension MacNetTests {
    /// The one place the real `proc_pidfdinfo` code runs: against this test process.
    @Suite struct PortOwnershipTests {
        let me = getpid()

        @Test func aLoopbackListenerOfThisProcessIsOwned() throws {
            let l = try Listener.make(bind: "127.0.0.1")
            defer { l.close() }
            #expect(greed_pid_listens_on_loopback(me, l.port) == 1)
            #expect(RealPortOwnership().ownsLoopbackListener(pid: me, port: l.port))
        }

        @Test func anotherPortIsNotOwned() throws {
            let l = try Listener.make(bind: "127.0.0.1")
            defer { l.close() }
            // Below the range the system hands out: every test runs in this one process, so the port next to ours is
            // often another test's listener.
            let other: UInt16 = 20001
            #expect(greed_pid_listens_on_loopback(me, other) == 0)
            #expect(RealPortOwnership().ownsLoopbackListener(pid: me, port: other) == false)
        }

        @Test func aWildcardListenerDoesNotCount() throws {
            let l = try Listener.make(bind: "0.0.0.0")
            defer { l.close() }
            #expect(greed_pid_listens_on_loopback(me, l.port) == 0, "the guard wants exactly 127.0.0.1")
        }

        @Test func anEstablishedConnectionIsNotAListener() throws {
            let l = try Listener.make(bind: "127.0.0.1")
            defer { l.close() }
            let client = socket(AF_INET, SOCK_STREAM, 0)
            defer { close(client) }
            var a = sockaddr_in()
            a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            a.sin_family = sa_family_t(AF_INET)
            a.sin_port = l.port.bigEndian
            inet_pton(AF_INET, "127.0.0.1", &a.sin_addr)
            let rc = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(client, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
            #expect(rc == 0)
            var local = sockaddr_in()
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            _ = withUnsafeMutablePointer(to: &local) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(client, $0, &length) } }
            let ephemeral = UInt16(bigEndian: local.sin_port)
            #expect(greed_pid_listens_on_loopback(me, ephemeral) == 0)
        }

        @Test func aClosedListenerStopsCounting() throws {
            let l = try Listener.make(bind: "127.0.0.1")
            #expect(greed_pid_listens_on_loopback(me, l.port) == 1)
            l.close()
            #expect(greed_pid_listens_on_loopback(me, l.port) == 0)
        }

        @Test func anotherProcessDoesNotOwnOurListener() throws {
            let l = try Listener.make(bind: "127.0.0.1")
            defer { l.close() }
            // The parent process (swift test or Xcode) is ours to inspect or refused: either way it must not be 1.
            #expect(greed_pid_listens_on_loopback(getppid(), l.port) != 1)
            #expect(RealPortOwnership().ownsLoopbackListener(pid: getppid(), port: l.port) == false)
        }

        @Test func aMissingPidIsAnError() {
            #expect(greed_pid_listens_on_loopback(999_999, 47080) == -1)
            #expect(RealPortOwnership().ownsLoopbackListener(pid: 999_999, port: 47080) == false)
        }

        @Test func aV4MappedLoopbackListenerCounts() throws {
            let l = try Listener.make(family: AF_INET6, bind: "::ffff:127.0.0.1")
            defer { l.close() }
            var storage = sockaddr_in6()
            var length = socklen_t(MemoryLayout<sockaddr_in6>.size)
            _ = withUnsafeMutablePointer(to: &storage) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(l.fd, $0, &length) } }
            let port = UInt16(bigEndian: storage.sin6_port)
            #expect(greed_pid_listens_on_loopback(me, port) == 1)
        }

        @Test func anIPv6LoopbackListenerIsNot127001() throws {
            let l = try Listener.make(family: AF_INET6, bind: "::1")
            defer { l.close() }
            var storage = sockaddr_in6()
            var length = socklen_t(MemoryLayout<sockaddr_in6>.size)
            _ = withUnsafeMutablePointer(to: &storage) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(l.fd, $0, &length) } }
            #expect(greed_pid_listens_on_loopback(me, UInt16(bigEndian: storage.sin6_port)) == 0)
        }

        /// The Mac forwarder binds with Network.framework exactly like this; the guard has to recognise it.
        @Test func aNetworkFrameworkListenerBoundLikeTheForwarderIsRecognised() async throws {
            let probe = try Listener.make(bind: "127.0.0.1")
            let port = probe.port
            probe.close()

            let parameters = NWParameters.tcp
            parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!)
            let listener = try NWListener(using: parameters)
            listener.newConnectionHandler = { $0.cancel() }
            let ready = Guarded<Bool>(false)
            listener.stateUpdateHandler = { if case .ready = $0 { ready.with { $0 = true } } }
            listener.start(queue: DispatchQueue(label: "test.listener"))
            defer { listener.cancel() }
            #expect(waitUntil { ready.with { $0 } })
            #expect(greed_pid_listens_on_loopback(me, port) == 1)
        }

        @Test func peerCredentialsOfARealUnixConnection() throws {
            let dir = try makeTempDirectory()
            defer { try? FileManager.default.removeItem(atPath: dir) }
            let path = dir + "/s.sock"
            let listenFD = try ListenSocket.bindUnix(path: path)
            defer { close(listenFD) }
            let client = try HelperSocketClient(socketPath: path, timeout: 2)
            defer { client.close() }
            let accepted = accept(listenFD, nil, nil)
            #expect(accepted >= 0)
            defer { close(accepted) }
            let peer = try RealPeerCredentialReader().read(fd: accepted)
            #expect(peer.uid == getuid())
            #expect(peer.pid == getpid())
        }

        @Test func theDevSocketIsOwnerOnly() throws {
            let dir = try makeTempDirectory()
            defer { try? FileManager.default.removeItem(atPath: dir) }
            let path = dir + "/s.sock"
            let fd = try ListenSocket.bindUnix(path: path)
            defer { close(fd) }
            var info = stat()
            #expect(lstat(path, &info) == 0)
            #expect(info.st_mode & 0o777 == 0o600)
            #expect(info.st_mode & S_IFMT == S_IFSOCK)
        }

        @Test func bindRefusesAPathThatIsNotOurSocket() throws {
            let dir = try makeTempDirectory()
            defer { try? FileManager.default.removeItem(atPath: dir) }
            let path = dir + "/regular"
            FileManager.default.createFile(atPath: path, contents: Data("x".utf8))
            #expect(throws: BackendError.self) { try ListenSocket.bindUnix(path: path) }
            #expect(throws: BackendError.self) { try ListenSocket.bindUnix(path: "relative.sock") }
            #expect(throws: BackendError.self) { try ListenSocket.bindUnix(path: "/" + String(repeating: "a", count: 120)) }
        }

        @Test func aStaleSocketFileIsReplaced() throws {
            let dir = try makeTempDirectory()
            defer { try? FileManager.default.removeItem(atPath: dir) }
            let path = dir + "/s.sock"
            close(try ListenSocket.bindUnix(path: path))
            let again = try ListenSocket.bindUnix(path: path)
            close(again)
        }
    }
}
