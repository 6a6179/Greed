import Darwin
import Foundation
import GreedHelperProtocol
import Synchronization
import Testing

@testable import GreedLink

private final class BundleAnchor {}

/// The `greedd` SwiftPM built next to the test bundle (the test target depends on the executable target).
private func greeddPath() throws -> String {
    var candidates = [Bundle(for: BundleAnchor.self).bundleURL.deletingLastPathComponent().appendingPathComponent("greedd")]
    var root = URL(fileURLWithPath: #filePath)
    for _ in 0..<3 { root.deleteLastPathComponent() }
    if let names = try? FileManager.default.contentsOfDirectory(atPath: root.path) {
        for name in names where name.hasPrefix(".build") {
            candidates.append(root.appendingPathComponent("\(name)/debug/greedd"))
            candidates.append(root.appendingPathComponent("\(name)/arm64-apple-macosx/debug/greedd"))
        }
    }
    guard let found = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0.path) }) else {
        throw TestFailure("greedd was not built; looked in \(candidates.map(\.path))")
    }
    return found.path
}

/// `greedd --dev-socket PATH --dry-run`: the real daemon, unprivileged, with every Mac-changing operation faked.
private final class DryRunDaemon: @unchecked Sendable {
    let dir: URL
    let socket: String
    let process = Process()
    private let errorFile: String

    init(pingTimeout: Double? = nil) throws {
        dir = try temporaryDirectory("greedd")
        socket = dir.appendingPathComponent("h.sock").path
        errorFile = dir.appendingPathComponent("stderr.log").path
        FileManager.default.createFile(atPath: errorFile, contents: nil)
        process.executableURL = URL(fileURLWithPath: try greeddPath())
        process.arguments = ["--dev-socket", socket, "--dry-run"] + (pingTimeout.map { ["--ping-timeout", "\($0)"] } ?? [])
        process.standardError = try FileHandle(forWritingTo: URL(fileURLWithPath: errorFile))
        process.standardOutput = FileHandle.nullDevice
        try process.run()
        let deadline = Date().addingTimeInterval(10)
        while !stderr.contains("dev mode (dry run)"), Date() < deadline { Thread.sleep(forTimeInterval: 0.02) }
        guard stderr.contains("dev mode (dry run)") else {
            process.terminate()
            throw TestFailure("greedd did not become ready: \(stderr)")
        }
    }

    var stderr: String { (try? String(contentsOfFile: errorFile, encoding: .utf8)) ?? "" }
    var operations: [String] {
        stderr.split(separator: "\n").compactMap { line in
            line.range(of: " greedd: op ").map { String(line[$0.upperBound...]) }
        }
    }

    func stop() {
        // Not waitUntilExit: it needs a run loop and can hang forever when called from a Swift concurrency thread.
        if process.isRunning { process.terminate() }
        let deadline = Date().addingTimeInterval(5)
        while process.isRunning, Date() < deadline { Thread.sleep(forTimeInterval: 0.01) }
        if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        try? FileManager.default.removeItem(at: dir)
    }
}

/// A listener on 127.0.0.1 owned by this process: the daemon's ownership check passes for it, and closing it makes the check fail.
private final class LoopbackListener: @unchecked Sendable {
    private(set) var fd: Int32
    let port: UInt16

    init() throws {
        let s = socket(AF_INET, SOCK_STREAM, 0)
        var a = sockaddr_in()
        a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        a.sin_family = sa_family_t(AF_INET)
        inet_pton(AF_INET, "127.0.0.1", &a.sin_addr)
        let rc = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(s, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        guard rc == 0, listen(s, 4) == 0 else { throw TestFailure("could not listen") }
        var bound = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &bound) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(s, $0, &length) } }
        fd = s
        port = UInt16(bigEndian: bound.sin_port)
    }

    func close() {
        if fd >= 0 { Darwin.close(fd) }
        fd = -1
    }

    deinit { close() }
}

private actor Collected {
    var events: [HelperClientEvent] = []
    func add(_ e: HelperClientEvent) { events.append(e) }
}

private func collect(_ client: HelperClient) -> (Collected, Task<Void, Never>) {
    let box = Collected()
    let task = Task { for await e in client.events { await box.add(e) } }
    return (box, task)
}

