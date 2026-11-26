#if os(macOS)
import Darwin
import Dispatch
import Foundation
import GreedHelperProtocol
import Synchronization

public enum HelperClientError: Error, Equatable, CustomStringConvertible {
    /// The socket is not there or refused the connection: the helper is not installed, or launchd has not started it.
    case unreachable(String)
    case notConnected
    /// The helper closed the connection, or the stream broke.
    case disconnected(String)
    case timeout
    case protocolViolation(String)
    /// The helper answered with an error.
    case helper(HelperErrorBody)
    /// The helper speaks another major version. Offer an update; restore and disable still work.
    case versionMismatch(helper: String, client: String)

    public var description: String {
        switch self {
        case .unreachable(let why): "helper not reachable: \(why)"
        case .notConnected: "not connected to the helper"
        case .disconnected(let why): "helper connection lost: \(why)"
        case .timeout: "the helper did not answer in time"
        case .protocolViolation(let why): "helper protocol violation: \(why)"
        case .helper(let body): "helper refused: \(body.code.rawValue): \(body.message)"
        case .versionMismatch(let helper, let client): "helper is version \(helper) but this app speaks \(client); update the helper"
        }
    }
}

public struct HelperHello: Sendable, Equatable {
    public var helperVersion: String
    /// False when the helper's major version differs: enable and up are refused, restore and disable still work.
    public var compatible: Bool
    public var state: HelperState
}

public enum HelperClientEvent: Sendable, Equatable {
    /// The helper's state changed (seen on a ping reply).
    case state(HelperState)
    /// The mode went to off without this client asking. `record` says why and what was put back; nil when the helper
    /// kept no record.
    case modeEndedByHelper(RestoreRecord?)
    /// The helper answered a ping with an error (for example `port-not-owned`). It hangs up after that, so a refusal
    /// can be followed by `connectionLost`: the two are separate signals (what the helper said, and that the session
    /// is over). A `close()` or a finished uninstall by this client is never reported as a loss.
    case helperError(HelperErrorBody)
    /// The connection is gone. The helper restores on EOF, so the Mac's network is back to normal.
    case connectionLost(String)
}

/// The app-side client of the helper socket.
///
/// All socket I/O runs on one serial utility queue, so a ping and a verb never interleave. While a mode is active it
/// holds a `ProcessInfo` activity (so the Mac does not nap the process) and pings from a zero-leeway timer; the helper
/// treats socket EOF as its primary dead-man signal and a missing ping for 60 s as a backstop.
public final class HelperClient: @unchecked Sendable {
    public nonisolated let events: AsyncStream<HelperClientEvent>
    private let sink: AsyncStream<HelperClientEvent>.Continuation

    private let socketPath: String
    private let clientVersion: String
    private let pingInterval: Double
    private let requestTimeout: Double
    private let pingTimeout: Double
    private let io = DispatchQueue(label: "app.greed.helper-client", qos: .utility)
    private let abortFD = Mutex<Int32>(-1)
    /// Set by `close()` and once an uninstall was answered: the hang-up that follows is expected, not a lost connection.
    private let closing = Mutex<Bool>(false)

    // Confined to `io`.
    private var fd: Int32 = -1
    private var decoder = FrameDecoder()
    private var nextID = 1
    private var compatible = false
    private var helperVersion = "unknown"
    private var intendedMode = HelperMode.off
    private var lastState: HelperState?
    private var timer: (any DispatchSourceTimer)?
    private var readSource: (any DispatchSourceRead)?
    private var activity: (any NSObjectProtocol)?
    private var lostReported = false

    /// - Parameter pingInterval: seconds between pings; `nil` disables the timer (tests that exercise the helper's own timeout).
    public init(
        socketPath: String = HelperPaths.socket, pingInterval: Double? = HelperProtocolInfo.recommendedPingIntervalSeconds,
        requestTimeout: Double = 30, pingTimeout: Double = 10, clientVersion: String = HelperProtocolInfo.version
    ) {
        self.socketPath = socketPath
        self.clientVersion = clientVersion
        self.pingInterval = pingInterval ?? 0
        self.requestTimeout = requestTimeout
        self.pingTimeout = pingTimeout
        (events, sink) = AsyncStream.makeStream(of: HelperClientEvent.self, bufferingPolicy: .bufferingNewest(64))
    }

