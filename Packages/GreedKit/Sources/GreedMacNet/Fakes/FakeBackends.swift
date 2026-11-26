#if os(macOS)
import Foundation
import GreedHelperProtocol

/// Interfaces that exist in the fake world, shared by the utun, engine and interface-check fakes.
public final class FakeWorld: @unchecked Sendable {
    private let state = Guarded<Set<String>>([])
    private let engineHeld = Guarded<Set<String>>([])

    public init(interfaces: Set<String> = ["lo0", "en0"]) { state.with { $0 = interfaces } }

    public func add(_ name: String) { state.with { _ = $0.insert(name) } }
    public func remove(_ name: String) { state.with { _ = $0.remove(name) } }
    public func has(_ name: String) -> Bool { state.with { $0.contains(name) } }
    func holdByEngine(_ name: String) { engineHeld.with { _ = $0.insert(name) } }
    func releaseEngine(_ name: String) { engineHeld.with { _ = $0.remove(name) }; remove(name) }
    func helperClosed(_ name: String) { if !engineHeld.with({ $0.contains(name) }) { remove(name) } }
}

public final class FakeInterfaces: InterfaceChecking {
    private let world: FakeWorld
    public init(world: FakeWorld) { self.world = world }
    public func exists(_ name: String) -> Bool { world.has(name) }
}

public final class FakeCommandRunner: CommandRunning, @unchecked Sendable {
    private let log: OperationLog
    private let state = Guarded<(responses: [String: CommandResult], failing: Set<String>)>(([:], []))
    private let utunName: String

    public init(log: OperationLog, utunName: String = "utun9") {
        self.log = log
        self.utunName = utunName
        installHealthyDefaults()
    }

    public static func key(_ path: String, _ arguments: [String]) -> String {
        ([path] + arguments).joined(separator: " ")
    }

    public func setResponse(_ path: String, _ arguments: [String], _ result: CommandResult) {
        state.with { $0.responses[Self.key(path, arguments)] = result }
    }

    /// Makes the command exit 1.
    public func fail(_ path: String, _ arguments: [String]) {
        state.with { _ = $0.failing.insert(Self.key(path, arguments)) }
    }

    public func run(_ path: String, _ arguments: [String]) throws -> CommandResult {
        try CommandPolicy.check(path, arguments, scope: .helper)
        let key = Self.key(path, arguments)
        log.record("cmd \(key)")
        return state.with { s in
            if s.failing.contains(key) { return CommandResult(status: 1, stderr: "fake failure") }
            return s.responses[key] ?? CommandResult()
        }
    }

    /// A Mac where nothing else owns the default route or DNS and the tunnel, once up, is in charge.
    private func installHealthyDefaults() {
        let tool = CommandPolicy.self
        setResponse(tool.netstat, ["-rn", "-f", "inet"], CommandResult(stdout: """
            Routing tables

            Internet:
            Destination        Gateway            Flags               Netif Expire
            default            192.168.1.1        UGScg                 en0
            127                127.0.0.1          UCS                   lo0

            """))
        setResponse(tool.netstat, ["-rn", "-f", "inet6"], CommandResult(stdout: """
            Internet6:
            Destination                             Gateway                                 Flags               Netif Expire
            default                                 fe80::1%en0                             UGcg                  en0

            """))
        setResponse(tool.scutil, ["--dns"], CommandResult(stdout: """
            DNS configuration

            resolver #1
              nameserver[0] : \(TunnelAddressing.dnsV4)
              if_index : 17 (\(utunName))
              flags    : Request A records
              reach    : 0x00000002 (Reachable)
              order    : 100

            resolver #2
              domain   : local
              options  : mdns
              flags    : Request A records

            DNS configuration (for scoped queries)

            resolver #1
              nameserver[0] : 192.168.1.1
              if_index : 14 (en0)

            """))
        setResponse(tool.route, ["-n", "get", "1.1.1.1"], CommandResult(stdout: """
               route to: 1.1.1.1
            destination: default
                   mask: default
              interface: \(utunName)
                  flags: <UP,DONE,CLONING,STATIC,GLOBAL>

            """))
        setResponse(tool.ifconfig, [utunName], CommandResult(stdout: "\(utunName): flags=8051<UP,POINTOPOINT,RUNNING,MULTICAST> mtu 1500\n\tinet \(TunnelAddressing.localV4) --> \(TunnelAddressing.localV4) netmask 0xffffffff\n"))
    }
}

