#if os(iOS)
import Foundation
import GreedProtocol
import GreedProxy
import GreedSupport
import Observation

/// A suspension or device sleep the engine's heartbeat detected.
public struct SuspensionRecord: Sendable, Equatable, Identifiable {
    public var id: Int
    public var at: Date
    public var gapSeconds: Double
    public var deviceSlept: Bool
}

/// The one object the app talks to. It owns the proxy engine, the keepalive layers, the lifecycle journal, the
/// stored settings and the diagnostics, and it answers the control API through `PhoneControlProvider`.
///
/// Heavy work stays off the main actor: the engine runs on its own queue and probes are plain async calls.
@MainActor @Observable
public final class PhoneController {
    // MARK: Observable state

    public private(set) var isRunning = false
    public private(set) var isStarting = false
    public private(set) var startError: String?
    public private(set) var listener = ListenerStatus(state: .idle, bindStrategy: .loopbackOnly, restarts: 0)
    public private(set) var cellular: CellularStatus = .unknown
    public private(set) var sessions = SessionCounts(active: 0, total: 0, refused: 0)
    public private(set) var bytesUp: UInt64 = 0
    public private(set) var bytesDown: UInt64 = 0
    public private(set) var upBytesPerSecond = 0.0
    public private(set) var downBytesPerSecond = 0.0
    public private(set) var uptimeSeconds = 0.0
    public private(set) var lastSuspensionGapSeconds: Double?
    public private(set) var suspensionCount = 0
    public private(set) var deviceSleepCount = 0
    public private(set) var suspensions: [SuspensionRecord] = []
    public private(set) var hotspotActive = false
    /// Reads the interface counters. Tests replace it with a slow one to stop the controller during a sample.
    @ObservationIgnored public var hotspotSampler: @Sendable () async -> Bool = { await PhoneController.sampleHotspot() }
    public private(set) var warnings: [PhoneWarning] = []
    public private(set) var appState: AppState = .unknown
    public private(set) var lab: LabConfig
    public private(set) var security: SecurityConfig
    public private(set) var labMode: Bool
    public private(set) var openLanSecondsRemaining: Double?
    public private(set) var egressInterfaces: [String: UInt64] = [:]
    public private(set) var lastSelftest: SelftestReport?
    public private(set) var isRunningSelftest = false
    public private(set) var instanceID: String

    public let keepalive: KeepaliveCoordinator
    public let journal: LifecycleJournal
    public let log: LogStore
    public let isSimulator: Bool
    public let launch: LaunchOptions
    public let signing: SigningInfo

    // MARK: Internals

    @ObservationIgnored private let environment: PhoneEnvironment
    @ObservationIgnored private let engine: ProxyEngine
    @ObservationIgnored private let provider: PhoneControlProvider
    @ObservationIgnored private let collector: DiagnosticsCollector
    @ObservationIgnored private let pairingStore: PairingStore
    @ObservationIgnored private let settingsStore: PhoneSettingsStore
    @ObservationIgnored private let deadMan: DeadManNotifier
    @ObservationIgnored private var pairing: Pairing
    @ObservationIgnored private var heartbeatTask: Task<Void, Never>?
    @ObservationIgnored private var eventsTask: Task<Void, Never>?
    @ObservationIgnored private var engineQueue: Task<Void, Never>?
    private struct SelftestRun {
        var id: Int
        var task: Task<SelftestReport, Never>
        var includesSpeed: Bool
    }

    @ObservationIgnored private var selftestRun: SelftestRun?
    @ObservationIgnored private var selftestRuns = 0
    @ObservationIgnored private var engineWarnings: [String] = []
    @ObservationIgnored private var nextSuspensionID = 0
    @ObservationIgnored private var launched = false
    /// iOS reports background, inactive, active, so the state before `.active` is `.inactive`; this remembers the last
    /// state that was not.
    @ObservationIgnored private var lastSettledState: AppState = .unknown

    /// A suspension counts as recent for the warning banner this long.
    private static let recentSuspensionWindow: Double = 600

