import SwiftUI
import GreedPhoneKit
import GreedProtocol

struct MainView: View {
    @Environment(PhoneController.self) private var phone

    var body: some View {
        NavigationStack {
            List {
                Section { hero }
                    .listRowBackground(Color.clear)
                if !phone.warnings.isEmpty {
                    Section("Needs attention") {
                        ForEach(phone.warnings) { WarningRow(warning: $0) }
                    }
                }
                Section("Link") {
                    LabeledContent("Listener", value: listenerText)
                    LabeledContent("Cellular", value: cellularText)
                    if phone.isRunning {
                        LabeledContent("Uptime", value: Fmt.duration(phone.uptimeSeconds))
                    }
                }
                Section("Traffic") {
                    LabeledContent {
                        Text("\(Fmt.rate(phone.upBytesPerSecond))  (\(Fmt.bytes(phone.bytesUp)))").monospacedDigit()
                    } label: { Label("Up", systemImage: "arrow.up") }
                    LabeledContent {
                        Text("\(Fmt.rate(phone.downBytesPerSecond))  (\(Fmt.bytes(phone.bytesDown)))").monospacedDigit()
                    } label: { Label("Down", systemImage: "arrow.down") }
                    LabeledContent("Sessions", value: "\(phone.sessions.active) active, \(phone.sessions.total) total")
                    if phone.sessions.refused > 0 {
                        LabeledContent("Refused", value: "\(phone.sessions.refused)")
                        Text("Diagnostics shows why.").font(.footnote).foregroundStyle(.secondary)
                    }
                }
                Section {
                    KeepaliveRow(title: "Stay awake", icon: "sun.max", status: phone.keepalive.status.foregroundHold)
                    KeepaliveRow(title: "Silent audio", icon: "speaker.wave.1", status: phone.keepalive.status.silentAudio)
                    KeepaliveRow(title: "Location", icon: "location", status: phone.keepalive.status.location)
                } header: {
                    Text("Keep running in background")
                } footer: {
                    if phone.launch.smoke {
                        Text("Smoke mode: keep-alive layers are disabled.")
                    } else {
                        Text("Layers can be changed in the Lab tab.")
                    }
                }
                if phone.isRunning {
                    Section {
                        Button {
                            phone.keepalive.awake.showOverlay()
                        } label: {
                            Label("Dim screen", systemImage: "moon.fill")
                        }
                        .disabled(!canDim)
                    } footer: {
                        Text(canDim ? "Shows a black screen to save power while Greed keeps running. Tap to wake." : "Turn on Hold screen on, or Stay awake while charging, in the Lab tab to use the dim screen.")
                    }
                }
            }
            .navigationTitle("Greed")
            .navigationBarTitleDisplayMode(.inline)
        }
    }

    private var hero: some View {
        VStack(spacing: 12) {
            Image(systemName: phone.isRunning ? "antenna.radiowaves.left.and.right" : "antenna.radiowaves.left.and.right.slash")
                .font(.system(size: 44))
                .foregroundStyle(phone.isRunning ? Color.green : Color.secondary)
                .symbolEffect(.pulse, isActive: phone.isRunning)
                .accessibilityHidden(true)
            Text(headline).font(.title2.bold()).multilineTextAlignment(.center)
            if let error = phone.startError {
                Text(error).font(.footnote).foregroundStyle(.red).multilineTextAlignment(.center)
            }
            Button {
                if phone.isRunning || phone.isStarting { phone.stop() } else { phone.start() }
            } label: {
                Text(phone.isRunning || phone.isStarting ? "Stop" : "Start")
                    .font(.title3.weight(.semibold))
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .buttonBorderShape(.capsule)
            .controlSize(.extraLarge)
            .tint(phone.isRunning || phone.isStarting ? .red : .accentColor)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 8)
    }

    private var canDim: Bool {
        !phone.launch.smoke && (phone.lab.keepalive.foregroundHold || phone.lab.keepalive.stayAwakeWhileCharging)
    }

    private var headline: String {
        if phone.isStarting { return "Starting" }
        guard phone.isRunning else { return "Stopped" }
        switch phone.listener.state {
        case .ready:
            return phone.listener.port.map { "Serving on port \($0)" } ?? "Serving"
        case .failed: return "Listener failed"
        default: return "Starting listener"
        }
    }

    private var listenerText: String {
        var text = phone.listener.state.rawValue.capitalized
        if phone.listener.state == .ready { text += ", " + phone.listener.bindStrategy.title.lowercased() }
        if phone.listener.restarts > 0 { text += ", \(phone.listener.restarts) restart(s)" }
        return text
    }

    private var cellularText: String {
        if phone.isSimulator && phone.lab.egressPolicy == .systemDefault { return "Not used (simulator)" }
        switch phone.cellular.status {
        case .satisfied: return "Available" + (phone.cellular.interfaceName.map { " on \($0)" } ?? "")
        case .unsatisfied: return "Unavailable"
        case .requiresConnection: return "Needs connection"
        case .unknown: return phone.isRunning ? "Checking" : "Not checked"
        }
    }
}

private struct WarningRow: View {
    let warning: PhoneWarning

    var body: some View {
        Label {
            Text(warning.message).font(.subheadline)
        } icon: {
            Image(systemName: icon).foregroundStyle(color)
        }
        .accessibilityElement(children: .combine)
    }

    private var icon: String {
        switch warning.severity {
        case .info: "info.circle.fill"
        case .warning: "exclamationmark.triangle.fill"
        case .critical: "xmark.octagon.fill"
        }
    }

    private var color: Color {
        switch warning.severity {
        case .info: .blue
        case .warning: .orange
        case .critical: .red
        }
    }
}

private struct KeepaliveRow: View {
    let title: String
    let icon: String
    let status: KeepaliveLayerStatus

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            LabeledContent {
                Text(status.enabled ? status.phase.title : "Off")
                    .foregroundStyle(color)
            } label: {
                Label(title, systemImage: icon)
            }
            if status.enabled, let detail = status.detail {
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private var color: Color {
        guard status.enabled else { return .secondary }
        switch status.phase {
        case .running: return .green
        case .starting, .interrupted: return .orange
        case .failed, .unavailable: return .red
        case .off: return .secondary
        }
    }
}
