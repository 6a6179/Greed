#if os(macOS)
import Dispatch
import Foundation
import GreedProtocol
import GreedProxy
import GreedSupport
import Network
import Synchronization

/// Accepts connections on `127.0.0.1` and relays each one, untouched, to a fresh stream to the phone's proxy port.
///
/// It never looks at the payload. The phone does the proxy protocol, so this layer is only a pipe with counters, a cap,
/// and a fast-reject mode for when the phone is known not to be serving.
///
/// Like `Relay`, it is confined to one serial queue and is `@unchecked Sendable` for that reason; the public methods
/// hop onto the queue themselves.
public final class LinkForwarder: @unchecked Sendable {
    public enum ListenerPhase: String, Sendable, Codable { case idle, listening, failed }

    public struct Snapshot: Sendable, Equatable, Codable {
        public var phase: ListenerPhase
        public var port: UInt16?
        public var lastError: String?
        public var fastReject: Bool
        public var activeSessions: Int
        public var totalSessions: UInt64
        /// Clients turned away at once: fast-reject mode or over the session cap.
        public var rejectedSessions: UInt64
        /// Clients dropped because the stream to the phone could not be opened.
        public var dialFailures: UInt64
        public var bytesUp: UInt64
        public var bytesDown: UInt64
        public var upBytesPerSecond: Double
        public var downBytesPerSecond: Double
    }

    public enum StartError: Error, Sendable, Equatable {
        case noFreePort(first: UInt16, tried: Int, lastError: String)
        case alreadyStarted
    }

    private struct Session {
        var client: NWConnection
        var dial: Task<Void, Never>?
        var relay: Relay?
        /// Accepted before the link decision: waiting, not dialled yet.
        var held = false
        /// Waiting for one of the dial slots.
        var queued = false
        /// A receive is armed on the client to notice a hang-up before a relay owns it.
        var watching = false
        /// The stream to the phone, once it is open.
        var upstream: NWConnection?
        /// Bytes the client sent while held. They were read only to notice a hang-up, so they go to the phone first.
        var early: [UInt8] = []
    }

    private let queue = DispatchQueue(label: "app.greed.link-forwarder")
    private let dialer: Mutex<PhoneDialer>
    private let requestedMaxSessions: Int
    private var maxSessions: Int

    // Everything below is touched only on `queue`.
    private var listener: NWListener?
    private var phase = ListenerPhase.idle
    private var port: UInt16?
    private var lastError: String?
    private var fastReject = false
    /// No decision has been made yet about whether the link can serve, so clients are held instead of dialled.
    private var undecided: Bool
    private var sessions: [Int: Session] = [:]
    private var nextID = 0
    private var total: UInt64 = 0
    private var rejected: UInt64 = 0
    private var dialFailures: UInt64 = 0
    private var finishedUp: UInt64 = 0
    private var finishedDown: UInt64 = 0
    private var upMeter = ByteRateMeter(window: 5)
    private var downMeter = ByteRateMeter(window: 5)
    private var lastUp: UInt64 = 0
    private var lastDown: UInt64 = 0
    private var timer: (any DispatchSourceTimer)?
    /// A start() is between its check and its bind completing.
    private var starting = false
    private var waitingSince = 0
    /// How long a running listener may sit in `waiting` (Network.framework may recover from a network flap) before it
    /// counts as failed.
    var waitGrace: Double = 15
    /// The longest a client is held for a link decision that does not come; it is then reset, because with no decision the
    /// route is not known to work and a dial could hang on a silent link. The supervisor sets it to outlast its first pass.
    var holdLimit: Double = 5
    /// The most dials to the phone in flight at once. The phone holds every peer, this one included, to the same caps:
    /// 128 connections still in their handshake (`Wire.Limits.handshakingCap`) and 512 live (`sessionCap`). Past either it
    /// refuses, and a refused client fails, so a burst is paced well under the handshake cap instead.
    var dialLimit = 32
    /// The longest a client waits for a dial slot; it is then reset, as for a hold.
    var dialWaitLimit: Double = 10
    /// Dials that have started and not yet returned a stream or an error.
    private var dialsInFlight = 0
    /// Bumped by `stop()`, so a dial from before it does not give back a slot it no longer holds.
    private var dialEpoch = 0
    /// Clients waiting for a slot, oldest first. An id whose session is gone or no longer `queued` is skipped.
    private var waiting: [Int] = []

    /// With `startUndecided`, clients that arrive before `setFastReject` is first called are held, not dialled: the route
    /// to the phone may not be known yet, and a dial with no route would close an already accepted connection.
    public init(dialer: PhoneDialer, maxSessions: Int = 512, startUndecided: Bool = false) {
        self.undecided = startUndecided
        self.dialer = Mutex(dialer)
        self.requestedMaxSessions = maxSessions
        self.maxSessions = maxSessions
    }

