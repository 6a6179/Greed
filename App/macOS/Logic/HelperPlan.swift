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
            case .missing(let what): "No \(what). Build with make mac."
            case .invalid(let why): why
            case .notPinned:
                "Not built with make mac. Build it that way, or use sudo scripts/install-helper.sh."
            case .modified(let what):
                "\(what) was modified. Download Greed again."
            }
        }
    }

    static let installedItems: [InstallItem] = [
        InstallItem(path: HelperPaths.helperBinary, what: "Helper, runs as root"),
        InstallItem(path: HelperPaths.tunBinary, what: "Tunnel engine, unprivileged"),
        InstallItem(path: HelperPaths.daemonPlist, what: "launchd job"),
        InstallItem(path: HelperPaths.helperConfig, what: "Allowed user and version"),
        InstallItem(path: HelperPaths.socket, what: "Socket, owner only"),
        InstallItem(path: HelperPaths.logFile, what: "Helper log"),
        InstallItem(path: HelperPaths.journal, what: "Original proxy settings"),
        InstallItem(path: HelperPaths.restoreRecord, what: "Last restore reason"),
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
        guard uid != 0 else { throw Problem.invalid("Run Greed as your own user.") }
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

    /// Shown before the password prompt: what the helper is, who can use it, and that it puts the network back.
    var explanation: [String] {
        switch kind {
        case .install, .update:
            [
                kind == .update
                    ? "Replaces the root helper (greedd) and tunnel engine in /Library."
                    : "Installs a root helper (greedd) and a tunnel engine in /Library.",
                "Only your account (uid \(uid)) can use it. It sets proxy and tunnel settings, nothing else.",
                "It restores your network if Greed quits or crashes. Deleting Greed.app leaves it installed.",
            ]
        case .uninstall:
            [
                "Restores your network, then removes the files below.",
                "No password needed if the helper is running.",
            ]
        }
    }

    /// The actions the Helper window offers for a setup. The first is the default, preselected when no plan is prepared.
    /// `installedMatches` says whether the helper files on disk are the ones this build carries. A helper keeps its
    /// version across builds, so an installed helper of the right version can still be an older build: then Update is
    /// offered, and offered first.
    static func kinds(for setup: HelperSetup, installedMatches: Bool = true) -> [Kind] {
        switch setup {
        case .notInstalled: [.install]
        case .installed: installedMatches ? [.uninstall] : [.update, .uninstall]
        case .outdated: [.update, .uninstall]
        case .orphaned: [.install, .uninstall]
        case .devOverride: []
        }
    }

    /// The Helper window's status word.
    static func status(for setup: HelperSetup, installedMatches: Bool) -> String {
        if case .installed = setup, !installedMatches { return "Update available" }
        return setup.status
    }
}

enum HelperFreshness {
    /// Whether the installed helper and engine are byte for byte the ones this build carries. A build with no pins has
    /// nothing to offer, so it counts as matching. An installed file that cannot be read counts as different.
    static func installedMatches(pins: HelperPins?, digest: (String) -> String? = { HelperDigest.sha256(path: $0) }) -> Bool {
        guard let pins, pins.isWellFormed else { return true }
        return digest(HelperPaths.helperBinary) == pins.greedd && digest(HelperPaths.tunBinary) == pins.greedTun
    }
}

enum HelperDigest {
    /// SHA-256 of a file as lowercase hex, nil when it cannot be read.
    static func sha256(path: String) -> String? {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path), options: .mappedIfSafe) else { return nil }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
