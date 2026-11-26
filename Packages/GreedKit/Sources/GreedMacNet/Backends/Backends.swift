#if os(macOS)
import Foundation
import GreedHelperProtocol

public struct BackendError: Error, CustomStringConvertible, Equatable, Sendable {
    public var message: String
    public init(_ message: String) { self.message = message }
    public var description: String { message }
}

public struct CommandResult: Equatable, Sendable {
    public var status: Int32
    public var stdout: String
    public var stderr: String
    public init(status: Int32 = 0, stdout: String = "", stderr: String = "") {
        self.status = status
        self.stdout = stdout
        self.stderr = stderr
    }
}

/// Runs an external tool by absolute path with an argv array. Never a shell.
public protocol CommandRunning: Sendable {
    func run(_ path: String, _ arguments: [String]) throws -> CommandResult
}

extension CommandRunning {
    /// Throws unless the tool exits 0.
    @discardableResult
    func runChecked(_ path: String, _ arguments: [String]) throws -> CommandResult {
        let result = try run(path, arguments)
        guard result.status == 0 else {
            let detail = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            throw BackendError("\(path) \(arguments.joined(separator: " ")) exited \(result.status)\(detail.isEmpty ? "" : ": \(detail)")")
        }
        return result
    }
}

public struct UtunDevice: Equatable, Sendable {
    public let fd: Int32
    public let name: String
    public init(fd: Int32, name: String) {
        self.fd = fd
        self.name = name
    }
}

public protocol UtunOpening: Sendable {
    func open() throws -> UtunDevice
    /// Closes the helper's own descriptor. The interface lives on while the engine holds its copy.
    func close(_ device: UtunDevice)
}

public protocol EngineProcess: AnyObject, Sendable {
    var pid: Int32 { get }
    /// Sends the 4-byte big-endian length and the YAML to the engine's stdin and keeps the pipe open: EOF is the
    /// engine's cue to stop.
    func writeConfig(_ yaml: Data) throws
    /// Closes stdin, sends SIGTERM, waits up to 2 s, then SIGKILL. Returns once the process is gone. Idempotent.
    func terminate()
}

public protocol EngineSpawning: Sendable {
    /// Starts the engine with `utun` as fd 3. `onExit` runs once, on any thread, with the exit status.
    func spawn(executable: String, utun: UtunDevice, onExit: @escaping @Sendable (Int32) -> Void) throws -> any EngineProcess
}

public protocol DynamicStoring: Sendable {
    /// `pattern` is a regular expression, as for SCDynamicStoreCopyKeyList.
    func keys(matching pattern: String) throws -> [String]
    func value(forKey key: String) throws -> PlistValue?
    /// Adds a key that disappears with this session. Throws when the key already exists: the underlying call only
    /// adds, and a FALSE return must never be ignored.
    func addTemporary(key: String, value: PlistValue) throws
    /// Removing a key that is already gone is not an error.
    func remove(key: String) throws
    /// Calls `handler` whenever one of `keys` changes.
    func watch(keys: [String], handler: @escaping @Sendable () -> Void) throws
}

public struct ServiceInfo: Equatable, Sendable {
    public var id: String
    public var name: String
    public var enabled: Bool
    public var bsdDevice: String?
    public var interfaceType: String?

    public init(id: String, name: String, enabled: Bool, bsdDevice: String?, interfaceType: String?) {
        self.id = id
        self.name = name
        self.enabled = enabled
        self.bsdDevice = bsdDevice
        self.interfaceType = interfaceType
    }
}

/// One open SCPreferences session. The calls are the real ones' shape so the real implementation stays thin.
public protocol ProxyPreferencesSession: AnyObject {
    func lock() throws
    func unlock()
    func services() throws -> [ServiceInfo]
    /// Is there a service with this id at all? Unlike `services()` it does not depend on the current Location's set.
    func serviceExists(_ serviceID: String) throws -> Bool
    /// The Proxies protocol's configuration, nil when the service has none.
    func proxies(of serviceID: String) throws -> [String: PlistValue]?
    func setProxies(_ value: [String: PlistValue]?, of serviceID: String) throws
    func commit() throws
    func apply() throws
}

public protocol ProxyPreferencesOpening: Sendable {
    func open() throws -> any ProxyPreferencesSession
}

