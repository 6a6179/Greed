import Foundation
import GreedProtocol

public struct PhoneWarning: Sendable, Equatable, Identifiable {
    public enum Kind: String, Sendable, CaseIterable {
        case cellularDenied, noCellular, hotspotActive, backgroundModeStripped, locationDenied, listenerFailed
        case lowPowerMode, signingExpiring, suspended, engine, egressNotPinned, verifyOff
    }

    public enum Severity: String, Sendable { case info, warning, critical }

    public var kind: Kind
    public var severity: Severity
    public var message: String
    public var id: String

    public init(kind: Kind, severity: Severity, message: String, id: String? = nil) {
        self.kind = kind
        self.severity = severity
        self.message = message
        self.id = id ?? kind.rawValue
    }
}

/// Everything the warnings list is computed from, so the rules are a plain function.
public struct WarningInputs: Sendable {
    public var running = false
    public var lab: LabConfig = .deviceDefault
    public var cellular: CellularStatus = .unknown
    public var listener = ListenerStatus(state: .idle, bindStrategy: .loopbackOnly, restarts: 0)
    public var hotspotActive = false
    public var audit = InfoPlistAudit(backgroundModes: [], hasLocationUsageDescription: false)
    public var keepalive = KeepaliveStatus()
    public var lowPowerMode = false
    public var signingDaysRemaining: Int?
    /// When the app stops launching (the earlier of the profile and the certificates), for the message.
    public var signingEndsAt: Date?
    /// Certificates in the profile whose date could not be read. The date above ignores them, so it may be too late.
    public var signingUnreadableCertificates = 0
    /// Set only for a suspension seen recently, so the banner goes away by itself.
    public var recentSuspensionSeconds: Double?
    public var engineWarnings: [String] = []
    public var isSimulator = false
    public var smoke = false

    public init() {}
}

public enum PhoneWarningBuilder {
    /// An info line this many whole days out, a warning from `signingWarningDays`. A dead app cannot warn anyone.
    static let signingInfoDays = 14
    static let signingWarningDays = 3

    /// The one warning the main screen shows: the first critical, else the first warning. Info never.
    public static func mainLine(_ warnings: [PhoneWarning]) -> PhoneWarning? {
        warnings.first { $0.severity == .critical } ?? warnings.first { $0.severity == .warning }
    }

    public static func build(_ i: WarningInputs) -> [PhoneWarning] {
        var out: [PhoneWarning] = []
        let needsCellular = i.lab.egressPolicy == .cellularRequired || i.lab.egressPolicy == .cellularInterface
        if i.running, needsCellular, !i.isSimulator, i.cellular.status == .unsatisfied {
            if (i.cellular.unsatisfiedReason ?? "").contains("cellularDenied") {
                out.append(PhoneWarning(kind: .cellularDenied, severity: .critical,
                    message: "Cellular off for Greed. Turn on in Settings."))
            } else {
                out.append(PhoneWarning(kind: .noCellular, severity: .critical,
                    message: "No cellular connection."))
            }
        }
        // Lab changes are stored, so a test run can leave the phone proxying over Wi-Fi after Lab mode is switched off.
        if !i.isSimulator, !i.smoke {
            switch i.lab.egressPolicy {
            case .systemDefault:
                out.append(PhoneWarning(kind: .egressNotPinned, severity: .critical,
                    message: "Not pinned to cellular. Reset in Lab."))
            case .wifiProhibited:
                out.append(PhoneWarning(kind: .egressNotPinned, severity: .warning,
                    message: "Cellular not required. Reset in Lab."))
            case .cellularRequired, .cellularInterface:
                // Still pinned: the interface requirement is on every connection. Only the extra check is off.
                if !i.lab.verifyCellularOnReady {
                    out.append(PhoneWarning(kind: .verifyOff, severity: .info,
                        message: "Cellular check off."))
                }
            }
        }
        if i.hotspotActive {
            // The owner's normal state, so it is a Details line and never the main line.
            out.append(PhoneWarning(kind: .hotspotActive, severity: .info, message: "Hotspot on."))
        }
        if !i.smoke {
            // Ids stay derived from the audit's long finding text so they do not change.
            for layer in KeepaliveLayer.allCases {
                guard case .unavailable(let finding) = i.audit.availability(of: layer) else { continue }
                let short: String
                switch layer {
                case .foregroundHold: short = "Background mode missing. Re-sign the app."
                case .silentAudio: short = "Audio mode missing. Re-sign the app."
                case .location: short = i.audit.backgroundModes.contains("location") ? "Location text missing. Re-sign the app." : "Location mode missing. Re-sign the app."
                }
                out.append(PhoneWarning(kind: .backgroundModeStripped, severity: .warning, message: short, id: "bg-" + String(finding.prefix(40))))
            }
        }
        // A missing background mode has its own warning, so this one is the permission case.
        if i.keepalive.location.phase == .unavailable, i.audit.availability(of: .location) == .available,
           i.keepalive.location.detail != nil {
            out.append(PhoneWarning(kind: .locationDenied, severity: .warning, message: "Location denied. Allow in Settings."))
        }
        if i.listener.state == .failed {
            out.append(PhoneWarning(kind: .listenerFailed, severity: .critical,
                message: "Listener failed. Retrying."))
        }
        if i.lowPowerMode {
            out.append(PhoneWarning(kind: .lowPowerMode, severity: .info,
                message: "Low Power Mode on."))
        }
        if let days = i.signingDaysRemaining, days <= Self.signingInfoDays {
            let text: String
            let severity: PhoneWarning.Severity
            if days < 0 {
                text = "Signature expired. Re-sign, reinstall."
                severity = .critical
            } else {
                severity = days <= Self.signingWarningDays ? .warning : .info
                let left = days == 0 ? "under a day" : days == 1 ? "1 day" : "\(days) days"
                text = "Signature ends in \(left)." + (severity == .warning ? " Re-sign." : "")
            }
            out.append(PhoneWarning(kind: .signingExpiring, severity: severity, message: text))
        }
        if i.signingEndsAt != nil, i.signingUnreadableCertificates > 0 {
            out.append(PhoneWarning(kind: .signingExpiring, severity: .info,
                message: "Signing date may be wrong.",
                id: "signing-unreadable"))
        }
        if let gap = i.recentSuspensionSeconds {
            out.append(PhoneWarning(kind: .suspended, severity: .warning,
                message: "Suspended for \(Int(gap.rounded())) s."))
        }
        for (n, text) in i.engineWarnings.enumerated() {
            out.append(PhoneWarning(kind: .engine, severity: .warning, message: text, id: "engine-\(n)"))
        }
        return out
    }
}
