#if os(iOS)
import CoreLocation
import Foundation
import GreedProtocol
import Observation
import Synchronization

/// Receives CoreLocation callbacks and does nothing but note the time. Coordinates are never read.
private final class LocationDelegate: NSObject, CLLocationManagerDelegate, Sendable {
    let lastUpdate = Mutex<Date?>(nil)
    let onAuthorization: @Sendable (CLAuthorizationStatus) -> Void
    let onError: @Sendable (Int, String) -> Void

    init(onAuthorization: @escaping @Sendable (CLAuthorizationStatus) -> Void, onError: @escaping @Sendable (Int, String) -> Void) {
        self.onAuthorization = onAuthorization
        self.onError = onError
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        lastUpdate.withLock { $0 = Date() }
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        onAuthorization(manager.authorizationStatus)
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: any Error) {
        let ns = error as NSError
        onError(ns.code, ns.localizedDescription)
    }
}

/// Low-accuracy continuous location with When-In-Use authorization and a retained `CLBackgroundActivitySession`.
/// If permission is denied the layer reports `unavailable` and the app carries on with audio alone.
@MainActor @Observable
public final class LocationKeepalive {
    public private(set) var state: KeepaliveLayerState = .off
    public private(set) var interruptionCount = 0
    public private(set) var lastReason: String?
    public private(set) var lastUpdateAt: Date?
    @ObservationIgnored public var onChange: (() -> Void)?

    @ObservationIgnored private var manager: CLLocationManager?
    @ObservationIgnored private var delegate: LocationDelegate?
    @ObservationIgnored private var session: CLBackgroundActivitySession?
    @ObservationIgnored private var diagnosticsTask: Task<Void, Never>?
    @ObservationIgnored private var requestPermission = true

    public init() {}

    /// Call on the main thread while the app is in the foreground. `availability` must come from `InfoPlistAudit`:
    /// enabling background updates without the `location` mode is a fatal error.
    public func start(availability: LayerAvailability, requestPermission: Bool) {
        if case .unavailable(let reason) = availability {
            setState(.unavailable(reason))
            return
        }
        guard manager == nil else { return }
        self.requestPermission = requestPermission
        setState(.starting)

        let delegate = LocationDelegate(
            onAuthorization: { [weak self] status in
                Task { @MainActor in self?.authorizationChanged(status) }
            },
            onError: { [weak self] code, text in
                Task { @MainActor in self?.failed(code: code, text: text) }
            }
        )
        let manager = CLLocationManager()
        manager.delegate = delegate
        manager.desiredAccuracy = kCLLocationAccuracyThreeKilometers
        manager.distanceFilter = kCLDistanceFilterNone
        manager.activityType = .other
        manager.pausesLocationUpdatesAutomatically = false
        manager.allowsBackgroundLocationUpdates = true
        manager.showsBackgroundLocationIndicator = true
        self.manager = manager
        self.delegate = delegate
        authorizationChanged(manager.authorizationStatus)
    }

    public func stop() {
        diagnosticsTask?.cancel()
        diagnosticsTask = nil
        manager?.stopUpdatingLocation()
        session?.invalidate()
        session = nil
        manager?.allowsBackgroundLocationUpdates = false
        manager?.delegate = nil
        manager = nil
        delegate = nil
        setState(.off)
    }

    // MARK: Authorization

    private func authorizationChanged(_ status: CLAuthorizationStatus) {
        guard let manager else { return }
        switch status {
        case .notDetermined:
            if requestPermission {
                manager.requestWhenInUseAuthorization()
            } else {
                setState(.unavailable("Location permission has not been requested."))
            }
        case .authorizedWhenInUse, .authorizedAlways:
            beginUpdates(manager)
        case .denied:
            degrade("Location permission is denied; Greed is running on audio alone.")
        case .restricted:
            degrade("Location access is restricted on this device; Greed is running on audio alone.")
        @unknown default:
            degrade("Unknown location authorization state.")
        }
    }

    private func degrade(_ reason: String) {
        manager?.stopUpdatingLocation()
        session?.invalidate()
        session = nil
        diagnosticsTask?.cancel()
        diagnosticsTask = nil
        lastReason = reason
        setState(.unavailable(reason))
    }

    private func beginUpdates(_ manager: CLLocationManager) {
        if session == nil {
            let session = CLBackgroundActivitySession()
            self.session = session
            diagnosticsTask?.cancel()
            diagnosticsTask = Task { [weak self] in
                do {
                    for try await d in session.diagnostics {
                        let flags = LocationDiagnosticFlags(
                            authorizationDenied: d.authorizationDenied, authorizationDeniedGlobally: d.authorizationDeniedGlobally,
                            authorizationRestricted: d.authorizationRestricted, insufficientlyInUse: d.insufficientlyInUse
                        )
                        self?.diagnostic(flags)
                    }
                } catch {
                    self?.lastReason = "diagnostics ended: \(error.localizedDescription)"
                }
            }
        }
        manager.startUpdatingLocation()
        if state != .active { setState(.active) }
    }

    private func diagnostic(_ flags: LocationDiagnosticFlags) {
        if let reason = flags.blockingReason {
            lastReason = reason
            if flags.authorizationDenied || flags.authorizationDeniedGlobally || flags.authorizationRestricted {
                setState(.unavailable(reason))
            } else if state == .active {
                interruptionCount += 1
                setState(.interrupted(reason))
            }
        } else if case .interrupted = state {
            setState(.active)
        }
    }

    private func failed(code: Int, text: String) {
        // `locationUnknown` is transient and the manager keeps trying; only a denial ends the layer.
        if code == CLError.denied.rawValue {
            degrade("Location permission is denied; Greed is running on audio alone.")
        } else {
            lastReason = "location error \(code)"
        }
    }

    /// Reads the delegate's timestamp. Cheap enough for the status poll.
    public func refreshLastUpdate() {
        let stamp = delegate?.lastUpdate.withLock { $0 }
        if stamp != lastUpdateAt { lastUpdateAt = stamp }
    }

    private func setState(_ new: KeepaliveLayerState) {
        guard state != new else { return }
        state = new
        onChange?()
    }
}
#endif