    /// Each relayed session holds two descriptors (the client socket and the usbmux socket); the rest is headroom for
    /// the listener, logs and the probe. Without this a 256 descriptor limit stalls the forwarder near 115 sessions.
    static func affordableSessions(requested: Int, descriptorLimit: UInt64) -> Int {
        let affordable = max(8, Int(min(descriptorLimit, UInt64(Int32.max)) / 2) - 32)
        return min(requested, affordable)
    }

    /// Binds `127.0.0.1:preferredPort`, or the next free port up to `portAttempts` ports on, and returns the bound port.
    /// `preferredPort` 0 asks the kernel for any free port. There is no local endpoint reuse: a port held by another
    /// process is skipped, never shared.
    public func start(preferredPort: UInt16 = Wire.macForwarderPort, portAttempts: Int = 16) async throws -> UInt16 {
        let alreadyStarted = queue.sync { () -> Bool in
            if listener != nil || starting { return true }
            starting = true
            return false
        }
        if alreadyStarted { throw StartError.alreadyStarted }
        defer { queue.sync { starting = false } }
        let descriptors = FileDescriptorLimit.raise(toward: 4096)
        queue.sync { maxSessions = Self.affordableSessions(requested: requestedMaxSessions, descriptorLimit: descriptors) }
        var lastFailure = "no attempt made"
        let attempts = preferredPort == 0 ? 1 : portAttempts
        for offset in 0..<attempts {
            let candidate = preferredPort == 0 ? 0 : UInt16(truncatingIfNeeded: Int(preferredPort) + offset)
            if preferredPort != 0, Int(preferredPort) + offset > 65535 { break }
            do {
                return try await bind(candidate)
            } catch {
                lastFailure = "\(error)"
                queue.sync { lastError = lastFailure }
            }
        }
        throw StartError.noFreePort(first: preferredPort, tried: attempts, lastError: lastFailure)
    }

