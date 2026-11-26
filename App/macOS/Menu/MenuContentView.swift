import AppKit
import GreedLink
import GreedProtocol
import SwiftUI

struct MenuContentView: View {
    let model: AppModel
    @Environment(\.openWindow) private var openWindow

    private static let modeButtons: [Mode] = [.direct, .systemProxy, .fullTunnel]

    var body: some View {
        let presentation = model.presentation
        let notices = model.notices
        let alerts = PopoverAlerts.make(presentation: presentation, notices: notices, advice: model.modeAdvice)
        VStack(alignment: .leading, spacing: 10) {
            header(presentation)
            if let alert = alerts.first { alertRow(alert, notices: notices) }
            modeBar
            if model.isOn, let snapshot = model.snapshot, presentation.glyph == .ready { rateLine(snapshot) }
            if !model.killSwitch, model.mode.needsHelper || model.switchingTo != nil {
                Label("Kill switch off", systemImage: "lock.open").font(.caption).foregroundStyle(.orange)
            }
            if let snapshot = model.snapshot, snapshot.needsDeviceChoice || snapshot.chosenDeviceMissing { deviceChooser(snapshot) }
            if let error = model.chromeError {
                Text(error).font(.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            footer(moreCount: alerts.count - 1)
        }
        .padding(12)
        .frame(width: 280)
        .onAppear { model.menuOpened() }
    }

    // MARK: Header

    private func header(_ p: Presentation) -> some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: p.glyph.symbolName)
                .font(.title2)
                .foregroundStyle(tint(p.glyph))
                .frame(width: 28)
                .accessibilityLabel("Status: \(p.glyph.accessibilityName)")
            VStack(alignment: .leading, spacing: 2) {
                Text(p.headline).font(.headline).lineLimit(1)
                if let fix = p.fix {
                    Text(fix).font(.callout).foregroundStyle(.secondary).lineLimit(2).fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 8)
            Toggle("Greed", isOn: Binding(get: { model.isOn }, set: { $0 ? model.turnOn() : model.turnOff() }))
                .toggleStyle(.switch)
                .labelsHidden()
                .accessibilityLabel("Turn Greed on")
        }
    }

    // MARK: The one alert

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

    private func openDiagnostics() {
        NSApp.activate()
        openWindow(id: "diagnostics")
    }

    private func alertRow(_ alert: PopoverAlert, notices: [Notice]) -> some View {
        let notice = alert.noticeID.flatMap { id in notices.first { $0.id == id } }
        let color: Color = alert.severity == .error ? .red : .orange
        let icon = alert.id == "consequence" ? "lock.fill" : alert.severity == .error ? "exclamationmark.octagon.fill" : "exclamationmark.triangle.fill"
        return HStack(spacing: 6) {
            Image(systemName: icon).foregroundStyle(color)
            Text(alert.text).lineLimit(1).truncationMode(.tail).foregroundStyle(color).help(alert.text)
            Spacer(minLength: 4)
            if let notice, let action = alert.action {
                Button(action.title) { run(action, on: notice) }.buttonStyle(.link).fixedSize()
            } else if let suggested = alert.suggested {
                Button(suggestedTitle(suggested)) { runSuggested(suggested) }.buttonStyle(.link).fixedSize()
            }
            if alert.dismissible, let notice {
                Button { model.perform(.dismiss, on: notice) } label: { Image(systemName: "xmark") }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("Dismiss")
            }
        }
        .font(.callout)
        .accessibilityElement(children: .contain)
    }

    private func suggestedTitle(_ action: SuggestedAction) -> String {
        switch action {
        case .installHelper: "Install…"
        case .repairHelper: "Repair…"
        case .updateHelper: "Update…"
        case .switchTo(let other): "Use \(other.shortTitle)"
        }
    }

    private func runSuggested(_ action: SuggestedAction) {
        switch action {
        case .installHelper, .repairHelper:
            model.prepareHelperPlan(.install)
            openHelperWindow()
        case .updateHelper:
            model.prepareHelperPlan(.update)
            openHelperWindow()
        case .switchTo(let other):
            model.select(other)
        }
    }

    // MARK: Mode bar

    private var modeBar: some View {
        HStack(spacing: 6) {
            ForEach(Self.modeButtons, id: \.self) { modeButton($0) }
        }
    }