private func within(_ seconds: Double, _ condition: @Sendable () async -> Bool) async -> Bool {
    await waitUntil(timeout: seconds) { await condition() }
}

extension LinkTests {
    @Suite struct HelperClientTests {
        @Test func helloVersionCheckAndEveryVerbAgainstTheDryRunDaemon() async throws {
            let daemon = try DryRunDaemon()
            defer { daemon.stop() }
            let listener = try LoopbackListener()
            let client = HelperClient(socketPath: daemon.socket)
            defer { client.close() }

            let hello = try await client.connect()
            #expect(hello.helperVersion == HelperProtocolInfo.version)
            #expect(hello.compatible)
            #expect(hello.state.mode == .off)
            #expect(try await client.status().mode == .off)

            // A port this process does not listen on is refused by the helper's own ownership check. It is below the range
            // the system hands out: every test runs in this one process, so the port next to ours is often another test's.
            let notOurs: UInt16 = 20001
            do {
                _ = try await client.enableProxy(socksPort: notOurs)
                Issue.record("expected port-not-owned")
            } catch HelperClientError.helper(let body) {
                #expect(body.code == .portNotOwned)
            }

            let enabled = try await client.enableProxy(socksPort: listener.port, extraBypass: ["corp.example"])
            #expect(enabled.state?.mode == .proxy)
            #expect(try await client.status().journal.present)
            do {
                _ = try await client.tunnelUp(socksPort: listener.port)
                Issue.record("expected wrong-mode")
            } catch HelperClientError.helper(let body) {
                #expect(body.code == .wrongMode)
            }
            #expect(try await client.disableProxy().restore?.proxyRestored.count == 2)

            let up = try await client.tunnelUp(socksPort: listener.port)
            #expect(up.state?.tunnelInterface == "utun9")
            #expect(try await client.status().mode == .tunnel)
            #expect(try await client.tunnelDown().restore?.tunnelTornDown == true)
            _ = try await client.restore()
            #expect(try await client.status().mode == .off)

            let ops = daemon.operations
            #expect(ops.contains("journal.write fsync services=2"))
            #expect(ops.contains("engine.terminate"))
        }

