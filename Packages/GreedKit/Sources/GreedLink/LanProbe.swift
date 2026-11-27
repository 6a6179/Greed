#if os(macOS)
import Dispatch
import Foundation
import GreedProtocol
import Network
import Synchronization

/// What an authenticated probe of one candidate found.
public enum LanProbeOutcome: Sendable, Equatable {
    /// The phone answered `GET /status` over an authenticated stream and is the phone that was paired.
    case authenticated(StatusResponse)
    case unreachable(String)
    /// Connected but no challenge came: LAN access is off on the phone, or this is not Greed.
    case noChallenge(String)
    /// The challenge was answered and the phone hung up: wrong token (rotated since pairing) or the phone refused.
    case rejected(String)
    /// Authenticated, but the instance ID differs from the paired phone's.
    case wrongPhone(expected: String, found: String)
    case apiMismatch(Int)
    case failed(String)
    /// Authenticated, then answered 503 with no body: a phone that holds the Mac to a connection cap refuses even the status
    /// request (the phone's own refusal, so it is serving, only full).
    case atCapacity

    public var isUsable: Bool { if case .authenticated = self { true } else { false } }

    public var summary: String {
        switch self {
        case .authenticated(let s): "authenticated, instance \(s.instanceID), cellular \(s.cellular.status.rawValue)"
        case .unreachable(let why): "unreachable: \(why)"
        case .noChallenge(let why): "no challenge: \(why)"
        case .rejected(let why): "rejected: \(why)"
        case .wrongPhone(let expected, let found): "a different phone answered (expected \(expected), got \(found))"
        case .apiMismatch(let v): "phone speaks API \(v), this Mac speaks \(Wire.apiVersion)"
        case .failed(let why): "failed: \(why)"
        case .atCapacity: "the phone answered but is at its connection limit"
        }
    }
}

public struct LanProbeResult: Sendable, Equatable {
    public var candidate: LinkCandidate
    public var outcome: LanProbeOutcome
    public var milliseconds: Double
}

/// Authenticated probe: nothing is trusted until the phone has answered `/status` over a stream that passed the HMAC.
public struct LanProber: Sendable {
    public var pairing: PairRecord
    public var resolver: any InterfaceResolver
    public var connectTimeout: Double
    public var authDeadline: Double
    public var requestDeadline: Double

    public init(
        pairing: PairRecord, resolver: any InterfaceResolver = SystemInterfaceResolver(), connectTimeout: Double = 3,
        authDeadline: Double = TCPLink.defaultAuthDeadline, requestDeadline: Double = 4
    ) {
        self.pairing = pairing
        self.resolver = resolver
        self.connectTimeout = connectTimeout
        self.authDeadline = authDeadline
        self.requestDeadline = requestDeadline
    }

    public func probe(_ candidate: LinkCandidate) async -> LanProbeResult {
        let started = ContinuousClock.now
        let outcome = await run(candidate)
        let elapsed = started.duration(to: .now)
        let ms = Double(elapsed.components.seconds) * 1000 + Double(elapsed.components.attoseconds) / 1e15
        return LanProbeResult(candidate: candidate, outcome: outcome, milliseconds: ms)
    }

    private func run(_ candidate: LinkCandidate) async -> LanProbeOutcome {
        guard let token = pairing.authToken else { return .failed("the stored token is not valid") }
        let connection: NWConnectionBox
        do {
            let queue = DispatchQueue(label: "app.greed.lan-probe")
            connection = NWConnectionBox(try await TCPLink.connect(
                to: candidate, token: token, instanceID: pairing.instanceID, resolver: resolver, queue: queue,
                connectTimeout: connectTimeout, authDeadline: authDeadline
            ))
        } catch let error as TCPLinkError {
            switch error {
            case .closedBeforeChallenge, .notAChallenge, .challengeTimeout: return .noChallenge(error.description)
            case .badAddress, .interfaceUnavailable, .unreachable: return .unreachable(error.description)
            }
        } catch {
            return .failed("\(error)")
        }
        // The stream is already authenticated; hand it to the client exactly once.
        var client = PhoneClient(
            dialer: PhoneDialer(label: "authenticated \(candidate)") { _ in
                guard let stream = connection.take() else { throw UsbmuxError.closed }
                return stream
            },
            deadline: requestDeadline, silenceDeadline: requestDeadline
        )
        client.readsHangUpAsClosed = true
        do {
            let status = try await client.status()
            guard status.apiVersion == Wire.apiVersion else { return .apiMismatch(status.apiVersion) }
            guard status.instanceID == pairing.instanceID else { return .wrongPhone(expected: pairing.instanceID, found: status.instanceID) }
            return .authenticated(status)
        } catch let error as PhoneClientError {
            switch error {
            // The phone ends a failed challenge by dropping the connection. The client reports every way the system shows
            // that, an orderly close or a reset seen on the read or on the write, as one case, and only when no byte of an
            // answer arrived. Silence, a timeout and a break in the middle of a response are other cases.
            case .closedWithoutResponse: return .rejected("the phone ended the connection after the challenge was answered (wrong or rotated token, or the connection dropped)")
            case .silent, .timeout: return .failed("the phone did not answer after authentication")
            case .http(status: 503, error: nil): return .atCapacity
            default: return .failed(error.description)
            }
        } catch {
            return .failed("\(error)")
        }
    }

