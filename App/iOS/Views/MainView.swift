import SwiftUI
import GreedPhoneKit
import GreedProtocol

struct MainView: View {
    @Environment(PhoneController.self) private var phone
    @State private var showDetails = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 20) {
                Image(systemName: isStarted ? "antenna.radiowaves.left.and.right" : "antenna.radiowaves.left.and.right.slash")
                    .font(.system(size: 44))
                    // The two symbols differ in height; one fixed height keeps everything below them still.
                    .frame(height: 48)
                    .foregroundStyle(isStarted ? Color.green : Color.secondary)
                    .symbolEffect(.pulse, isActive: isStarted)
                    .accessibilityHidden(true)
                Text(stateWord)
                    .font(.largeTitle.bold())
                    .foregroundStyle(stateColor)
                    .accessibilityLabel(stateLabel)
                Button {
                    if isStarted { phone.stop() } else { phone.start() }
                } label: {
                    Text(isStarted ? "Stop" : "Start")
                        .font(.title3.weight(.semibold))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
                .controlSize(.extraLarge)
                .tint(isStarted ? .red : .accentColor)
                .accessibilityLabel(isStarted ? "Stop proxy" : "Start proxy")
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

    /// Start was tapped and Stop was not. The few moments the listener takes to come up are not shown as a state of
    /// their own: the screen goes from Off to On, and to Failed if the listener could not start.
    private var isStarted: Bool { phone.isRunning || phone.isStarting }

    private var listenerFailed: Bool { phone.isRunning && phone.listener.state == .failed }

    private var stateWord: String {
        guard isStarted else { return "Off" }
        return listenerFailed ? "Failed" : "On"
    }

    private var stateLabel: String {
        guard isStarted else { return "Greed is off" }
        return listenerFailed ? "Listener failed" : "Greed is on"
    }

    private var stateColor: Color {
        if phone.startError != nil || mainWarning?.severity == .critical { return .red }
        guard isStarted else { return .secondary }
        return listenerFailed ? .red : .green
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