public protocol JournalStoring: Sendable {
    func load() throws -> Journal?
    /// Cheap and side-effect free: is a journal there, and for how many services. An unreadable one counts as present.
    func status() -> JournalStatus
    /// Returns only after the bytes are on stable storage.
    func writeDurably(_ journal: Journal) throws
    func remove() throws
    /// Moves an unreadable journal aside (keeping the bytes) so it stops counting as pending.
    func quarantine() throws
    /// Is there a set-aside journal whose live proxy state nobody has checked yet? It outlives the process, so a second
    /// enable, a tunnel.up or a restore after a restart still knows the settings may be Greed's.
    func hasUnacknowledgedQuarantine() -> Bool
    /// The live settings were checked: the set-aside files stay (renamed) for diagnosis but stop counting.
    func acknowledgeQuarantine() throws
    /// Is the journal one another format version wrote? It stays in place and no retry here can ever read it.
    func hasForeignVersion() -> Bool
}

extension JournalStoring {
    public func hasForeignVersion() -> Bool { false }
}

public protocol PortOwnership: Sendable {
    /// Does `pid` hold a listening TCP socket on 127.0.0.1:`port`?
    func ownsLoopbackListener(pid: Int32, port: UInt16) -> Bool
}

public protocol InterfaceChecking: Sendable {
    func exists(_ name: String) -> Bool
}

public protocol ProcessLiveness: Sendable {
    func isAlive(pid: Int32) -> Bool
}

public protocol DNSProbing: Sendable {
    /// Sends an A query for a name that only the fake-IP resolver would answer and returns the first A record.
    func queryFakeIP(server: String, timeout: Double) throws -> String
}

public protocol HelperUninstalling: Sendable {
    /// Removes the installed files in the fixed list. Returns what it removed.
    func removeInstalledFiles() throws -> [String]
}

public protocol RestoreRecordStoring: Sendable {
    func load() -> RestoreRecord?
    func save(_ record: RestoreRecord) throws
    func clear()
}

public protocol ClockTimer: Sendable {
    func cancel()
}

public protocol HelperClock: Sendable {
    /// Monotonic seconds. Never goes backwards and does not jump with the wall clock.
    func now() -> Double
    func wallClock() -> Date
    /// Runs `work` on the helper's queue after `seconds`.
    func schedule(after seconds: Double, _ work: @escaping @Sendable () -> Void) -> any ClockTimer
    /// Blocks the helper's queue. Used only for short readiness retries.
    func sleep(_ seconds: Double)
}

public struct PeerIdentity: Equatable, Sendable {
    public var uid: UInt32
    public var pid: Int32
    public init(uid: UInt32, pid: Int32) {
        self.uid = uid
        self.pid = pid
    }
}

public protocol PeerCredentialReading: Sendable {
    func read(fd: Int32) throws -> PeerIdentity
}

/// Everything privileged or environmental the helper touches.
public struct HelperBackends: Sendable {
    public var commands: any CommandRunning
    public var utun: any UtunOpening
    public var engine: any EngineSpawning
    public var store: any DynamicStoring
    public var preferences: any ProxyPreferencesOpening
    public var journal: any JournalStoring
    public var ports: any PortOwnership
    public var interfaces: any InterfaceChecking
    public var processes: any ProcessLiveness
    public var dns: any DNSProbing
    public var uninstaller: any HelperUninstalling
    public var clock: any HelperClock
    public var restoreRecords: any RestoreRecordStoring

    public init(
        commands: any CommandRunning, utun: any UtunOpening, engine: any EngineSpawning, store: any DynamicStoring,
        preferences: any ProxyPreferencesOpening, journal: any JournalStoring, ports: any PortOwnership,
        interfaces: any InterfaceChecking, processes: any ProcessLiveness, dns: any DNSProbing,
        uninstaller: any HelperUninstalling, clock: any HelperClock, restoreRecords: any RestoreRecordStoring
    ) {
        self.commands = commands
        self.utun = utun
        self.engine = engine
        self.store = store
        self.preferences = preferences
        self.journal = journal
        self.ports = ports
        self.interfaces = interfaces
        self.processes = processes
        self.dns = dns
        self.uninstaller = uninstaller
        self.clock = clock
        self.restoreRecords = restoreRecords
    }
}
#endif
