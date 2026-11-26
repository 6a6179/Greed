import SwiftUI
import GreedPhoneKit
import GreedProtocol

struct LabView: View {
    @Environment(PhoneController.self) private var phone

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Toggle("Lab mode", isOn: Binding(get: { phone.labMode }, set: { phone.setLabMode($0) }))
                } footer: {
                    Text("While on, the Mac can change these settings over USB. It resets to off every time Greed launches. Security settings can never be changed remotely.")
                }

                Section {
                    Picker("Egress", selection: lab(\.egressPolicy)) {
                        ForEach(EgressPolicy.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    Toggle("Verify cellular when connected", isOn: lab(\.verifyCellularOnReady))
                    Picker("IPv4 literals", selection: lab(\.ipv4LiteralStrategy)) {
                        ForEach(IPv4LiteralStrategy.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                } header: {
                    Text("Outbound path")
                } footer: {
                    if phone.lab.egressPolicy != .cellularRequired && !phone.isSimulator {
                        Text("Traffic may leave over Wi-Fi or another interface instead of cellular. Use Cellular only unless you are testing.")
                            .foregroundStyle(.orange)
                    } else {
                        Text("IPv4 literals decide how a numeric address like 1.2.3.4 is reached on an IPv6-only carrier network.")
                    }
                }

                Section {
                    layerToggle("Hold screen on while in app", icon: "sun.max", isOn: lab(\.keepalive.foregroundHold), status: nil)
                    layerToggle("Stay awake while charging", icon: "bolt.fill", isOn: lab(\.keepalive.stayAwakeWhileCharging), status: phone.keepalive.status.foregroundHold)
                    layerToggle("Silent audio", icon: "speaker.wave.1", isOn: lab(\.keepalive.silentAudio), status: phone.keepalive.status.silentAudio)
                    if phone.lab.keepalive.silentAudio {
                        Picker("Audio signal", selection: lab(\.keepalive.audioVariant)) {
                            ForEach(AudioVariant.allCases, id: \.self) { Text($0.title).tag($0) }
                        }
                    }
                    layerToggle("Location", icon: "location", isOn: lab(\.keepalive.location), status: phone.keepalive.status.location)
                } header: {
                    Text("Keep-alive layers")
                } footer: {
                    Text("Each layer is a different way to keep iOS from suspending Greed in the background. Layers whose background mode the signing service removed show as unavailable.")
                }
            }
            .navigationTitle("Lab")
        }
    }

    private func lab<V: Equatable>(_ keyPath: WritableKeyPath<LabConfig, V>) -> Binding<V> {
        Binding(
            get: { phone.lab[keyPath: keyPath] },
            set: { new in phone.updateLab { $0[keyPath: keyPath] = new } }
        )
    }

    private func layerToggle(_ title: String, icon: String, isOn: Binding<Bool>, status: KeepaliveLayerStatus?) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Toggle(isOn: isOn) { Label(title, systemImage: icon) }
            if let status, status.enabled, phone.isRunning {
                Text(status.detail.map { "\(status.phase.title): \($0)" } ?? status.phase.title)
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}