    /// Probes every candidate at once and returns the results in the candidates' order.
    public func probeAll(_ candidates: [LinkCandidate]) async -> [LanProbeResult] {
        await withTaskGroup(of: (Int, LanProbeResult).self) { group in
            for (index, candidate) in candidates.enumerated() {
                group.addTask { (index, await probe(candidate)) }
            }
            var results: [(Int, LanProbeResult)] = []
            for await item in group { results.append(item) }
            return results.sorted { $0.0 < $1.0 }.map(\.1)
        }
    }

    /// The first usable result in discovery order.
    public static func firstUsable(_ results: [LanProbeResult]) -> LanProbeResult? {
        results.first { $0.outcome.isUsable }
    }
}

/// Lets a `@Sendable` closure hand over a connection exactly once.
final class NWConnectionBox: Sendable {
    private let storage: Mutex<NWConnection?>
    init(_ connection: NWConnection) { storage = Mutex(connection) }
    func take() -> NWConnection? { storage.withLock { $0.take() } }
}

/// Which link carries the traffic. USB is preferred; LAN is a fallback for a paired phone when no USB device is there or
/// the attached one does not answer (the supervisor asks the selector with `.absent` for that case).
public enum LinkKind: String, Sendable, Codable, Equatable {
    case usb, lan, none
}

public enum UsbAvailability: Sendable, Equatable {
    /// A device is selected and attached.
    case selected(deviceID: Int)
    /// Several are attached and none is chosen. The user has to choose; the Mac does not guess a different link.
    case needsChoice
    /// Nothing is attached, or the remembered phone is not (another phone being attached does not make it present).
    case absent
}

public struct LinkChoice: Sendable, Equatable {
    public var kind: LinkKind
    public var usbDeviceID: Int?
    public var lanCandidate: LinkCandidate?
    public var reason: String
}

public enum LinkSelector {
    /// USB when a device is selected. LAN only when USB is absent (or silent, which the caller reports as absent), the user enabled LAN, the phone is paired and an
    /// authenticated probe found a candidate. Otherwise nothing, with the reason.
    public static func choose(usb: UsbAvailability, lanEnabled: Bool, paired: Bool, usableCandidate: LinkCandidate?) -> LinkChoice {
        switch usb {
        case .selected(let id):
            return LinkChoice(kind: .usb, usbDeviceID: id, lanCandidate: nil, reason: "USB device attached")
        case .needsChoice:
            return LinkChoice(kind: .none, usbDeviceID: nil, lanCandidate: nil, reason: "several USB devices are attached; choose one")
        case .absent:
            guard lanEnabled else { return LinkChoice(kind: .none, usbDeviceID: nil, lanCandidate: nil, reason: "no USB device attached") }
            guard paired else {
                return LinkChoice(kind: .none, usbDeviceID: nil, lanCandidate: nil, reason: "no USB device attached and the phone is not paired for LAN (connect it over USB once)")
            }
            guard let candidate = usableCandidate else {
                return LinkChoice(kind: .none, usbDeviceID: nil, lanCandidate: nil, reason: "no USB device attached and no LAN candidate answered")
            }
            return LinkChoice(kind: .lan, usbDeviceID: nil, lanCandidate: candidate, reason: "no USB device; paired phone answered on the LAN")
        }
    }
}
#endif
