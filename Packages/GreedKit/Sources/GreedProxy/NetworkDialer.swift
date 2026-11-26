import Dispatch
import Foundation
import GreedProtocol
import Network
import Synchronization

/// The production dialer: one `NWConnection` per attempt, fail-fast on `.waiting`, egress pin on outbound parameters only.
public struct NetworkDialer: Dialer {
    /// Test hook: maps a requested name to another name before resolution, so a hostname that passes the name guard
    /// can still resolve to loopback and exercise the post-resolution check. Not reachable from the control API.
    package var hostAliases: [String: String] = [:]

    public init() {}

    package init(hostAliases: [String: String]) {
        self.hostAliases = hostAliases
    }

    public func dial(
        _ request: DialRequest,
        queue: DispatchSerialQueue,
        completion: @escaping @Sendable (DialOutcome) -> Void
    ) -> any DialHandle {
        let operation = DialOperation(request: request, hostAliases: hostAliases, queue: queue, completion: completion)
        operation.begin()
        return operation
    }
}

final class DialOperation: DialHandle, Sendable {
    private struct State {
        var finished = false
        var index = 0
        var connection: NWConnection?
        var timer: (any DispatchSourceTimer)?
        var lastFailure: ConnectFailure = .general
        var lastDetail: String?
    }

    private let request: DialRequest
    private let hostAliases: [String: String]
    private let queue: DispatchSerialQueue
    private let completion: @Sendable (DialOutcome) -> Void
    private let startedAt = DispatchTime.now().uptimeNanoseconds
    private let state = Mutex(State())

    init(request: DialRequest, hostAliases: [String: String], queue: DispatchSerialQueue, completion: @escaping @Sendable (DialOutcome) -> Void) {
        self.request = request
        self.hostAliases = hostAliases
        self.queue = queue
        self.completion = completion
    }

    func begin() { startAttempt(at: 0) }

    func cancel() {
        let (connection, timer) = state.withLock { s -> (NWConnection?, (any DispatchSourceTimer)?) in
            s.finished = true
            defer { s.connection = nil; s.timer = nil }
            return (s.connection, s.timer)
        }
        timer?.cancel()
        connection?.stateUpdateHandler = nil
        connection?.cancel()
    }

    private func remainingBudget() -> Double {
        let elapsed = Double(DispatchTime.now().uptimeNanoseconds &- startedAt) / 1e9
        return max(0.1, request.connectTimeout - elapsed)
    }

    private func startAttempt(at index: Int) {
        guard index < request.attempts.count else {
            let (failure, detail) = state.withLock { ($0.lastFailure, $0.lastDetail) }
            finish(.failed(failure, detail: detail))
            return
        }
        let attempt = request.attempts[index]
        let params: NWParameters
        do {
            params = try OutboundParameters.make(
                egress: request.egress, cellularInterface: request.cellularInterface,
                connectTimeout: remainingBudget()
            )
        } catch {
            finish(.failed(.cellularUnavailable, detail: "no cellular interface"))
            return
        }
        var host = attempt.host
        if case .name(let name, let iface) = host, let alias = hostAliases[name] { host = .name(alias, iface) }
        let connection = NWConnection(host: host, port: NWEndpoint.Port(rawValue: request.target.port) ?? 80, using: params)

        let isLast = index == request.attempts.count - 1
        let budget = isLast ? remainingBudget() : min(request.firstAttemptTimeout, remainingBudget())
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + budget)
        timer.setEventHandler { [self] in
            attemptFailed(connection, .timedOut, "connect timeout")
        }

        timer.resume()
        let proceed = state.withLock { s -> Bool in
            guard !s.finished else { return false }
            s.index = index
            s.connection = connection
            s.timer = timer
            return true
        }
        guard proceed else {
            timer.cancel()
            return
        }
        connection.stateUpdateHandler = { [self] newState in
            switch newState {
            case .ready:
                ready(connection, attempt)
            case .waiting(let error):
                attemptFailed(connection, ConnectErrorMapper.failure(for: error, unsatisfiedReason: connection.currentPath?.unsatisfiedReason), "waiting")
            case .failed(let error):
                attemptFailed(connection, ConnectErrorMapper.failure(for: error, unsatisfiedReason: connection.currentPath?.unsatisfiedReason), "failed")
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    private func isCurrent(_ connection: NWConnection) -> Bool {
        state.withLock { !$0.finished && $0.connection === connection }
    }

    private func attemptFailed(_ connection: NWConnection, _ failure: ConnectFailure, _ detail: String) {
        let next: Int? = state.withLock { s in
            guard !s.finished, s.connection === connection else { return nil }
            s.lastFailure = failure
            s.lastDetail = detail
            s.timer?.cancel()
            s.timer = nil
            s.connection = nil
            return s.index + 1
        }
        guard let next else { return }
        connection.stateUpdateHandler = nil
        connection.cancel()
        startAttempt(at: next)
    }

    private func ready(_ connection: NWConnection, _ attempt: DialAttempt) {
        guard isCurrent(connection) else { return }
        let path = connection.currentPath
        if request.verifyCellularOnReady, path?.usesInterfaceType(.cellular) != true {
            // The pin is the whole point of the app: a connection that quietly went over Wi-Fi is worse than a failed one.
            attemptFailed(connection, .cellularUnavailable, "path is not cellular")
            return
        }
        let iface = path?.availableInterfaces.first
        let info = DialInfo(
            remoteAddress: path?.remoteEndpoint.flatMap { IPAddress(endpoint: $0) },
            interfaceName: iface?.name,
            interfaceType: iface.map { Self.typeName($0.type) },
            attemptLabel: attempt.label
        )
        let timer = state.withLock { s -> (any DispatchSourceTimer)? in
            s.finished = true
            defer { s.timer = nil; s.connection = nil }
            return s.timer
        }
        timer?.cancel()
        connection.stateUpdateHandler = nil
        completion(.connected(connection, info))
    }

    private func finish(_ outcome: DialOutcome) {
        let proceed = state.withLock { s -> Bool in
            guard !s.finished else { return false }
            s.finished = true
            s.timer?.cancel()
            s.timer = nil
            return true
        }
        if proceed { completion(outcome) }
    }

    static func typeName(_ type: NWInterface.InterfaceType) -> String {
        switch type {
        case .cellular: "cellular"
        case .wifi: "wifi"
        case .wiredEthernet: "wired"
        case .loopback: "loopback"
        case .other: "other"
        @unknown default: "unknown"
        }
    }
}