public final class FakeUtun: UtunOpening, @unchecked Sendable {
    private let log: OperationLog
    private let world: FakeWorld
    private let state = Guarded<(names: [String], nextFD: Int32, fail: Bool)>((Array(repeating: "utun9", count: 16), 1001, false))

    public init(log: OperationLog, world: FakeWorld) {
        self.log = log
        self.world = world
    }

    public func failNextOpen() { state.with { $0.fail = true } }

    public func open() throws -> UtunDevice {
        let (name, fd) = try state.with { s -> (String, Int32) in
            if s.fail {
                s.fail = false
                throw BackendError("fake utun open failed")
            }
            let name = s.names.isEmpty ? "utun99" : s.names.removeFirst()
            defer { s.nextFD += 1 }
            return (name, s.nextFD)
        }
        world.add(name)
        log.record("utun.open \(name)")
        return UtunDevice(fd: fd, name: name)
    }

    public func close(_ device: UtunDevice) {
        log.record("utun.close \(device.name)")
        world.helperClosed(device.name)
    }
}

public final class FakeEngineProcess: EngineProcess, @unchecked Sendable {
    public let pid: Int32
    private let log: OperationLog
    private let world: FakeWorld
    private let interface: String
    private let state = Guarded<(config: Data?, terminated: Bool, onExit: (@Sendable (Int32) -> Void)?, failWrite: Bool)>((nil, false, nil, false))

    init(pid: Int32, interface: String, log: OperationLog, world: FakeWorld, onExit: @escaping @Sendable (Int32) -> Void, failWrite: Bool) {
        self.pid = pid
        self.interface = interface
        self.log = log
        self.world = world
        state.with { $0.onExit = onExit; $0.failWrite = failWrite }
    }

    public var receivedConfig: Data? { state.with { $0.config } }

    public func writeConfig(_ yaml: Data) throws {
        if state.with({ $0.failWrite }) { throw BackendError("fake engine pipe closed") }
        state.with { $0.config = yaml }
        log.record("engine.writeConfig")
    }

    public func terminate() {
        let already = state.with { s -> Bool in
            let was = s.terminated
            s.terminated = true
            return was
        }
        guard !already else { return }
        log.record("engine.terminate")
        world.releaseEngine(interface)
    }

    /// The engine dies on its own.
    public func simulateExit(status: Int32 = 1) {
        let callback = state.with { s -> (@Sendable (Int32) -> Void)? in
            guard !s.terminated else { return nil }
            s.terminated = true
            return s.onExit
        }
        world.releaseEngine(interface)
        callback?(status)
    }
}

public final class FakeEngineSpawner: EngineSpawning, @unchecked Sendable {
    private let log: OperationLog
    private let world: FakeWorld
    private let state = Guarded<(processes: [FakeEngineProcess], nextPID: Int32, failSpawn: Bool, failWrite: Bool)>(([], 40_000, false, false))

    public init(log: OperationLog, world: FakeWorld) {
        self.log = log
        self.world = world
    }

    public func failNextSpawn() { state.with { $0.failSpawn = true } }
    public func failConfigWrite() { state.with { $0.failWrite = true } }
    public var processes: [FakeEngineProcess] { state.with { $0.processes } }
    public var last: FakeEngineProcess? { processes.last }

    public func spawn(executable: String, utun: UtunDevice, onExit: @escaping @Sendable (Int32) -> Void) throws -> any EngineProcess {
        let (pid, failWrite) = try state.with { s -> (Int32, Bool) in
            if s.failSpawn {
                s.failSpawn = false
                throw BackendError("fake spawn failed")
            }
            s.nextPID += 1
            return (s.nextPID, s.failWrite)
        }
        log.record("engine.spawn \(executable) fd3=\(utun.name)")
        world.holdByEngine(utun.name)
        let process = FakeEngineProcess(pid: pid, interface: utun.name, log: log, world: world, onExit: onExit, failWrite: failWrite)
        state.with { $0.processes.append(process) }
        return process
    }
}

