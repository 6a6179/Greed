#if os(macOS)
import Foundation
import GreedHelperProtocol

/// What `greedd` does with its arguments. Dev flags let the daemon run unprivileged against fake backends; they must
/// never take effect in a root process, so the decision lives in one pure function that is tested.
public enum DaemonLaunchPlan: Equatable, Sendable {
    case printVersion
    case refuse(String)
    /// `ignoredDevFlags` carries the logged refusal when dev flags were passed to a root process.
    case runReal(ignoredDevFlags: String?)
    case runDev(socket: String, pingTimeout: Double?)
    /// Replay the journal, tear down leftover Greed state and exit. The uninstall script runs it as root first.
    case restoreAndExit

    public static func decide(arguments: [String], effectiveUID: UInt32) -> DaemonLaunchPlan {
        var devSocket: String?
        var dryRun = false
        var pingTimeout: Double?
        var wantsVersion = false
        var wantsRestore = false

        var index = 0
        while index < arguments.count {
            let argument = arguments[index]
            switch argument {
            case "--version":
                wantsVersion = true
            case "--dry-run":
                dryRun = true
            case "--restore-and-exit":
                wantsRestore = true
            case "--dev-socket":
                index += 1
                guard index < arguments.count else { return .refuse("--dev-socket needs a path") }
                devSocket = arguments[index]
            case "--ping-timeout":
                index += 1
                guard index < arguments.count, let seconds = Double(arguments[index]), (0.2...3600).contains(seconds) else {
                    return .refuse("--ping-timeout needs a number of seconds between 0.2 and 3600")
                }
                pingTimeout = seconds
            default:
                return .refuse("unknown argument \(argument)")
            }
            index += 1
        }

        if wantsVersion { return .printVersion }
        let anyDevFlag = devSocket != nil || dryRun || pingTimeout != nil
        if wantsRestore {
            guard !anyDevFlag else { return .refuse("--restore-and-exit cannot be combined with dev flags") }
            guard effectiveUID == 0 else { return .refuse("--restore-and-exit changes the network and needs root") }
            return .restoreAndExit
        }

        if effectiveUID == 0 {
            return .runReal(ignoredDevFlags: anyDevFlag ? "refusing dev flags (--dev-socket, --dry-run, --ping-timeout) because this process is root; running normally" : nil)
        }
        guard let devSocket, dryRun else {
            return .refuse("greedd must run as root, started by launchd. For development use --dev-socket PATH --dry-run together.")
        }
        guard devSocket.hasPrefix("/"), devSocket.utf8.count < 104 else {
            return .refuse("--dev-socket must be an absolute path shorter than 104 bytes")
        }
        return .runDev(socket: devSocket, pingTimeout: pingTimeout)
    }
}

public enum StartupDisposition: Equatable, Sendable {
    case serve
    case exitNow

    /// A boot-time launch with nothing to recover and nobody connecting has no reason to stay: launchd starts it again
    /// when a client connects. A pending connection means launchd started it for that client.
    public static func decide(didRecoveryWork: Bool, connectionPending: Bool) -> StartupDisposition {
        (didRecoveryWork || connectionPending) ? .serve : .exitNow
    }
}
#endif