    /// Call `close()` when done: the ping timer and read source keep this object alive until then.
    deinit { abort() }

    // MARK: Connection

    /// Connects and sends `hello`. A major-version mismatch is returned, not thrown, so the UI can offer an update while
    /// restore and disable remain possible.
    public func connect() async throws -> HelperHello {
        try await onIO { [self] in
            guard fd < 0 else { throw HelperClientError.protocolViolation("already connected") }
            closing.withLock { $0 = false }
            try openSocket()
            // A failed hello is reported by the throw; a connectionLost event on top of it would be a second signal.
            lostReported = true
            do {
                let result = try request(.hello(clientVersion: clientVersion), timeout: pingTimeout)
                guard let version = result.helperVersion, let state = result.state else {
                    throw HelperClientError.protocolViolation("hello reply has no version or state")
                }
                compatible = result.compatible ?? false
                helperVersion = version
                lastState = state
                lostReported = false
                startWatching()
                return HelperHello(helperVersion: version, compatible: compatible, state: state)
            } catch {
                closeSocket()
                throw error
            }
        }
    }

    /// Stops pinging and closes the socket. The helper restores whatever mode was active when it sees the EOF.
    public func close() {
        closing.withLock { $0 = true }
        abort()
        io.async { [self] in
            teardown()
        }
    }

    /// Callable from any thread, also while a request is blocked: the blocked read sees the hang-up and returns.
    private func abort() {
        // Under the lock: closeSocket() clears the number before it closes the descriptor, so this cannot hit a reused one.
        abortFD.withLock { fd in
            if fd >= 0 { shutdown(fd, SHUT_RDWR) }
            fd = -1
        }
    }

    // MARK: Verbs

    @discardableResult
    public func status(timeout: Double? = nil) async throws -> HelperState {
        let result = try await send(.status, timeout: timeout)
        guard let state = result.state else { throw HelperClientError.protocolViolation("status reply has no state") }
        return state
    }

    @discardableResult
    public func enableProxy(socksPort: UInt16, extraBypass: [String] = []) async throws -> HelperResult {
        try await send(.proxyEnable(try ProxyParams(socksPort: Int(socksPort), extraBypass: extraBypass)))
    }

    @discardableResult
    public func disableProxy() async throws -> HelperResult { try await send(.proxyDisable) }

    @discardableResult
    public func tunnelUp(socksPort: UInt16) async throws -> HelperResult {
        try await send(.tunnelUp(try TunnelParams(socksPort: Int(socksPort))))
    }

    @discardableResult
    public func tunnelDown() async throws -> HelperResult { try await send(.tunnelDown) }

    @discardableResult
    public func restore() async throws -> HelperResult { try await send(.restore) }

    /// The helper restores, replies, closes this connection and removes itself.
    @discardableResult
    public func uninstall() async throws -> HelperResult {
        let result = try await send(.uninstall)
        close()
        return result
    }

    /// Sends one request. Errors from the helper are thrown as `.helper`.
    /// `timeout` overrides the client's request timeout for this one call.
    public func send(_ request: HelperRequest, timeout: Double? = nil) async throws -> HelperResult {
        try await onIO { [self] in
            guard fd >= 0 else { throw HelperClientError.notConnected }
            if request.verb.needsCompatibleVersion, !compatible {
                throw HelperClientError.versionMismatch(helper: helperVersion, client: clientVersion)
            }
            let result = try self.request(request, timeout: timeout ?? requestTimeout)
            applyOutcome(of: request, result: result)
            return result
        }
    }

    // MARK: One-shot lookups