        @Test func aMajorVersionMismatchIsReturnedAndOnlyEnableAndUpAreRefused() async throws {
            let daemon = try DryRunDaemon()
            defer { daemon.stop() }
            let listener = try LoopbackListener()
            let client = HelperClient(socketPath: daemon.socket, clientVersion: "2.0.0")
            defer { client.close() }

            let hello = try await client.connect()
            #expect(!hello.compatible)
            #expect(hello.helperVersion == HelperProtocolInfo.version)
            await #expect(throws: HelperClientError.versionMismatch(helper: HelperProtocolInfo.version, client: "2.0.0")) {
                _ = try await client.enableProxy(socksPort: listener.port)
            }
            await #expect(throws: HelperClientError.versionMismatch(helper: HelperProtocolInfo.version, client: "2.0.0")) {
                _ = try await client.tunnelUp(socksPort: listener.port)
            }
            // Restoring must never be blocked by a version skew.
            _ = try await client.restore()
            _ = try await client.disableProxy()
            _ = try await client.tunnelDown()
            #expect(try await client.status().mode == .off)
        }

        @Test func aSecondClientIsToldTheHelperIsBusy() async throws {
            let daemon = try DryRunDaemon()
            defer { daemon.stop() }
            let first = HelperClient(socketPath: daemon.socket)
            defer { first.close() }
            _ = try await first.connect()
            let second = HelperClient(socketPath: daemon.socket)
            defer { second.close() }
            do {
                _ = try await second.connect()
                Issue.record("expected busy")
            } catch HelperClientError.helper(let body) {
                #expect(body.code == .busy)
            }
        }

        @Test func aMissingSocketIsReportedAsUnreachable() async throws {
            let client = HelperClient(socketPath: NSTemporaryDirectory() + "greed-none-\(getpid()).sock")
            defer { client.close() }
            do {
                _ = try await client.connect()
                Issue.record("expected unreachable")
            } catch HelperClientError.unreachable(let why) {
                #expect(why.contains("no socket"))
            }
            await #expect(throws: HelperClientError.notConnected) { _ = try await client.status() }
        }

        // MARK: Dead-man behaviour

        @Test func pingingKeepsTheModeAliveWellPastTheHelpersTimeout() async throws {
            let daemon = try DryRunDaemon(pingTimeout: 1)
            defer { daemon.stop() }
            let listener = try LoopbackListener()
            let client = HelperClient(socketPath: daemon.socket, pingInterval: 0.2)
            defer { client.close() }
            _ = try await client.connect()
            _ = try await client.tunnelUp(socksPort: listener.port)
            try await Task.sleep(for: .seconds(3))
            #expect(try await client.status().mode == .tunnel, "three timeouts' worth of silence would have restored it")
        }

        @Test func aHelperSideTimeoutIsNoticedWithoutAnyPingAndItsReasonIsSurfaced() async throws {
            let daemon = try DryRunDaemon(pingTimeout: 1)
            defer { daemon.stop() }
            let listener = try LoopbackListener()
            // No ping timer: only the idle read can discover that the helper hung up.
            let client = HelperClient(socketPath: daemon.socket, pingInterval: nil)
            let (events, task) = collect(client)
            defer { task.cancel(); client.close() }
            _ = try await client.connect()
            _ = try await client.tunnelUp(socksPort: listener.port)

            #expect(await within(6) { await events.events.contains { if case .connectionLost = $0 { true } else { false } } })
            await #expect(throws: HelperClientError.notConnected) { _ = try await client.status() }

            let record = await HelperClient.lastRestore(socketPath: daemon.socket)
            #expect(record?.reason == .pingTimeout)
            #expect(record?.reason.isAutomatic == true)
            #expect(record?.report.tunnelTornDown == true)
        }

        @Test func theHelperDyingEndsTheSessionWithAConnectionLostEvent() async throws {
            let daemon = try DryRunDaemon()
            defer { daemon.stop() }
            let client = HelperClient(socketPath: daemon.socket, pingInterval: 0.2)
            let (events, task) = collect(client)
            defer { task.cancel(); client.close() }
            _ = try await client.connect()
            daemon.process.terminate()
            #expect(await within(5) { await events.events.contains { if case .connectionLost = $0 { true } else { false } } })
            await #expect(throws: HelperClientError.notConnected) { _ = try await client.status() }
        }

        @Test func losingTheListenerMakesTheHelperRestoreAndTheClientSayWhy() async throws {
            let daemon = try DryRunDaemon()
            defer { daemon.stop() }
            let listener = try LoopbackListener()
            let client = HelperClient(socketPath: daemon.socket, pingInterval: 0.2)
            let (events, task) = collect(client)
            defer { task.cancel(); client.close() }
            _ = try await client.connect()
            _ = try await client.tunnelUp(socksPort: listener.port)
            listener.close()

            #expect(await within(6) { await events.events.contains { if case .connectionLost = $0 { true } else { false } } })
            let all = await events.events
            #expect(all.contains { if case .helperError(let b) = $0 { b.code == .portNotOwned } else { false } })
            #expect(await HelperClient.lastRestore(socketPath: daemon.socket)?.reason == .portOwnershipLost)
        }

        @Test func closingTheClientRestoresTheNetworkLikeAKill() async throws {
            let daemon = try DryRunDaemon()
            defer { daemon.stop() }
            let listener = try LoopbackListener()
            let client = HelperClient(socketPath: daemon.socket, pingInterval: 0.2)
            _ = try await client.connect()
            _ = try await client.enableProxy(socksPort: listener.port)
            client.close()
            #expect(await within(5) { daemon.operations.contains("journal.remove") })
            #expect(daemon.operations.contains("prefs.commit"))
            let record = await HelperClient.lastRestore(socketPath: daemon.socket)
            #expect(record?.reason == .clientDisconnected)
        }

        // MARK: A helper that restores and stays connected

        @Test func aModeThatEndsByItselfIsReportedWithTheHelpersRecord() async throws {
            let record = RestoreRecord(reason: .engineExited, at: "2026-11-26T00:00:00Z", report: {
                var r = RestoreReport()
                r.tunnelTornDown = true
                return r
            }())
            let server = try ScriptedHelper { request, count in
                switch request {
                case .hello: return HelperResult(helperVersion: HelperProtocolInfo.version, protocolMajor: 1, compatible: true, state: HelperState(mode: .off, journal: JournalStatus(present: false, serviceCount: 0)))
                case .tunnelUp: return HelperResult(state: HelperState(mode: .tunnel, tunnelInterface: "utun9", socksPort: 1234, journal: JournalStatus(present: false, serviceCount: 0)))
                case .ping where count < 3: return HelperResult(state: HelperState(mode: .tunnel, tunnelInterface: "utun9", socksPort: 1234, journal: JournalStatus(present: false, serviceCount: 0)))
                case .ping: return HelperResult(state: HelperState(mode: .off, journal: JournalStatus(present: false, serviceCount: 0), lastRestore: record))
                default: return HelperResult()
                }
            }
            defer { server.stop() }
            let client = HelperClient(socketPath: server.path, pingInterval: 0.1)
            let (events, task) = collect(client)
            defer { task.cancel(); client.close() }
            _ = try await client.connect()
            _ = try await client.tunnelUp(socksPort: 1234)

            #expect(await within(5) { await events.events.contains { if case .modeEndedByHelper = $0 { true } else { false } } })
            let ended = await events.events.compactMap { e -> RestoreRecord?? in if case .modeEndedByHelper(let r) = e { .some(r) } else { nil } }
            #expect(ended.first == .some(record))
            // It is not a lost connection: the socket is still there.
            #expect(await events.events.allSatisfy { if case .connectionLost = $0 { false } else { true } })
        }

        @Test func pingsAreSentOnATimerEvenWhileNothingElseHappens() async throws {
            let pings = Mutex(0)
            let server = try ScriptedHelper { request, _ in
                if case .ping = request { pings.withLock { $0 += 1 } }
                return HelperResult(helperVersion: HelperProtocolInfo.version, protocolMajor: 1, compatible: true, state: HelperState(mode: .off, journal: JournalStatus(present: false, serviceCount: 0)))
            }
            defer { server.stop() }
            let client = HelperClient(socketPath: server.path, pingInterval: 0.1)
            defer { client.close() }
            _ = try await client.connect()
            try await Task.sleep(for: .seconds(1))
            let n = pings.withLock { $0 }
            #expect(n >= 6 && n <= 11, "expected about ten pings in a second at a 0.1 s interval, saw \(n)")
        }

        // MARK: connectionLost is for losses nobody asked for

        private static let offState = HelperState(mode: .off, journal: JournalStatus(present: false, serviceCount: 0))
        private static let hello = HelperResult(helperVersion: HelperProtocolInfo.version, protocolMajor: 1, compatible: true, state: offState)

        @Test func aFailedHelloIsNotAlsoReportedAsALostConnection() async throws {
            let daemon = try DryRunDaemon()
            defer { daemon.stop() }
            let first = HelperClient(socketPath: daemon.socket)
            defer { first.close() }
            _ = try await first.connect()
            let second = HelperClient(socketPath: daemon.socket)
            let (events, task) = collect(second)
            defer { task.cancel(); second.close() }
            await #expect(throws: HelperClientError.self) { _ = try await second.connect() }
            try await Task.sleep(for: .milliseconds(500))
            #expect(await events.events.allSatisfy { if case .connectionLost = $0 { false } else { true } })
        }

        @Test func aHelloTheHelperNeverAnswersIsNotAlsoReportedAsALostConnection() async throws {
            let server = try ScriptedHelper { _, _ in Self.hello }
            server.dropOn = .hello
            defer { server.stop() }
            let client = HelperClient(socketPath: server.path, pingInterval: nil)
            let (events, task) = collect(client)
            defer { task.cancel(); client.close() }
            await #expect(throws: HelperClientError.self) { _ = try await client.connect() }
            try await Task.sleep(for: .milliseconds(300))
            #expect(await events.events.allSatisfy { if case .connectionLost = $0 { false } else { true } }, "the throw is the signal")
        }

        @Test func aStatusCallCanUseAShortTimeoutOfItsOwn() async throws {
            let server = try ScriptedHelper { _, _ in Self.hello }
            server.silentOn = .status
            defer { server.stop() }
            let client = HelperClient(socketPath: server.path, pingInterval: nil, requestTimeout: 30)
            defer { client.close() }
            _ = try await client.connect()
            let started = ContinuousClock.now
            await #expect(throws: HelperClientError.self) { _ = try await client.status(timeout: 0.4) }
            #expect(started.duration(to: .now) < .seconds(5), "the call's own timeout applies, not the client's 30 s")
        }

        @Test func closingWhileARequestIsInFlightIsNotALostConnection() async throws {
            let server = try ScriptedHelper { request, _ in
                if case .status = request { Thread.sleep(forTimeInterval: 0.6) }
                return Self.hello
            }
            defer { server.stop() }
            let client = HelperClient(socketPath: server.path, pingInterval: nil)
            let (events, task) = collect(client)
            defer { task.cancel() }
            _ = try await client.connect()
            let pending = Task { try? await client.status() }
            try await Task.sleep(for: .milliseconds(150))
            client.close()
            _ = await pending.value
            try await Task.sleep(for: .milliseconds(300))
            #expect(await events.events.allSatisfy { if case .connectionLost = $0 { false } else { true } }, "the app asked for this")
        }

        @Test func anUninstallThatEndsWithTheHelpersHangUpIsNotALostConnection() async throws {
            let server = try ScriptedHelper { _, _ in Self.hello }
            server.hangUpAfter = .uninstall
            defer { server.stop() }
            let client = HelperClient(socketPath: server.path, pingInterval: nil)
            let (events, task) = collect(client)
            defer { task.cancel(); client.close() }
            _ = try await client.connect()
            _ = try await client.uninstall()
            try await Task.sleep(for: .milliseconds(400))
            #expect(await events.events.allSatisfy { if case .connectionLost = $0 { false } else { true } })
        }

        @Test func aHelperThatHangsUpUnexpectedlyIsStillReportedOnce() async throws {
            let server = try ScriptedHelper { _, _ in Self.hello }
            server.hangUpAfter = .hello
            defer { server.stop() }
            let client = HelperClient(socketPath: server.path, pingInterval: nil)
            let (events, task) = collect(client)
            defer { task.cancel(); client.close() }
            _ = try await client.connect()
            #expect(await within(5) { await events.events.contains { if case .connectionLost = $0 { true } else { false } } })
            try await Task.sleep(for: .milliseconds(200))
            #expect(await events.events.filter { if case .connectionLost = $0 { true } else { false } }.count == 1)
        }

        // MARK: Installation state from files

        @Test func installationStateIsReadFromTheFilesAnyUserCanRead() throws {
            let dir = try temporaryDirectory("install")
            defer { try? FileManager.default.removeItem(at: dir) }
            let config = dir.appendingPathComponent("helper.plist").path
            let binary = dir.appendingPathComponent("greedd").path
            let plist = dir.appendingPathComponent("daemon.plist").path
            func detect() -> HelperInstallation { HelperInstallation.detect(configPath: config, binaryPath: binary, daemonPlistPath: plist) }

            #expect(detect() == .notInstalled)
            FileManager.default.createFile(atPath: binary, contents: Data())
            if case .orphaned(let why) = detect() { #expect(why.contains("helper.plist")) } else { Issue.record("expected orphaned") }
            FileManager.default.createFile(atPath: plist, contents: Data())
            func writeConfig(_ version: String?) throws {
                var dict: [String: Any] = ["AllowedUID": 501]
                if let version { dict["InstalledVersion"] = version }
                try PropertyListSerialization.data(fromPropertyList: dict, format: .xml, options: 0).write(to: URL(fileURLWithPath: config))
            }
            try writeConfig(HelperProtocolInfo.version)
            #expect(detect() == .installed(version: HelperProtocolInfo.version))
            try writeConfig("0.9.0")
            #expect(detect() == .outdated(version: "0.9.0"))
            try writeConfig(nil)
            if case .orphaned = detect() {} else { Issue.record("expected orphaned without a version") }
        }
    }
}

