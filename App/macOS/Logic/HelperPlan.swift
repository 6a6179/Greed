import CryptoKit
import Foundation
import GreedHelperProtocol

/// Builds the one command the app runs with administrator rights, and nothing else.
///
/// The command is `osascript -e <script>`, run with an argv array (no shell on the app side). The AppleScript wraps
/// every argument in `quoted form of`, so a path with a space, a quote or `$(...)` in it reaches `/bin/sh` as one
/// harmless word. The app never builds a shell string itself.
enum AdminCommand {
    enum BuildError: Error, Equatable, CustomStringConvertible {
        /// NUL and other control characters (except tab) cannot be shown safely in a prompt or a path.
        case controlCharacter(argument: Int)
        case notAbsolute(String)
        var description: String {
            switch self {
            case .controlCharacter(let i): "argument \(i) contains a control character"
            case .notAbsolute(let p): "\(p) is not an absolute path"
            }
        }
    }

    /// An AppleScript string literal. Backslash and double quote are escaped; line breaks and tabs use their escapes.
    static func appleScriptLiteral(_ text: String) throws -> String {
        var out = "\""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\\": out += "\\\\"
            case "\"": out += "\\\""
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            default:
                if scalar.value < 0x20 || scalar.value == 0x7F { throw BuildError.controlCharacter(argument: -1) }
                out.unicodeScalars.append(scalar)
            }
        }
        return out + "\""
    }

    /// `do shell script (quoted form of "/bin/sh") & " " & (quoted form of "<arg>") ... [with administrator privileges]`
    /// `elevated: false` exists for tests that check the quoting end to end without a password prompt.
    static func script(executable: String, arguments: [String], prompt: String, elevated: Bool = true) throws -> String {
        guard executable.hasPrefix("/") else { throw BuildError.notAbsolute(executable) }
        var pieces: [String] = []
        for (index, word) in ([executable] + arguments).enumerated() {
            do {
                pieces.append("(quoted form of \(try appleScriptLiteral(word)))")
            } catch BuildError.controlCharacter {
                throw BuildError.controlCharacter(argument: index)
            }
        }
        var script = "do shell script " + pieces.joined(separator: " & \" \" & ")
        if elevated { script += " with prompt \(try appleScriptLiteral(prompt)) with administrator privileges" }
        return script
    }

    /// The argv for `Process`: `/usr/bin/osascript -e <script>`.
    static func osascriptArguments(executable: String, arguments: [String], prompt: String, elevated: Bool = true) throws -> [String] {
        ["-e", try script(executable: executable, arguments: arguments, prompt: prompt, elevated: elevated)]
    }

    /// POSIX single-quoting, for text the user copies into a terminal.
    static func shellQuoted(_ word: String) -> String {
        "'" + word.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

/// What installing the helper will put where, and the exact command that does it. Built before any prompt so the user
/// reads it first.
struct InstallItem: Equatable, Sendable {
    var path: String
    var what: String
}

/// What this build of the app vouches for, compiled into the app by `scripts/build-mac.sh` after the helper binaries are
/// signed: their SHA-256 digests and the text of the two scripts. Root runs only this text and only binaries that match,
/// never anything it reads from the app bundle, which the installing user (and any process running as them) can write.
struct HelperPins: Equatable, Sendable {
    var greedd: String
    var greedTun: String
    var installScript: String
    var uninstallScript: String

    var isWellFormed: Bool {
        func hex(_ s: String) -> Bool { s.count == 64 && s.allSatisfy { ("0"..."9").contains($0) || ("a"..."f").contains($0) } }
        return hex(greedd) && hex(greedTun) && !installScript.isEmpty && !uninstallScript.isEmpty
    }
}

struct HelperPlan: Equatable, Sendable {
    enum Kind: Equatable, Sendable { case install, update, uninstall }

    var kind: Kind
    /// The script text, run with `/bin/sh -c`; its name is only what the shell shows as `$0`.
    var scriptName: String
    var scriptText: String
    /// The directory the install script copies `greedd` and `greed-tun` from. Its contents are checked against the pins
    /// by root, on the staged copy.
    var sourceDirectory: String
    var pins: HelperPins
    var uid: UInt32
    var items: [InstallItem]

    enum Problem: Error, Equatable, CustomStringConvertible {
        case missing(String)
        case invalid(String)
        /// This build carries no pinned hashes: it was not made by `make mac`.
        case notPinned
        /// A file in the bundle is not the one this build was made with.
        case modified(String)
        var description: String {
            switch self {
            case .missing(let what): "This copy of Greed has no \(what). Build the app with `make mac`, which bundles the helper files."
            case .invalid(let why): why
            case .notPinned:
                "This build of Greed does not carry the fingerprints of its helper files (it was not built with `make mac`), so it will not run them as root. Build with `make mac`, or install from Terminal with `sudo scripts/install-helper.sh <Greed.app>/Contents/Helpers $(id -u)` after reading the script."
            case .modified(let what):
                "\(what) in this copy of Greed is not the file it was built with, so it will not be run as root. Download Greed again."
            }
        }
    }

    static let installedItems: [InstallItem] = [
        InstallItem(path: HelperPaths.helperBinary, what: "The helper program (greedd). Runs as root, started by launchd."),
        InstallItem(path: HelperPaths.tunBinary, what: "The tunnel engine (greed-tun). Started by the helper, drops to an unprivileged user."),
        InstallItem(path: HelperPaths.daemonPlist, what: "The launchd job that starts the helper when Greed connects, and once at boot to undo anything left behind."),
        InstallItem(path: HelperPaths.helperConfig, what: "Which user may talk to the helper, and its version."),
        InstallItem(path: HelperPaths.socket, what: "The socket Greed talks to the helper over. Created by launchd, readable only by you."),
        InstallItem(path: HelperPaths.logFile, what: "The helper's log."),
        InstallItem(path: HelperPaths.journal, what: "Written only while System proxy is on: your original proxy settings, so they can be put back."),
        InstallItem(path: HelperPaths.restoreRecord, what: "Written when the helper puts your network back on its own: why it did, so Greed can tell you."),
    ]

    /// True when the bundle holds the helper binaries, whether or not this build can vouch for them.
    static func bundleHasFiles(bundle: URL, exists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }) -> Bool {
        let helpers = bundle.appendingPathComponent("Contents/Helpers", isDirectory: true).path
        return exists("\(helpers)/\(HelperPaths.sourceHelperName)") && exists("\(helpers)/\(HelperPaths.sourceTunName)")
    }

    /// - Parameters:
    ///   - bundle: the app bundle's URL.
    ///   - pins: what this build vouches for; nil makes the install and update plans impossible (see `Problem.notPinned`).
    ///   - exists, digest: file checks, injectable for tests. `digest` returns a file's SHA-256 as lowercase hex.
    static func make(
        kind: Kind, bundle: URL, uid: UInt32, pins: HelperPins?,
        exists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) },
        digest: (String) -> String? = { HelperDigest.sha256(path: $0) }
    ) throws -> HelperPlan {
        guard uid != 0 else { throw Problem.invalid("The helper cannot be installed for root; run Greed as your own user.") }
        let helpers = bundle.appendingPathComponent("Contents/Helpers", isDirectory: true).path
        let script = kind == .uninstall ? "uninstall-helper.sh" : "install-helper.sh"
        if kind != .uninstall {
            guard exists("\(helpers)/\(HelperPaths.sourceHelperName)") else { throw Problem.missing("greedd helper binary") }
            guard exists("\(helpers)/\(HelperPaths.sourceTunName)") else { throw Problem.missing("greed-tun engine binary") }
        }
        guard let pins, pins.isWellFormed else { throw Problem.notPinned }
        if kind != .uninstall {
            // An early, friendly failure. The authoritative check is root's, on the staged copy.
            guard digest("\(helpers)/\(HelperPaths.sourceHelperName)") == pins.greedd else { throw Problem.modified("greedd") }
            guard digest("\(helpers)/\(HelperPaths.sourceTunName)") == pins.greedTun else { throw Problem.modified("greed-tun") }
        }
        return HelperPlan(
            kind: kind, scriptName: script, scriptText: kind == .uninstall ? pins.uninstallScript : pins.installScript,
            sourceDirectory: helpers, pins: pins, uid: uid, items: installedItems)
    }

    private var pinArguments: [String] { ["--sha256", "greedd=\(pins.greedd)", "--sha256", "greed-tun=\(pins.greedTun)"] }

    /// The words handed to `/bin/sh` as root: `-c <script text> <name> <script arguments>`.
    var shellArguments: [String] {
        switch kind {
        case .install, .update: ["-c", scriptText, scriptName] + pinArguments + [sourceDirectory, String(uid)]
        case .uninstall: ["-c", scriptText, scriptName]
        }
    }

    /// The same steps with `--dry-run`: the script prints each action and performs none, and needs no privileges.
    var dryRunArguments: [String] {
        switch kind {
        case .install, .update: ["-c", scriptText, scriptName, "--dry-run"] + pinArguments + [sourceDirectory, String(uid)]
        case .uninstall: ["-c", scriptText, scriptName, "--dry-run"]
        }
    }

    func adminOsascriptArguments() throws -> [String] {
        let prompt = switch kind {
        case .install: "Greed wants to install its network helper."
        case .update: "Greed wants to update its network helper."
        case .uninstall: "Greed wants to remove its network helper."
        }
        return try AdminCommand.osascriptArguments(executable: "/bin/sh", arguments: shellArguments, prompt: prompt)
    }

    var headline: String {
        switch kind {
        case .install: "Install the Greed helper"
        case .update: "Update the Greed helper"
        case .uninstall: "Remove the Greed helper"
        }
    }

    /// Plain-language explanation shown before the password prompt.
    var explanation: [String] {
        switch kind {
        case .install, .update:
            [
                "System proxy and Full tunnel change settings only an administrator can change, so they go through a small helper that runs as root.",
                "macOS will ask for your administrator password once. This one step copies the files below into /Library and starts the helper with launchd.",
                "Only your user account (uid \(uid)) can talk to the helper. It can do three things: set proxy settings, create the tunnel interface and routes, and put everything back. It runs only a fixed set of system tools (ifconfig, route, dscacheutil, killall) and never anything you or a website give it.",
                "It puts your network back when Greed quits, crashes or stops answering. Deleting Greed.app does not remove it; use Uninstall helper first.",
            ]
        case .uninstall:
            [
                "The helper first restores your network settings, then stops and removes everything listed below.",
                "If the helper is running and answering, it removes itself and no password is needed. If it is not, macOS asks for your administrator password and runs the uninstall script.",
            ]
        }
    }
}

enum HelperDigest {
    /// SHA-256 of a file as lowercase hex, nil when it cannot be read.
    static func sha256(path: String) -> String? {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path), options: .mappedIfSafe) else { return nil }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
