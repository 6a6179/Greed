import Darwin
import Foundation
import GreedHelperProtocol
import Testing

@testable import GreedMacNet

private final class BundleAnchor {}

/// Finds the `greedd` that SwiftPM built next to the test bundle.
private func greeddPath() throws -> String {
    var candidates: [URL] = [Bundle(for: BundleAnchor.self).bundleURL.deletingLastPathComponent().appendingPathComponent("greedd")]
    // swift test from the package directory: .build*/<triple>/debug/greedd
    var dir = URL(fileURLWithPath: #filePath)
    for _ in 0..<4 { dir.deleteLastPathComponent() }
    if let names = try? FileManager.default.contentsOfDirectory(atPath: dir.path) {
        for name in names where name.hasPrefix(".build") {
            candidates.append(dir.appendingPathComponent("\(name)/debug/greedd"))
            candidates.append(dir.appendingPathComponent("\(name)/arm64-apple-macosx/debug/greedd"))
        }
    }
    guard let found = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0.path) }) else {
        throw TestFailure("greedd was not built; looked in \(candidates.map(\.path))")
    }
    return found.path
}

/// A real `greedd --dev-socket ... --dry-run` process. Its stderr (log lines and every recorded fake operation) goes to
/// a file the test reads.
private final class DaemonProcess {
    let dir: String
    let socket: String
    let errorFile: String
    let process = Process()

    init(extraArguments: [String] = []) throws {
        dir = try makeTempDirectory()
        socket = dir + "/helper.sock"
        errorFile = dir + "/stderr.log"
        FileManager.default.createFile(atPath: errorFile, contents: nil)
        process.executableURL = URL(fileURLWithPath: try greeddPath())
        process.arguments = ["--dev-socket", socket, "--dry-run"] + extraArguments
        process.standardError = try FileHandle(forWritingTo: URL(fileURLWithPath: errorFile))
        process.standardOutput = FileHandle.nullDevice
        try process.run()
        guard waitUntil(timeout: 10, { stderr.contains("dev mode (dry run)") }) else {
            process.terminate()
            throw TestFailure("greedd did not become ready: \(stderr)")
        }
    }

    var stderr: String { (try? String(contentsOfFile: errorFile, encoding: .utf8)) ?? "" }

    /// The recorded fake operations, in order, without timestamps.
    var operations: [String] {
        stderr.split(separator: "\n").compactMap { line in
            guard let range = line.range(of: " greedd: op ") else { return nil }
            return String(line[range.upperBound...])
        }
    }

    func client() throws -> HelperSocketClient { try HelperSocketClient(socketPath: socket, timeout: 8) }

    func stop() {
        if process.isRunning {
            process.terminate()
            process.waitUntilExit()
        }
        try? FileManager.default.removeItem(atPath: dir)
    }
}

/// A TCP listener on loopback owned by the test process, so the daemon's real ownership check passes for it.
private func loopbackListener() throws -> (fd: Int32, port: Int) {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    var a = sockaddr_in()
    a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    a.sin_family = sa_family_t(AF_INET)
    inet_pton(AF_INET, "127.0.0.1", &a.sin_addr)
    let rc = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
    guard rc == 0, listen(fd, 4) == 0 else { throw TestFailure("could not listen") }
    var bound = sockaddr_in()
    var length = socklen_t(MemoryLayout<sockaddr_in>.size)
    _ = withUnsafeMutablePointer(to: &bound) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) } }
    return (fd, Int(UInt16(bigEndian: bound.sin_port)))
}

extension MacNetTests {
    /// The real `greedd` binary, unprivileged, against the recording fakes.
    @Suite struct EndToEndTests {
        @Test func refusesToStartWithoutBothDevFlags() throws {
            for args in [[], ["--dry-run"], ["--dev-socket", "/tmp/never.sock"], ["--bogus"]] {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: try greeddPath())
                p.arguments = args
                let err = Pipe()
                p.standardError = err
                try p.run()
                p.waitUntilExit()
                #expect(p.terminationStatus == 64, "\(args)")
                let text = String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                #expect(text.contains("refused"))
            }
        }

