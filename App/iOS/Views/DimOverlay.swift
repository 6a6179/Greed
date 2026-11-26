import SwiftUI
import GreedPhoneKit

/// Pure black so OLED pixels are off. The readout drifts slowly so no pixel stays lit for hours.
struct DimOverlay: View {
    @Environment(PhoneController.self) private var phone

    var body: some View {
        GeometryReader { proxy in
            TimelineView(.periodic(from: .now, by: 5)) { timeline in
                let t = timeline.date.timeIntervalSinceReferenceDate
                let p = DimOverlayDrift.fraction(atSeconds: t)
                readout
                    .position(x: proxy.size.width * p.x, y: proxy.size.height * p.y)
            }
        }
        .background(Color.black.ignoresSafeArea())
        .contentShape(Rectangle())
        .onTapGesture { phone.keepalive.awake.hideOverlay() }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Greed is serving. Screen dimmed.")
        .accessibilityHint("Double tap to wake the display.")
        .accessibilityAddTraits(.isButton)
    }

    private var readout: some View {
        VStack(spacing: 4) {
            Text(phone.isRunning ? "Serving" : "Stopped")
                .font(.footnote.weight(.semibold))
            Text("\(Image(systemName: "arrow.up")) \(Fmt.rate(phone.upBytesPerSecond))   \(Image(systemName: "arrow.down")) \(Fmt.rate(phone.downBytesPerSecond))")
                .font(.caption.monospacedDigit())
            Text("\(phone.sessions.active) active")
                .font(.caption2)
            Text("Tap to wake")
                .font(.caption2)
        }
        .foregroundStyle(Color.white.opacity(0.5))
    }
}
