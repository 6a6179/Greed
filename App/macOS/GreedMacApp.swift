import SwiftUI

@main
struct GreedMacApp: App {
    @State private var model: AppModel

    init() {
        LegacyDefaults.adopt()
        let model = AppModel()
        model.bootstrap()
        _model = State(initialValue: model)
    }

    var body: some Scene {
        MenuBarExtra {
            MenuContentView(model: model)
        } label: {
            Image(systemName: model.presentation.glyph.symbolName)
                .accessibilityLabel("Greed: \(model.presentation.glyph.accessibilityName)")
        }
        .menuBarExtraStyle(.window)

        Window("Greed Diagnostics", id: "diagnostics") {
            DiagnosticsView(model: model)
        }

        Window("Greed Helper", id: "helper") {
            HelperView(model: model)
        }
    }
}