    private func modeButton(_ target: Mode) -> some View {
        let availability = model.availability(of: target)
        let selected = model.mode == target
        let switching = model.switchingTo == target
        // Selected stays enabled (so it is not dimmed) and does nothing; the rest follow the old disabled rule.
        let blocked = !availability.isAvailable || (model.switchingTo != nil && target.needsHelper)
        return Button {
            if !selected { model.select(target) }
        } label: {
            ZStack {
                if switching { ProgressView().controlSize(.small) } else { Text(target.shortTitle) }
            }
            .font(.callout.weight(selected ? .semibold : .regular))
            .frame(maxWidth: .infinity, minHeight: 24)
            .foregroundStyle(selected ? Color.white : Color.primary)
            .background(selected ? Color.accentColor : Color.primary.opacity(0.08), in: .capsule)
            .contentShape(.capsule)
        }
        .buttonStyle(.plain)
        .disabled(blocked && !selected)
        .opacity(blocked && !selected ? 0.5 : 1)
        .accessibilityLabel(Self.fullName(target))
        .accessibilityValue(selected ? "selected" : availability.reason ?? "")
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityHint(isPhoneReason(availability) ? "Needs the iPhone ready, or the Mac loses its network." : "")
    }

    private static func fullName(_ mode: Mode) -> String {
        mode == .direct ? "Direct, SOCKS proxy" : mode.title
    }

    /// Unavailable because the phone cannot carry traffic, as opposed to a helper or Mac-network reason.
    private func isPhoneReason(_ availability: Availability) -> Bool {
        guard model.isOn, case .unavailable(let reason, _) = availability,
              case .notServing(let headline, _) = ModeRules.readiness(of: model.snapshot) else { return false }
        return reason.hasPrefix(headline)
    }

    // MARK: Rate, device, footer

    private func rateLine(_ s: LinkSnapshot) -> some View {
        let down = Format.rate(s.forwarder.downBytesPerSecond)
        let up = Format.rate(s.forwarder.upBytesPerSecond)
        return Text("↓ \(down)   ↑ \(up)")
            .font(.callout)
            .monospacedDigit()
            .foregroundStyle(.secondary)
            .accessibilityLabel("Download \(down), upload \(up)")
    }

    private func deviceChooser(_ s: LinkSnapshot) -> some View {
        Menu("Choose…") {
            Button("Automatic") { model.selectDevice(udid: nil) }
            ForEach(s.devices, id: \.udid) { device in
                Button("iPhone ending \(Format.shortUDID(device.udid))") { model.selectDevice(udid: device.udid) }
            }
        }
        .font(.callout)
    }

    private func footer(moreCount: Int) -> some View {
        HStack {
            if ChromeLauncher.installedURL() != nil {
                Button { model.openChrome() } label: { Image(systemName: "globe") }
                    .buttonStyle(.plain)
                    .disabled(model.boundPort == nil)
                    .help("Open Chrome through Greed")
                    .accessibilityLabel("Open Chrome through Greed")
            }
            Spacer()
            moreMenu(moreCount: moreCount)
        }
    }

    private func moreMenu(moreCount: Int) -> some View {
        Menu {
            Button("Copy proxy env") { model.copyProxyEnvironment() }.disabled(model.boundPort == nil)
            if moreCount > 0 { Button("More alerts (\(moreCount))") { openDiagnostics() } }
            if let snapshot = model.snapshot, snapshot.devices.count > 1 || model.preferredUDID != nil {
                Menu("iPhone") {
                    Picker("iPhone", selection: Binding(get: { model.preferredUDID ?? "" }, set: { model.selectDevice(udid: $0.isEmpty ? nil : $0) })) {
                        Text("Automatic").tag("")
                        ForEach(snapshot.devices, id: \.udid) { device in
                            Text("iPhone ending \(Format.shortUDID(device.udid))").tag(device.udid)
                        }
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()
                }
            }
            Divider()
            Toggle("Kill switch", isOn: Binding(get: { model.killSwitch }, set: { model.killSwitch = $0 }))
                .help(model.killSwitch
                    ? "While System proxy or Full tunnel is on and the iPhone is unavailable, traffic stops instead of using your normal network."
                    : "If the iPhone is unavailable for \(Int(KillSwitchPolicy.graceSeconds)) seconds, Greed switches the mode off and your normal network is used.")
            Toggle("LAN fallback", isOn: Binding(get: { model.lanFallback }, set: { model.lanFallback = $0 }))
                .help("Uses the iPhone over Wi-Fi when the cable is out.")
            if model.lanFallback, model.snapshot?.lan.paired == true {
                Button("Forget pairing") { model.forgetPairing() }
            }
            Divider()
            Button(model.helperMatchesBundle ? "Helper…" : "Update helper…") { openHelperWindow() }
            Button("Diagnostics") { openDiagnostics() }
            Divider()
            Button("Quit") { model.quit() }
                .keyboardShortcut("q")
                .accessibilityLabel("Quit Greed")
        } label: {
            Image(systemName: "ellipsis.circle")
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityLabel("More")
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
