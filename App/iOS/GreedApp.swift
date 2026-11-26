import SwiftUI
import GreedPhoneKit
import GreedProtocol

@main
struct GreedApp: App {
    @State private var phone = PhoneController()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(phone)
                .preferredColorScheme(.dark)
                .task { phone.launchApp() }
                .onChange(of: scenePhase, initial: true) { _, new in
                    phone.scenePhaseChanged(Self.appState(for: new))
                }
        }
    }

    private static func appState(for phase: ScenePhase) -> AppState {
        switch phase {
        case .active: .active
        case .inactive: .inactive
        case .background: .background
        @unknown default: .unknown
        }
    }
}
