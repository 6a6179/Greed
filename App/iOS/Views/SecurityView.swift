import SwiftUI
import GreedPhoneKit
import GreedProtocol

struct SecurityView: View {
    @Environment(PhoneController.self) private var phone
    @State private var confirmOpenLan = false
    @State private var confirmWildcard = false
    @State private var confirmGuardOff = false
    @State private var confirmRotate = false
    @State private var confirmWipe = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("LAN access", selection: lanBinding) {
                        ForEach(LanAccess.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    if phone.isRunning, phone.security.lanAccess == .open, let left = phone.openLanSecondsRemaining {
                        LabeledContent("Switches off in", value: Fmt.clock(left)).monospacedDigit()
                    }
                } header: {
                    Text("Who can connect")
                } footer: {
                    Text("Off: only your Mac over USB. With token: other devices on your network must prove they hold the pairing token. Open: any device on your private network can use your data plan, and it switches itself off after an hour.")
                }

                Section {
                    Picker("Listen on", selection: bindBinding) {
                        ForEach(BindStrategy.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    Toggle("Block private and local targets", isOn: guardBinding)
                } header: {
                    Text("Network")
                } footer: {
                    Text("Blocking stops the proxy from being used to reach addresses inside this phone or your home network. Changes apply to the running proxy straight away.")
                }

                Section {
                    LabeledContent("Instance", value: String(phone.instanceID.prefix(8)))
                    Button("Rotate pairing token") { confirmRotate = true }
                } header: {
                    Text("Pairing")
                } footer: {
                    Text("Rotating invalidates the token other devices were using for LAN access. Your Mac over USB is not affected.")
                }

                Section {
                    Button("Wipe all Greed data", role: .destructive) { confirmWipe = true }
                } footer: {
                    Text("Stops the proxy, deletes the pairing token, settings and logs, and restores defaults.")
                }
            }
            .navigationTitle("Security")
            .confirmationDialog("Open LAN access?", isPresented: $confirmOpenLan, titleVisibility: .visible) {
                Button("Allow for 1 hour", role: .destructive) { phone.updateSecurity { $0.lanAccess = .open } }
            } message: {
                Text("Any device on a private network that can reach this phone will be able to browse through your cellular plan, with no password.")
            }
            .confirmationDialog("Listen on all interfaces?", isPresented: $confirmWildcard, titleVisibility: .visible) {
                Button("Listen on all interfaces", role: .destructive) { phone.updateSecurity { $0.bindStrategy = .wildcard } }
            } message: {
                Text("Includes the cellular interface. Other checks still refuse public addresses, but it widens what can reach the listener.")
            }
            .confirmationDialog("Allow private and local targets?", isPresented: $confirmGuardOff, titleVisibility: .visible) {
                Button("Turn blocking off", role: .destructive) { phone.updateSecurity { $0.targetGuardEnabled = false } }
            } message: {
                Text("Clients could then reach services on this phone and on networks it is connected to.")
            }
            .confirmationDialog("Rotate pairing token?", isPresented: $confirmRotate, titleVisibility: .visible) {
                Button("Rotate token", role: .destructive) { phone.rotateToken() }
            }
            .confirmationDialog("Wipe all Greed data?", isPresented: $confirmWipe, titleVisibility: .visible) {
                Button("Wipe data", role: .destructive) { phone.wipeData() }
            } message: {
                Text("This cannot be undone.")
            }
        }
    }

    private var lanBinding: Binding<LanAccess> {
        Binding(get: { phone.security.lanAccess }, set: { new in
            if new == .open { confirmOpenLan = true } else { phone.updateSecurity { $0.lanAccess = new } }
        })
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
