#if os(iOS)
import Foundation
import GreedProtocol
import GreedProxy

/// Everything `PhoneController` reads from the outside world, gathered so a test can supply its own.
public struct PhoneEnvironment {
    public var launch: LaunchOptions
    public var defaults: UserDefaults
    public var instanceDirectory: URL
    public var logDirectory: URL
    public var isSimulator: Bool
    public var appVersion: String
    public var gitSHA: String
    public var signing: SigningInfo
    public var audit: InfoPlistAudit
    public var endpoints: DiagnosticsEndpoints
    /// 0 picks an ephemeral port (tests).
    public var port: UInt16
    public var limits: ProxyLimits

    public init(
        launch: LaunchOptions, defaults: UserDefaults, instanceDirectory: URL, logDirectory: URL, isSimulator: Bool,
        appVersion: String, gitSHA: String, signing: SigningInfo, audit: InfoPlistAudit,
        endpoints: DiagnosticsEndpoints = DiagnosticsEndpoints(), port: UInt16 = Wire.phoneProxyPort,
        limits: ProxyLimits = ProxyLimits()
    ) {
        self.launch = launch
        self.defaults = defaults
        self.instanceDirectory = instanceDirectory
        self.logDirectory = logDirectory
        self.isSimulator = isSimulator
        self.appVersion = appVersion
        self.gitSHA = gitSHA
        self.signing = signing
        self.audit = audit
        self.endpoints = endpoints
        self.port = port
        self.limits = limits
    }

    /// The running app: its bundle, its arguments, `Documents/Greed/logs` (visible in the Files app) and
    /// `Application Support/Greed` (not visible, not backed up).
    public static func live(arguments: [String] = ProcessInfo.processInfo.arguments, bundle: Bundle = .main) -> PhoneEnvironment {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first ?? FileManager.default.temporaryDirectory
        #if targetEnvironment(simulator)
        let simulator = true
        #else
        let simulator = false
        #endif
        let launch = LaunchOptions(arguments: arguments)
        // A smoke launch clears the resume marker; on the app's real defaults that would erase a genuine one.
        let defaults = launch.smoke ? (UserDefaults(suiteName: "app.greed.smoke") ?? .standard) : UserDefaults.standard
        return PhoneEnvironment(
            launch: launch,
            defaults: defaults,
            instanceDirectory: InstanceStore.defaultDirectory(),
            logDirectory: documents.appendingPathComponent("Greed/logs", isDirectory: true),
            isSimulator: simulator,
            appVersion: bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0",
            gitSHA: bundle.object(forInfoDictionaryKey: "GreedGitSHA") as? String ?? "unknown",
            signing: .current(bundle: bundle),
            audit: .read(bundle: bundle)
        )
    }
}
#endif