public final class FakeDynamicStore: DynamicStoring, @unchecked Sendable {
    private let log: OperationLog
    private let state = Guarded<(values: [String: PlistValue], failAdd: Bool, handlers: [@Sendable () -> Void], autoPrimary: Bool, savedPrimary: PlistValue?)>(([:], false, [], true, nil))

    public init(log: OperationLog, autoPrimary: Bool = true) {
        self.log = log
        state.with { $0.autoPrimary = autoPrimary }
    }

    /// Puts a value in without logging: scenario setup.
    public func seed(_ key: String, _ value: PlistValue) { state.with { $0.values[key] = value } }

    /// Gives the fake Mac a primary network service, as a Mac on Wi-Fi has.
    public func seedPrimaryService(id: String = "SVC-WIFI", interface: String = "en0") {
        seed(DynamicStoreKeys.globalIPv4, .dict(["PrimaryService": .string(id), "PrimaryInterface": .string(interface)]))
    }
    public func rawValue(_ key: String) -> PlistValue? { state.with { $0.values[key] } }
    public var allKeys: [String] { state.with { Array($0.values.keys).sorted() } }
    public func failNextAdd() { state.with { $0.failAdd = true } }

    /// Simulates a `State:/Network/Global/...` change notification.
    public func fireChange() {
        let handlers = state.with { $0.handlers }
        for handler in handlers { handler() }
    }

    public func keys(matching pattern: String) throws -> [String] {
        log.record("store.keys")
        guard let regex = try? NSRegularExpression(pattern: "^(?:\(pattern))$") else { throw BackendError("bad pattern") }
        return state.with { s in
            s.values.keys.filter { regex.firstMatch(in: $0, range: NSRange($0.startIndex..., in: $0)) != nil }.sorted()
        }
    }

    public func value(forKey key: String) throws -> PlistValue? {
        log.record("store.get \(key)")
        return state.with { $0.values[key] }
    }

    public func addTemporary(key: String, value: PlistValue) throws {
        log.record("store.add \(key)")
        try state.with { s in
            if s.failAdd {
                s.failAdd = false
                throw BackendError("SCDynamicStoreAddTemporaryValue returned false")
            }
            guard s.values[key] == nil else { throw BackendError("SCDynamicStoreAddTemporaryValue returned false: key exists") }
            s.values[key] = value
            if s.autoPrimary, let parts = DynamicStoreKeys.split(serviceKey: key), parts.proto == "IPv4",
                value.dictValue?["OverridePrimary"] == .int(1) {
                s.savedPrimary = s.values[DynamicStoreKeys.globalIPv4]
                s.values[DynamicStoreKeys.globalIPv4] = .dict([
                    "PrimaryService": .string(parts.id),
                    "PrimaryInterface": value.dictValue?["InterfaceName"] ?? .string(""),
                ])
            }
        }
    }

    public func remove(key: String) throws {
        log.record("store.remove \(key)")
        state.with { s in
            s.values[key] = nil
            if s.autoPrimary, let parts = DynamicStoreKeys.split(serviceKey: key), parts.proto == "IPv4",
                s.values[DynamicStoreKeys.globalIPv4]?.dictValue?["PrimaryService"]?.stringValue == parts.id {
                s.values[DynamicStoreKeys.globalIPv4] = s.savedPrimary
                s.savedPrimary = nil
            }
        }
    }

    public func watch(keys: [String], handler: @escaping @Sendable () -> Void) throws {
        log.record("store.watch")
        state.with { $0.handlers.append(handler) }
    }
}

public final class FakeProxyPreferences: ProxyPreferencesOpening, @unchecked Sendable {
    fileprivate let log: OperationLog
    fileprivate let state = Guarded<(services: [ServiceInfo], committed: [String: [String: PlistValue]], failLock: Int, failCommit: Bool, commits: Int)>(([], [:], 0, false, 0))

    public init(log: OperationLog, services: [ServiceInfo] = FakeProxyPreferences.defaultServices) {
        self.log = log
        state.with { $0.services = services }
    }

