import SwiftUI
import GreedPhoneKit

struct RootView: View {
    @Environment(PhoneController.self) private var phone

    var body: some View {
        ZStack {
            TabView {
                Tab("Proxy", systemImage: "antenna.radiowaves.left.and.right") { MainView() }
                Tab("Diagnostics", systemImage: "stethoscope") { DiagnosticsView() }
                Tab("Lab", systemImage: "flask") { LabView() }
                Tab("Security", systemImage: "lock.shield") { SecurityView() }
            }
            if phone.keepalive.awake.isOverlayVisible {
                DimOverlay()
                    .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.25), value: phone.keepalive.awake.isOverlayVisible)
        .statusBarHidden(phone.keepalive.awake.isOverlayVisible)
        .persistentSystemOverlays(phone.keepalive.awake.isOverlayVisible ? .hidden : .automatic)
    }
}