    /// Asks a running helper why it last restored on its own. The helper keeps that in memory and exits 30 s after its
    /// last client, so this is only useful right after a connection was lost.
    public static func lastRestore(socketPath: String = HelperPaths.socket) async -> RestoreRecord? {
        let client = HelperClient(socketPath: socketPath, pingInterval: nil, requestTimeout: 5, pingTimeout: 5)
        defer { client.close() }
        guard (try? await client.connect()) != nil, let state = try? await client.status() else { return nil }
        return state.lastRestore
    }

    // MARK: On the io queue

    private func onIO<T: Sendable>(_ body: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<T, any Error>) in
            io.async { continuation.resume(with: Result { try body() }) }
        }
    }

    private func openSocket() throws {
        var address = sockaddr_un()
        let bytes = Array(socketPath.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else { throw HelperClientError.unreachable("socket path is too long") }
        let s = socket(AF_UNIX, SOCK_STREAM, 0)
        guard s >= 0 else { throw HelperClientError.unreachable("socket: errno \(errno)") }
        var on: Int32 = 1
        setsockopt(s, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            for (i, b) in bytes.enumerated() { raw[i] = b }
        }
        let rc = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(s, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard rc == 0 else {
            let e = errno
            Darwin.close(s)
            let why = e == ENOENT ? "no socket at \(socketPath)" : e == ECONNREFUSED ? "connection refused" : e == EACCES ? "permission denied" : "errno \(e)"
            throw HelperClientError.unreachable(why)
        }
        _ = fcntl(s, F_SETFL, fcntl(s, F_GETFL) | O_NONBLOCK)
        fd = s
        decoder = FrameDecoder()
        abortFD.withLock { $0 = s }
    }

    private func closeSocket() {
        timer?.cancel()
        timer = nil
        if fd >= 0 {
            abortFD.withLock { $0 = -1 }
            if let readSource {
                // Closing a descriptor a dispatch source still watches lets its number be reused while the source is
                // registered, and the next source on that number (a reconnect gets the same one) can then miss its
                // events. So the source closes it from its cancel handler; the helper still sees the hang-up now.
                shutdown(fd, SHUT_RDWR)
                readSource.cancel()
            } else {
                Darwin.close(fd)
            }
            fd = -1
        }
        readSource = nil
        endActivity()
    }

    private func teardown() {
        closeSocket()
        intendedMode = .off
    }

    /// Reports the loss once, closes, and forgets the mode: the helper restores on EOF.
    private func lost(_ reason: String) {
        closeSocket()
        intendedMode = .off
        guard !lostReported, !closing.withLock({ $0 }) else { return }
        lostReported = true
        sink.yield(.connectionLost(reason))
    }

    private func request(_ request: HelperRequest, timeout: Double) throws -> HelperResult {
        guard fd >= 0 else { throw HelperClientError.notConnected }
        let id = nextID
        nextID += 1
        let frame: Data
        do {
            frame = try HelperEnvelope(id: id, request: request).encodedFrame()
        } catch {
            throw HelperClientError.protocolViolation("\(error)")
        }
        do {
            do {
                try writeAll(frame, timeout: timeout)
            } catch {
                // A helper that refuses a client (busy, unauthorized) says so and hangs up before our request lands.
                // The refusal is still waiting to be read; report it instead of a broken pipe.
                if let reply = try? readFrame(timeout: 0.5), let response = try? HelperResponse.decode(reply), let body = response.error {
                    // The helper hung up on us: that ends the session as surely as an EOF would, so the app must hear it.
                    lost("the helper refused the request and hung up: \(body.message)")
                    throw HelperClientError.helper(body)
                }
                throw error
            }
            while true {
                guard let reply = try readFrame(timeout: timeout) else {
                    lost("the helper closed the connection")
                    throw HelperClientError.disconnected("the helper closed the connection")
                }
                let response = try HelperResponse.decode(reply)
                // A reply to something else (an unsolicited error that arrived first) is surfaced, then the wait continues.
                if let rid = response.id, rid != id, !response.ok, let body = response.error {
                    sink.yield(.helperError(body))
                    continue
                }
                if response.ok, let result = response.result { return result }
                if let body = response.error {
                    // The helper hangs up after these; the next read confirms it.
                    throw HelperClientError.helper(body)
                }
                throw HelperClientError.protocolViolation("reply has neither a result nor an error")
            }
        } catch let error as HelperClientError {
            if case .timeout = error { lost("the helper did not answer in time") }
            throw error
        } catch {
            lost("\(error)")
            throw HelperClientError.disconnected("\(error)")
        }
    }

    private func applyOutcome(of request: HelperRequest, result: HelperResult) {
        switch request {
        case .proxyEnable:
            intendedMode = .proxy
            beginActivity()
        case .tunnelUp:
            intendedMode = .tunnel
            beginActivity()
        case .proxyDisable, .tunnelDown, .restore, .uninstall:
            // The helper hangs up right after an uninstall reply; that EOF may be read before uninstall() gets to close().
            if case .uninstall = request { closing.withLock { $0 = true } }
            intendedMode = .off
            endActivity()
        default:
            break
        }
        if let state = result.state { lastState = state }
    }

    // MARK: Pinging and EOF

    private func startWatching() {
        if pingInterval > 0 {
            let source = DispatchSource.makeTimerSource(flags: .strict, queue: io)
            source.schedule(deadline: .now() + pingInterval, repeating: pingInterval, leeway: .nanoseconds(0))
            source.setEventHandler { [self] in pingOnce() }
            source.resume()
            timer = source
        }
        // Between requests the queue is free, so a hang-up is noticed at once instead of at the next ping.
        let reader = DispatchSource.makeReadSource(fileDescriptor: fd, queue: io)
        reader.setEventHandler { [self] in idleReadable() }
        // From here on the source owns the descriptor and closes it once it has let go of it (see closeSocket()).
        let owned = fd
        reader.setCancelHandler { Darwin.close(owned) }
        reader.resume()
        readSource = reader
    }

    private func pingOnce() {
        guard fd >= 0 else { return }
        do {
            let result = try request(.ping, timeout: pingTimeout)
            if let state = result.state { noteState(state) }
        } catch let error as HelperClientError {
            if case .helper(let body) = error { sink.yield(.helperError(body)) }
            // Other failures already called `lost`.
        } catch {
            lost("\(error)")
        }
    }

    private func noteState(_ state: HelperState) {
        let changed = state != lastState
        let before = lastState
        lastState = state
        if intendedMode != .off, state.mode == .off {
            intendedMode = .off
            endActivity()
            sink.yield(.modeEndedByHelper(state.lastRestore))
        } else if changed, before != nil {
            sink.yield(.state(state))
        }
    }

    private func idleReadable() {
        guard fd >= 0 else { return }
        var probe: UInt8 = 0
        let peeked = recv(fd, &probe, 1, MSG_PEEK)
        if peeked == 0 {
            lost("the helper closed the connection")
        } else if peeked < 0 {
            if errno == EAGAIN || errno == EINTR { return }
            lost("read: errno \(errno)")
        } else {
            // Bytes nobody asked for: an error frame the helper sent before hanging up.
            var chunk = [UInt8](repeating: 0, count: 8192)
            var ended = false
            while true {
                do {
                    while let frame = try decoder.next() {
                        if let response = try? HelperResponse.decode(frame), let body = response.error { sink.yield(.helperError(body)) }
                    }
                } catch {
                    lost("\(error)")
                    return
                }
                let n = Darwin.read(fd, &chunk, chunk.count)
                if n > 0 {
                    decoder.append(Data(chunk[0..<n]))
                } else if n == 0 {
                    ended = true
                    break
                } else if errno == EINTR {
                    continue
                } else {
                    if errno != EAGAIN { ended = true }
                    break
                }
            }
            if ended { lost("the helper closed the connection") }
        }
    }

    // MARK: Activity

    private func beginActivity() {
        guard activity == nil else { return }
        activity = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep, reason: "Greed is holding a network mode")
    }

    private func endActivity() {
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
        activity = nil
    }

    // MARK: Raw I/O (non-blocking fd, poll for readiness)

    private func writeAll(_ data: Data, timeout: Double) throws {
        var offset = 0
        let deadline = Date().addingTimeInterval(timeout)
        try data.withUnsafeBytes { raw in
            while offset < raw.count {
                let n = Darwin.write(fd, raw.baseAddress!.advanced(by: offset), raw.count - offset)
                if n > 0 {
                    offset += n
                } else if n < 0, errno == EINTR {
                    continue
                } else if n < 0, errno == EAGAIN {
                    try waitFor(POLLOUT, until: deadline)
                } else {
                    throw HelperClientError.disconnected("write: errno \(errno)")
                }
            }
        }
    }

    /// The next whole frame, or nil on EOF.
    private func readFrame(timeout: Double) throws -> Data? {
        let deadline = Date().addingTimeInterval(timeout)
        var chunk = [UInt8](repeating: 0, count: 8192)
        while true {
            do {
                if let frame = try decoder.next() { return frame }
            } catch {
                throw HelperClientError.protocolViolation("\(error)")
            }
            let n = Darwin.read(fd, &chunk, chunk.count)
            if n > 0 {
                decoder.append(Data(chunk[0..<n]))
            } else if n == 0 {
                return nil
            } else if errno == EINTR {
                continue
            } else if errno == EAGAIN {
                try waitFor(POLLIN, until: deadline)
            } else if errno == ECONNRESET {
                return nil
            } else {
                throw HelperClientError.disconnected("read: errno \(errno)")
            }
        }
    }

    private func waitFor(_ events: Int32, until deadline: Date) throws {
        let remaining = deadline.timeIntervalSinceNow
        guard remaining > 0 else { throw HelperClientError.timeout }
        var entry = pollfd(fd: fd, events: Int16(events), revents: 0)
        let rc = poll(&entry, 1, Int32(min(remaining * 1000, Double(Int32.max))))
        if rc == 0 { throw HelperClientError.timeout }
        if rc < 0, errno != EINTR { throw HelperClientError.disconnected("poll: errno \(errno)") }
    }
}

