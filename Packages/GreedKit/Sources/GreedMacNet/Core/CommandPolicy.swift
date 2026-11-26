#if os(macOS)
import Foundation
import GreedHelperProtocol

/// What the helper may execute. A real runner and the recording fake both consult it, so a test fails if the
/// controllers ever ask for something outside the list.
public enum CommandPolicy {
    public enum Scope: Sendable {
        /// The root helper: mutating network tools plus read-only queries.
        case helper
        /// greedctl and the app: read-only queries only.
        case readOnly
    }

    public static let ifconfig = "/sbin/ifconfig"
    public static let route = "/sbin/route"
    public static let dscacheutil = "/usr/bin/dscacheutil"
    public static let killall = "/usr/bin/killall"
    public static let netstat = "/usr/sbin/netstat"
    public static let scutil = "/usr/sbin/scutil"
    public static let launchctl = "/bin/launchctl"

    public static func check(_ path: String, _ arguments: [String], scope: Scope = .helper) throws {
        func deny(_ why: String) -> BackendError { BackendError("command not allowed: \(path) \(arguments.joined(separator: " ")) (\(why))") }

        switch path {
        case netstat:
            guard [["-rn"], ["-rn", "-f", "inet"], ["-rn", "-f", "inet6"]].contains(arguments) else { throw deny("netstat form") }
        case scutil:
            guard arguments == ["--dns"] || arguments == ["--proxy"] else { throw deny("scutil form") }
        case ifconfig:
            if arguments.count == 1 {
                guard isUtunName(arguments[0]) else { throw deny("interface") }
                return
            }
            guard scope == .helper else { throw deny("read-only scope") }
            guard arguments.count >= 2, isUtunName(arguments[0]) else { throw deny("interface") }
            let words: Set<String> = ["inet", "inet6", "netmask", "mtu", "up", "alias", "prefixlen"]
            for argument in arguments.dropFirst() where !words.contains(argument) && !isAddressOrNumber(argument) { throw deny("argument") }
        case route:
            if arguments.starts(with: ["-n", "get"]) {
                guard arguments.count == 3, isAddressOrNumber(arguments[2]) else { throw deny("route get form") }
                return
            }
            guard scope == .helper else { throw deny("read-only scope") }
            // -q -n add (-inet|-inet6) [-host] <destination> -interface utunN
            let words: Set<String> = ["-q", "-n", "add", "-inet", "-inet6", "-host", "-interface"]
            guard arguments.contains("add"), let i = arguments.firstIndex(of: "-interface"), i + 1 < arguments.count,
                isUtunName(arguments[i + 1]), arguments.last == arguments[i + 1] else { throw deny("route add form") }
            for argument in arguments where !words.contains(argument) && !isAddressOrNumber(argument) && !isUtunName(argument) { throw deny("argument") }
        case dscacheutil:
            guard scope == .helper, arguments == ["-flushcache"] else { throw deny("dscacheutil form") }
        case killall:
            guard scope == .helper, arguments == ["-HUP", "mDNSResponder"] else { throw deny("killall form") }
        case launchctl:
            guard scope == .helper, arguments == ["bootout", "system/\(HelperPaths.label)"] else { throw deny("launchctl form") }
        default:
            throw deny("tool")
        }
    }

    static func isUtunName(_ s: String) -> Bool {
        guard s.hasPrefix("utun") else { return false }
        let digits = s.dropFirst(4)
        return (1...4).contains(digits.count) && digits.allSatisfy { $0.isASCII && $0.isNumber }
    }

    /// Addresses, prefixes and plain numbers: hex digits, dots, colons, slashes only.
    static func isAddressOrNumber(_ s: String) -> Bool {
        guard (1...64).contains(s.utf8.count) else { return false }
        return s.utf8.allSatisfy { b in
            (0x30...0x39).contains(b) || (0x61...0x66).contains(b) || (0x41...0x46).contains(b) || b == UInt8(ascii: ".") || b == UInt8(ascii: ":") || b == UInt8(ascii: "/")
        }
    }
}
#endif
