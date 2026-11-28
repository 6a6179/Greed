import SwiftUI
import GreedPhoneKit
import GreedProtocol

struct SecurityView: View {
    @Environment(PhoneController.self) private var phone
    @State private var confirmWildcard = false
    @State private var confirmGuardOff = false
    @State private var confirmWipe = false

    var body: some View {
        // Each confirmation hangs on the row that asks for it, so the system anchors it there.
        Form {
            Toggle("Hotspot access", isOn: lanBinding)
            Picker("Listen on", selection: bindBinding) {
                ForEach(BindStrategy.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .confirmationDialog("Listen on all interfaces?", isPresented: $confirmWildcard, titleVisibility: .visible) {
                Button("Listen on all", role: .destructive) { phone.updateSecurity { $0.bindStrategy = .wildcard } }
            } message: {
                Text("Includes cellular. Widens exposure.")
            }
            Toggle("Block local targets", isOn: guardBinding)
                .confirmationDialog("Allow local targets?", isPresented: $confirmGuardOff, titleVisibility: .visible) {
                    Button("Turn blocking off", role: .destructive) { phone.updateSecurity { $0.targetGuardEnabled = false } }
                } message: {
                    Text("Clients could reach this phone and your LAN.")
                }
            LabeledContent("Instance", value: String(phone.instanceID.prefix(8)))
            Button("Wipe data", role: .destructive) { confirmWipe = true }
                .confirmationDialog("Wipe all Greed data?", isPresented: $confirmWipe, titleVisibility: .visible) {
                    Button("Wipe", role: .destructive) { phone.wipeData() }
                } message: {
                    Text("Deletes settings and logs. Cannot be undone.")
                }
        }
        .navigationTitle("Security")
        .navigationBarTitleDisplayMode(.inline)
    }

    private var lanBinding: Binding<Bool> {
        Binding(get: { phone.security.lanAccess == .on }, set: { on in phone.updateSecurity { $0.lanAccess = on ? .on : .off } })
    }

    private var bindBinding: Binding<BindStrategy> {
        Binding(get: { phone.security.bindStrategy }, set: { new in
            if new == .wildcard { confirmWildcard = true } else { phone.updateSecurity { $0.bindStrategy = new } }
        })
    }

    private var guardBinding: Binding<Bool> {
        Binding(get: { phone.security.targetGuardEnabled }, set: { on in
            if on { phone.updateSecurity { $0.targetGuardEnabled = true } } else { confirmGuardOff = true }
        })
    }
}
