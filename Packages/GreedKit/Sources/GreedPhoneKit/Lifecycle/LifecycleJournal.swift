#if os(iOS)
import Foundation
import GreedProtocol
import GreedSupport
import Observation
import UIKit

/// A record of everything that explains why iOS did or did not keep Greed running: scene phase, memory warnings,
/// thermal state, Low Power Mode, battery, protected data, and how the previous process ended. Entries go to the log
/// store (category `lifecycle`) and to a short in-memory list for the UI.
@MainActor @Observable
public final class LifecycleJournal {
    public struct Entry: Sendable, Equatable, Identifiable {
        public var id: Int
        public var time: Date
        public var kind: String
        public var detail: String
    }

    public private(set) var entries: [Entry] = []
    public private(set) var previousExit: PreviousExit = .firstLaunch
    public private(set) var previousMarker: ExitMarker?
    public private(set) var phase: AppState = .unknown
    public private(set) var lowPowerMode = false
    public private(set) var thermalState = "nominal"
    public private(set) var batteryDescription = "unknown"
    public private(set) var protectedDataAvailable = true
    public private(set) var memoryWarningCount = 0

    @ObservationIgnored private let log: LogStore?
    @ObservationIgnored private let markers: ExitMarkerStore
    @ObservationIgnored private var observers: [any NSObjectProtocol] = []
    @ObservationIgnored private var backgroundTask: Task<Void, Never>?
    @ObservationIgnored private var serving = false
    /// Until `start()` has read the previous marker, nothing may overwrite it.
    @ObservationIgnored private var started = false
    @ObservationIgnored private var nextID = 0
    @ObservationIgnored private let capacity = 200
    /// Smoke runs persist nothing: their marker would make the next normal launch resume serving.
    @ObservationIgnored private let persistsMarkers: Bool

    public init(log: LogStore?, markers: ExitMarkerStore = ExitMarkerStore(), persistsMarkers: Bool = true) {
        self.log = log
        self.markers = markers
        self.persistsMarkers = persistsMarkers
    }

    /// Reads the previous exit marker, then begins observing. Call once at launch.
    public func start() {
        guard !started else { return }
        started = true
        previousMarker = markers.read()
        previousExit = ExitMarker.classify(previousMarker)
        note("launch", "previous exit: \(previousExit.rawValue)", level: previousExit == .crashed ? .warning : .info)

        let process = ProcessInfo.processInfo
        lowPowerMode = process.isLowPowerModeEnabled
        thermalState = Self.describe(process.thermalState)
        UIDevice.current.isBatteryMonitoringEnabled = true
        batteryDescription = Self.describeBattery()
        protectedDataAvailable = UIApplication.shared.isProtectedDataAvailable
        note("environment", "thermal \(thermalState), low power \(lowPowerMode), battery \(batteryDescription), protected data \(protectedDataAvailable)")

        let center = NotificationCenter.default
        observe(center, UIApplication.didReceiveMemoryWarningNotification) { j in
            j.memoryWarningCount += 1
            j.note("memory", "memory warning #\(j.memoryWarningCount)", level: .warning)
        }
        observe(center, ProcessInfo.thermalStateDidChangeNotification) { j in
            j.thermalState = Self.describe(ProcessInfo.processInfo.thermalState)
            j.note("thermal", j.thermalState, level: j.thermalState == "nominal" || j.thermalState == "fair" ? .info : .warning)
        }
        observe(center, .NSProcessInfoPowerStateDidChange) { j in
            j.lowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled
            j.note("power", "low power mode \(j.lowPowerMode ? "on" : "off")")
        }
        observe(center, UIDevice.batteryStateDidChangeNotification) { j in
            j.batteryDescription = Self.describeBattery()
            j.note("battery", j.batteryDescription)
        }
        observe(center, UIDevice.batteryLevelDidChangeNotification) { j in
            j.batteryDescription = Self.describeBattery()
        }
        observe(center, UIApplication.protectedDataDidBecomeAvailableNotification) { j in
            j.protectedDataAvailable = true
            j.note("protected-data", "available")
        }
        observe(center, UIApplication.protectedDataWillBecomeUnavailableNotification) { j in
            j.protectedDataAvailable = false
            j.note("protected-data", "becoming unavailable (device locking)")
        }
        observe(center, UIApplication.willTerminateNotification) { j in
            j.note("terminate", "applicationWillTerminate")
            j.writeMarker(cleanTermination: true)
        }
    }

    public func stop() {
        for token in observers { NotificationCenter.default.removeObserver(token) }
        observers.removeAll()
        backgroundTask?.cancel()
        backgroundTask = nil
    }

    public func scenePhaseChanged(_ new: AppState) {
        guard new != phase else { return }
        phase = new
        note("scene", new.rawValue)
        writeMarker()
        backgroundTask?.cancel()
        backgroundTask = nil
        if new == .background { startBackgroundSampling() }
    }

    public func servingChanged(_ isServing: Bool) {
        serving = isServing
        note("serving", isServing ? "started" : "stopped")
        writeMarker()
    }

    /// An event from outside the journal's own observers (a suspension gap, a listener rebuild).
    public func record(_ kind: String, _ detail: String, level: LogLevel = .info) {
        note(kind, detail, level: level)
    }

    // MARK: Internals

    private func writeMarker(cleanTermination: Bool = false) {
        guard started, persistsMarkers else { return }
        markers.write(ExitMarker(phase: phase == .unknown ? .active : phase, serving: serving, cleanTermination: cleanTermination))
    }

    private func note(_ kind: String, _ detail: String, level: LogLevel = .info) {
        nextID += 1
        entries.append(Entry(id: nextID, time: Date(), kind: kind, detail: detail))
        if entries.count > capacity { entries.removeFirst(entries.count - capacity) }
        log?.log(level, "lifecycle", kind, fields: ["detail": detail])
    }

    private func observe(_ center: NotificationCenter, _ name: Notification.Name, _ body: @escaping @MainActor (LifecycleJournal) -> Void) {
        observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                if let self { body(self) }
            }
        })
    }

    /// While backgrounded, record how much time iOS says is left, every 10 s. The samples stop when the process is
    /// suspended, so the last one before a gap is itself evidence.
    private func startBackgroundSampling() {
        backgroundTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(10))
                guard let self, !Task.isCancelled else { return }
                let remaining = UIApplication.shared.backgroundTimeRemaining
                let text = remaining > 1e9 ? "unlimited" : String(Int(remaining.rounded()))
                self.note("background", "time remaining \(text)", level: .debug)
            }
        }
    }

    private static func describe(_ state: ProcessInfo.ThermalState) -> String {
        switch state {
        case .nominal: "nominal"
        case .fair: "fair"
        case .serious: "serious"
        case .critical: "critical"
        @unknown default: "unknown"
        }
    }

    private static func describeBattery() -> String {
        let device = UIDevice.current
        let state: String = switch device.batteryState {
        case .unknown: "unknown"
        case .unplugged: "unplugged"
        case .charging: "charging"
        case .full: "full"
        @unknown default: "unknown"
        }
        let level = device.batteryLevel
        return level < 0 ? state : "\(state) \(Int((level * 100).rounded()))%"
    }
}
#endif