        @Test func printsItsVersion() throws {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: try greeddPath())
            p.arguments = ["--version"]
            let out = Pipe()
            p.standardOutput = out
            try p.run()
            p.waitUntilExit()
            #expect(String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self) == HelperProtocolInfo.version + "\n")
        }

        @Test func drivesEveryVerbOverTheSocket() throws {
            let daemon = try DaemonProcess()
            defer { daemon.stop() }
            let (listenerFD, port) = try loopbackListener()
            defer { close(listenerFD) }

            let c = try daemon.client()
            let hello = try c.send(.hello(clientVersion: HelperProtocolInfo.version)).result
            #expect(hello?.helperVersion == HelperProtocolInfo.version)
            #expect(hello?.compatible == true)
            #expect(try c.send(.status).result?.state?.mode == .off)

            // The real proc_pidfdinfo check, against this process's own listener.
            // Below the range the system hands out: every test runs in this one process, so the port next to ours is
            // often another test's listener.
            let notOurs = 20001
            #expect(try c.send(.proxyEnable(try ProxyParams(socksPort: notOurs))).error?.code == .portNotOwned)
            #expect(try c.send(.tunnelUp(try TunnelParams(socksPort: notOurs))).error?.code == .portNotOwned)

            let enabled = try c.send(.proxyEnable(try ProxyParams(socksPort: port, extraBypass: ["corp.example"])))
            #expect(enabled.ok, "\(String(describing: enabled.error))")
            #expect(try c.send(.ping).result?.state?.mode == .proxy)
            #expect(try c.send(.tunnelUp(try TunnelParams(socksPort: port))).error?.code == .wrongMode)
            #expect(try c.send(.proxyDisable).result?.restore?.proxyRestored.count == 2)

            let up = try c.send(.tunnelUp(try TunnelParams(socksPort: port)))
            #expect(up.ok, "\(String(describing: up.error))")
            #expect(up.result?.state?.tunnelInterface == "utun9")
            #expect(try c.send(.ping).ok)
            #expect(try c.send(.tunnelDown).ok)
            #expect(try c.send(.restore).ok)

            let ops = daemon.operations
            #expect(ops.contains("journal.write fsync services=2"))
            let write = try #require(ops.firstIndex { $0.hasPrefix("journal.write") })
            let firstSet = try #require(ops.firstIndex { $0.hasPrefix("prefs.set") })
            #expect(write < firstSet)
            #expect(ops.contains("engine.terminate"))
            #expect(ops.contains { $0.hasPrefix("store.add State:/Network/Service/") && $0.hasSuffix("/IPv4") })
        }

        @Test func killingTheClientMidSessionRestoresTheTunnel() throws {
            let daemon = try DaemonProcess()
            defer { daemon.stop() }
            let (listenerFD, port) = try loopbackListener()
            defer { close(listenerFD) }

            let c = try daemon.client()
            _ = try c.send(.hello(clientVersion: HelperProtocolInfo.version))
            #expect(try c.send(.tunnelUp(try TunnelParams(socksPort: port))).ok)
            let before = daemon.operations.count
            c.close()

            #expect(waitUntil { daemon.operations.contains("engine.terminate") })
            let restore = Array(daemon.operations.dropFirst(before))
            let removed = restore.filter { $0.hasPrefix("store.remove") }
            #expect(removed.count == 3, "all three fabricated keys are removed")
            let terminate = try #require(restore.firstIndex(of: "engine.terminate"))
            #expect(restore.firstIndex { $0.hasPrefix("store.remove") }! < terminate, "keys go first, then the engine")
            #expect(restore.contains("cmd /usr/bin/dscacheutil -flushcache"))

            let again = try daemon.client()
            let state = try again.send(.status).result?.state
            #expect(state?.mode == .off)
            #expect(state?.lastRestore?.reason == .clientDisconnected)
        }

        @Test func killingTheClientMidProxySessionRestoresTheSettings() throws {
            let daemon = try DaemonProcess()
            defer { daemon.stop() }
            let (listenerFD, port) = try loopbackListener()
            defer { close(listenerFD) }

            let c = try daemon.client()
            _ = try c.send(.hello(clientVersion: HelperProtocolInfo.version))
            #expect(try c.send(.proxyEnable(try ProxyParams(socksPort: port))).ok)
            let before = daemon.operations.count
            c.close()
            #expect(waitUntil { daemon.operations.contains("journal.remove") })
            let restore = Array(daemon.operations.dropFirst(before))
            #expect(restore.contains("prefs.commit"))
            #expect(restore.contains("prefs.apply"))
            #expect(restore.filter { $0.hasPrefix("prefs.set") }.count == 2)
        }

        /// A real separate process holds the socket and the port, then gets kill -9.
        @Test(.enabled(if: FileManager.default.isExecutableFile(atPath: "/usr/bin/python3")))
        func aRealClientProcessKilledWithSIGKILLIsCleanedUp() throws {
            let daemon = try DaemonProcess()
            defer { daemon.stop() }

            let script = """
                import json, socket, struct, sys, time
                def frame(o):
                    b = json.dumps(o).encode()
                    return struct.pack('>I', len(b)) + b
                def read(s):
                    h = b''
                    while len(h) < 4: h += s.recv(4 - len(h))
                    n = struct.unpack('>I', h)[0]
                    b = b''
                    while len(b) < n: b += s.recv(n - len(b))
                    return json.loads(b)
                l = socket.socket(); l.bind(('127.0.0.1', 0)); l.listen(4)
                port = l.getsockname()[1]
                s = socket.socket(socket.AF_UNIX); s.connect(sys.argv[1])
                s.sendall(frame({'id': 1, 'verb': 'hello', 'params': {'clientVersion': '1.0.0'}})); read(s)
                s.sendall(frame({'id': 2, 'verb': 'tunnel.up', 'params': {'socksPort': port}}))
                r = read(s)
                print('UP' if r.get('ok') else 'FAIL ' + json.dumps(r), flush=True)
                time.sleep(120)
                """
            let child = Process()
            child.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            child.arguments = ["-I", "-c", script, daemon.socket]
            let out = Pipe()
            child.standardOutput = out
            child.standardError = FileHandle.nullDevice
            try child.run()
            defer { if child.isRunning { child.terminate() } }

            let line = Guarded<String>("")
            DispatchQueue.global().async {
                let data = out.fileHandleForReading.availableData
                line.with { $0 = String(decoding: data, as: UTF8.self) }
            }
            #expect(waitUntil(timeout: 15) { line.with { $0 }.contains("UP") || line.with { $0 }.contains("FAIL") })
            #expect(line.with { $0 }.hasPrefix("UP"), "\(line.with { $0 })")

            kill(child.processIdentifier, SIGKILL)
            child.waitUntilExit()
            #expect(waitUntil { daemon.operations.contains("engine.terminate") })
            #expect(daemon.stderr.contains("restored (client-disconnected)"))
        }

        @Test func sigtermRestoresAndExitsCleanly() throws {
            let daemon = try DaemonProcess()
            defer { daemon.stop() }
            let (listenerFD, port) = try loopbackListener()
            defer { close(listenerFD) }

            let c = try daemon.client()
            _ = try c.send(.hello(clientVersion: HelperProtocolInfo.version))
            #expect(try c.send(.tunnelUp(try TunnelParams(socksPort: port))).ok)

            kill(daemon.process.processIdentifier, SIGTERM)
            daemon.process.waitUntilExit()
            #expect(daemon.process.terminationStatus == 0)
            #expect(daemon.operations.contains("engine.terminate"))
            #expect(daemon.stderr.contains("restored (sigterm)"))
            #expect(try c.readResponse() == nil)
        }

        @Test func aHungClientIsRestoredAfterThePingTimeout() throws {
            let daemon = try DaemonProcess(extraArguments: ["--ping-timeout", "1"])
            defer { daemon.stop() }
            let (listenerFD, port) = try loopbackListener()
            defer { close(listenerFD) }

            let c = try daemon.client()
            _ = try c.send(.hello(clientVersion: HelperProtocolInfo.version))
            #expect(try c.send(.tunnelUp(try TunnelParams(socksPort: port))).ok)
            let started = Date()
            #expect(try c.readResponse() == nil, "the daemon hung up on the silent client")
            #expect(Date().timeIntervalSince(started) < 6)
            #expect(daemon.operations.contains("engine.terminate"))
            #expect(daemon.stderr.contains("restored (ping-timeout)"))
        }

        @Test func aSecondClientIsRefusedWhileTheFirstIsConnected() throws {
            let daemon = try DaemonProcess()
            defer { daemon.stop() }
            let first = try daemon.client()
            _ = try first.send(.hello(clientVersion: HelperProtocolInfo.version))
            let second = try daemon.client()
            #expect(try second.readResponse()?.error?.code == .busy)
            #expect(try first.send(.ping).ok)
        }

        @Test func aMismatchedClientCannotEnableAnything() throws {
            let daemon = try DaemonProcess()
            defer { daemon.stop() }
            let (listenerFD, port) = try loopbackListener()
            defer { close(listenerFD) }
            let c = try daemon.client()
            #expect(try c.send(.hello(clientVersion: "9.0.0")).result?.compatible == false)
            #expect(try c.send(.proxyEnable(try ProxyParams(socksPort: port))).error?.code == .versionMismatch)
            #expect(daemon.operations.contains { $0.hasPrefix("prefs.set") } == false)
        }
    }
}
