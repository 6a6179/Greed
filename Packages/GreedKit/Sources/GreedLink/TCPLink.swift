#if os(macOS)
import Dispatch
import Foundation
import GreedProtocol
import Network
import Synchronization

/// Where on the LAN a phone might be, and which of this Mac's interfaces reaches it.
public struct LinkCandidate: Sendable, Hashable, Codable, CustomStringConvertible {
    public enum Origin: String, Sendable, Codable {
        /// The Mac's default router for some service: on a hotspot the phone is the router.
        case defaultRouter
        /// An address the phone listed for itself over USB.
        case usbLearned
        case manual
    }

    /// Textual address without a zone.
    public var host: String
    /// The Mac interface the socket is bound to. Only a manual entry may leave it nil, which means "normal routing".
    public var interface: String?
    public var origin: Origin
    public var port: UInt16

    public init(host: String, interface: String?, origin: Origin, port: UInt16 = Wire.phoneProxyPort) {
        self.host = host
        self.interface = interface
        self.origin = origin
        self.port = port
    }

    public var description: String {
        let label: String = switch origin {
        case .defaultRouter: "default router"
        case .usbLearned: "learned over USB"
        case .manual: "manual"
        }
        return "\(host)\(interface.map { " via \($0)" } ?? "") (\(label))"
    }
}

public enum TCPLinkError: Error, Equatable, CustomStringConvertible {
    case badAddress(String)
    /// The named interface is not one the system offers for connections, so the socket cannot be bound to it.
    case interfaceUnavailable(String)
    case unreachable(String)
    /// The peer closed before it sent a challenge: LAN access is off on the phone, or the peer is not Greed.
    case closedBeforeChallenge
    /// The peer sent bytes that are not the challenge.
    case notAChallenge
    /// The challenge did not arrive in time.
    case challengeTimeout

    public var description: String {
        switch self {
        case .badAddress(let a): "not a usable address: \(a)"
        case .interfaceUnavailable(let i): "interface \(i) is not available for connections"
        case .unreachable(let why): "could not connect: \(why)"
        case .closedBeforeChallenge: "the peer closed the connection before challenging (LAN access is probably off on the phone)"
        case .notAChallenge: "the peer did not send a Greed challenge"
        case .challengeTimeout: "no challenge arrived in time (not a Greed phone, or LAN access is off)"
        }
    }
}

/// Finds the `NWInterface` for a BSD name. `NWInterface` has no public initializer, so the only source is a path monitor.
public protocol InterfaceResolver: Sendable {
    func resolve(name: String) async -> NWInterface?
    /// Drops anything remembered for `name`. Called after a connect over that interface failed.
    func invalidate(name: String)
}

extension InterfaceResolver {
    public func invalidate(name: String) {}
}

/// Remembers resolved interfaces for a short time: the LAN dialer resolves once per proxied connection, and a page load
/// opens dozens, each of which would otherwise start and wait for its own path monitor.
public final class CachingInterfaceResolver: InterfaceResolver {
    private let base: any InterfaceResolver
    private let lifetime: Double
    private let clock: @Sendable () -> Double
    private let entries = Mutex<[String: (interface: NWInterface, at: Double)]>([:])

    public init(
        base: any InterfaceResolver = SystemInterfaceResolver(), lifetime: Double = 30,
        clock: @escaping @Sendable () -> Double = { Double(DispatchTime.now().uptimeNanoseconds) / 1e9 }
    ) {
        self.base = base
        self.lifetime = lifetime
        self.clock = clock
    }

    public func resolve(name: String) async -> NWInterface? {
        let now = clock()
        if let hit = entries.withLock({ $0[name] }), now - hit.at < lifetime { return hit.interface }
        guard let interface = await base.resolve(name: name) else { return nil }
        entries.withLock { $0[name] = (interface, now) }
        return interface
    }

    public func invalidate(name: String) {
        entries.withLock { _ = $0.removeValue(forKey: name) }
    }
}

public struct SystemInterfaceResolver: InterfaceResolver {
    public init() {}

    public func resolve(name: String) async -> NWInterface? {
        let monitor = NWPathMonitor()
        let queue = DispatchQueue(label: "app.greed.interface-resolver")
        defer { monitor.cancel() }
        return await withCheckedContinuation { (continuation: CheckedContinuation<NWInterface?, Never>) in
            let once = Mutex<CheckedContinuation<NWInterface?, Never>?>(continuation)
            monitor.pathUpdateHandler = { path in
                once.withLock { $0.take() }?.resume(returning: path.availableInterfaces.first { $0.name == name })
            }
            monitor.start(queue: queue)
            queue.asyncAfter(deadline: .now() + 2) { once.withLock { $0.take() }?.resume(returning: nil) }
        }
    }
}

/// The client half of the LAN leg: a TCP connection bound to one interface, then the HMAC challenge-response. Afterwards
/// the stream is an ordinary proxy connection to the phone, so `Relay` and `PhoneClient` use it as they use a usbmux one.
public enum TCPLink {
    /// What the phone gives a client to answer its challenge.
    public static let defaultAuthDeadline = Wire.Limits.lanAuthDeadline