    private func bind(_ candidate: UInt16) async throws -> UInt16 {
        let parameters = NWParameters.tcp
        parameters.acceptLocalOnly = true
        let port = NWEndpoint.Port(rawValue: candidate) ?? .any
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: port)
        let listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [self] connection in accept(connection) }
        let bound: UInt16 = try await withCheckedThrowingContinuation { continuation in
            let once = OneShot(continuation)
            listener.stateUpdateHandler = { [self] state in
                switch state {
                case .ready:
                    // From here on a state change is a failure of a running listener, not of the bind attempt.
                    listener.stateUpdateHandler = { [self] later in runningListenerChanged(listener, later) }
                    once.resume(returning: listener.port?.rawValue ?? candidate)
                case .failed(let error):
                    listener.cancel()
                    once.resume(throwing: StreamError(error))
                    listenerFailed(listener, "\(error)")
                case .waiting(let error):
                    // A port that cannot be taken shows up as waiting before it ever becomes ready.
                    listener.cancel()
                    once.resume(throwing: StreamError(error))
                case .cancelled:
                    once.resume(throwing: StreamError.cancelled)
                default:
                    break
                }
            }
            listener.start(queue: queue)
        }
        queue.sync {
            self.listener = listener
            self.port = bound
            self.phase = .listening
            self.lastError = nil
            startTimer()
        }
        return bound
    }

    /// Test seam: delivers a state change to the running listener, which cannot be made to fail on demand.
    func deliverListenerStateForTesting(_ state: NWListener.State) {
        queue.sync { if let listener { runningListenerChanged(listener, state) } }
    }

    private func runningListenerChanged(_ changed: NWListener, _ state: NWListener.State) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard listener === changed else { return }
        switch state {
        case .ready:
            waitingSince += 1
            phase = .listening
            lastError = nil
        case .failed(let error):
            listenerFailed(changed, "\(error)")
        case .waiting(let error):
            // Network.framework may recover (a network flap, wake from sleep), and a rebind would drop every session
            // and may land on another port. Give it a grace period; the supervisor rebinds if it does not come back.
            waitingSince += 1
            let mark = waitingSince
            lastError = "waiting: \(error)"
            queue.asyncAfter(deadline: .now() + waitGrace) { [self] in
                guard waitingSince == mark, listener === changed else { return }
                listenerFailed(changed, "still waiting: \(error)")
            }
        case .cancelled:
            listenerFailed(changed, "listener cancelled by the system")
        default:
            break
        }
    }

    private func listenerFailed(_ failed: NWListener, _ message: String) {
        guard listener === failed else { return }
        phase = .failed
        lastError = message
    }

    /// Closes the listener and every session.
    public func stop() {
        queue.sync {
            listener?.cancel()
            listener = nil
            port = nil
            phase = .idle
            timer?.cancel()
            timer = nil
            dialEpoch += 1
            dialsInFlight = 0
            waiting = []
            for (id, session) in sessions { tearDown(id: id, session: session) }
        }
    }

    /// While on, new clients are reset at once. The supervisor turns it on when the phone is not serving, so a browser
    /// gets an immediate failure instead of hanging for a dial timeout.
    ///
    /// The first call is also the link decision: clients held until then are reset (on) or dialled (off).
    public func setFastReject(_ on: Bool) {
        queue.sync {
            if undecided {
                release(fastReject: on)
            } else {
                fastReject = on
                if on { resetWaiting() }
            }
        }
    }

    /// Holds new clients again until the next `setFastReject`. A verdict from before is forgotten with the decision.
    public func holdUntilDecided() {
        queue.sync {
            undecided = true
            fastReject = false
        }
    }

    public func replaceDialer(_ new: PhoneDialer) { dialer.withLock { $0 = new } }

    public func snapshot() -> Snapshot {
        queue.sync {
            var up = finishedUp
            var down = finishedDown
            for session in sessions.values {
                up &+= session.relay?.bytesToUpstream ?? 0
                down &+= session.relay?.bytesToClient ?? 0
            }
            let now = Self.seconds()
            return Snapshot(
                phase: phase, port: port, lastError: lastError, fastReject: fastReject, activeSessions: sessions.count,
                totalSessions: total, rejectedSessions: rejected, dialFailures: dialFailures, bytesUp: up, bytesDown: down,
                upBytesPerSecond: upMeter.bytesPerSecond(at: now), downBytesPerSecond: downMeter.bytesPerSecond(at: now)
            )
        }
    }

    // MARK: Sessions (on `queue`)

    private func accept(_ client: NWConnection) {
        dispatchPrecondition(condition: .onQueue(queue))
        total &+= 1
        client.start(queue: queue)
        if sessions.count >= maxSessions || (!undecided && fastReject) {
            rejected &+= 1
            client.forceCancel()
            return
        }
        let id = nextID
        nextID += 1
        sessions[id] = Session(client: client, held: undecided)
        // Until the relay takes over, only a dead client matters: its death abandons the dial.
        client.stateUpdateHandler = { [self] state in
            switch state {
            case .failed, .cancelled:
                abandon(id: id)
            default:
                break
            }
        }
        if undecided {
            armHoldTimer(id: id)
            watchClient(id: id)
        } else {
            requestDial(id: id)
        }
    }

    /// Dials at once while a slot is free, else the client waits its turn.
    private func requestDial(id: Int) {
        dispatchPrecondition(condition: .onQueue(queue))
        if dialsInFlight < dialLimit {
            startDial(id: id)
            return
        }
        sessions[id]?.queued = true
        waiting.append(id)
        watchClient(id: id)
        queue.asyncAfter(deadline: .now() + dialWaitLimit) { [self] in
            guard let session = sessions[id], session.queued else { return }
            rejected &+= 1
            session.client.stateUpdateHandler = nil
            session.client.forceCancel()
            sessions[id] = nil
        }
    }

    /// A slot frees when a dial returns, whether it succeeded or not, so the next client in line goes then.
    private func dialNextWaiting() {
        dispatchPrecondition(condition: .onQueue(queue))
        while dialsInFlight < dialLimit, !waiting.isEmpty {
            let id = waiting.removeFirst()
            guard sessions[id]?.queued == true else { continue }
            startDial(id: id)
        }
    }

    /// The link is known not to serve: clients waiting for a slot are reset, not dialled.
    private func resetWaiting() {
        dispatchPrecondition(condition: .onQueue(queue))
        let ids = waiting
        waiting = []
        for id in ids {
            guard let session = sessions[id], session.queued else { continue }
            rejected &+= 1
            session.client.stateUpdateHandler = nil
            session.client.forceCancel()
            sessions[id] = nil
        }
    }

    private func startDial(id: Int) {
        let dial = dialer.withLock { $0 }
        let epoch = dialEpoch
        dialsInFlight += 1
        sessions[id]?.queued = false
        let task = Task { [self] in
            let result: Result<NWConnection, any Error>
            do { result = .success(try await dial.dial(queue)) } catch { result = .failure(error) }
            queue.async { [self] in
                if epoch == dialEpoch { dialsInFlight -= 1 }
                switch result {
                case .success(let upstream): attach(id: id, upstream: upstream)
                case .failure: dialFailed(id: id)
                }
                dialNextWaiting()
            }
        }
        sessions[id]?.dial = task
    }

    /// Ends the hold: held clients are reset when the link cannot serve, dialled when it can.
    private func release(fastReject reject: Bool) {
        dispatchPrecondition(condition: .onQueue(queue))
        undecided = false
        fastReject = reject
        // In arrival order, so the clients that waited longest are dialled first.
        for id in sessions.keys.sorted() {
            guard let session = sessions[id], session.held else { continue }
            if reject {
                rejected &+= 1
                session.client.stateUpdateHandler = nil
                session.client.forceCancel()
                sessions[id] = nil
            } else {
                sessions[id]?.held = false
                requestDial(id: id)
            }
        }
        if reject { resetWaiting() }
    }

    /// A hold that outlives its decision would hang browsers, so it ends on its own. The client is reset, never dialled:
    /// nothing has said the route works.
    private func armHoldTimer(id: Int) {
        queue.asyncAfter(deadline: .now() + holdLimit) { [self] in
            guard let session = sessions[id], session.held else { return }
            rejected &+= 1
            session.client.stateUpdateHandler = nil
            session.client.forceCancel()
            sessions[id] = nil
        }
    }

    /// A held or waiting client has no relay, so nothing would read from it and a hang-up would go unnoticed until the release. One
    /// receive watches for it. Whatever the client sends meanwhile is kept for the phone (or forwarded at once when the
    /// relay is already running). While no relay owns the client the watch is armed again after each chunk, so a hang-up
    /// after the request bytes is still seen. Past 64 KiB kept it stops reading, so TCP backpressure makes the client wait,
    /// as in a relay.
    private func watchClient(id: Int) {
        guard let session = sessions[id], !session.watching else { return }
        sessions[id]?.watching = true
        watchHeld(id: id, client: session.client)
    }

    private func watchHeld(id: Int, client: NWConnection) {
        client.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { [self] data, _, isComplete, error in
            dispatchPrecondition(condition: .onQueue(queue))
            guard let session = sessions[id], session.client === client else { return }
            if let data, !data.isEmpty {
                if let upstream = session.upstream {
                    // The relay's own receive is queued behind this one, so these bytes are the first the phone must see.
                    finishedUp &+= UInt64(data.count)
                    upstream.send(content: data, completion: .contentProcessed { _ in })
                } else {
                    sessions[id]?.early.append(contentsOf: data)
                    if session.early.count + data.count < 64 * 1024 { watchHeld(id: id, client: client) }
                }
            } else if error != nil || isComplete {
                // With a relay running, its own receive sees the same end.
                abandon(id: id)
            }
        }
    }

    private func attach(id: Int, upstream: NWConnection) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard let session = sessions[id], session.relay == nil else {
            upstream.forceCancel()
            return
        }
        let relay = Relay(client: session.client, upstream: upstream, queue: queue) { [self] _ in
            finish(id: id)
        }
        sessions[id]?.relay = relay
        sessions[id]?.upstream = upstream
        sessions[id]?.early = []
        relay.start(initialToUpstream: session.early)
    }

    private func dialFailed(id: Int) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard let session = sessions.removeValue(forKey: id) else { return }
        dialFailures &+= 1
        session.client.stateUpdateHandler = nil
        session.client.forceCancel()
    }

    private func abandon(id: Int) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard let session = sessions[id], session.relay == nil else { return }
        sessions[id] = nil
        session.dial?.cancel()
        session.client.stateUpdateHandler = nil
        session.client.cancel()
    }

    private func finish(id: Int) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard let session = sessions.removeValue(forKey: id) else { return }
        finishedUp &+= session.relay?.bytesToUpstream ?? 0
        finishedDown &+= session.relay?.bytesToClient ?? 0
    }

    private func tearDown(id: Int, session: Session) {
        session.dial?.cancel()
        if let relay = session.relay {
            relay.forceCancel()
        } else {
            session.client.stateUpdateHandler = nil
            session.client.forceCancel()
        }
        sessions[id] = nil
    }

    // MARK: Rates

    private func startTimer() {
        timer?.cancel()
        let source = DispatchSource.makeTimerSource(queue: queue)
        source.schedule(deadline: .now() + 1, repeating: 1)
        source.setEventHandler { [self] in
            var up = finishedUp
            var down = finishedDown
            for session in sessions.values {
                up &+= session.relay?.bytesToUpstream ?? 0
                down &+= session.relay?.bytesToClient ?? 0
            }
            let now = Self.seconds()
            upMeter.record(up &- lastUp, at: now)
            downMeter.record(down &- lastDown, at: now)
            lastUp = up
            lastDown = down
        }
        source.resume()
        timer = source
    }

    private static func seconds() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1e9 }
}
#endif
