#if os(macOS)
import Dispatch
import Foundation
import Network
import Synchronization

/// Failures of the byte-stream plumbing, before any protocol meaning is attached. Public because `greedctl` and the app
/// use the same `NWConnection` helpers below.
public enum StreamError: Error, Sendable, Equatable {
    /// The peer ended the stream before the bytes we needed arrived.
    case closed
    case timeout
    case cancelled
    case refused
    /// The peer reset the connection or ended it. The system reports one hang-up as ECONNRESET, ENOTCONN or EPIPE,
    /// depending on whether the reset had arrived before the call.
    case peerEnded(POSIXErrorCode)
    case failed(String)

    init(_ error: NWError) {
        if case .posix(let code) = error {
            switch code {
            case .ECONNREFUSED: self = .refused
            case .ECANCELED: self = .cancelled
            case .ECONNRESET, .ENOTCONN, .EPIPE: self = .peerEnded(code)
            default: self = .failed("\(error)")
            }
        } else {
            self = .failed("\(error)")
        }
    }

    /// The system's own wording for a hang-up.
    var peerEndedText: String? {
        if case .peerEnded(let code) = self { return "\(code): \(String(cString: strerror(code.rawValue)))" }
        return nil
    }
}

/// Resumes a continuation at most once, whichever of several callbacks gets there first.
final class OneShot<T: Sendable, E: Error>: Sendable {
    private let continuation: Mutex<CheckedContinuation<T, E>?>

    init(_ continuation: CheckedContinuation<T, E>) { self.continuation = Mutex(continuation) }

    func resume(returning value: T) { continuation.withLock { $0.take() }?.resume(returning: value) }
    func resume(throwing error: E) { continuation.withLock { $0.take() }?.resume(throwing: error) }
}

extension NWConnection {
    /// Starts the connection on `queue` and waits until it is usable. A path that is only `waiting` (no such socket,
    /// no route) is a failure here: the callers all want a quick answer, not a retry loop.
    public func awaitReady(queue: DispatchQueue) async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                let once = OneShot(continuation)
                stateUpdateHandler = { [weak self] state in
                    switch state {
                    case .ready:
                        self?.stateUpdateHandler = nil
                        once.resume(returning: ())
                    case .failed(let error):
                        self?.stateUpdateHandler = nil
                        once.resume(throwing: StreamError(error))
                    case .waiting(let error):
                        self?.stateUpdateHandler = nil
                        self?.cancel()
                        once.resume(throwing: StreamError(error))
                    case .cancelled:
                        self?.stateUpdateHandler = nil
                        once.resume(throwing: StreamError.cancelled)
                    default:
                        break
                    }
                }
                start(queue: queue)
            }
        } onCancel: {
            self.cancel()
        }
    }

    public func sendAll(_ bytes: some Sequence<UInt8>) async throws {
        let data = Data(bytes)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            send(content: data, completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: StreamError(error)) } else { continuation.resume() }
            })
        }
    }

    /// Reads exactly `count` bytes and never more, so nothing that follows (a raw stream after `Connect`) is swallowed.
    public func receiveExactly(_ count: Int) async throws -> [UInt8] {
        if count == 0 { return [] }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<[UInt8], any Error>) in
                receive(minimumIncompleteLength: count, maximumLength: count) { data, _, _, error in
                    if let error {
                        continuation.resume(throwing: StreamError(error))
                    } else if let data, data.count == count {
                        continuation.resume(returning: Array(data))
                    } else {
                        continuation.resume(throwing: StreamError.closed)
                    }
                }
            }
        } onCancel: {
            self.cancel()
        }
    }

    /// Whatever is available next, up to `max` bytes. `nil` is the peer's orderly end.
    public func receiveSome(max: Int) async throws -> [UInt8]? {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<[UInt8]?, any Error>) in
                receive(minimumIncompleteLength: 1, maximumLength: max) { data, _, isComplete, error in
                    if let error {
                        continuation.resume(throwing: StreamError(error))
                    } else if let data, !data.isEmpty {
                        continuation.resume(returning: Array(data))
                    } else if isComplete {
                        continuation.resume(returning: nil)
                    } else {
                        continuation.resume(returning: [])
                    }
                }
            }
        } onCancel: {
            self.cancel()
        }
    }
}

/// Runs `body` and, if it has not finished after `seconds`, calls `onExpire` (which must make `body` return promptly,
/// normally by cancelling a connection) and throws `StreamError.timeout`.
public func withDeadline<T: Sendable>(
    _ seconds: Double, onExpire: @escaping @Sendable () -> Void, _ body: @escaping @Sendable () async throws -> T
) async throws -> T {
    try await withThrowingTaskGroup(of: T?.self) { group in
        group.addTask { try await body() }
        group.addTask {
            try await Task.sleep(for: .seconds(seconds))
            onExpire()
            return nil
        }
        defer { group.cancelAll() }
        guard let first = try await group.next() else { throw StreamError.timeout }
        if let value = first { return value }
        _ = try? await group.next()
        throw StreamError.timeout
    }
}
#endif