    public static let defaultServices = [
        ServiceInfo(id: "SVC-WIFI", name: "Wi-Fi", enabled: true, bsdDevice: "en0", interfaceType: "IEEE80211"),
        ServiceInfo(id: "SVC-USB", name: "USB 10/100/1000 LAN", enabled: true, bsdDevice: "en5", interfaceType: "Ethernet"),
        ServiceInfo(id: "SVC-VPN", name: "Corp VPN", enabled: true, bsdDevice: nil, interfaceType: "VPN"),
        ServiceInfo(id: "SVC-OFF", name: "Thunderbolt Bridge", enabled: false, bsdDevice: "bridge0", interfaceType: "Bridge"),
    ]

    public var services: [ServiceInfo] {
        get { state.with { $0.services } }
        set { state.with { $0.services = newValue } }
    }

    /// The stored (committed) Proxies dictionary; tests edit it to play the user.
    public func committed(_ id: String) -> [String: PlistValue]? { state.with { $0.committed[id] } }
    public func setCommitted(_ id: String, _ value: [String: PlistValue]?) { state.with { $0.committed[id] = value } }
    /// Deletes a service outright: gone from the set and from the stored configuration.
    public func deleteService(_ id: String) { state.with { $0.services.removeAll { $0.id == id }; $0.committed[id] = nil } }
    public var commitCount: Int { state.with { $0.commits } }
    /// The next `times` locks fail, whoever asks.
    public func failNextLock(times: Int = 1) { state.with { $0.failLock = times } }
    public func failNextCommit() { state.with { $0.failCommit = true } }
    fileprivate let lockGrace = Guarded<Int>(0)
    /// The next `successes` locks work, then the following `times` fail.
    public func failLock(afterSuccesses successes: Int, times: Int = 1) {
        lockGrace.with { $0 = successes }
        state.with { $0.failLock = times }
    }

    public func open() throws -> any ProxyPreferencesSession {
        log.record("prefs.open")
        return FakeProxySession(owner: self, staged: state.with { $0.committed })
    }
}

final class FakeProxySession: ProxyPreferencesSession {
    private let owner: FakeProxyPreferences
    private var staged: [String: [String: PlistValue]]
    private var locked = false

    init(owner: FakeProxyPreferences, staged: [String: [String: PlistValue]]) {
        self.owner = owner
        self.staged = staged
    }

    func lock() throws {
        owner.log.record("prefs.lock")
        let spared = owner.lockGrace.with { g -> Bool in
            if g > 0 { g -= 1; return true }
            return false
        }
        if !spared {
            try owner.state.with { s in
                if s.failLock > 0 {
                    s.failLock -= 1
                    throw BackendError("SCPreferencesLock failed")
                }
            }
        }
        locked = true
    }

    func unlock() {
        guard locked else { return }
        locked = false
        owner.log.record("prefs.unlock")
    }

    func services() throws -> [ServiceInfo] {
        owner.log.record("prefs.services")
        return owner.state.with { $0.services }
    }

    func serviceExists(_ serviceID: String) throws -> Bool {
        owner.state.with { s in s.services.contains { $0.id == serviceID } || s.committed[serviceID] != nil }
    }

    func proxies(of serviceID: String) throws -> [String: PlistValue]? {
        owner.log.record("prefs.proxies \(serviceID)")
        return staged[serviceID]
    }

    func setProxies(_ value: [String: PlistValue]?, of serviceID: String) throws {
        owner.log.record("prefs.set \(serviceID)")
        staged[serviceID] = value
    }

    func commit() throws {
        owner.log.record("prefs.commit")
        try owner.state.with { s in
            if s.failCommit {
                s.failCommit = false
                throw BackendError("SCPreferencesCommitChanges failed")
            }
            s.committed = staged
            s.commits += 1
        }
    }

    func apply() throws {
        owner.log.record("prefs.apply")
    }
}

public final class FakeJournalStore: JournalStoring, @unchecked Sendable {
    private let log: OperationLog
    private let state = Guarded<(journal: Journal?, unreadable: Bool, failWrite: Bool, quarantined: Bool)>((nil, false, false, false))
    private let unacknowledged = Guarded<Bool>(false)
    private let foreignVersion = Guarded<Int?>(nil)

    public init(log: OperationLog) { self.log = log }

    /// Another format version's journal: present, left in place, never readable.
    public func makeForeignVersion(_ version: Int = 99) { foreignVersion.with { $0 = version } }
    public func hasForeignVersion() -> Bool { foreignVersion.with { $0 != nil } }