    public init(environment: PhoneEnvironment = .live(), engine: ProxyEngine? = nil) {
        self.environment = environment
        self.isSimulator = environment.isSimulator
        self.launch = environment.launch
        self.signing = environment.signing

        let log = LogStore(directory: environment.logDirectory)
        self.log = log
        let store = PhoneSettingsStore(defaults: environment.defaults)
        self.settingsStore = store
        let settings = environment.launch.smoke ? PhoneSettings.smoke : store.load(isSimulator: environment.isSimulator)
        self.lab = settings.lab
        self.security = settings.security
        self.labMode = environment.launch.labMode

        let pairingStore = PairingStore(directory: environment.pairingDirectory)
        self.pairingStore = pairingStore
        let pairing: Pairing
        do {
            pairing = try pairingStore.load()
        } catch {
            // Without a writable Application Support the phone still serves, but the identity dies with the process.
            pairing = Pairing(instanceID: UUID().uuidString.lowercased(), token: .generate())
            log.error("pairing", "could not persist pairing", fields: ["error": error.localizedDescription])
        }
        self.pairing = pairing
        self.instanceID = pairing.instanceID
        log.redaction = RedactionPolicy(hostnames: log.redaction.hostnames, secrets: [pairing.token.base64URL])

        let fields = PhoneStatusFields(
            appVersion: environment.appVersion, gitSHA: environment.gitSHA, isSimulator: environment.isSimulator,
            appState: .unknown, keepalive: KeepaliveStatus(), hotspotActive: false, bundleID: environment.signing.bundleID,
            signingExpiry: environment.signing.signingExpiry, backgroundModes: environment.signing.backgroundModes,
            profileExpiry: environment.signing.profileExpiry, certificateExpiry: environment.signing.certificateExpiry
        )
        let provider = PhoneControlProvider(log: log, fields: fields, labMode: environment.launch.labMode)
        self.provider = provider
        self.engine = engine ?? ProxyEngine(provider: provider, log: log)
        self.collector = DiagnosticsCollector(endpoints: environment.endpoints)
        self.keepalive = KeepaliveCoordinator(audit: environment.audit, smoke: environment.launch.smoke)
        self.journal = LifecycleJournal(
            log: log, markers: ExitMarkerStore(defaults: environment.defaults), persistsMarkers: !environment.launch.smoke
        )
        self.deadMan = DeadManNotifier(enabled: !environment.launch.smoke, log: log)

        var hooks = PhoneControlProvider.Hooks()
        hooks.labConfigApplied = { [weak self] lab in
            Task { @MainActor in self?.adoptLabFromAPI(lab) }
        }
        hooks.selftest = { [weak self] request, reply in
            Task { @MainActor in
                guard let self else { return }
                reply(await self.runSelftest(options: SelftestOptions(request)))
            }
        }
        provider.setHooks(hooks)
        keepalive.onChange = { [weak self] in self?.pushStatus() }
        pushStatus()
        refreshWarnings()
        startEventLoop()
    }

    // MARK: Launch

    /// Call once when the app finishes launching. Starts the journal, then resumes serving if the arguments ask for
    /// it or the previous process died while serving.
    public func launchApp() {
        guard !launched else { return }
        launched = true
        journal.start()
        // A smoke run writes no marker, but an earlier build did; left alone it would auto-resume the next real launch.
        if launch.smoke { ExitMarkerStore(defaults: environment.defaults).clear() }
        log.info("app", "launch", fields: [
            "version": environment.appVersion, "sha": environment.gitSHA, "simulator": String(isSimulator),
            "smoke": String(launch.smoke), "previousExit": journal.previousExit.rawValue,
        ])
        let resume = !launch.smoke && journal.previousMarker?.serving == true
        if launch.autostart || resume { start() }
    }

    public func scenePhaseChanged(_ state: AppState) {
        let wasBackground = lastSettledState == .background
        if state != .inactive { lastSettledState = state }
        appState = state
        journal.scenePhaseChanged(state)
        keepalive.foregroundChanged(state == .active)
        pushStatus()
        if state == .active {
            if isRunning {
                enqueueEngine { await $0.noteAppBecameActive() }
                if wasBackground { journal.record("resume", "returned to the foreground while serving") }
            }
            if isRunning || isStarting { Task { await deadMan.requestPermissionIfNeeded() } }
        }
    }

    // MARK: Start and stop

