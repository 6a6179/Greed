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

    public static func build(_ i: WarningInputs) -> [PhoneWarning] {
        var out: [PhoneWarning] = []
        let needsCellular = i.lab.egressPolicy == .cellularRequired || i.lab.egressPolicy == .cellularInterface
        if i.running, needsCellular, !i.isSimulator, i.cellular.status == .unsatisfied {
            if (i.cellular.unsatisfiedReason ?? "").contains("cellularDenied") {
                out.append(PhoneWarning(kind: .cellularDenied, severity: .critical,
                    message: "Cellular Data is off for Greed. Turn it on in Settings > Cellular, or connections will fail."))
            } else {
                out.append(PhoneWarning(kind: .noCellular, severity: .critical,
                    message: "No cellular connection" + (i.cellular.unsatisfiedReason.map { " (\($0))" } ?? "") + ". Connections will fail."))
            }
        }
        // Lab changes are stored, so a test run can leave the phone proxying over Wi-Fi after Lab mode is switched off.
        if !i.isSimulator, !i.smoke {
            switch i.lab.egressPolicy {
            case .systemDefault:
                out.append(PhoneWarning(kind: .egressNotPinned, severity: .critical,
                    message: "Traffic is not pinned to cellular (Lab setting). It may leave over Wi-Fi or the hotspot. Reset it in the Lab tab."))
            case .wifiProhibited:
                out.append(PhoneWarning(kind: .egressNotPinned, severity: .warning,
                    message: "Wi-Fi is blocked for Greed's connections, but nothing requires them to use cellular (Lab setting). Reset it in the Lab tab."))
            case .cellularRequired, .cellularInterface:
                // Still pinned: the interface requirement is on every connection. Only the extra check is off.
                if !i.lab.verifyCellularOnReady {
                    out.append(PhoneWarning(kind: .verifyOff, severity: .info,
                        message: "The check that a connection really left over cellular is off (Lab setting). Connections are still pinned to cellular."))
                }
            }
        }
        if i.hotspotActive {
            out.append(PhoneWarning(kind: .hotspotActive, severity: .warning,
                message: "Personal Hotspot is ON. Devices on the hotspot can reach this phone's network; Greed still only trusts USB and loopback unless LAN access is on."))
        }
        if !i.smoke {
            for finding in i.audit.findings {
                out.append(PhoneWarning(kind: .backgroundModeStripped, severity: .warning, message: finding, id: "bg-" + String(finding.prefix(40))))
            }
        }
        // A missing background mode has its own warning, so this one is the permission case.
        if i.keepalive.location.phase == .unavailable, i.audit.availability(of: .location) == .available,
           let reason = i.keepalive.location.detail {
            out.append(PhoneWarning(kind: .locationDenied, severity: .warning, message: reason))
        }
        if i.listener.state == .failed {
            out.append(PhoneWarning(kind: .listenerFailed, severity: .critical,
                message: "The proxy listener failed" + (i.listener.lastError.map { ": \($0)" } ?? "") + ". Greed is retrying."))
        }
        if i.lowPowerMode {
            out.append(PhoneWarning(kind: .lowPowerMode, severity: .info,
                message: "Low Power Mode is on. iOS may suspend Greed sooner."))
        }
        if let days = i.signingDaysRemaining, days <= Self.signingInfoDays {
            let date = i.signingEndsAt.map { $0.formatted(Date.ISO8601FormatStyle().year().month().day()) + " UTC" }
            let text: String
            let severity: PhoneWarning.Severity
            if days < 0 {
                text = "The signature on this app has expired." + (date.map { " It ended on \($0)." } ?? "") + " Re-sign and reinstall."
                severity = .critical
            } else {
                let left = days == 0 ? "less than a day left" : days == 1 ? "1 day left" : "\(days) days left"
                text = "Signed until \(date ?? "an unknown date"), \(left). Re-sign and reinstall before then."
                severity = days <= Self.signingWarningDays ? .warning : .info
            }
            out.append(PhoneWarning(kind: .signingExpiring, severity: severity, message: text))
        }
        if i.signingEndsAt != nil, i.signingUnreadableCertificates > 0 {
            out.append(PhoneWarning(kind: .signingExpiring, severity: .info,
                message: "\(i.signingUnreadableCertificates) signing certificate(s) could not be read, so the signing date shown may be later than the real one.",
                id: "signing-unreadable"))
        }
        if let gap = i.recentSuspensionSeconds {
            out.append(PhoneWarning(kind: .suspended, severity: .warning,
                message: "Greed was suspended for \(Int(gap.rounded())) s. Connections made during that time failed."))
        }
        for (n, text) in i.engineWarnings.enumerated() {
            out.append(PhoneWarning(kind: .engine, severity: .warning, message: text, id: "engine-\(n)"))
        }
        return out
    }
}
