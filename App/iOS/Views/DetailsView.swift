import SwiftUI
import GreedPhoneKit
import GreedProtocol

struct DetailsView: View {
    @Environment(PhoneController.self) private var phone
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section {
                    if phone.isRunning, let port = phone.listener.port {
                        LabeledContent("Port", value: "\(port)")
                    }
                    LabeledContent("Cellular", value: cellularText)
                    if phone.isRunning {
                        LabeledContent("Uptime", value: Fmt.duration(phone.uptimeSeconds))
                        LabeledContent("Traffic", value: "↑ \(Fmt.rate(phone.upBytesPerSecond))  ↓ \(Fmt.rate(phone.downBytesPerSecond))")
                            .monospacedDigit()
                    }
                    LabeledContent("Sessions", value: sessionsText)
                    LabeledContent("Keep-alive", value: keepaliveText)
                    if phone.isRunning {
                        Button {
                            phone.keepalive.awake.showOverlay()
                            dismiss()
                        } label: {
                            HStack {
                                Label("Dim screen", systemImage: "moon.fill")
                                if !canDim {
                                    Spacer()
                                    Text("Needs Hold screen on").font(.footnote).foregroundStyle(.secondary)
                                }
                            }
                        }
                        .disabled(!canDim)
                    }
                }

                if !phone.warnings.isEmpty {
                    Section {
                        ForEach(phone.warnings) { WarningRow(warning: $0) }
                    }
                }

                Section {
                    NavigationLink { SecurityView() } label: { Label("Security", systemImage: "lock.shield") }
                    NavigationLink { LabView() } label: { Label("Lab", systemImage: "flask") }
                    NavigationLink { DiagnosticsView() } label: { Label("Diagnostics", systemImage: "stethoscope") }
                }
            }
            .navigationTitle("Details")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) { Button("Done") { dismiss() } }
            }
        }
    }

    private var canDim: Bool {
        !phone.launch.smoke && (phone.lab.keepalive.foregroundHold || phone.lab.keepalive.stayAwakeWhileCharging)
    }

    private var sessionsText: String {
        var text = "\(phone.sessions.active) active"
        if phone.sessions.refused > 0 { text += ", \(phone.sessions.refused) refused" }
        return text
    }

    private var cellularText: String {
        if phone.isSimulator && phone.lab.egressPolicy == .systemDefault { return "Skipped" }
        switch phone.cellular.status {
        case .satisfied: return "OK"
        case .unsatisfied: return "None"
        case .requiresConnection: return "Waiting"
        case .unknown: return phone.isRunning ? "Checking" : "Off"
        }
    }

    private var keepaliveText: String {
        if phone.launch.smoke { return "Off" }
        let layers: [(String, KeepaliveLayerStatus)] = [
            ("Awake", phone.keepalive.status.foregroundHold),
            ("Audio", phone.keepalive.status.silentAudio),
            ("Location", phone.keepalive.status.location),
        ].filter { $0.1.enabled }
        if layers.isEmpty { return "Off" }
        if layers.allSatisfy({ $0.1.phase == .running }) { return "OK" }
        func rank(_ p: KeepaliveLayerPhase) -> Int {
            switch p {
            case .failed: 5
            case .unavailable: 4
            case .interrupted: 3
            case .starting: 2
            case .off: 1
            case .running: 0
            }
        }
        let worst = layers.reduce(layers[0]) { rank($1.1.phase) > rank($0.1.phase) ? $1 : $0 }
        return "\(worst.0) \(worst.1.phase.title.lowercased())"
    }
}