/// Where the helper is, read from files any user may read. Does not talk to the helper.
public enum HelperInstallation: Sendable, Equatable {
    case notInstalled
    case installed(version: String)
    /// Installed, but its version differs from the one this app speaks.
    case outdated(version: String)
    /// Some of the helper's files are there and others are missing (the app was deleted, or an install was interrupted).
    case orphaned(String)

    public static func detect(
        configPath: String = HelperPaths.helperConfig, binaryPath: String = HelperPaths.helperBinary,
        daemonPlistPath: String = HelperPaths.daemonPlist, fileManager: FileManager = .default
    ) -> HelperInstallation {
        let hasConfig = fileManager.fileExists(atPath: configPath)
        let hasBinary = fileManager.fileExists(atPath: binaryPath)
        let hasPlist = fileManager.fileExists(atPath: daemonPlistPath)
        if !hasConfig, !hasBinary, !hasPlist { return .notInstalled }
        guard hasConfig, hasBinary, hasPlist else {
            var missing: [String] = []
            if !hasConfig { missing.append("helper.plist") }
            if !hasBinary { missing.append("the helper binary") }
            if !hasPlist { missing.append("the LaunchDaemon plist") }
            return .orphaned("missing \(missing.joined(separator: ", "))")
        }
        guard let data = fileManager.contents(atPath: configPath),
              let object = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
              let version = object["InstalledVersion"] as? String else {
            return .orphaned("helper.plist has no InstalledVersion")
        }
        return version == HelperProtocolInfo.version ? .installed(version: version) : .outdated(version: version)
    }
}
#endif
