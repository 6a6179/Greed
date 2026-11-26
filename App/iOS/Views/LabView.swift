import SwiftUI
import GreedPhoneKit
import GreedProtocol

struct LabView: View {
    @Environment(PhoneController.self) private var phone

    var body: some View {
        Form {
            Toggle("Lab mode", isOn: Binding(get: { phone.labMode }, set: { phone.setLabMode($0) }))
                .accessibilityHint("Lets the Mac change these settings over USB. Resets when Greed launches. Security settings are never remote.")
            Picker("Egress", selection: lab(\.egressPolicy)) {
                ForEach(EgressPolicy.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            Toggle("Verify cellular", isOn: lab(\.verifyCellularOnReady))
            Picker("IPv4 literals", selection: lab(\.ipv4LiteralStrategy)) {
                ForEach(IPv4LiteralStrategy.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            layerToggle("Hold screen on", icon: "sun.max", isOn: lab(\.keepalive.foregroundHold), status: nil)
            layerToggle("Awake while charging", icon: "bolt.fill", isOn: lab(\.keepalive.stayAwakeWhileCharging), status: phone.keepalive.status.foregroundHold)
            layerToggle("Silent audio", icon: "speaker.wave.1", isOn: lab(\.keepalive.silentAudio), status: phone.keepalive.status.silentAudio)
            if phone.lab.keepalive.silentAudio {
                Picker("Audio signal", selection: lab(\.keepalive.audioVariant)) {
                    ForEach(AudioVariant.allCases, id: \.self) { Text($0.title).tag($0) }
                }
            }
            layerToggle("Location", icon: "location", isOn: lab(\.keepalive.location), status: phone.keepalive.status.location)
        }
        .navigationTitle("Lab")
        .navigationBarTitleDisplayMode(.inline)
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
            if let status, status.enabled, phone.isRunning,
               [.failed, .unavailable, .interrupted].contains(status.phase) {
                Text(status.detail ?? status.phase.title)
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}
