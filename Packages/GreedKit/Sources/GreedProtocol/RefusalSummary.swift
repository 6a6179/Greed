/// Plain wording for why the phone refused connections, shared by greedctl, the Mac app and the phone so all three
/// say the same thing. Counts are totals since the phone app started.
public enum RefusalSummary {
    public struct Line: Sendable, Equatable {
        public var count: UInt64
        public var text: String
        /// Only for the blocked-destination line: what the destinations were, most frequent first.
        public var detail: [String]

        public init(count: UInt64, text: String, detail: [String] = []) {
            self.count = count
            self.text = text
            self.detail = detail
        }

        /// `blocked destination 120 (private network 80, link-local 40)`
        public var rendered: String {
            detail.isEmpty ? "\(text) \(count)" : "\(text) \(count) (\(detail.joined(separator: ", ")))"
        }
    }

    /// One line per reason, highest count first and ties by name. Empty when nothing was refused or when the phone
    /// build did not report reasons; use `isReported` to tell those apart.
    public static func lines(_ counts: SessionCounts) -> [Line] {
        guard let byReason = counts.refusedByReason else { return [] }
        let guards = counts.guardRefusedByClass ?? [:]
        let all = byReason.filter { $0.value > 0 }.map { key, value -> (key: String, line: Line) in
            let detail = key == "targetGuard" ? ordered(guards).map { "\(guardWording($0.key)) \($0.value)" } : []
            return (key, Line(count: value, text: reasonWording(key), detail: detail))
        }
        return all.sorted { ($0.line.count, $1.key) > ($1.line.count, $0.key) }.map(\.line)
    }

    /// Whether this phone build reports reasons at all. False means only the total is known.
    public static func isReported(_ counts: SessionCounts) -> Bool { counts.refusedByReason != nil }

    public static let notReportedNote = "this phone build does not report reasons"

    /// An unknown key is shown as it came, so a newer phone never hides a reason from an older Mac.
    public static func reasonWording(_ key: String) -> String {
        switch key {
        case "nonLocalPeer": "from an address that is not local"
        case "lanAccessOff": "LAN access is off"
        case "spoofedLoopback": "fake loopback source"
        case "overCapacity": "too many at once"
        case "lanAuthFailed": "wrong LAN token"
        case "lanAuthTimeout": "LAN sign-in took too long"
        case "handshakeTimeout": "went quiet before asking for anything"
        case "handshakeRejected": "not a valid proxy request"
        case "targetGuard": "blocked destination"
        default: key
        }
    }

    public static func guardWording(_ key: String) -> String {
        switch key {
        case "thisNetwork": "this network (0.0.0.0)"
        case "loopback": "this device"
        case "privateUse": "private network"
        case "linkLocal": "link-local"
        case "sharedAddressSpace": "carrier shared space"
        case "benchmarking": "198.18.0.0/15 (the Mac tunnel's fake addresses)"
        case "protocolAssignment": "protocol-reserved"
        case "multicast": "multicast addresses"
        case "reserved": "reserved addresses"
        case "broadcast": "broadcast address"
        case "uniqueLocal": "private IPv6 network"
        case "localName": "a .local or localhost name"
        case "noRemoteAddress": "no remote address to check"
        default: key
        }
    }

    private static func ordered(_ counts: [String: UInt64]) -> [(key: String, value: UInt64)] {
        counts.filter { $0.value > 0 }.sorted { ($0.value, $1.key) > ($1.value, $0.key) }
    }
}
