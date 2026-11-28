import GreedLink
import GreedProtocol

/// The words for the hotspot fallback, in one place so the menu, Diagnostics and the tests agree.
enum HotspotWords {
    static let fallbackTitle = "Hotspot fallback"
    static let fallbackHelp = "Uses the iPhone's hotspot when the cable is out."

    /// The link carrying traffic, as Diagnostics shows it. The raw value stays for JSON.
    static func link(_ kind: LinkKind) -> String {
        switch kind {
        case .usb: "USB"
        case .lan: "Hotspot"
        case .none: "None"
        }
    }

    /// The phone's Hotspot access switch as Diagnostics shows it. Unknown until the phone has answered.
    static func access(_ lanAccess: LanAccess?) -> String {
        guard let lanAccess else { return "unknown" }
        return lanAccess == .off ? "Off" : "On"
    }
}