    public func start() {
        guard !isRunning, !isStarting else { return }
        isStarting = true
        startError = nil
        engineWarnings = []
        // Open is a one-hour, explicitly confirmed grant. It does not carry over into a later run of the proxy.
        if security.lanAccess == .open {
            security.lanAccess = .off
            if !launch.smoke { settingsStore.saveSecurity(security) }
            engineWarnings.append("Open LAN access was switched off. Turn it on again while Greed is running if you still want it.")
            log.info("security", "open LAN access dropped at start")
        }
        keepalive.start(lab.keepalive, isForeground: appState != .background)
        journal.servingChanged(true)
        let configuration = makeConfiguration()
        enqueueEngine { [weak self] engine in
            do {
                try await engine.start(configuration)
                await MainActor.run { self?.didStart() }
            } catch {
                await MainActor.run { self?.didFailToStart(error) }
            }
        }
        if appState != .background { Task { await deadMan.requestPermissionIfNeeded() } }
    }

    public func stop() {
        guard isRunning || isStarting else { return }
        isRunning = false
        isStarting = false
        heartbeatTask?.cancel()
        heartbeatTask = nil
        deadMan.cancel()
        keepalive.stop()
        journal.servingChanged(false)
        enqueueEngine { await $0.stop() }
        listener.state = .idle
        listener.port = nil
        sessions.active = 0
        upBytesPerSecond = 0
        downBytesPerSecond = 0
        // Both are sampled only while serving; keeping the last values would show a hotspot or cellular state that is stale.
        hotspotActive = false
        cellular = .unknown
        openLanSecondsRemaining = nil
        if security.lanAccess == .open {
            security.lanAccess = .off
            if !launch.smoke { settingsStore.saveSecurity(security) }
            log.info("security", "open LAN access switched off at stop")
        }
        pushStatus()
        refreshWarnings()
    }

    private func didStart() {
        guard isStarting else { return }
        isStarting = false
        isRunning = true
        heartbeatTask?.cancel()
        heartbeatTask = Task { [weak self] in await self?.runHeartbeat() }
    }

    private func didFailToStart(_ error: any Error) {
        isStarting = false
        startError = error.localizedDescription
        keepalive.stop()
        journal.servingChanged(false)
        log.error("app", "engine failed to start", fields: ["error": error.localizedDescription])
        refreshWarnings()
    }

    /// Engine calls from the main actor run one after another, so a quick Stop then Start cannot overtake itself.
    private func enqueueEngine(_ work: @escaping @Sendable (ProxyEngine) async -> Void) {
        let previous = engineQueue
        let engine = engine
        engineQueue = Task {
            await previous?.value
            await work(engine)
        }
    }

    private func makeConfiguration() -> ProxyConfiguration {
        ProxyConfiguration(
            port: environment.port, lab: lab, security: security, instanceID: pairing.instanceID, token: pairing.token,
            limits: environment.limits
        )
    }

    private func pushConfiguration() {
        guard isRunning || isStarting else { return }
        let configuration = makeConfiguration()
        enqueueEngine { await $0.update(configuration) }
    }

    // MARK: Settings

    /// Lab settings changed on the phone.
    public func updateLab(_ change: (inout LabConfig) -> Void) {
        var new = lab
        change(&new)
        guard new != lab else { return }
        lab = new
        persistLab()
        keepalive.update(new.keepalive)
        pushConfiguration()
        pushStatus()
        refreshWarnings()
    }

    /// Security settings. This is the only path that changes them: the API cannot.
    public func updateSecurity(_ change: (inout SecurityConfig) -> Void) {
        var new = security
        change(&new)
        guard new != security else { return }
        security = new
        if !launch.smoke { settingsStore.saveSecurity(new) }
        log.info("security", "changed", fields: ["lanAccess": new.lanAccess.rawValue, "bind": new.bindStrategy.rawValue, "targetGuard": String(new.targetGuardEnabled)])
        pushConfiguration()
        pushStatus()
    }

    public func setLabMode(_ on: Bool) {
        labMode = on
        provider.setLabMode(on)
        log.info("lab", on ? "lab mode on" : "lab mode off")
    }

    public func rotateToken() {
        do {
            pairing = try pairingStore.rotateToken()
        } catch {
            pairing = Pairing(instanceID: pairing.instanceID, token: .generate())
            log.error("pairing", "rotated token could not be saved", fields: ["error": error.localizedDescription])
        }
        log.redaction = RedactionPolicy(hostnames: log.redaction.hostnames, secrets: [pairing.token.base64URL])
        log.info("pairing", "token rotated")
        pushConfiguration()
    }

