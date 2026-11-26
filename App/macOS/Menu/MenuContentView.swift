import AppKit
import GreedLink
import GreedProtocol
import SwiftUI

struct MenuContentView: View {
    let model: AppModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        let presentation = model.presentation
        let notices = model.notices
        VStack(alignment: .leading, spacing: 12) {
            header(presentation)
            if let consequence = presentation.consequence {
                Label(consequence, systemImage: "lock.fill")
                    .font(.callout)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ForEach(notices) { noticeView($0) }
            if !presentation.warnings.isEmpty { warnings(presentation.warnings) }
            ForEach(presentation.notes, id: \.self) { note in
                Text(note).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if let snapshot = model.snapshot {
                Divider()
                details(snapshot, presentation)
            }
            Divider()
            modes
            if model.mode.needsHelper || model.switchingTo != nil { failPolicy }
            Divider()
            helperSection
            Divider()
            settings
            Divider()
            actions
        }
        .padding(14)
        .frame(width: 360)
        .onAppear { model.menuOpened() }
    }

    /// Notice buttons that open the helper window do so here, where `openWindow` is available.
    private func run(_ action: NoticeAction, on notice: Notice) {
        model.perform(action, on: notice)
        switch action {
        case .installHelper, .updateHelper, .openHelperWindow: openHelperWindow()
        default: break
        }
    }

    private func openHelperWindow() {
        NSApp.activate()
        openWindow(id: "helper")
    }

    private func noticeView(_ notice: Notice) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Label(notice.title, systemImage: notice.severity == .info ? "info.circle" : "exclamationmark.octagon")
                .font(.callout.bold())
                .foregroundStyle(notice.severity == .error ? Color.red : notice.severity == .warning ? Color.orange : Color.secondary)
            Text(notice.body).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if !notice.actions.isEmpty {
                HStack(spacing: 10) {
                    ForEach(Array(notice.actions.enumerated()), id: \.offset) { _, action in
                        Button(action.title) { run(action, on: notice) }.buttonStyle(.link)
                    }
                }
            }
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 6))
        .accessibilityElement(children: .contain)
    }

    private func header(_ p: Presentation) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: p.glyph.symbolName)
                .font(.title2)
                .foregroundStyle(tint(p.glyph))
                .frame(width: 28)
                .accessibilityLabel("Status: \(p.glyph.accessibilityName)")
            VStack(alignment: .leading, spacing: 3) {
                Text(p.headline).font(.headline).fixedSize(horizontal: false, vertical: true)
                if let fix = p.fix {
                    Text(fix).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 8)
            Toggle("Greed", isOn: Binding(get: { model.isOn }, set: { $0 ? model.turnOn() : model.turnOff() }))
                .toggleStyle(.switch)
                .labelsHidden()
                .accessibilityLabel("Turn Greed on")
        }
    }

    private func warnings(_ lines: [String]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(lines, id: \.self) { line in
                Label(line, systemImage: "exclamationmark.triangle")
                    .font(.callout)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func details(_ s: LinkSnapshot, _ p: Presentation) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if s.devices.count > 1 || (s.devices.count == 1 && model.preferredUDID != nil) { devicePicker(s) }
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 4) {
                if let line = p.modeLine {
                    GridRow {
                        Text("Mode").foregroundStyle(.secondary)
                        Text(line).fixedSize(horizontal: false, vertical: true)
                    }
                }
                GridRow {
                    Text("Link").foregroundStyle(.secondary)
                    Text(linkLine(s))
                }
                if model.lanFallback || s.lan.bypassedBytes > 0 || !s.lan.hotspotInterfaces.isEmpty {
                    GridRow {
                        Text("Bypassed").foregroundStyle(.secondary)
                        Text(bypassLine(s.lan)).monospacedDigit()
                    }
                }
                GridRow {
                    Text("Up").foregroundStyle(.secondary)
                    Text("\(Format.rate(s.forwarder.upBytesPerSecond))  (\(Format.bytes(s.forwarder.bytesUp)))").monospacedDigit()
                }
                GridRow {
                    Text("Down").foregroundStyle(.secondary)
                    Text("\(Format.rate(s.forwarder.downBytesPerSecond))  (\(Format.bytes(s.forwarder.bytesDown)))").monospacedDigit()
                }
                GridRow {
                    Text("Sessions").foregroundStyle(.secondary)
                    Text("\(s.forwarder.activeSessions) active, \(s.forwarder.totalSessions) total").monospacedDigit()
                }
                if let phone = s.phone {
                    GridRow {
                        Text("iPhone").foregroundStyle(.secondary)
                        Text(phoneLine(phone))
                    }
                }
                GridRow {
                    Text("Egress IP").foregroundStyle(.secondary)
                    egressRow(canCheck: s.phone != nil)
                }
            }
            .font(.callout)
        }
    }

    private func linkLine(_ s: LinkSnapshot) -> String {
        switch s.link {
        case .usb: return "USB cable"
        case .lan: return "LAN: \(s.lan.activeCandidate ?? "phone")"
        case .none:
            if s.lan.enabled { return s.lan.paired ? "none (LAN fallback ready)" : "none (not paired for LAN yet)" }
            return "none"
        }
    }

    private func bypassLine(_ lan: LanStatus) -> String {
        let amount = Format.bytes(lan.bypassedBytes)
        let scope = lan.hotspotInterfaces.isEmpty ? "no hotspot interface seen" : "on \(lan.hotspotInterfaces.joined(separator: ", "))"
        return "\(amount) in \(lan.bypassWindowMinutes) min, \(scope)"
    }

    private func phoneLine(_ phone: StatusResponse) -> String {
        var parts = ["up \(Format.duration(phone.uptimeSeconds))"]
        parts.append(phone.suspensionCount == 0 ? "no suspensions" : "\(phone.suspensionCount) suspensions")
        if let gap = phone.lastSuspensionGapSeconds, phone.suspensionCount > 0 { parts.append("longest gap \(Format.duration(gap))") }
        return parts.joined(separator: ", ")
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

    private func devicePicker(_ s: LinkSnapshot) -> some View {
        Picker("Device", selection: Binding(get: { model.preferredUDID ?? "" }, set: { model.selectDevice(udid: $0.isEmpty ? nil : $0) })) {
            Text("Automatic").tag("")
            ForEach(s.devices, id: \.udid) { device in
                Text("iPhone ending \(Format.shortUDID(device.udid))").tag(device.udid)
            }
        }
        .font(.callout)
    }

    private var modes: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Mode").font(.caption).foregroundStyle(.secondary)
            ForEach(Mode.allCases, id: \.self) { modeRow($0) }
        }
    }

    private func modeRow(_ target: Mode) -> some View {
        let availability = model.availability(of: target)
        let selected = model.mode == target
        let switching = model.switchingTo == target
        return VStack(alignment: .leading, spacing: 2) {
            Button { model.select(target) } label: {
                HStack(spacing: 6) {
                    Image(systemName: selected ? "largecircle.fill.circle" : "circle")
                    Text(target.title)
                    Spacer()
                    if switching { ProgressView().controlSize(.small) }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!availability.isAvailable || selected || (model.switchingTo != nil && target.needsHelper))
            .foregroundStyle(availability.isAvailable ? Color.primary : Color.secondary)
            .accessibilityValue(selected ? "selected" : availability.reason ?? "")
            if let reason = availability.reason {
                Text(reason).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true).padding(.leading, 22)
                if let action = availability.action { suggested(action).padding(.leading, 22) }
            }
        }
    }

    @ViewBuilder
    private func suggested(_ action: SuggestedAction) -> some View {
        switch action {
        case .installHelper, .repairHelper:
            Button("Install helper…") { model.prepareHelperPlan(.install); openHelperWindow() }.buttonStyle(.link).font(.caption)
        case .updateHelper:
            Button("Update helper…") { model.prepareHelperPlan(.update); openHelperWindow() }.buttonStyle(.link).font(.caption)
        case .switchTo(let other):
            Button("Switch to \(other.title)") { model.select(other) }.buttonStyle(.link).font(.caption)
        }
    }

    private var failPolicy: some View {
        DisclosureGroup("If something goes wrong") {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(FailPolicyText.lines(for: model.switchingTo ?? model.mode), id: \.self) { line in
                    Text(line).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                Text(FailPolicyText.killSwitchNote).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            .padding(.top, 4)
        }
        .font(.callout)
    }

    private var helperSection: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Helper").font(.caption).foregroundStyle(.secondary)
            Text(model.helperSetup.summary).font(.callout).fixedSize(horizontal: false, vertical: true)
            if model.canChangeHelper {
                HStack(spacing: 12) {
                    switch model.helperSetup {
                    case .notInstalled:
                        Button("Install helper…") { model.prepareHelperPlan(.install); openHelperWindow() }
                    case .outdated:
                        Button("Update helper…") { model.prepareHelperPlan(.update); openHelperWindow() }
                        Button("Uninstall helper…") { model.prepareHelperPlan(.uninstall); openHelperWindow() }
                    case .installed:
                        Button("Uninstall helper…") { model.prepareHelperPlan(.uninstall); openHelperWindow() }
                    case .orphaned:
                        Button("Repair…") { model.prepareHelperPlan(.install); openHelperWindow() }
                        Button("Uninstall helper…") { model.prepareHelperPlan(.uninstall); openHelperWindow() }
                    case .devOverride:
                        EmptyView()
                    }
                }
                .buttonStyle(.link)
                .font(.callout)
            }
        }
    }

    private var settings: some View {
        VStack(alignment: .leading, spacing: 4) {
            Toggle("Kill switch", isOn: Binding(get: { model.killSwitch }, set: { model.killSwitch = $0 }))
            Text(model.killSwitch
                ? "While System proxy or Full tunnel is on and the iPhone is unavailable, traffic stops instead of using your normal network."
                : "If the iPhone is unavailable for \(Int(KillSwitchPolicy.graceSeconds)) seconds, Greed switches the mode off and your normal network is used.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Toggle("LAN fallback", isOn: Binding(get: { model.lanFallback }, set: { model.lanFallback = $0 }))
            Text("Use the iPhone over Wi-Fi when the cable is out. Pairs automatically while it is attached over USB.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if model.lanFallback, model.snapshot?.lan.paired == true {
                Button("Forget pairing") { model.forgetPairing() }.buttonStyle(.link).font(.caption)
            }
        }
        .toggleStyle(.switch)
        .controlSize(.small)
        .font(.callout)
    }

    private var actions: some View {
        VStack(alignment: .leading, spacing: 2) {
            if ChromeLauncher.installedURL() != nil {
                MenuRow("Open Chrome through Greed", systemImage: "globe", enabled: model.boundPort != nil) { model.openChrome() }
            }
            MenuRow("Copy proxy env", systemImage: "doc.on.clipboard", enabled: model.boundPort != nil) { model.copyProxyEnvironment() }
            MenuRow("Diagnostics", systemImage: "stethoscope") {
                NSApp.activate()
                openWindow(id: "diagnostics")
            }
            if let error = model.chromeError {
                Text(error).font(.caption).foregroundStyle(.red).padding(.horizontal, 6)
            }
            MenuRow("Quit Greed", systemImage: "power") { model.quit() }
        }
    }

    private func tint(_ glyph: Glyph) -> Color {
        switch glyph {
        case .off: .secondary
        case .connecting: .yellow
        case .ready: .green
        case .problem: .orange
        }
    }
}

struct MenuRow: View {
    let title: String
    let systemImage: String
    let enabled: Bool
    let action: () -> Void
    @State private var hovering = false

    init(_ title: String, systemImage: String, enabled: Bool = true, action: @escaping () -> Void) {
        self.title = title
        self.systemImage = systemImage
        self.enabled = enabled
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            Label(title, systemImage: systemImage)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 6)
                .padding(.vertical, 4)
                .contentShape(Rectangle())
                .background(hovering && enabled ? Color.primary.opacity(0.1) : .clear, in: .rect(cornerRadius: 5))
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .onHover { hovering = $0 }
    }
}
