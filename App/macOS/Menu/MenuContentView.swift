import AppKit
import GreedLink
import GreedProtocol
import SwiftUI

struct MenuContentView: View {
    let model: AppModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        let presentation = model.presentation
        VStack(alignment: .leading, spacing: 12) {
            header(presentation)
            if !presentation.warnings.isEmpty { warnings(presentation.warnings) }
            if let snapshot = model.snapshot {
                Divider()
                details(snapshot)
            }
            Divider()
            modes
            Divider()
            actions
        }
        .padding(14)
        .frame(width: 330)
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

    private func details(_ s: LinkSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if s.devices.count > 1 || (s.devices.count == 1 && model.preferredUDID != nil) { devicePicker(s) }
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 4) {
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
        VStack(alignment: .leading, spacing: 4) {
            Text("Mode").font(.caption).foregroundStyle(.secondary)
            Label("SOCKS proxy on 127.0.0.1:\(String(model.boundPort ?? Wire.macForwarderPort))", systemImage: "checkmark.circle")
                .font(.callout)
            disabledMode("System proxy")
            disabledMode("Full tunnel")
        }
    }

    private func disabledMode(_ name: String) -> some View {
        HStack {
            Text(name)
            Spacer()
            Text("coming in the next build").font(.caption)
        }
        .font(.callout)
        .foregroundStyle(.tertiary)
        .accessibilityElement(children: .combine)
        .accessibilityHint("Not available yet")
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
