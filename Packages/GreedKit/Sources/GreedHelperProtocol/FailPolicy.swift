/// The fail-open / fail-closed policy, written once so the UI shows exactly what the helper does.
public enum FailPolicy {
    public enum Mode: String, Sendable, CaseIterable { case tunnel, proxy }
    public enum Event: String, Sendable, CaseIterable { case phoneUnavailable, appQuit, appCrash, helperCrash, macSleep }
    public enum Behaviour: String, Sendable { case failsClosed, failsOpen, unchanged }

    public struct Entry: Sendable, Equatable {
        public let mode: Mode
        public let event: Event
        public let behaviour: Behaviour
        public let text: String
    }

    public static let table: [Entry] = [
        Entry(mode: .tunnel, event: .phoneUnavailable, behaviour: .failsClosed,
              text: "Traffic stops until the phone is back (kill switch). Turning Greed off restores your normal network."),
        Entry(mode: .tunnel, event: .appQuit, behaviour: .failsOpen,
              text: "The tunnel is torn down and your normal network is used."),
        Entry(mode: .tunnel, event: .appCrash, behaviour: .failsOpen,
              text: "The helper sees the connection close and tears the tunnel down; traffic uses your normal network."),
        Entry(mode: .tunnel, event: .helperCrash, behaviour: .failsOpen,
              text: "The tunnel engine stops when the helper dies, and the interface, routes and DNS entries go with it."),
        Entry(mode: .tunnel, event: .macSleep, behaviour: .unchanged,
              text: "The tunnel stays up and the link is re-checked on wake."),
        Entry(mode: .proxy, event: .phoneUnavailable, behaviour: .failsClosed,
              text: "Proxied apps fail until the phone is back. Settings stay; turning Greed off restores them."),
        Entry(mode: .proxy, event: .appQuit, behaviour: .failsOpen,
              text: "Your original proxy settings are put back."),
        Entry(mode: .proxy, event: .appCrash, behaviour: .failsOpen,
              text: "The helper sees the connection close and puts your original proxy settings back."),
        Entry(mode: .proxy, event: .helperCrash, behaviour: .failsClosed,
              text: "Settings stay until the helper starts again (the next app connection or a reboot), which replays its journal."),
        Entry(mode: .proxy, event: .macSleep, behaviour: .unchanged,
              text: "Settings persist across sleep."),
    ]

    public static func entry(_ mode: Mode, _ event: Event) -> Entry? {
        table.first { $0.mode == mode && $0.event == event }
    }

    /// A kill switch cannot outlive the process that holds the state.
    public static let killSwitchNote = "A kill switch only holds while the Greed app is running. If the app or the helper dies, Greed restores your network, which means traffic then uses whatever network exists."
}
