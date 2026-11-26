/// Names, paths and limits shared by the daemon, the app, greedctl and the shell scripts.
/// `scripts/install-helper.sh` repeats the paths; a test keeps the two in step.
public enum HelperProtocolInfo {
    /// `major.minor.patch`. Mutating verbs are refused when the majors differ.
    public static let version = "1.0.0"
    public static let major = 1

    public static let maxFrameBytes = 64 * 1024

    /// Socket EOF is the real dead-man signal. This only catches an app that is alive but hung, and is long enough
    /// that App Nap or timer coalescing cannot trip it.
    public static let pingTimeoutSeconds: Double = 60
    /// What the app should use for its zero-leeway timer.
    public static let recommendedPingIntervalSeconds: Double = 5

    /// A helper with no client for this long exits; launchd starts it again on the next connection.
    public static let idleExitSeconds: Double = 30

    public static let socksPortRange: ClosedRange<Int> = 1024...65535
    public static let maxBypassEntries = 32
    public static let maxBypassLength = 64
}

public enum HelperPaths {
    public static let label = "app.greed.helper"
    public static let socket = "/var/run/app.greed.helper.sock"
    public static let toolsDirectory = "/Library/PrivilegedHelperTools"
    public static let helperBinary = "/Library/PrivilegedHelperTools/app.greed.greedd"
    public static let tunBinary = "/Library/PrivilegedHelperTools/app.greed.greed-tun"
    public static let daemonPlist = "/Library/LaunchDaemons/app.greed.helper.plist"
    public static let supportDirectory = "/Library/Application Support/Greed"
    public static let helperConfig = "/Library/Application Support/Greed/helper.plist"
    public static let journal = "/Library/Application Support/Greed/journal.plist"
    /// `FileJournalStore` writes here and renames; a crash in between leaves it behind.
    public static let journalTemp = "/Library/Application Support/Greed/journal.plist.tmp"
    /// Why the helper last restored on its own, kept across the helper's idle exit.
    public static let restoreRecord = "/Library/Application Support/Greed/last-restore.json"
    public static let logFile = "/var/log/app.greed.helper.log"
    public static let launchdSocketName = "Listeners"
    /// Names of the two files inside the source directory handed to `install-helper.sh`.
    public static let sourceHelperName = "greedd"
    public static let sourceTunName = "greed-tun"

    /// Every file the installer creates, in removal order. The uninstall verb, `uninstall-helper.sh` and the app's list of
    /// what is installed all come from this; tests keep the scripts in step.
    public static let installedFiles = [
        daemonPlist, helperBinary, tunBinary, helperConfig, journal, journalTemp, restoreRecord, socket, logFile,
    ]
}

/// The fake-IP and tunnel addressing the helper programs. Only the SOCKS port ever varies.
public enum TunnelAddressing {
    public static let localV4 = "198.18.0.1"
    public static let dnsV4 = "198.18.0.2"
    public static let localV6 = "fd67:7265:6564::1"
    public static let fakeIPPrefix = "198.19."
    public static let mtu = 1500
}
