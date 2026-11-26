import Foundation
import GreedProtocol

/// Whether a keepalive layer may run in this build.
public enum LayerAvailability: Sendable, Equatable {
    case available
    case unavailable(String)
}

/// What the running bundle declares. A re-signer can strip `UIBackgroundModes`, and turning on background location
/// updates without the `location` mode is a fatal error, so every layer asks here before it starts.
public struct InfoPlistAudit: Sendable, Equatable {
    public var backgroundModes: [String]
    public var hasLocationUsageDescription: Bool

    public init(backgroundModes: [String], hasLocationUsageDescription: Bool) {
        self.backgroundModes = backgroundModes
        self.hasLocationUsageDescription = hasLocationUsageDescription
    }

    public init(infoDictionary: [String: Any]?) {
        let modes = (infoDictionary?["UIBackgroundModes"] as? [Any])?.compactMap { $0 as? String } ?? []
        let usage = infoDictionary?["NSLocationWhenInUseUsageDescription"] as? String
        self.init(backgroundModes: modes, hasLocationUsageDescription: !(usage ?? "").isEmpty)
    }

    public static func read(bundle: Bundle = .main) -> InfoPlistAudit {
        InfoPlistAudit(infoDictionary: bundle.infoDictionary)
    }

    public func availability(of layer: KeepaliveLayer) -> LayerAvailability {
        switch layer {
        case .foregroundHold:
            return .available
        case .silentAudio:
            return backgroundModes.contains("audio") ? .available
                : .unavailable("The app has no 'audio' background mode (a signer removed it), so silent audio cannot keep Greed running.")
        case .location:
            guard backgroundModes.contains("location") else {
                return .unavailable("The app has no 'location' background mode (a signer removed it), so the location layer is off.")
            }
            guard hasLocationUsageDescription else {
                return .unavailable("The app has no location usage description, so iOS would not allow location access.")
            }
            return .available
        }
    }

    /// One line per layer that cannot run, for the warnings list.
    public var findings: [String] {
        KeepaliveLayer.allCases.compactMap { layer in
            if case .unavailable(let reason) = availability(of: layer) { return reason }
            return nil
        }
    }
}