    public var stored: Journal? { state.with { $0.journal } }
    public func setStored(_ journal: Journal?) { state.with { $0.journal = journal } }
    public func makeUnreadable() { state.with { $0.unreadable = true } }
    public func failNextWrite() { state.with { $0.failWrite = true } }

    public func load() throws -> Journal? {
        log.record("journal.load")
        if let version = foreignVersion.with({ $0 }) { throw JournalForeignVersion(version: version) }
        return try state.with { s in
            if s.unreadable { throw JournalUnreadable("journal is corrupt") }
            return s.journal
        }
    }

    public func status() -> JournalStatus {
        state.with { s in JournalStatus(present: s.journal != nil || s.unreadable || foreignVersion.with { $0 != nil }, serviceCount: s.journal?.entries.count ?? 0) }
    }

    public func writeDurably(_ journal: Journal) throws {
        log.record("journal.write fsync services=\(journal.entries.count)")
        try state.with { s in
            if s.failWrite {
                s.failWrite = false
                throw BackendError("journal write failed")
            }
            s.journal = journal
        }
    }

    public func remove() throws {
        log.record("journal.remove")
        state.with { $0.journal = nil; $0.unreadable = false }
    }

    public var quarantined: Bool { state.with { $0.quarantined } }

    public func quarantine() throws {
        log.record("journal.quarantine")
        state.with { $0.journal = nil; $0.unreadable = false; $0.quarantined = true }
        unacknowledged.with { $0 = true }
    }

    public func hasUnacknowledgedQuarantine() -> Bool { unacknowledged.with { $0 } }

    public func acknowledgeQuarantine() throws {
        log.record("journal.acknowledge")
        unacknowledged.with { $0 = false }
    }
}

public final class FakePortOwnership: PortOwnership {
    private let log: OperationLog
    private let state = Guarded<(owned: Set<String>, allowAll: Bool)>(([], true))

    public init(log: OperationLog) { self.log = log }

    /// By default every port counts as owned. `denyAll()` flips to an allow-list.
    public func denyAll() { state.with { $0.allowAll = false } }
    public func allowAll() { state.with { $0.allowAll = true } }
    public func setOwned(pid: Int32, port: UInt16, _ owned: Bool) {
        state.with { s in
            if owned { s.owned.insert("\(pid):\(port)") } else { s.owned.remove("\(pid):\(port)") }
        }
    }

    public func ownsLoopbackListener(pid: Int32, port: UInt16) -> Bool {
        log.record("port.check pid=\(pid) port=\(port)")
        return state.with { $0.allowAll || $0.owned.contains("\(pid):\(port)") }
    }
}

public final class FakeProcessLiveness: ProcessLiveness {
    private let alive = Guarded<Set<Int32>>([])
    public init(alive: Set<Int32> = []) { self.alive.with { $0 = alive } }
    public func setAlive(_ pid: Int32, _ value: Bool) { alive.with { if value { $0.insert(pid) } else { $0.remove(pid) } } }
    public func isAlive(pid: Int32) -> Bool { alive.with { $0.contains(pid) } }
}

public final class FakeDNSProbe: DNSProbing {
    private let log: OperationLog
    private let answer = Guarded<Result<String, BackendError>>(.success("198.19.0.1"))

    public init(log: OperationLog) { self.log = log }
    private let silentTries = Guarded<Int>(0)
    public func setAnswer(_ value: Result<String, BackendError>) { answer.with { $0 = value } }
    /// The next `count` queries get no answer, then the configured answer applies.
    public func stayQuiet(for count: Int) { silentTries.with { $0 = count } }

    public func queryFakeIP(server: String, timeout: Double) throws -> String {
        log.record("dns.probe \(server)")
        let silent = silentTries.with { tries -> Bool in
            guard tries > 0 else { return false }
            tries -= 1
            return true
        }
        if silent { throw BackendError("no DNS answer from \(server) within \(timeout) s") }
        return try answer.with { try $0.get() }
    }
}

public final class FakeUninstaller: HelperUninstalling {
    private let log: OperationLog
    public init(log: OperationLog) { self.log = log }

    public func removeInstalledFiles() throws -> [String] {
        log.record("uninstall.removeFiles")
        return []
    }
}

