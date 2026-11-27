#if os(macOS)
import Foundation
import GreedProtocol

/// What the Mac concludes about the phone. `hotspotActive` is a warning on a phone that still works.
public enum PhoneState: String, Sendable, Codable, CaseIterable {
    /// Nothing has been learned yet.
    case checking
    case noDevice
    /// A device is attached but will not talk: locked, or the trust prompt has not been accepted.
    case lockedOrUntrusted
    /// The device is there and nothing listens on the proxy port.
    case appNotListening
    /// Nothing answered on the link: the app is suspended or the phone is locked. Also what any other probe error shows.
    case phoneSuspended
    /// The LAN link worked, and the Mac is no longer on a network where the phone answered.
    case offNetwork
    case noCellular
    case hotspotActive
    case apiMismatch
    case ready

    /// Whether traffic sent now has a chance of being served. When it is false the forwarder rejects clients at once.
    public var phoneIsServing: Bool {
        switch self {
        case .checking, .ready, .hotspotActive, .noCellular: true
        case .noDevice, .lockedOrUntrusted, .appNotListening, .phoneSuspended, .offNetwork, .apiMismatch: false
        }
    }

    /// A phone that answered a probe, as opposed to one that could not be reached.
    var isReachable: Bool {
        switch self {
        case .ready, .hotspotActive, .noCellular, .apiMismatch: true
        default: false
        }
    }
}

/// One probe's raw result, before hysteresis.
public enum ProbeOutcome: Sendable, Equatable {
    case status(StatusResponse)
    /// The paired phone answered the LAN check after authentication with "too many connections": present and serving, only full.
    case phoneFull
    case apiMismatch(version: Int)
    case noDevice
    case lockedOrUntrusted(String)
    case refused
    case silent
    case closedWithoutResponse
    case failed(String)
    /// A LAN link that worked is gone and the Mac is no longer on a network where the phone answered. The text is the
    /// same "LAN link lost" detail a `failed` carries.
    case offNetwork(String)

    /// The soak log's class names.
    public var className: String {
        switch self {
        case .status, .phoneFull, .apiMismatch: "ok"
        case .noDevice: "noDevice"
        case .lockedOrUntrusted: "muxError"
        case .refused, .closedWithoutResponse: "refused"
        case .silent: "acceptedSilent"
        case .failed: "failed"
        case .offNetwork: "offNetwork"
        }
    }

    public var isSuccess: Bool {
        switch self {
        case .status, .phoneFull, .apiMismatch: true
        default: false
        }
    }

    /// The state this outcome stands for.
    public var state: PhoneState {
        switch self {
        case .status(let s):
            if s.apiVersion != Wire.apiVersion { return .apiMismatch }
            if s.cellular.status == .unsatisfied, s.egressPolicy != .systemDefault { return .noCellular }
            if s.hotspotActive { return .hotspotActive }
            return .ready
        case .phoneFull: return .ready
        case .apiMismatch: return .apiMismatch
        case .noDevice: return .noDevice
        case .lockedOrUntrusted: return .lockedOrUntrusted
        case .refused, .closedWithoutResponse: return .appNotListening
        case .silent: return .phoneSuspended
        case .failed: return .phoneSuspended
        case .offNetwork: return .offNetwork
        }
    }

    public var detail: String? {
        switch self {
        case .lockedOrUntrusted(let why), .failed(let why), .offNetwork(let why): why
        case .apiMismatch(let v): "phone speaks API \(v), this Mac speaks \(Wire.apiVersion)"
        case .status(let s) where s.apiVersion != Wire.apiVersion: "phone speaks API \(s.apiVersion), this Mac speaks \(Wire.apiVersion)"
        default: nil
        }
    }
}

/// Turns a stream of probe outcomes into a stable state: one success recovers at once, but it takes two failures in a row
/// to leave a good state, so a single dropped probe does not flap the UI.
public struct HealthTracker: Sendable, Equatable {
    public private(set) var state: PhoneState = .checking
    public private(set) var detail: String?
    public private(set) var status: StatusResponse?
    public private(set) var consecutiveFailures = 0
    public let failureThreshold: Int

    public init(failureThreshold: Int = 2) { self.failureThreshold = failureThreshold }

    /// Returns whether the published state changed.
    @discardableResult
    public mutating func record(_ outcome: ProbeOutcome) -> Bool {
        let before = state
        let beforeDetail = detail
        switch outcome {
        case .status(let s):
            consecutiveFailures = 0
            status = s
            adopt(outcome)
        case .phoneFull:
            // Proof the phone is there, with nothing new to show: the last status, if one is kept, stays.
            consecutiveFailures = 0
            if let status { adopt(.status(status)) } else { adopt(outcome) }
        case .apiMismatch:
            consecutiveFailures = 0
            status = nil
            adopt(outcome)
        case .noDevice:
            // Nothing is attached, so there is nothing to wait for a second probe about.
            consecutiveFailures = 0
            status = nil
            adopt(outcome)
        case .lockedOrUntrusted, .refused, .silent, .closedWithoutResponse, .failed, .offNetwork:
            consecutiveFailures += 1
            if consecutiveFailures >= failureThreshold {
                status = nil
                adopt(outcome)
            }
        }
        return before != state || beforeDetail != detail
    }

    private mutating func adopt(_ outcome: ProbeOutcome) {
        state = outcome.state
        detail = outcome.detail
    }
}

/// Asks the phone for its status over a fresh stream and classifies whatever happens.
public struct PhoneProbe: Sendable {
    public var client: PhoneClient

    /// `silenceDeadline` is how long an accepted connection may stay mute before the phone counts as suspended.
    public init(dialer: PhoneDialer, silenceDeadline: Double = 2, deadline: Double = 5) {
        client = PhoneClient(dialer: dialer, deadline: deadline, silenceDeadline: silenceDeadline)
    }

    public func probe() async -> ProbeOutcome {
        do {
            let raw = try await client.send(.get, .status)
            do {
                let status = try GreedJSON.decode(StatusResponse.self, from: raw.body)
                return .status(status)
            } catch {
                // A phone from another API generation may not decode at all; its version is still readable.
                struct Version: Decodable { var apiVersion: Int }
                if let v = try? GreedJSON.decode(Version.self, from: raw.body), v.apiVersion != Wire.apiVersion {
                    return .apiMismatch(version: v.apiVersion)
                }
                return .failed("status did not decode: \(error)")
            }
        } catch {
            return Self.classify(error)
        }
    }

    public static func classify(_ error: any Error) -> ProbeOutcome {
        switch error {
        case let e as PhoneClientError:
            switch e {
            case .dial(let mux): return classify(mux)
            case .silent, .timeout: return .silent
            case .closedWithoutResponse: return .closedWithoutResponse
            case .http(let status, _): return .failed("HTTP \(status)")
            case .malformedResponse(let why), .decoding(let why): return .failed(why)
            }
        case let e as UsbmuxError: return classify(e)
        default: return .failed("\(error)")
        }
    }

    public static func classify(_ error: UsbmuxError) -> ProbeOutcome {
        switch error {
        case .connectionRefused: .refused
        case .badDevice: .lockedOrUntrusted("usbmuxd has no usable device (result 2)")
        case .timeout: .silent
        case .socketUnavailable(let why): .failed("usbmuxd unavailable: \(why)")
        case .badCommand, .badVersion, .unexpectedResult, .protocolViolation, .closed: .lockedOrUntrusted("\(error)")
        }
    }
}
#endif
