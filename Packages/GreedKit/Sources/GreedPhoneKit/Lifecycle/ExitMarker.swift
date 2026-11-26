import Foundation
import GreedProtocol

/// How the previous process ended, judged from the last thing it wrote down. iOS gives no reliable exit reason, so
/// these are heuristics: `crashed` also covers a force-quit while in the foreground, and `terminatedInBackground`
/// also covers a user swiping the app away or the system reclaiming memory.
public enum PreviousExit: String, Codable, Sendable, Equatable {
    case firstLaunch
    case clean
    case terminatedInBackground
    case crashed
}

public struct ExitMarker: Codable, Sendable, Equatable {
    public var phase: AppState
    /// The proxy was meant to be running.
    public var serving: Bool
    /// `applicationWillTerminate` ran.
    public var cleanTermination: Bool

    public init(phase: AppState, serving: Bool, cleanTermination: Bool = false) {
        self.phase = phase
        self.serving = serving
        self.cleanTermination = cleanTermination
    }

    public static func classify(_ marker: ExitMarker?) -> PreviousExit {
        guard let marker else { return .firstLaunch }
        if marker.cleanTermination { return .clean }
        if marker.phase == .background { return .terminatedInBackground }
        return .crashed
    }
}

public struct ExitMarkerStore {
    public static let key = "greed.lifecycle.marker"
    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    public func read() -> ExitMarker? {
        defaults.data(forKey: Self.key).flatMap { try? JSONDecoder().decode(ExitMarker.self, from: $0) }
    }

    public func write(_ marker: ExitMarker) {
        if let data = try? JSONEncoder().encode(marker) { defaults.set(data, forKey: Self.key) }
    }

    public func clear() {
        defaults.removeObject(forKey: Self.key)
    }
}
