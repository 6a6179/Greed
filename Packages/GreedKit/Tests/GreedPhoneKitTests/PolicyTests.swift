import Foundation
import GreedPhoneKit
import GreedProtocol
import Testing

@Suite("Pure policies")
struct PolicyTests {
    @Test func previousExitClassification() {
        #expect(ExitMarker.classify(nil) == .firstLaunch)
        #expect(ExitMarker.classify(ExitMarker(phase: .background, serving: true)) == .terminatedInBackground)
        #expect(ExitMarker.classify(ExitMarker(phase: .active, serving: true)) == .crashed)
        #expect(ExitMarker.classify(ExitMarker(phase: .inactive, serving: false)) == .crashed)
        #expect(ExitMarker.classify(ExitMarker(phase: .active, serving: true, cleanTermination: true)) == .clean)
        #expect(ExitMarker.classify(ExitMarker(phase: .background, serving: true, cleanTermination: true)) == .clean)
    }

    @Test func exitMarkerPersists() {
        let (defaults, name) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: name) }
        let store = ExitMarkerStore(defaults: defaults)
        #expect(store.read() == nil)
        store.write(ExitMarker(phase: .background, serving: true))
        #expect(store.read() == ExitMarker(phase: .background, serving: true))
        store.clear()
        #expect(store.read() == nil)
    }

    @Test func deadManReschedulesOnlyAfterTheMinimumInterval() {
        let policy = DeadManPolicy(leadSeconds: 90, minimumRescheduleSeconds: 10)
        #expect(policy.shouldReschedule(lastScheduledAt: nil, now: 5))
        #expect(!policy.shouldReschedule(lastScheduledAt: 100, now: 109.9))
        #expect(policy.shouldReschedule(lastScheduledAt: 100, now: 110))
        #expect(DeadManPolicy().leadSeconds == 90)
        // A stale notification is at most minimumReschedule behind, so the lead stays well above it.
        #expect(DeadManPolicy().leadSeconds > DeadManPolicy().minimumRescheduleSeconds * 5)
    }

    @Test func idleTimerRules() {
        func held(_ running: Bool, _ fg: Bool, _ hold: Bool, _ stay: Bool, _ charging: Bool) -> Bool {
            KeepAwakePolicy.shouldDisableIdleTimer(running: running, foreground: fg, holdForeground: hold, stayAwakeWhileCharging: stay, charging: charging)
        }
        #expect(held(true, true, true, false, false))
        #expect(held(true, true, false, true, true))
        #expect(!held(true, true, false, true, false))
        #expect(!held(true, false, true, true, true))
        #expect(!held(false, true, true, true, true))
        #expect(!held(true, true, false, false, true))
    }

    @Test func dimOverlayDriftStaysOnScreen() {
        for t in stride(from: 0.0, through: 200_000, by: 137) {
            let p = DimOverlayDrift.fraction(atSeconds: t)
            #expect((0.09...0.91).contains(p.x) && (0.09...0.91).contains(p.y))
        }
        let a = DimOverlayDrift.fraction(atSeconds: 0)
        let b = DimOverlayDrift.fraction(atSeconds: 60)
        #expect(a.x != b.x || a.y != b.y)
    }

    @Test func layerStatesMapToTheAPIPhases() {
        #expect(KeepaliveLayerState.off.status(enabled: false, interruptions: 0) == .off)
        #expect(KeepaliveLayerState.active.status(enabled: true, interruptions: 2) == KeepaliveLayerStatus(enabled: true, phase: .running, detail: nil, interruptions: 2))
        #expect(KeepaliveLayerState.starting.status(enabled: true, interruptions: 0).phase == .starting)
        let interrupted = KeepaliveLayerState.interrupted("call").status(enabled: true, interruptions: 1)
        #expect(interrupted.phase == .interrupted && interrupted.detail == "call")
        let unavailable = KeepaliveLayerState.unavailable("stripped").status(enabled: true, interruptions: 0)
        #expect(unavailable.phase == .unavailable && unavailable.detail == "stripped")
        #expect(KeepaliveLayerState.failed("boom").status(enabled: true, interruptions: 0).phase == .failed)
        #expect(KeepaliveLayerState.active.isActive && !KeepaliveLayerState.starting.isActive)
    }

    @Test func locationDiagnosticsExplainThemselves() {
        #expect(LocationDiagnosticFlags().blockingReason == nil)
        #expect(LocationDiagnosticFlags(authorizationDenied: true).blockingReason?.contains("denied") == true)
        #expect(LocationDiagnosticFlags(authorizationDeniedGlobally: true).blockingReason?.contains("Location Services") == true)
        #expect(LocationDiagnosticFlags(authorizationRestricted: true).blockingReason?.contains("restricted") == true)
        #expect(LocationDiagnosticFlags(insufficientlyInUse: true).blockingReason?.contains("in use") == true)
        // Global denial wins over the app-level flag because it is the thing the user has to fix.
        #expect(LocationDiagnosticFlags(authorizationDenied: true, authorizationDeniedGlobally: true).blockingReason?.contains("Location Services") == true)
    }

    @Test func radioTechnologyNames() {
        #expect(RadioTechnology.describe("CTRadioAccessTechnologyNR") == "5G")
        #expect(RadioTechnology.describe("CTRadioAccessTechnologyNRNSA") == "5G (non-standalone)")
        #expect(RadioTechnology.describe("CTRadioAccessTechnologyLTE") == "LTE")
        #expect(RadioTechnology.describe("CTRadioAccessTechnologyFuture") == "Future")
        #expect(RadioTechnology.describe("weird") == "weird")
    }
}
