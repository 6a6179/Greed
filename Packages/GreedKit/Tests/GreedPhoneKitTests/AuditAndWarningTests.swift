import Foundation
import GreedPhoneKit
import GreedProtocol
import Testing

@Suite("Info.plist audit and warnings")
struct AuditAndWarningTests {
    @Test func intactBundleAllowsEveryLayer() {
        let audit = InfoPlistAudit(infoDictionary: [
            "UIBackgroundModes": ["audio", "location"],
            "NSLocationWhenInUseUsageDescription": "because",
        ])
        for layer in KeepaliveLayer.allCases { #expect(audit.availability(of: layer) == .available) }
        #expect(audit.findings.isEmpty)
    }

    @Test func strippedModesDisableTheirLayersAndSayWhy() {
        let audit = InfoPlistAudit(infoDictionary: ["NSLocationWhenInUseUsageDescription": "because"])
        #expect(audit.availability(of: .foregroundHold) == .available)
        guard case .unavailable(let audioReason) = audit.availability(of: .silentAudio) else { Issue.record("audio should be unavailable"); return }
        #expect(audioReason.contains("audio"))
        guard case .unavailable(let locationReason) = audit.availability(of: .location) else { Issue.record("location should be unavailable"); return }
        #expect(locationReason.contains("location"))
        #expect(audit.findings.count == 2)
    }

    @Test func missingUsageStringDisablesLocationOnly() {
        let audit = InfoPlistAudit(backgroundModes: ["audio", "location"], hasLocationUsageDescription: false)
        #expect(audit.availability(of: .silentAudio) == .available)
        guard case .unavailable(let reason) = audit.availability(of: .location) else { Issue.record("location should be unavailable"); return }
        #expect(reason.contains("usage description"))
    }

    @Test func malformedPlistValuesAreTolerated() {
        let audit = InfoPlistAudit(infoDictionary: ["UIBackgroundModes": "audio", "NSLocationWhenInUseUsageDescription": 5])
        #expect(audit.backgroundModes.isEmpty && !audit.hasLocationUsageDescription)
        #expect(InfoPlistAudit(infoDictionary: nil).backgroundModes.isEmpty)
        #expect(InfoPlistAudit(infoDictionary: ["UIBackgroundModes": ["audio", 3, "location"]]).backgroundModes == ["audio", "location"])
        #expect(!InfoPlistAudit(infoDictionary: ["NSLocationWhenInUseUsageDescription": ""]).hasLocationUsageDescription)
    }

    func kinds(_ inputs: WarningInputs) -> Set<PhoneWarning.Kind> { Set(PhoneWarningBuilder.build(inputs).map(\.kind)) }

    var intact: InfoPlistAudit { InfoPlistAudit(backgroundModes: ["audio", "location"], hasLocationUsageDescription: true) }

    @Test func quietWhenEverythingIsFine() {
        var i = WarningInputs()
        i.audit = intact
        i.running = true
        i.cellular = CellularStatus(status: .satisfied, interfaceName: "pdp_ip0", supportsIPv4: true, supportsIPv6: true)
        #expect(PhoneWarningBuilder.build(i).isEmpty)
    }

    @Test func aStoredNonCellularEgressWarnsEvenWhileStopped() {
        var i = WarningInputs()
        i.audit = intact
        i.running = false
        i.lab.egressPolicy = .systemDefault
        #expect(kinds(i).contains(.egressNotPinned))
        i.lab = .deviceDefault
        i.lab.verifyCellularOnReady = false
        #expect(!kinds(i).contains(.egressNotPinned), "still pinned: the interface requirement is on every connection")
        #expect(kinds(i).contains(.verifyOff))
        #expect(PhoneWarningBuilder.build(i).first { $0.kind == .verifyOff }?.severity == .info)
        i.lab = .deviceDefault
        i.lab.egressPolicy = .wifiProhibited
        let wifi = PhoneWarningBuilder.build(i).first { $0.kind == .egressNotPinned }
        #expect(wifi?.severity == .warning)
        #expect(wifi?.message.contains("may leave over Wi-Fi") == false)
        #expect(wifi?.message == "Cellular not required. Reset in Lab.")
        i.lab = .deviceDefault
        #expect(!kinds(i).contains(.egressNotPinned))
        i.lab.egressPolicy = .systemDefault
        i.isSimulator = true
        #expect(!kinds(i).contains(.egressNotPinned), "the simulator has no cellular interface to pin to")
    }

    @Test func cellularDeniedIsCalledOutByName() {
        var i = WarningInputs()
        i.audit = intact
        i.running = true
        i.cellular = CellularStatus(status: .unsatisfied, unsatisfiedReason: "cellularDenied", supportsIPv4: false, supportsIPv6: false)
        let w = PhoneWarningBuilder.build(i)
        #expect(w.map(\.kind) == [.cellularDenied])
        #expect(w[0].message == "Cellular off for Greed. Turn on in Settings.")
        #expect(w[0].severity == .critical)
    }

    @Test func otherUnsatisfiedReasonsAreNoCellular() {
        var i = WarningInputs()
        i.audit = intact
        i.running = true
        i.cellular = CellularStatus(status: .unsatisfied, unsatisfiedReason: "wifiDenied", supportsIPv4: false, supportsIPv6: false)
        #expect(kinds(i) == [.noCellular])
    }

    @Test func cellularWarningsDoNotApplyWhenNotPinnedOrOnTheSimulator() {
        var i = WarningInputs()
        i.audit = intact
        i.running = true
        i.cellular = CellularStatus(status: .unsatisfied, unsatisfiedReason: "cellularDenied", supportsIPv4: false, supportsIPv6: false)
        i.lab.egressPolicy = .systemDefault
        #expect(kinds(i) == [.egressNotPinned], "no cellular warning, but the unpinned egress itself is flagged")
        i.lab.egressPolicy = .cellularRequired
        i.isSimulator = true
        #expect(kinds(i).isEmpty)
        i.isSimulator = false
        i.running = false
        #expect(kinds(i).isEmpty)
    }

    @Test func hotspotStrippedModesAndLocationDenial() {
        var i = WarningInputs()
        i.hotspotActive = true
        i.audit = InfoPlistAudit(backgroundModes: [], hasLocationUsageDescription: true)
        #expect(kinds(i) == [.hotspotActive, .backgroundModeStripped])
        #expect(PhoneWarningBuilder.build(i).first { $0.kind == .hotspotActive }?.severity == .info)

        i.audit = intact
        i.hotspotActive = false
        i.keepalive.location = KeepaliveLayerStatus(enabled: true, phase: .unavailable, detail: "Location permission is denied; Greed is running on audio alone.")
        #expect(kinds(i) == [.locationDenied])
    }

    @Test func smokeModeSuppressesTheSignerWarnings() {
        var i = WarningInputs()
        i.smoke = true
        i.audit = InfoPlistAudit(backgroundModes: [], hasLocationUsageDescription: false)
        #expect(kinds(i).isEmpty)
    }

    @Test func listenerPowerSigningSuspensionAndEngineNotes() {
        var i = WarningInputs()
        i.audit = intact
        i.listener = ListenerStatus(state: .failed, bindStrategy: .wildcard, restarts: 3, lastError: "address in use")
        i.lowPowerMode = true
        i.signingDaysRemaining = 1
        i.recentSuspensionSeconds = 42.4
        i.engineWarnings = ["a", "b"]
        let w = PhoneWarningBuilder.build(i)
        #expect(Set(w.map(\.kind)) == [.listenerFailed, .lowPowerMode, .signingExpiring, .suspended, .engine])
        #expect(w.first { $0.kind == .listenerFailed }?.message == "Listener failed. Retrying.")
        #expect(i.listener.lastError == "address in use")
        #expect(w.first { $0.kind == .suspended }?.message.contains("42") == true)
        #expect(Set(w.map(\.id)).count == w.count)

        i.signingDaysRemaining = -2
        #expect(PhoneWarningBuilder.build(i).first { $0.kind == .signingExpiring }?.severity == .critical)
        i.signingDaysRemaining = 20
        #expect(!kinds(i).contains(.signingExpiring))
    }

    @Test func signingExpiryWarnsFromFourteenDaysAsInfoAndFromThreeAsAWarning() throws {
        var i = WarningInputs()
        i.audit = intact
        i.signingEndsAt = Date(timeIntervalSince1970: 1_893_456_000)  // 2030-01-01
        func signing(_ days: Int) -> PhoneWarning? {
            i.signingDaysRemaining = days
            return PhoneWarningBuilder.build(i).first { $0.kind == .signingExpiring }
        }
        #expect(signing(15) == nil)
        let info = try #require(signing(14))
        #expect(info.severity == .info)
        #expect(info.message == "Signature ends in 14 days.")
        #expect(try #require(signing(4)).severity == .info)
        #expect(try #require(signing(3)).severity == .warning)
        #expect(try #require(signing(0)).severity == .warning)
        #expect(try #require(signing(0)).message == "Signature ends in under a day. Re-sign.")
        #expect(!(try #require(signing(0)).message.contains("0 days")))
        #expect(try #require(signing(-1)).severity == .critical)
        #expect(try #require(signing(-1)).message == "Signature expired. Re-sign, reinstall.")
        i.signingDaysRemaining = 60
        i.signingUnreadableCertificates = 2
        let note = try #require(PhoneWarningBuilder.build(i).first { $0.id == "signing-unreadable" })
        #expect(note.severity == .info && note.message == "Signing date may be wrong.")
        i.signingUnreadableCertificates = 0
        #expect(!PhoneWarningBuilder.build(i).contains { $0.id == "signing-unreadable" })
        #expect(try #require(signing(1)).message == "Signature ends in 1 day. Re-sign.")
        #expect(try #require(signing(3)).message == "Signature ends in 3 days. Re-sign.")
        let dead = try #require(signing(-1))
        #expect(dead.severity == .critical)
        #expect(dead.message.contains("expired"))
    }

    @Test func mainLinePicksCriticalThenWarningNeverInfoAndFirstWins() {
        func w(_ s: PhoneWarning.Severity, _ id: String) -> PhoneWarning { PhoneWarning(kind: .engine, severity: s, message: id, id: id) }
        #expect(PhoneWarningBuilder.mainLine([]) == nil)
        #expect(PhoneWarningBuilder.mainLine([w(.info, "a")]) == nil)
        #expect(PhoneWarningBuilder.mainLine([w(.info, "a"), w(.warning, "b")])?.id == "b")
        #expect(PhoneWarningBuilder.mainLine([w(.warning, "a"), w(.critical, "b"), w(.critical, "c")])?.id == "b")
        #expect(PhoneWarningBuilder.mainLine([w(.warning, "a"), w(.warning, "b")])?.id == "a")
    }

    @Test func backgroundModeStrippedIdsAndShortMessages() {
        var i = WarningInputs()
        i.audit = InfoPlistAudit(backgroundModes: [], hasLocationUsageDescription: true)
        let w = PhoneWarningBuilder.build(i).filter { $0.kind == .backgroundModeStripped }
        #expect(w.map(\.id) == ["bg-" + String(i.audit.findings[0].prefix(40)), "bg-" + String(i.audit.findings[1].prefix(40))])
        #expect(w.map(\.id) == ["bg-The app has no 'audio' background mode (", "bg-The app has no 'location' background mod"])
        #expect(w.map(\.message) == ["Audio mode missing. Re-sign the app.", "Location mode missing. Re-sign the app."])
        i.audit = InfoPlistAudit(backgroundModes: ["audio", "location"], hasLocationUsageDescription: false)
        let t = PhoneWarningBuilder.build(i).filter { $0.kind == .backgroundModeStripped }
        #expect(t.map(\.message) == ["Location text missing. Re-sign the app."])
    }
}
