import SwiftUI
import GreedPhoneKit
import GreedProtocol

struct MainView: View {
    @Environment(PhoneController.self) private var phone
    @State private var showDetails = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 20) {
                Image(systemName: phone.isRunning ? "antenna.radiowaves.left.and.right" : "antenna.radiowaves.left.and.right.slash")
                    .font(.system(size: 44))
                    // The two symbols differ in height; one fixed height keeps everything below them still.
                    .frame(height: 48)
                    .foregroundStyle(phone.isRunning ? Color.green : Color.secondary)
                    .symbolEffect(.pulse, isActive: phone.isRunning)
                    .accessibilityHidden(true)
                Text(stateWord)
                    .font(.largeTitle.bold())
                    .foregroundStyle(stateColor)
                    .accessibilityLabel(stateLabel)
                Button {
                    if phone.isRunning || phone.isStarting { phone.stop() } else { phone.start() }
                } label: {
                    Text(phone.isRunning || phone.isStarting ? "Stop" : "Start")
                        .font(.title3.weight(.semibold))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
                .controlSize(.extraLarge)
                .tint(phone.isRunning || phone.isStarting ? .red : .accentColor)
                .accessibilityLabel(phone.isRunning || phone.isStarting ? "Stop proxy" : "Start proxy")
                // Room for the line is always there, so nothing above it moves when the line comes and goes.
                Text(" ")
                    .font(.footnote)
                    .lineLimit(2, reservesSpace: true)
                    .frame(maxWidth: .infinity)
                    .hidden()
                    .accessibilityHidden(true)
                    .overlay(alignment: .top) { line }
            }
            .padding(.horizontal, 24)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .navigationTitle("")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { showDetails = true } label: {
                        Image(systemName: "ellipsis.circle")
                            .overlay(alignment: .topTrailing) {
                                if showsInfoDot {
                                    Circle().fill(Color.blue).frame(width: 8, height: 8).offset(x: 3, y: -3)
                                }
                            }
                    }
                    .accessibilityLabel("Details")
                }
            }
            .sheet(isPresented: $showDetails) { DetailsView() }
        }
    }

    // MARK: State word

    private var mainWarning: PhoneWarning? { PhoneWarningBuilder.mainLine(phone.warnings) }

    private var showsInfoDot: Bool {
        mainWarning == nil && phone.startError == nil && phone.warnings.contains { $0.severity == .info }
    }

    private var stateWord: String {
        if phone.isStarting { return "Starting" }
        guard phone.isRunning else { return "Off" }
        switch phone.listener.state {
        case .ready: return "On"
        case .failed: return "Failed"
        default: return "Starting"
        }
    }

    private var stateLabel: String {
        if phone.isStarting { return "Greed is starting" }
        guard phone.isRunning else { return "Greed is off" }
        switch phone.listener.state {
        case .ready: return "Greed is on"
        case .failed: return "Listener failed"
        default: return "Greed is starting"
        }
    }

    private var stateColor: Color {
        if phone.startError != nil || mainWarning?.severity == .critical { return .red }
        if phone.isStarting { return .orange }
        guard phone.isRunning else { return .secondary }
        switch phone.listener.state {
        case .ready: return .green
        case .failed: return .red
        default: return .orange
        }
    }

    // MARK: The one line

    @ViewBuilder
    private var line: some View {
        if let error = phone.startError {
            Text(error)
                .font(.footnote).foregroundStyle(.red)
                .multilineTextAlignment(.center).lineLimit(2)
        } else if let warning = mainWarning {
            Text(warning.message)
                .font(.footnote)
                .foregroundStyle(warning.severity == .critical ? Color.red : Color.orange)
                .multilineTextAlignment(.center).lineLimit(2)
                .contentShape(Rectangle())
                .onTapGesture { showDetails = true }
                .accessibilityAddTraits(.isButton)
                .accessibilityHint("Opens Details")
        } else if phone.isRunning, phone.upBytesPerSecond > 0 || phone.downBytesPerSecond > 0 {
            Text("↓ \(Fmt.rate(phone.downBytesPerSecond))  ↑ \(Fmt.rate(phone.upBytesPerSecond))")
                .font(.footnote.monospacedDigit()).foregroundStyle(.secondary)
                .accessibilityLabel("Down \(Fmt.rate(phone.downBytesPerSecond)), up \(Fmt.rate(phone.upBytesPerSecond))")
        }
    }
}

struct WarningRow: View {
    let warning: PhoneWarning

    var body: some View {
        Label {
            Text(warning.message).font(.subheadline)
        } icon: {
            Image(systemName: icon).foregroundStyle(color)
        }
        .accessibilityElement(children: .combine)
    }

    private var icon: String {
        switch warning.severity {
        case .info: "info.circle.fill"
        case .warning: "exclamationmark.triangle.fill"
        case .critical: "xmark.octagon.fill"
        }
    }

    private var color: Color {
        switch warning.severity {
        case .info: .blue
        case .warning: .orange
        case .critical: .red
        }
    }
}
