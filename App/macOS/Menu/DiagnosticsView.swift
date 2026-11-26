import AppKit
import GreedLink
import GreedProtocol
import SwiftUI

struct DiagnosticsView: View {
    let model: AppModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                summary
                alerts
                counters
                probeHistory
                recentProblems
                selftest
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(minWidth: 620, minHeight: 560)
    }

    private var summary: some View {
        let p = model.presentation
        return HStack(alignment: .firstTextBaseline) {
            Image(systemName: p.glyph.symbolName).font(.title)
            VStack(alignment: .leading) {
                Text(p.headline).font(.title3.bold())
                if let fix = p.fix { Text(fix).foregroundStyle(.secondary) }
                if let detail = model.snapshot?.detail { Text(detail).font(.callout).foregroundStyle(.secondary).textSelection(.enabled) }
            }
            Spacer()
            Button("Probe now") { model.probeNow() }.disabled(!model.isOn)
            Button("Copy state as JSON") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(model.reportJSON(), forType: .string)
            }
        }
    }

    /// Every notice of every severity, with the full text the popover leaves out.
    @ViewBuilder
    private var alerts: some View {
        let notices = model.notices
        if !notices.isEmpty {
            GroupBox("Alerts") {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(notices) { notice in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(notice.title).font(.callout.bold())
                            Text(notice.body).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
                            let actions = notice.actions.filter { $0 != .dismiss }.map(\.title)
                            if !actions.isEmpty {
                                Text(actions.joined(separator: ", ")).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                .padding(4)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private var counters: some View {
        GroupBox("Counters") {
            if let s = model.snapshot {
                Grid(alignment: .leading, horizontalSpacing: 24, verticalSpacing: 4) {
                    section("Mac forwarder")
                    row("Listener", "\(s.forwarder.phase.rawValue) on \(s.forwarder.port.map { "127.0.0.1:\($0)" } ?? "none")")
                    row("Fast reject", s.forwarder.fastReject ? "on" : "off")
                    row("Sessions", "\(s.forwarder.activeSessions) active, \(s.forwarder.totalSessions) total")
                    row("Rejected at once", "\(s.forwarder.rejectedSessions)")
                    row("Dial failures", "\(s.forwarder.dialFailures)")
                    row("Up", "\(Format.bytes(s.forwarder.bytesUp)), \(Format.rate(s.forwarder.upBytesPerSecond))")
                    row("Down", "\(Format.bytes(s.forwarder.bytesDown)), \(Format.rate(s.forwarder.downBytesPerSecond))")
                    row("Mode", model.presentation.modeLine ?? model.mode.title)
                    GridRow {
                        Text("Egress IP").foregroundStyle(.secondary)
                        egressRow(canCheck: s.phone != nil)
                    }
                    if let error = s.forwarder.lastError { row("Last error", error) }
                    ForEach(model.presentation.notes, id: \.self) { row("Note", $0) }
                    lanRows(s)
                    helperRows
                    if let phone = s.phone { phoneRows(phone) }
                }
                .font(.callout)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(4)
            } else {
                Text("Greed is off.").foregroundStyle(.secondary).padding(4)
            }
        }
    }

    @ViewBuilder
    private func lanRows(_ s: LinkSnapshot) -> some View {
        section("Link and LAN")
        row("Carrying traffic", s.link.rawValue)
        if s.usbSilent { row("USB cable", "attached but not answering\(s.usbSilentDetail.map { ": \($0)" } ?? "")") }
        row("LAN fallback", s.lan.enabled ? "on" : "off")
        row("Paired", s.lan.paired ? "yes (instance \(s.lan.pairedInstanceID.map { String($0.prefix(8)) } ?? "?"))" : "no")
        row("Phone LAN access", s.lan.phoneLanAccess?.rawValue ?? "unknown")
        row("LAN candidates", s.lan.candidates.isEmpty ? "none" : s.lan.candidates.joined(separator: ", "))
        if let active = s.lan.activeCandidate { row("Active LAN address", active) }
        if let error = s.lan.lastError { row("LAN note", error) }
        row("Hotspot interfaces", s.lan.hotspotInterfaces.isEmpty ? "none seen" : s.lan.hotspotInterfaces.joined(separator: ", "))
        row("Bypassed Greed", "\(Format.bytes(s.lan.bypassedBytes)) in the last \(s.lan.bypassWindowMinutes) min")
        if s.phoneAtConnectionLimit { row("Phone connection limit", "reached") }
    }

    @ViewBuilder
    private func egressRow(canCheck: Bool) -> some View {
        HStack(spacing: 6) {
            switch model.egress {
            case .idle: Text("not checked").foregroundStyle(.secondary)
            case .running: ProgressView().controlSize(.small); Text("checking").foregroundStyle(.secondary)
            case .found(let ip): Text(ip).textSelection(.enabled)
            case .unavailable(let why): Text(why).foregroundStyle(.secondary).lineLimit(2)
            }
            if canCheck && model.egress != .running {
                Button("Check") { model.runSelftest() }.buttonStyle(.link)
            }
        }
    }

    @ViewBuilder
    private var helperRows: some View {
        section("Mode and helper")
        row("Helper", model.helperSetup.summary)
        row("Connected", model.client != nil ? "yes" : "no")
        if let state = model.helperState {
            row("Helper mode", state.mode.rawValue)
            if let interface = state.tunnelInterface { row("Tunnel interface", interface) }
            if let port = state.socksPort { row("Points at port", String(port)) }
            row("Journal", state.journal.present ? "present, \(state.journal.serviceCount) service(s)" : "none")
            if let v = state.verification { row("Tunnel checks", v.ok ? "all passed" : NoticeFactory.verificationText(v)) }
            if let record = state.lastRestore { row("Last restore", "\(record.at): \(NoticeFactory.reasonText(record.reason))") }
        }
        row("Kill switch", model.killSwitch ? "on" : "off")
    }

    @ViewBuilder
    private func phoneRows(_ phone: StatusResponse) -> some View {
        section("iPhone")
        row("Build", "\(phone.appVersion) (\(phone.gitSHA)), API \(phone.apiVersion)\(phone.isSimulator ? ", simulator" : "")")
        row("App state", "\(phone.appState.rawValue), up \(Format.duration(phone.uptimeSeconds))")
        row("Listener", "\(phone.listener.state.rawValue), \(phone.listener.bindStrategy.rawValue), \(phone.listener.restarts) restarts")
        row("Sessions", "\(phone.sessions.active) active, \(phone.sessions.total) total, \(phone.sessions.refused) refused")
        if phone.sessions.refused > 0 {
            if RefusalSummary.isReported(phone.sessions) {
                ForEach(RefusalSummary.lines(phone.sessions), id: \.text) { row("  Refused", $0.rendered) }
            } else {
                row("  Refused", RefusalSummary.notReportedNote)
            }
        }
        row("Traffic", "up \(Format.bytes(phone.bytesUp)), down \(Format.bytes(phone.bytesDown))")
        row("Egress policy", phone.egressPolicy.rawValue)
        row("Cellular", "\(phone.cellular.status.rawValue)\(phone.cellular.interfaceName.map { " on \($0)" } ?? "")\(phone.cellular.unsatisfiedReason.map { " (\($0))" } ?? "")")
        row("Suspensions", "\(phone.suspensionCount)\(phone.lastSuspensionGapSeconds.map { ", last gap \(Format.duration($0))" } ?? "")")
        row("Hotspot", phone.hotspotActive ? "active" : "off")
        row("LAN access", phone.lanAccess.rawValue)
        row("Lab mode", phone.labMode ? "on" : "off")
        row("Signing expiry", phone.signingExpiry ?? "unknown")
        if let date = phone.profileExpiry { row("  Profile expires", date) }
        if let date = phone.certificateExpiry { row("  Certificate expires", date) }
    }

    private func section(_ title: String) -> some View {
        GridRow { Text(title).font(.callout.bold()).gridCellColumns(2).padding(.top, 6) }
    }

    private func row(_ label: String, _ value: String) -> some View {
        GridRow {
            Text(label).foregroundStyle(.secondary)
            Text(value).textSelection(.enabled)
        }
    }

    private var recentProblems: some View {
        GroupBox("Recent problems") {
            if model.recentFailures.isEmpty {
                Text("None since Greed started.").foregroundStyle(.secondary).padding(4)
            } else {
                Grid(alignment: .topLeading, horizontalSpacing: 12, verticalSpacing: 6) {
                    ForEach(model.recentFailures.newestFirst) { entry in
                        GridRow {
                            Text(Format.clock(entry.at)).monospacedDigit().foregroundStyle(.secondary)
                            Text(entry.text).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
                .font(.callout)
                .padding(4)
            }
        }
    }

    private var probeHistory: some View {
        GroupBox("Probe history") {
            if model.history.isEmpty {
                Text("No probes.").foregroundStyle(.secondary).padding(4)
            } else {
                Table(model.history.reversed()) {
                    TableColumn("Time") { Text(Format.clock($0.at)).monospacedDigit() }.width(80)
                    TableColumn("State") { Text($0.state.rawValue) }.width(130)
                    TableColumn("Latency") { Text($0.milliseconds.map { String(format: "%.0f ms", $0) } ?? "-").monospacedDigit() }.width(80)
                    TableColumn("Detail") { Text($0.detail ?? "") }
                }
                .frame(height: 220)
            }
        }
    }

    private var selftest: some View {
        GroupBox("Phone self-test") {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Button("Run self-test") { model.runSelftest() }.disabled(model.snapshot?.phone == nil || model.egress == .running)
                    if model.egress == .running { ProgressView().controlSize(.small) }
                    if case .unavailable(let why) = model.egress { Text(why).foregroundStyle(.secondary) }
                }
                if let text = model.selftestText {
                    ScrollView {
                        Text(text).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(height: 160)
                }
            }
            .padding(4)
        }
    }
}