public final class FakeRestoreRecordStore: RestoreRecordStoring {
    private let state = Guarded<RestoreRecord?>(nil)
    public init(initial: RestoreRecord? = nil) { state.with { $0 = initial } }
    public var stored: RestoreRecord? { state.with { $0 } }
    public func load() -> RestoreRecord? { state.with { $0 } }
    public func save(_ record: RestoreRecord) throws { state.with { $0 = record } }
    public func clear() { state.with { $0 = nil } }
}

/// Time that moves only when told to. Timers fire in order as it advances.
public final class ManualClock: HelperClock, @unchecked Sendable {
    private final class Timer: ClockTimer, @unchecked Sendable {
        let due: Double
        let seq: Int
        let work: @Sendable () -> Void
        let cancelled = Guarded<Bool>(false)
        init(due: Double, seq: Int, work: @escaping @Sendable () -> Void) {
            self.due = due
            self.seq = seq
            self.work = work
        }
        func cancel() { cancelled.with { $0 = true } }
    }

    private let state = Guarded<(now: Double, timers: [Timer], seq: Int)>((0, [], 0))
    private let epoch: Date

    public init(epoch: Date = Date(timeIntervalSince1970: 1_800_000_000)) { self.epoch = epoch }

    public func now() -> Double { state.with { $0.now } }
    public func wallClock() -> Date { epoch.addingTimeInterval(now()) }

    public func schedule(after seconds: Double, _ work: @escaping @Sendable () -> Void) -> any ClockTimer {
        state.with { s in
            s.seq += 1
            let timer = Timer(due: s.now + seconds, seq: s.seq, work: work)
            s.timers.append(timer)
            return timer
        }
    }

    public func sleep(_ seconds: Double) { advance(by: seconds) }

    public var pendingTimerCount: Int { state.with { $0.timers.filter { !$0.cancelled.with { $0 } }.count } }

    public func advance(by seconds: Double) {
        let target = state.with { $0.now + seconds }
        while true {
            let next = state.with { s -> Timer? in
                s.timers.removeAll { $0.cancelled.with { $0 } }
                guard let t = s.timers.filter({ $0.due <= target }).min(by: { ($0.due, $0.seq) < ($1.due, $1.seq) }) else { return nil }
                s.timers.removeAll { $0 === t }
                s.now = max(s.now, t.due)
                return t
            }
            guard let timer = next else { break }
            timer.work()
        }
        state.with { $0.now = target }
    }
}

public struct FakeBackendSet: Sendable {
    public let backends: HelperBackends
    public let log: OperationLog
    public let world: FakeWorld
    public let commands: FakeCommandRunner
    public let utun: FakeUtun
    public let engine: FakeEngineSpawner
    public let store: FakeDynamicStore
    public let preferences: FakeProxyPreferences
    public let journal: FakeJournalStore
    public let ports: FakePortOwnership
    public let processes: FakeProcessLiveness
    public let dns: FakeDNSProbe
    public let uninstaller: FakeUninstaller
    public let clock: ManualClock
    public let restoreRecords: FakeRestoreRecordStore

    /// `ports` can be replaced (the dry-run daemon uses the real ownership check, which is read-only).
    public init(log: OperationLog = OperationLog(), clock: ManualClock = ManualClock(), ports: (any PortOwnership)? = nil) {
        self.log = log
        let world = FakeWorld()
        self.world = world
        self.clock = clock
        commands = FakeCommandRunner(log: log)
        utun = FakeUtun(log: log, world: world)
        engine = FakeEngineSpawner(log: log, world: world)
        store = FakeDynamicStore(log: log)
        preferences = FakeProxyPreferences(log: log)
        journal = FakeJournalStore(log: log)
        let fakePorts = FakePortOwnership(log: log)
        self.ports = fakePorts
        processes = FakeProcessLiveness()
        dns = FakeDNSProbe(log: log)
        uninstaller = FakeUninstaller(log: log)
        restoreRecords = FakeRestoreRecordStore()
        backends = HelperBackends(
            commands: commands, utun: utun, engine: engine, store: store, preferences: preferences, journal: journal,
            ports: ports ?? fakePorts, interfaces: FakeInterfaces(world: world), processes: processes, dns: dns,
            uninstaller: uninstaller, clock: clock, restoreRecords: restoreRecords)
    }
}
#endif
