import Foundation

/// The state line that goes to the unified log with every value public. Only keys of fixed vocabulary pass: free text (notice
/// bodies, service names, conflict names, paths, the helper setup line) can name what the user has, so it never gets in.
/// A key added to the state dump stays out of the log until it is listed here.
nonisolated enum PublicState {
    private static let plainKeys: Set<String> = [
        "on", "mode", "glyph", "probes", "killSwitch", "lanFallback", "switchingTo", "noticeIDs",
        "phoneState", "usbmuxReachable", "devices", "needsDeviceChoice", "isSimulator", "link", "forwarder", "lan",
    ]

    static func line(from state: [String: Any]) -> String {
        var out = state.filter { plainKeys.contains($0.key) }
        if let stale = state["staleProxies"] as? [Any] { out["staleProxies"] = stale.count }
        if let modes = state["modes"] as? [String: String] {
            out["modes"] = modes.mapValues { $0 == "available" ? "available" : "unavailable" }
        }
        if let helper = state["helper"] as? [String: Any] {
            out["helper"] = helper.filter { ["connected", "compatible", "version", "mode", "tunnelInterface", "socksPort", "journal", "conflicts"].contains($0.key) }
        }
        let data = (try? JSONSerialization.data(withJSONObject: out, options: [.sortedKeys])) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }
}