    /// Deletes the pairing, stored settings, the lifecycle marker and the logs, and returns to defaults.
    public func wipeData() {
        stop()
        try? pairingStore.wipe()
        settingsStore.wipe()
        ExitMarkerStore(defaults: environment.defaults).clear()
        log.removeAll()
        let defaults = launch.smoke ? PhoneSettings.smoke : PhoneSettings.defaults(isSimulator: isSimulator)
        lab = defaults.lab
        security = defaults.security
        lastSelftest = nil
        provider.setLastSelftest(nil)
        if let fresh = try? pairingStore.load() { pairing = fresh } else { pairing = Pairing(instanceID: UUID().uuidString.lowercased(), token: .generate()) }
        instanceID = pairing.instanceID
        log.redaction = RedactionPolicy(hostnames: log.redaction.hostnames, secrets: [pairing.token.base64URL])
        log.info("app", "data wiped")
        pushStatus()
        refreshWarnings()
    }

    private func persistLab() {
        if !launch.smoke { settingsStore.saveLab(lab) }
    }

    private func adoptLabFromAPI(_ new: LabConfig) {
        guard new != lab else { return }
        lab = new
        persistLab()
        keepalive.update(new.keepalive)
        log.info("lab", "config changed over the API", fields: ["egress": new.egressPolicy.rawValue, "ipv4Literal": new.ipv4LiteralStrategy.rawValue])
        pushStatus()
        refreshWarnings()
    }

    // MARK: Diagnostics

    /// Runs the self-test, or joins one already running. A run that skipped the speed test does not answer a request
    /// for one: that request waits for it to finish and then runs its own. The result is kept for the UI and for the
    /// log export.
    @discardableResult
    public func runSelftest(options requested: SelftestOptions = SelftestOptions()) async -> SelftestReport {
        let queued = ContinuousClock.now
        while let running = selftestRun {
            let report = await running.task.value
            finishSelftest(running.id, report)
            if !requested.includeSpeed || running.includesSpeed { return report }
        }
        // Time spent behind another run is part of the caller's 60 s control deadline, so it comes off the speed leg.
        var adjusted = requested
        if adjusted.includeSpeed {
            let waited = queued.duration(to: .now)
            adjusted.speedSeconds = Self.speedSecondsLeft(adjusted.speedSeconds, waited: Double(waited.components.seconds) + Double(waited.components.attoseconds) / 1e18)
        }
        let options = adjusted
        isRunningSelftest = true
        let context = SelftestContext(egressPolicy: lab.egressPolicy, cellular: cellular, isSimulator: isSimulator)
        let collector = collector
        let task = Task { await collector.runSelftest(context: context, options: options) }
        selftestRuns += 1
        let id = selftestRuns
        selftestRun = SelftestRun(id: id, task: task, includesSpeed: options.includeSpeed)
        let report = await task.value
        finishSelftest(id, report)
        return report
    }

    /// The speed leg's length after `waited` seconds in the queue, never below the shortest the control API allows.
    static func speedSecondsLeft(_ requested: Double, waited: Double) -> Double {
        max(Double(SelftestRequest.speedSecondsRange.lowerBound), requested - waited)
    }

    /// Every caller waiting on a run calls this when it ends; only the first does anything.
    private func finishSelftest(_ id: Int, _ report: SelftestReport) {
        guard selftestRun?.id == id else { return }
        selftestRun = nil
        isRunningSelftest = false
        lastSelftest = report
        provider.setLastSelftest(report)
        log.info("selftest", "finished", fields: ["seconds": String(format: "%.1f", report.durationSeconds), "violations": String(report.contexts.filter(\.violatesPin).count)])
    }

    /// Writes the shareable log to a temporary file and returns it. It contains the public IP; show `LogExport.warning`.
    public func makeLogExportFile() throws -> URL {
        let data = Data(provider.exportLog())
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(LogExport.fileName(generatedAt: Date()))
        try data.write(to: url, options: .atomic)
        return url
    }

    /// The log directory, visible in the Files app under Greed (file sharing is on). Rotated files, newest first.
    public var logFileURLs: [URL] { log.fileURLs }

    // MARK: Heartbeat and events