    /// The parameters for dialling `candidate`: bound to its interface when it names one.
    static func connectionParameters(for candidate: LinkCandidate, resolver: any InterfaceResolver) async throws -> NWParameters {
        let parameters = NWParameters.tcp
        parameters.preferNoProxies = true
        if let name = candidate.interface {
            if isLoopbackName(name) {
                // Only reachable from tests and `greedctl --allow-loopback`: the system never offers lo0 as a path interface.
                // A connection to a loopback address cannot leave this Mac, and requiring the loopback type for one is
                // refused with "address in use" for about 30 seconds after a listener in this process accepted a
                // connection from the destination's port. Any other address under this name keeps the requirement.
                let toLoopbackAddress = IPAddress(string: candidate.host).map { PeerAdmission.classify($0) == .loopback } ?? false
                if !toLoopbackAddress { parameters.requiredInterfaceType = .loopback }
            } else if let interface = await resolver.resolve(name: name) {
                parameters.requiredInterface = interface
            } else {
                // Never fall back to an unbound socket: that would send the token's proof out of whatever interface routing picks.
                throw TCPLinkError.interfaceUnavailable(name)
            }
        }
        return parameters
    }

    public static func connect(
        to candidate: LinkCandidate, token: AuthToken, instanceID: String, resolver: any InterfaceResolver = SystemInterfaceResolver(),
        queue: DispatchQueue, connectTimeout: Double = 4, authDeadline: Double = TCPLink.defaultAuthDeadline
    ) async throws -> NWConnection {
        guard let port = NWEndpoint.Port(rawValue: candidate.port) else { throw TCPLinkError.badAddress("port 0") }
        let parameters = try await connectionParameters(for: candidate, resolver: resolver)
        let hostText = (candidate.interface != nil && candidate.host.contains(":") && candidate.host.lowercased().hasPrefix("fe80"))
            ? "\(candidate.host)%\(candidate.interface!)" : candidate.host
        guard !hostText.isEmpty, hostText.rangeOfCharacter(from: .whitespacesAndNewlines) == nil else {
            throw TCPLinkError.badAddress(candidate.host)
        }
        let connection = NWConnection(host: NWEndpoint.Host(hostText), port: port, using: parameters)
        do {
            try await withDeadline(connectTimeout, onExpire: { connection.cancel() }) {
                try await connection.awaitReady(queue: queue)
            }
        } catch {
            connection.cancel()
            // The path may have changed under a cached interface; the next dial resolves it afresh.
            if let name = candidate.interface { resolver.invalidate(name: name) }
            throw TCPLinkError.unreachable(Self.describe(error))
        }
        do {
            try await respondToChallenge(on: connection, token: token, instanceID: instanceID, deadline: authDeadline)
        } catch {
            connection.cancel()
            throw error
        }
        return connection
    }

    /// Reads the phone's greeting (magic and nonce) and answers it. Returns once the answer is sent: whether the phone
    /// accepted it is learned from the first byte of the proxy conversation, because the phone says nothing on success.
    public static func respondToChallenge(on connection: NWConnection, token: AuthToken, instanceID: String, deadline: Double) async throws {
        let greeting: [UInt8]
        do {
            greeting = try await withDeadline(deadline, onExpire: { connection.cancel() }) {
                try await connection.receiveExactly(Wire.Auth.magic.count + Wire.Auth.nonceLength)
            }
        } catch StreamError.timeout {
            throw TCPLinkError.challengeTimeout
        } catch {
            if case StreamError.closed = StreamError.from(error) { throw TCPLinkError.closedBeforeChallenge }
            throw TCPLinkError.unreachable(Self.describe(error))
        }
        guard Array(greeting.prefix(Wire.Auth.magic.count)) == Wire.Auth.magic else { throw TCPLinkError.notAChallenge }
        let nonce = Array(greeting.suffix(Wire.Auth.nonceLength))
        let answer = LANAuth.response(token: token, nonce: nonce, instanceID: instanceID)
        do {
            try await connection.sendAll(answer)
        } catch {
            throw TCPLinkError.unreachable(Self.describe(error))
        }
    }

    static func describe(_ error: any Error) -> String {
        if let e = error as? StreamError {
            switch e {
            case .refused: return "connection refused"
            case .timeout: return "timed out"
            case .closed: return "closed"
            case .cancelled: return "cancelled"
            case .peerEnded: return e.peerEndedText ?? "connection ended"
            case .failed(let why): return why
            }
        }
        return "\(error)"
    }
}

func isLoopbackName(_ name: String) -> Bool { name.hasPrefix("lo") && name.dropFirst(2).allSatisfy(\.isNumber) }

extension PhoneDialer {
    /// The LAN path: bound TCP connection plus the challenge-response. The token never leaves this closure.
    public static func lan(
        candidate: LinkCandidate, pairing: PairRecord, resolver: any InterfaceResolver = CachingInterfaceResolver(),
        connectTimeout: Double = 4, authDeadline: Double = TCPLink.defaultAuthDeadline
    ) -> PhoneDialer {
        PhoneDialer(label: "lan \(candidate)") { queue in
            guard let token = pairing.authToken else { throw UsbmuxError.protocolViolation("stored token is not valid") }
            do {
                return try await TCPLink.connect(
                    to: candidate, token: token, instanceID: pairing.instanceID, resolver: resolver, queue: queue,
                    connectTimeout: connectTimeout, authDeadline: authDeadline
                )
            } catch let error as TCPLinkError {
                switch error {
                case .unreachable(let why) where why == "connection refused": throw UsbmuxError.connectionRefused
                case .challengeTimeout: throw UsbmuxError.timeout
                default: throw UsbmuxError.protocolViolation(error.description)
                }
            }
        }
    }
}
#endif