// MARK: A scripted helper for behaviour the dry-run daemon cannot produce on demand

private final class ScriptedHelper: @unchecked Sendable {
    let path: String
    private let listenFD: Int32
    private let handler: @Sendable (HelperRequest, Int) -> HelperResult
    /// Hangs up right after answering this verb, as the real helper does after an uninstall.
    var hangUpAfter: HelperVerb?
    /// Hangs up on this verb without answering.
    var dropOn: HelperVerb?
    /// Reads this verb and never answers it, leaving the connection open.
    var silentOn: HelperVerb?
    // Every descriptor here has exactly one owner that closes it, once: the accept thread closes the listener and each
    // serving thread closes its own client. stop() only wakes them. A second close would hit whatever got the number
    // next, which in a parallel test run is some other test's socket.
    private let clients = Mutex<Set<Int32>>([])
    private let stopping = Mutex(false)
    private let acceptEnded = DispatchSemaphore(value: 0)

    init(handler: @escaping @Sendable (HelperRequest, Int) -> HelperResult) throws {
        self.handler = handler
        path = NSTemporaryDirectory() + "greed-scripted-\(getpid())-\(UInt32.random(in: 0...UInt32.max)).sock"
        listenFD = socket(AF_UNIX, SOCK_STREAM, 0)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else {
            Darwin.close(listenFD)
            throw TestFailure("socket path too long")
        }
        withUnsafeMutableBytes(of: &address.sun_path) { raw in for (i, b) in bytes.enumerated() { raw[i] = b } }
        let rc = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(listenFD, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
        guard rc == 0, listen(listenFD, 4) == 0 else {
            Darwin.close(listenFD)
            throw TestFailure("could not listen on \(path)")
        }
        let fd = listenFD
        // Non-blocking, so a connection that goes away between poll() and accept() cannot park the thread in accept().
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        Thread.detachNewThread { [self] in
            defer {
                Darwin.close(fd)
                acceptEnded.signal()
            }
            while true {
                var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                let ready = poll(&descriptor, 1, 50)
                if stopping.withLock({ $0 }) { return }
                guard ready > 0 else { continue }
                let client = accept(fd, nil, nil)
                if client < 0 { continue }
                // The accepted socket inherits the listener's non-blocking flag; serve() uses blocking reads and writes.
                _ = fcntl(client, F_SETFL, fcntl(client, F_GETFL) & ~O_NONBLOCK)
                // A reply written after the client hung up (a slow handler) must be an error, not a SIGPIPE for the whole test run.
                var on: Int32 = 1
                setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
                // Registered under the lock stop() takes, so a client accepted during stop() is either woken by it or
                // refused here.
                let registered = clients.withLock { set -> Bool in
                    if stopping.withLock({ $0 }) { return false }
                    set.insert(client)
                    return true
                }
                guard registered else {
                    Darwin.close(client)
                    return
                }
                Thread.detachNewThread { [self] in
                    serve(client)
                    // Out of the set first: stop() must never touch a number this thread has already given back.
                    clients.withLock { _ = $0.remove(client) }
                    Darwin.close(client)
                }
            }
        }
    }

    /// Returns when the conversation is over. The caller closes `fd`.
    private func serve(_ fd: Int32) {
        var decoder = FrameDecoder()
        var counts: [HelperVerb: Int] = [:]
        var chunk = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = read(fd, &chunk, chunk.count)
            if n <= 0 { return }
            decoder.append(Data(chunk[0..<n]))
            while let frame = try? decoder.next() {
                guard let envelope = try? HelperRequestParser.parse(frame) else { return }
                if envelope.request.verb == dropOn { return }
                if envelope.request.verb == silentOn { continue }
                counts[envelope.request.verb, default: 0] += 1
                let result = handler(envelope.request, counts[envelope.request.verb] ?? 0)
                guard let out = try? HelperResponse(id: envelope.id, result: result).encodedFrame() else { return }
                out.withUnsafeBytes { _ = write(fd, $0.baseAddress, $0.count) }
                if envelope.request.verb == hangUpAfter { return }
            }
        }
    }

    func stop() {
        stopping.withLock { $0 = true }
        // Under the lock every number in the set is still open (its thread takes this lock before closing), so the
        // shutdown wakes that thread's read and nothing else.
        clients.withLock { set in for c in set { shutdown(c, SHUT_RDWR) } }
        // The accept thread notices within its poll interval and closes the listener itself.
        _ = acceptEnded.wait(timeout: .now() + 2)
        unlink(path)
    }
}
