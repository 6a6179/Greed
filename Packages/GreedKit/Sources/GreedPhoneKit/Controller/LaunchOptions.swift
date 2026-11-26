/// Automation switches read from the process arguments (`-greed.autostart YES`).
public struct LaunchOptions: Sendable, Equatable {
    /// Start serving as soon as the app launches.
    public var autostart = false
    /// No permission prompts, no keepalive layers, loopback-only bind, system-default egress, nothing persisted.
    public var smoke = false
    /// Start with Lab mode on, so a script can change test settings over the API.
    public var labMode = false

    public init(autostart: Bool = false, smoke: Bool = false, labMode: Bool = false) {
        self.autostart = autostart
        self.smoke = smoke
        self.labMode = labMode
    }

    public init(arguments: [String]) {
        self.init(
            autostart: Self.flag("-greed.autostart", in: arguments),
            smoke: Self.flag("-greed.smoke", in: arguments),
            labMode: Self.flag("-greed.labmode", in: arguments)
        )
    }

    /// `-name YES|TRUE|1` is on, `-name` with no value is on, anything else is off.
    static func flag(_ name: String, in arguments: [String]) -> Bool {
        guard let index = arguments.lastIndex(of: name) else { return false }
        guard index + 1 < arguments.count else { return true }
        let value = arguments[index + 1]
        if value.hasPrefix("-") { return true }
        return ["yes", "true", "1"].contains(value.lowercased())
    }
}