    private func runHeartbeat() async {
        var beats = 0
        while !Task.isCancelled {
            let snapshot = await engine.snapshot()
            if Task.isCancelled { return }
            ingest(snapshot)
            deadMan.beat(now: MonotonicClock.continuousSeconds())
            if beats % 5 == 0 {
                let sampled = await hotspotSampler()
                // stop() landed during the sample and already cleared the state; a stale value must not come back.
                if Task.isCancelled { return }
                hotspotActive = sampled
            }
            beats += 1
            keepalive.location.refreshLastUpdate()
            pushStatus()
            refreshWarnings()
            try? await Task.sleep(for: .seconds(1))
        }
    }

    @concurrent
    private static func sampleHotspot() async -> Bool {
        InterfaceInventory.isHotspotActive(InterfaceInventory.snapshot())
    }

    private func ingest(_ s: EngineSnapshot) {
        listener = s.listener
        cellular = s.cellular
        sessions = s.sessions
        bytesUp = s.bytesUp
        bytesDown = s.bytesDown
        upBytesPerSecond = s.upBytesPerSecond
        downBytesPerSecond = s.downBytesPerSecond
        uptimeSeconds = s.uptimeSeconds
        suspensionCount = s.suspensionCount
        deviceSleepCount = s.deviceSleepCount
        lastSuspensionGapSeconds = s.lastSuspensionGapSeconds
        openLanSecondsRemaining = s.openLanSecondsRemaining
        egressInterfaces = s.egressInterfaces
    }

    private func startEventLoop() {
        let events = engine.events
        eventsTask = Task { [weak self] in
            for await event in events {
                guard let self else { return }
                self.handle(event)
            }
        }
    }

    private func handle(_ event: EngineEvent) {
        switch event {
        case .listener(let status):
            listener = status
        case .cellular(let status):
            cellular = status
        case .suspension(let gap, let slept):
            nextSuspensionID += 1
            suspensions.append(SuspensionRecord(id: nextSuspensionID, at: Date(), gapSeconds: gap, deviceSlept: slept))
            if suspensions.count > 50 { suspensions.removeFirst(suspensions.count - 50) }
            lastSuspensionGapSeconds = gap
            journal.record(slept ? "device-sleep" : "suspension", "gap \(String(format: "%.1f", gap)) s", level: .warning)
        case .listenerRebuilt(let reason):
            journal.record("listener-rebuilt", reason)
        case .labConfig(let new):
            adoptLabFromAPI(new)
        case .lanAccessLapsed:
            security.lanAccess = .off
            engineWarnings.append("Open LAN access expired after an hour and was switched off.")
            log.info("security", "open LAN access lapsed")
        case .warning(let text):
            engineWarnings.append(text)
            if engineWarnings.count > 5 { engineWarnings.removeFirst(engineWarnings.count - 5) }
        }
        pushStatus()
        refreshWarnings()
    }

    // MARK: Derived

    private func pushStatus() {
        provider.setFields(PhoneStatusFields(
            appVersion: environment.appVersion, gitSHA: environment.gitSHA, isSimulator: isSimulator, appState: appState,
            keepalive: keepalive.status, hotspotActive: hotspotActive, bundleID: signing.bundleID,
            signingExpiry: signing.signingExpiry, backgroundModes: signing.backgroundModes,
            profileExpiry: signing.profileExpiry, certificateExpiry: signing.certificateExpiry
        ))
    }

    private func refreshWarnings() {
        var inputs = WarningInputs()
        inputs.running = isRunning
        inputs.lab = lab
        inputs.cellular = cellular
        inputs.listener = listener
        inputs.hotspotActive = hotspotActive
        inputs.audit = environment.audit
        inputs.keepalive = keepalive.status
        inputs.lowPowerMode = journal.lowPowerMode
        inputs.signingDaysRemaining = signing.daysUntilExpiry()
        inputs.signingEndsAt = signing.effectiveExpiryDate
        inputs.signingUnreadableCertificates = signing.profile?.unreadableCertificates ?? 0
        if let last = suspensions.last, Date().timeIntervalSince(last.at) < Self.recentSuspensionWindow {
            inputs.recentSuspensionSeconds = last.gapSeconds
        }
        inputs.engineWarnings = engineWarnings
        inputs.isSimulator = isSimulator
        inputs.smoke = launch.smoke
        let new = PhoneWarningBuilder.build(inputs)
        if new != warnings { warnings = new }
    }
}
#endif
