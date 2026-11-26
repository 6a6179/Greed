import SwiftUI
import GreedPhoneKit

struct RootView: View {
    @Environment(PhoneController.self) private var phone

    var body: some View {
        ZStack {
            MainView()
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
