#if os(macOS)
import Dispatch
import Foundation
import GreedProtocol
import Network
import Synchronization

/// What a probe of one candidate found.
public enum LanProbeOutcome: Sendable, Equatable {
    /// The phone answered `GET /status`.
    case answered(StatusResponse)
    case unreachable(String)
    /// Connected, and the peer hung up without answering: Hotspot access is off on the phone, or this is not its hotspot.
    case rejected(String)
    case apiMismatch(Int)
    case failed(String)
    /// The phone answered 503 with no body: a phone that holds the Mac to a connection cap refuses even the status request
    /// (the phone's own refusal, so it is serving, only full).
    case atCapacity

    public var isUsable: Bool { if case .answered = self { true } else { false } }

    public var summary: String {
        switch self {
        case .answered(let s): "answered, instance \(s.instanceID), cellular \(s.cellular.status.rawValue)"
        case .unreachable(let why): "unreachable: \(why)"
        case .rejected(let why): "rejected: \(why)"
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

/// Asks one candidate for `/status`. Nothing is trusted until it has answered.
public struct LanProber: Sendable {
    public var resolver: any InterfaceResolver
    public var connectTimeout: Double
    public var requestDeadline: Double

    public init(resolver: any InterfaceResolver = SystemInterfaceResolver(), connectTimeout: Double = 3, requestDeadline: Double = 4) {
        self.resolver = resolver
        self.connectTimeout = connectTimeout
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
        let connection: NWConnectionBox
        do {
            let queue = DispatchQueue(label: "app.greed.lan-probe")
            connection = NWConnectionBox(try await TCPLink.connect(to: candidate, resolver: resolver, queue: queue, connectTimeout: connectTimeout))
        } catch let error as TCPLinkError {
            return .unreachable(error.description)
        } catch {
            return .failed("\(error)")
        }
        // The stream is already open; hand it to the client exactly once.
        var client = PhoneClient(
            dialer: PhoneDialer(label: "probe \(candidate)") { _ in
                guard let stream = connection.take() else { throw UsbmuxError.closed }
                return stream
            },
            deadline: requestDeadline, silenceDeadline: requestDeadline
        )
        client.readsHangUpAsClosed = true
        do {
            let status = try await client.status()
            guard status.apiVersion == Wire.apiVersion else { return .apiMismatch(status.apiVersion) }
            return .answered(status)
        } catch let error as PhoneClientError {
            switch error {
            // A phone that refuses a peer drops the connection. The client reports every way the system shows that, an
            // orderly close or a reset seen on the read or on the write, as one case, and only when no byte of an answer
            // arrived. Silence, a timeout and a break in the middle of a response are other cases.
            case .closedWithoutResponse: return .rejected("the phone closed the connection without answering (Hotspot access is off on the iPhone, or this network is not its hotspot)")
            case .silent, .timeout: return .failed("the phone did not answer")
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

/// Which link carries the traffic. USB is preferred; LAN is a fallback for the phone's hotspot when no USB device is there or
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
    /// USB when a device is selected. LAN only when USB is absent (or silent, which the caller reports as absent), the user enabled LAN and a
    /// probe found a candidate that answered. Otherwise nothing, with the reason.
    public static func choose(usb: UsbAvailability, lanEnabled: Bool, usableCandidate: LinkCandidate?) -> LinkChoice {
        switch usb {
        case .selected(let id):
            return LinkChoice(kind: .usb, usbDeviceID: id, lanCandidate: nil, reason: "USB device attached")
        case .needsChoice:
            return LinkChoice(kind: .none, usbDeviceID: nil, lanCandidate: nil, reason: "several USB devices are attached; choose one")
        case .absent:
            guard lanEnabled else { return LinkChoice(kind: .none, usbDeviceID: nil, lanCandidate: nil, reason: "no USB device attached") }
            guard let candidate = usableCandidate else {
                return LinkChoice(kind: .none, usbDeviceID: nil, lanCandidate: nil, reason: "no USB device attached and no hotspot candidate answered")
            }
            return LinkChoice(kind: .lan, usbDeviceID: nil, lanCandidate: candidate, reason: "no USB device; the phone answered over the hotspot")
        }
    }
}
#endif
