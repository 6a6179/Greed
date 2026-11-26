import Dispatch
import Foundation
import Network

/// Pumps bytes between two connections in both directions, with one chunk in flight per direction.
///
/// The next receive on a side is issued only after the matching send has been processed by the other side, which is the
/// whole backpressure mechanism: a slow reader stalls its peer's sender instead of growing memory.
///
/// This is the one deliberate `@unchecked Sendable` class in the package. All state is confined to `queue`, both
/// connections must have been started on that queue, and every method must be called on it. The Mac forwarder reuses
/// it with two arbitrary connections.
public final class Relay: @unchecked Sendable {
    public enum Direction: Sendable { case toUpstream, toClient }

    public enum Outcome: Sendable, Equatable {
        /// Both directions ended with a FIN and everything was forwarded.
        case clean
        case error(String)
        /// Stopped by `cancel()` or `forceCancel()`.
        case cancelled
    }

    private struct Half {
        var finished = false
        var inFlight = 0
        var emptyReads = 0
    }

    private let client: NWConnection
    private let upstream: NWConnection
    private let queue: DispatchQueue
    private let chunk: Int
    private var onFinish: ((Outcome) -> Void)?
    private var toUpstream = Half()
    private var toClient = Half()
    private var finished = false
    private var lastActivity = DispatchTime.now().uptimeNanoseconds

    public private(set) var bytesToUpstream: UInt64 = 0
    public private(set) var bytesToClient: UInt64 = 0
    /// Largest number of bytes that were received from one side and not yet processed by the other, per direction.
    /// With the one-chunk rule it can never exceed `chunk`.
    public private(set) var peakInFlightBytes = 0

    public init(
        client: NWConnection, upstream: NWConnection, queue: DispatchQueue,
        chunk: Int = 128 * 1024, onFinish: @escaping (Outcome) -> Void
    ) {
        self.client = client
        self.upstream = upstream
        self.queue = queue
        self.chunk = chunk
        self.onFinish = onFinish
    }

    public var isFinished: Bool { finished }

    /// True once exactly one direction has ended: the session lingers on the other until it too ends or goes idle.
    public var isHalfClosed: Bool { toUpstream.finished != toClient.finished }

    public func idleSeconds(now: UInt64 = DispatchTime.now().uptimeNanoseconds) -> Double {
        Double(now &- lastActivity) / 1e9
    }

    /// Sends the leftover handshake bytes (`initialToUpstream` to the upstream, `initialToClient` to the client, in
    /// that order relative to later traffic) and begins pumping.
    public func start(initialToUpstream: [UInt8] = [], initialToClient: [UInt8] = []) {
        dispatchPrecondition(condition: .onQueue(queue))
        // Connection state is deliberately not observed. Network.framework moves a connection to `.failed` as soon as both
        // of its directions have closed, which would turn an orderly end into an error. A real failure still reaches us:
        // every direction that has not ended has a receive outstanding, and that completes with the error.
        client.stateUpdateHandler = nil
        upstream.stateUpdateHandler = nil
        if !initialToClient.isEmpty { sendInitial(initialToClient, to: client, direction: .toClient) }
        if !initialToUpstream.isEmpty { sendInitial(initialToUpstream, to: upstream, direction: .toUpstream) }
        receive(.toUpstream)
        receive(.toClient)
    }

    private func sendInitial(_ bytes: [UInt8], to connection: NWConnection, direction: Direction) {
        add(UInt64(bytes.count), direction)
        connection.send(content: Data(bytes), completion: .contentProcessed { [self] error in
            if let error { fail("initial send failed: \(error)") }
        })
    }

    /// Closes both sides gracefully, flushing pending sends.
    public func cancel() {
        dispatchPrecondition(condition: .onQueue(queue))
        finish(.cancelled, force: false)
    }

    /// Aborts both sides immediately, discarding unsent data.
    public func forceCancel() {
        dispatchPrecondition(condition: .onQueue(queue))
        finish(.cancelled, force: true)
    }

    /// Aborts when no byte has moved for `timeout` seconds. Returns whether it did.
    @discardableResult
    public func cancelIfIdle(for timeout: Double, now: UInt64 = DispatchTime.now().uptimeNanoseconds) -> Bool {
        guard !finished, idleSeconds(now: now) >= timeout else { return false }
        finish(.error("idle"), force: true)
        return true
    }

    private func source(_ d: Direction) -> NWConnection { d == .toUpstream ? client : upstream }
    private func sink(_ d: Direction) -> NWConnection { d == .toUpstream ? upstream : client }

    private func mutate(_ d: Direction, _ body: (inout Half) -> Void) {
        if d == .toUpstream { body(&toUpstream) } else { body(&toClient) }
    }

    private func add(_ count: UInt64, _ d: Direction) {
        if d == .toUpstream { bytesToUpstream &+= count } else { bytesToClient &+= count }
        lastActivity = DispatchTime.now().uptimeNanoseconds
    }

    private func receive(_ d: Direction) {
        guard !finished else { return }
        source(d).receive(minimumIncompleteLength: 1, maximumLength: chunk) { [self] data, _, isComplete, error in
            dispatchPrecondition(condition: .onQueue(queue))
            guard !finished else { return }
            if let error {
                fail("receive failed: \(error)")
                return
            }
            if let data, !data.isEmpty {
                mutate(d) { $0.emptyReads = 0; $0.inFlight = data.count }
                peakInFlightBytes = max(peakInFlightBytes, data.count)
                add(UInt64(data.count), d)
                sink(d).send(content: data, completion: .contentProcessed { [self] error in
                    guard !finished else { return }
                    mutate(d) { $0.inFlight = 0 }
                    if let error {
                        fail("send failed: \(error)")
                        return
                    }
                    lastActivity = DispatchTime.now().uptimeNanoseconds
                    if isComplete { endDirection(d) } else { receive(d) }
                })
            } else if isComplete {
                endDirection(d)
            } else {
                var spin = 0
                mutate(d) { $0.emptyReads += 1; spin = $0.emptyReads }
                // A source that keeps answering "nothing, not complete" would otherwise spin this loop forever.
                if spin > 8 { fail("receive spin") } else { receive(d) }
            }
        }
    }

    /// The source reached its end: forward the FIN so the other side sees a half-close, not a reset.
    private func endDirection(_ d: Direction) {
        sink(d).send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { [self] error in
            guard !finished else { return }
            if let error {
                fail("FIN send failed: \(error)")
                return
            }
            mutate(d) { $0.finished = true }
            lastActivity = DispatchTime.now().uptimeNanoseconds
            if toUpstream.finished && toClient.finished { finish(.clean, force: false) }
        })
    }

    private func fail(_ message: String) {
        finish(.error(message), force: true)
    }

    private func finish(_ outcome: Outcome, force: Bool) {
        guard !finished else { return }
        finished = true
        client.stateUpdateHandler = nil
        upstream.stateUpdateHandler = nil
        // On an error the side that did not fail is torn down hard so the truncation is visible as a reset rather
        // than mistaken for an orderly end.
        if force {
            client.forceCancel()
            upstream.forceCancel()
        } else {
            client.cancel()
            upstream.cancel()
        }
        let callback = onFinish
        onFinish = nil
        callback?(outcome)
    }
}
