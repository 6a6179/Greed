import AppKit
import Foundation
import GreedHelperProtocol
import GreedLink
import GreedProtocol
import Observation
import OSLog

/// Everything the menu and the Diagnostics window show. The link logic lives in `LinkSupervisor` and the helper
/// conversation in `HelperClient`; this class decides when each runs and turns their output into UI state.
///
/// Mode changes run one at a time through `enqueue`, so a quick second click waits for the first to finish instead of
/// racing it.
@MainActor @Observable
final class AppModel {
    struct ProbeRecord: Identifiable, Equatable {
        let id: Int
        let at: Date
        let state: PhoneState
        let milliseconds: Double?
        let detail: String?
    }

    enum EgressCheck: Equatable {
        case idle
        case running
        case found(String)
        case unavailable(String)
    }

    static let preferredUDIDKey = "greed.preferredUDID"
    static let killSwitchKey = "greed.killSwitch"
    static let lanFallbackKey = "greed.lanFallback"
    private static let historyLimit = 200

    // The link.
    private(set) var snapshot: LinkSnapshot?
    private(set) var startError: String?
    private(set) var history: [ProbeRecord] = []
    private(set) var egress = EgressCheck.idle
    private(set) var selftestText: String?
    private(set) var chromeError: String?
    private(set) var preferredUDID: String?

    // Modes and the helper.
    private(set) var mode = Mode.off
    private(set) var switchingTo: Mode?
    var helperSetup: HelperSetup
    /// False when the installed helper files are not the ones this app carries: an update would change something.
    var helperMatchesBundle = true
    var helperCompatible = true
    private(set) var helperVersion: String?
    private(set) var helperState: HelperState?
    var macFacts = MacFacts.unknown
    private(set) var transientNotices: [Notice] = []
    private(set) var dismissedNotices: Set<String> = []
    var killSwitch: Bool {
        didSet { UserDefaults.standard.set(killSwitch, forKey: Self.killSwitchKey) }
    }
    var lanFallback: Bool {
        didSet {
            UserDefaults.standard.set(lanFallback, forKey: Self.lanFallbackKey)
            if oldValue != lanFallback { restartForwardingForNewSettings() }
        }
    }

    // The helper window.
    var helperPlan: HelperPlan?
    var helperPlanProblem: String?
    var helperDryRun: String?
    var helperOperation = HelperOperation.idle

    enum HelperOperation: Equatable {
        case idle
        case running(String)
        case finished(String)
        case failed(String)
    }

    let endpoint: HelperEndpoint
    let bundleHasHelperFiles: Bool

    var isOn: Bool { mode != .off }

    var presentation: Presentation {
        .make(Presentation.Input(
            mode: mode, switchingTo: switchingTo, startError: startError, snapshot: snapshot, helperState: helperState,
            rememberedExpiry: signingMemory.expiry(forDevice: snapshot?.selectedUDID), killSwitch: killSwitch))
    }

    /// One line about a system-wide mode that cannot be switched on, unless the header already says what is wrong.
    var modeAdvice: ModeAdvice? {
        ModeAdvice.make(system: availability(of: .systemProxy), tunnel: availability(of: .fullTunnel), glyph: presentation.glyph)
    }

    /// What the popover may show under the header, most important first.
    var alerts: [PopoverAlert] {
        PopoverAlerts.make(presentation: presentation, notices: notices, advice: modeAdvice)
    }

    var boundPort: UInt16? { snapshot?.forwarder.port }

    @ObservationIgnored var session: Session?
    @ObservationIgnored var client: HelperClient?
    @ObservationIgnored var clientEvents: Task<Void, Never>?
    @ObservationIgnored private var chain: Task<Void, Never>?
    @ObservationIgnored private var activations = ActivationGate()
    @ObservationIgnored private var activity: (any NSObjectProtocol)?
    @ObservationIgnored private var nextRecordID = 0
    @ObservationIgnored private var wakeObserver: (any NSObjectProtocol)?
    @ObservationIgnored var signalSources: [DispatchSourceSignal] = []
    @ObservationIgnored var lastDumpedSignature = ""
    @ObservationIgnored let dumpsState = UserDefaults.standard.bool(forKey: "greed.dumpState")
    /// The last effective signing expiry seen per iPhone, for the day its app no longer starts.
    private(set) var signingMemory = SigningMemory.load()
    @ObservationIgnored let logger = Logger(subsystem: "app.greed.mac", category: "state")
    /// Failures are logged at a level the unified log keeps. The state dump above is info and is not kept.
    @ObservationIgnored let modeLogger = Logger(subsystem: "app.greed.mac", category: "mode")
    /// The last failed starts and refusals, so a retry does not erase the first one. The full text lives only here;
    /// the unified log gets it as private.
    private(set) var recentFailures = ProblemList()
    @ObservationIgnored private var phoneUnavailableSince: Date?
    @ObservationIgnored private var factsTick = 0

    final class Session {
        let supervisor: LinkSupervisor
        var runner: Task<Void, Never>?
        var ticker: Task<Void, Never>?
        init(supervisor: LinkSupervisor) { self.supervisor = supervisor }
    }

    init() {
        let defaults = UserDefaults.standard
        preferredUDID = defaults.string(forKey: Self.preferredUDIDKey)
        killSwitch = defaults.object(forKey: Self.killSwitchKey) as? Bool ?? true
        lanFallback = defaults.object(forKey: Self.lanFallbackKey) as? Bool ?? true
        let resolved = HelperEndpoint.resolve(environment: ProcessInfo.processInfo.environment)
        endpoint = resolved
        if case .development(let path) = resolved {
            helperSetup = .devOverride(path: path)
        } else {
            helperSetup = HelperSetup(HelperInstallation.detect())
        }
        bundleHasHelperFiles = HelperPlan.bundleHasFiles(bundle: Bundle.main.bundleURL)
        refreshHelperFreshness()
    }

    /// Called once at launch. `-greed.autostart YES` turns Greed on without a click, for scripted runs; `-greed.mode`
    /// (direct, proxy or tunnel) picks the mode it starts in.
    func bootstrap() {
        installSignalHandlers()
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                await self?.session?.supervisor.noteWake()
                self?.redetectHelper()
                self?.reconcileHelperAfterWake()
                await self?.refreshFacts()
            }
        }
        Task { await refreshFacts() }
        Task { await reportBootRecovery() }
        if UserDefaults.standard.bool(forKey: "greed.autostart") {
            select(UserDefaults.standard.string(forKey: "greed.mode").flatMap(Mode.init(argument:)) ?? .direct)
        }
        dumpIfChanged()
    }

    /// The Mac slept: the helper may have restored, died or lost the tunnel's network meanwhile. Ask it, and take the same
    /// paths a live loss would. Queued behind any switch in flight, and decided against the mode at that point.
    private func reconcileHelperAfterWake() {
        guard mode.needsHelper else { return }
        enqueue {
            guard self.mode.needsHelper else { return }
            let current = self.client
            // A short timeout: this job sits on the mode queue, and Off or a mode switch waits behind it.
            func ask() async -> WakeReconcile.Answer {
                if let current, let state = try? await current.status(timeout: WakeReconcile.statusTimeoutSeconds) { return .state(state) }
                return .gone
            }
            let action = await WakeReconcile.decideConfirmed(mode: self.mode, answer: await ask()) {
                try? await Task.sleep(for: .seconds(WakeReconcile.recheckDelaySeconds))
                return await ask()
            }
            switch action {
            case .nothing:
                break
            case .connectionLost:
                // The failed status call also reports the loss on the event stream, and that handler may have run
                // during the wait. Decide against what is true now, or a second notice would name the wrong mode.
                let stillCurrent = current.map { self.client === $0 } ?? false
                switch WakeReconcile.lossPath(clientStillCurrent: stillCurrent, modeNow: self.mode) {
                case .viaClient:
                    if let current { self.handle(.connectionLost("the helper did not answer after the Mac woke"), from: current) }
                case .announce:
                    let was = self.mode
                    self.mode = .direct
                    self.post(NoticeFactory.connectionLost("the helper is not connected", record: nil, mode: was))
                case .alreadyHandled:
                    break
                }
            case .endedByHelper(let record):
                if let current, self.client === current { self.handle(.modeEndedByHelper(record), from: current) }
            case .restoreAndWarn(let problem):
                let clean = await self.disconnectHelper()
                self.post(NoticeFactory.wakeProblem(problem, restoredCleanly: clean))
            }
        }
    }

    /// Called whenever the menu opens: what is installed and what is on the network can change while it is closed.
    func menuOpened() {
        redetectHelper()
        Task { await refreshFacts() }
    }

    // MARK: Choosing a mode

    func availability(of target: Mode) -> Availability {
        ModeRules.availability(of: target, context())
    }

    func context() -> ModeContext {
        ModeContext(
            helper: helperSetup, helperCompatible: helperCompatible, bundleHasHelperFiles: bundleHasHelperFiles, mac: macFacts,
            phone: isOn ? ModeRules.readiness(of: snapshot) : .unknown
        )
    }

    /// The one entry point for every mode change, from the menu, the toggle and scripted runs.
    func select(_ target: Mode) {
        switch target {
        case .off, .direct:
            // Whatever is still waiting for the phone is abandoned now, not after it finishes: the request behind it in
            // the queue would otherwise wait out the 15 s verdict, then run after the tunnel had been raised.
            abandonPendingActivation()
            enqueue { await (target == .off ? self.shutdown() : self.goDirect()) }
        case .systemProxy, .fullTunnel:
            let ticket = activations.begin()
            enqueue { await self.activate(target, generation: ticket) }
        }
    }

    /// Abandoning makes an activation that has not reached the helper yet stop at its next check.
    private func abandonPendingActivation() { activations.abandon() }

    private func isStale(_ ticket: Int) -> Bool { Task.isCancelled || !activations.isCurrent(ticket) }

    func turnOn() { select(.direct) }
    func turnOff() { select(.off) }

    private func enqueue(_ body: @escaping @MainActor () async -> Void) {
        let previous = chain
        chain = Task {
            await previous?.value
            await body()
        }
    }

    /// Closes the listener and waits until it is closed. Quit calls this before exiting.
    func shutdown() async {
        // The network goes back first, while the listener still exists: a proxy setting pointing at a closed port is worse
        // than one pointing at an open one.
        await disconnectHelper()
        guard let current = session else {
            mode = .off
            return
        }
        session = nil
        mode = .off
        switchingTo = nil
        snapshot = nil
        egress = .idle
        phoneUnavailableSince = nil
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
        activity = nil
        current.runner?.cancel()
        current.ticker?.cancel()
        await current.runner?.value
        await current.supervisor.stop()
        dumpIfChanged()
    }

    func quit() {
        chain?.cancel()
        let pending = chain
        Task {
            await pending?.value
            await shutdown()
            NSApplication.shared.terminate(nil)
        }
    }

    private func goDirect() async {
        if mode == .off {
            startForwarding()
        } else if mode.needsHelper {
            await disconnectHelper()
            mode = .direct
        }
        dumpIfChanged()
    }

    // MARK: Forwarding

    private func startForwarding() {
        guard session == nil else { return }
        var lan = LanOptions()
        lan.enabled = lanFallback
        lan.monitorBypass = true
        if let directory = Self.pairingDirectory { lan.store = PairingStore(directory: directory) }
        let supervisor = LinkSupervisor(configuration: LinkConfiguration(preferredUDID: preferredUDID, lan: lan, networkChanges: { SystemNetworkChanges.stream() }))
        let current = Session(supervisor: supervisor)
        session = current
        mode = .direct
        startError = nil
        snapshot = nil
        egress = .idle
        // Without this App Nap throttles the app's timers while it sits in the menu bar, and the probe slows down.
        activity = ProcessInfo.processInfo.beginActivity(
            options: .userInitiatedAllowingIdleSystemSleep, reason: "Forwarding traffic to the iPhone"
        )
        current.runner = Task {
            do {
                try await supervisor.start()
            } catch {
                fail(current, error)
                return
            }
            for await next in await supervisor.snapshots() { apply(next, from: current) }
        }
        current.ticker = Task {
            // Rates and byte counts change between probes; the supervisor only publishes on events.
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                apply(await supervisor.current(), from: current)
            }
        }
        dumpIfChanged()
    }

    /// `GREED_PAIRING_DIR` keeps a scripted run from writing a stand-in phone's pairing into the real Application Support.
    private static var pairingDirectory: URL? {
        guard let path = ProcessInfo.processInfo.environment["GREED_PAIRING_DIR"], path.hasPrefix("/"), !path.contains("..") else { return nil }
        return URL(fileURLWithPath: path, isDirectory: true)
    }

    /// LAN settings are fixed when the supervisor is built, so a change restarts it. A privileged mode stays up through
    /// the restart only because the helper sees the same listener come back; to be safe it is taken down first.
    private func restartForwardingForNewSettings() {
        guard isOn else { return }
        enqueue {
            // Decided when it runs, not when it was asked: an Off that ran first must stay off, and a mode switched on
            // ahead of this must be reported as the one that is taken down.
            guard let restart = ModeTransitions.restart(modeWhenRun: self.mode) else { return }
            await self.shutdown()
            self.startForwarding()
            if let was = restart.announceRemoved {
                self.post(Notice(
                    id: "settings-restart", severity: .info, title: "Greed restarted its link",
                    body: "Changing LAN fallback restarts the link, so \(was.title) was switched off. Turn it on again.", actions: [.dismiss]
                ))
            }
        }
    }

    private func fail(_ current: Session, _ error: any Error) {
        guard session === current else { return }
        let text: String
        if case LinkForwarder.StartError.noFreePort(let first, let tried, _) = error {
            text = "Ports \(first)-\(first + UInt16(tried - 1)) are in use. Quit what uses them."
        } else {
            text = "\(error)"
        }
        startError = text
        recordProblem(id: "start-failed", severity: .error, text: "Greed did not start: \(text)")
        session = nil
        mode = .off
        switchingTo = nil
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
        activity = nil
        current.ticker?.cancel()
        dumpIfChanged()
    }

    // MARK: Snapshots

    private func apply(_ next: LinkSnapshot, from current: Session) {
        guard session === current else { return }
        if next != snapshot { snapshot = next }
        if let at = next.lastProbeAt, at != history.last?.at {
            history.append(ProbeRecord(id: nextRecordID, at: at, state: next.state, milliseconds: next.lastProbeMilliseconds, detail: next.detail))
            nextRecordID += 1
            if history.count > Self.historyLimit { history.removeFirst(history.count - Self.historyLimit) }
        }
        if signingMemory.record(from: next) { signingMemory.save() }
        watchKillSwitch(next)
        factsTick += 1
        if factsTick % 30 == 0 { Task { await refreshFacts() } }
        dumpIfChanged()
    }

    /// With the kill switch on (the default) nothing happens here: the forwarder resets clients and the settings stay.
    /// With it off, a phone that stays unavailable gets the Mac its normal network back.
    private func watchKillSwitch(_ snapshot: LinkSnapshot) {
        guard mode.needsHelper, switchingTo == nil else {
            phoneUnavailableSince = nil
            return
        }
        if case .notServing = ModeRules.readiness(of: snapshot) {
            let since = phoneUnavailableSince ?? Date()
            phoneUnavailableSince = since
            if KillSwitchPolicy.shouldDisconnect(killSwitchOn: killSwitch, phoneUnavailableSince: since, now: Date()) {
                phoneUnavailableSince = nil
                let was = mode
                enqueue {
                    guard self.mode == was else { return }
                    let clean = await self.disconnectHelper()
                    self.mode = .direct
                    self.post(NoticeFactory.killSwitchOff(was: was, restoredCleanly: clean))
                }
            }
        } else {
            phoneUnavailableSince = nil
        }
    }

    func selectDevice(udid: String?) {
        preferredUDID = udid
        UserDefaults.standard.set(udid, forKey: Self.preferredUDIDKey)
        Task { await session?.supervisor.selectDevice(udid: udid) }
    }

    func probeNow() {
        Task { await session?.supervisor.probeNow() }
    }

    // MARK: Switching on a helper mode

    private func activate(_ target: Mode, generation: Int) async {
        if isStale(generation) { return }
        clearTransient(ids: ["previous-mode-removed", "restore-incomplete", "mode-failed", "conflict", "verify-failed", "no-primary", "port-not-owned", "busy", "unauthorized", "unavailable", "kill-switch-off", "connection-lost", "restored"])
        await refreshFacts()
        if let blocked = refuse(target) { post(blocked); return }

        if mode == .off { startForwarding() }
        switchingTo = target
        dumpIfChanged()
        defer {
            switchingTo = nil
            dumpIfChanged()
        }

        // A system-wide mode on top of a phone that cannot carry traffic would cut the Mac off at once.
        await waitForPhoneVerdict(generation: generation)
        if isStale(generation) { return }
        if let blocked = refuse(target) { post(blocked); return }
        guard let port = snapshot?.forwarder.port else {
            post(Notice(id: "mode-failed", severity: .error, title: "\(target.shortTitle) did not start", body: "The local proxy is not listening yet.", actions: [.retry(target), .dismiss]))
            return
        }

        let connected: HelperClient
        do {
            connected = try await connectHelper()
        } catch {
            if isStale(generation) { return }
            post(NoticeFactory.failed(error as? HelperClientError ?? .disconnected("\(error)"), mode: target))
            return
        }
        // Off or Direct was asked while the helper was being reached: nothing has changed on the Mac yet, so just leave.
        if isStale(generation) {
            if mode.needsHelper == false { endHelperSession(connected) }
            return
        }

        let previous = mode
        do {
            if mode.needsHelper, mode != target { _ = try await connected.restore() }
            let result: HelperResult
            switch target {
            case .systemProxy: result = try await connected.enableProxy(socksPort: port, extraBypass: [])
            default: result = try await connected.tunnelUp(socksPort: port)
            }
            helperState = result.state
            mode = target
            Task { await refreshFacts() }
        } catch {
            let failure = error as? HelperClientError ?? .disconnected("\(error)")
            modeLogger.error("mode \(target.rawValue, privacy: .public) failed: \(NoticeFactory.failureCode(failure), privacy: .public) \(String(describing: failure), privacy: .private)")
            post(NoticeFactory.failed(failure, mode: target))
            if previous.needsHelper, previous != target {
                // Switching takes the old mode down first, so "your network is as it was" does not hold.
                post(NoticeFactory.previousModeRemoved(previous))
            }
            if mode.needsHelper { mode = .direct }
            endHelperSession(connected)
        }
    }

    private func refuse(_ target: Mode) -> Notice? {
        guard case .unavailable(let reason, let action) = availability(of: target) else { return nil }
        var actions: [NoticeAction] = []
        switch action {
        case .installHelper?, .repairHelper?: actions.append(.installHelper)
        case .updateHelper?: actions.append(.updateHelper)
        case .switchTo(let other)?: actions.append(.switchTo(other))
        case nil: break
        }
        actions.append(.dismiss)
        return Notice(id: "unavailable", severity: .warning, title: "\(target.shortTitle) unavailable", body: reason, actions: actions)
    }

    private func waitForPhoneVerdict(generation: Int) async {
        let deadline = Date().addingTimeInterval(15)
        while Date() < deadline, !isStale(generation) {
            if session == nil { return }
            if ModeRules.readiness(of: snapshot) != .unknown { return }
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    private func connectHelper() async throws -> HelperClient {
        if let client { return client }
        let fresh = HelperClient(socketPath: endpoint.socketPath)
        client = fresh
        startEvents(of: fresh)
        do {
            let hello = try await fresh.connect()
            helperVersion = hello.helperVersion
            helperCompatible = hello.compatible
            helperState = hello.state
            guard hello.compatible else {
                endHelperSession(fresh)
                throw HelperClientError.versionMismatch(helper: hello.helperVersion, client: HelperProtocolInfo.version)
            }
            return fresh
        } catch {
            endHelperSession(fresh)
            throw error
        }
    }

    /// Puts the Mac's network back and hangs up. Always safe: restore is idempotent and EOF restores anyway. Returns
    /// whether the helper confirmed a clean restore; when it did not, the "may not be fully switched off" notice has
    /// been posted (except at quit, where the app exits before anyone could read it).
    @discardableResult
    func disconnectHelper() async -> Bool {
        guard let current = client else { return true }
        let was = mode
        var problem: String?
        do {
            let result = try await current.restore()
            if let report = result.restore, !report.errors.isEmpty || !report.proxyLeftAlone.isEmpty {
                problem = NoticeFactory.restoreSummary(RestoreRecord(reason: .requested, at: "", report: report))
            }
        } catch {
            problem = "Greed could not confirm that the helper put the network back (\(error)). The helper keeps trying on its own."
        }
        endHelperSession(current)
        if mode.needsHelper { mode = .direct }
        if let problem, was.needsHelper {
            post(NoticeFactory.restoreIncomplete(mode: was, problem: problem, restoreCommand: staleRestoreCommand))
            Task { await refreshFacts() }
            return false
        }
        return true
    }

    func endHelperSession(_ current: HelperClient) {
        guard client === current else {
            current.close()
            return
        }
        clientEvents?.cancel()
        clientEvents = nil
        current.close()
        client = nil
        helperState = nil
    }

    private func startEvents(of current: HelperClient) {
        clientEvents?.cancel()
        clientEvents = Task { [weak self] in
            for await event in current.events {
                guard let self, self.client === current else { return }
                self.handle(event, from: current)
            }
        }
    }

    private func handle(_ event: HelperClientEvent, from current: HelperClient) {
        switch event {
        case .state(let state):
            helperState = state
        case .modeEndedByHelper(let record):
            let was = mode
            endHelperSession(current)
            if was.needsHelper { mode = .direct }
            post(NoticeFactory.restoredByHelper(record, mode: was))
            if let record { UserDefaults.standard.set(record.at, forKey: Self.shownRestoreKey) }
        case .helperError(let body):
            post(NoticeFactory.failed(body, mode: mode))
        case .connectionLost(let reason):
            let was = mode
            endHelperSession(current)
            if was.needsHelper { mode = .direct }
            // During an activation the failed switch reports itself, and Direct has not stopped.
            if !ModeTransitions.reportsConnectionLoss(was: was, switching: switchingTo != nil) { break }
            let path = endpoint.socketPath
            Task {
                let record = await HelperClient.lastRestore(socketPath: path)
                post(NoticeFactory.connectionLost(reason, record: record, mode: was))
                if let record { UserDefaults.standard.set(record.at, forKey: Self.shownRestoreKey) }
            }
        }
        dumpIfChanged()
    }

    // MARK: Notices

    var notices: [Notice] {
        var list: [Notice] = []
        switch endpoint {
        case .development(let path): list.append(NoticeFactory.devHelper(path: path))
        case .rejected(let path, let why):
            list.append(Notice(id: "dev-helper-rejected", severity: .info, title: "\(HelperEndpoint.variable) ignored", body: "\(path): \(why).", actions: [.dismiss]))
        case .installed: break
        }
        list.append(contentsOf: transientNotices)
        if mode.needsHelper {
            if let n = NoticeFactory.liveConflict(helperState?.conflicts ?? []) { list.append(n) }
            if mode == .fullTunnel, let n = NoticeFactory.liveVerification(helperState?.verification) { list.append(n) }
        }
        let liveForwarder = snapshot.flatMap { $0.forwarder.phase == .listening ? $0.forwarder.port.map(Int.init) : nil }
        if mode != .systemProxy, switchingTo != .systemProxy,
           let n = NoticeFactory.staleProxy(
               macFacts.staleProxies, helperUsable: helperSetup.isUsable && helperCompatible, command: staleRestoreCommand,
               liveForwarderPort: liveForwarder, helperBusy: client != nil) {
            list.append(n)
        }
        if let n = NoticeFactory.helperProblem(helperSetup) { list.append(n) }
        return list.filter { !dismissedNotices.contains($0.id) }
    }

    /// Writes a problem to the unified log and keeps it for the Diagnostics window. The id and severity are public; the
    /// text is private because it can name network services.
    func recordProblem(id: String, severity: Notice.Severity, text: String) {
        let flat = ProblemList.oneLine(text)
        if severity == .error {
            modeLogger.error("problem \(id, privacy: .public): \(flat, privacy: .private)")
        } else {
            modeLogger.notice("problem \(id, privacy: .public) (\(severity.rawValue, privacy: .public)): \(flat, privacy: .private)")
        }
        recentFailures.add("\(id): \(flat)", at: Date())
    }

    func post(_ notice: Notice) {
        if notice.severity != .info {
            recordProblem(id: notice.id, severity: notice.severity, text: NoticeFactory.logDetail(for: notice))
        }
        dismissedNotices.remove(notice.id)
        transientNotices.removeAll { $0.id == notice.id }
        transientNotices.append(notice)
        dumpIfChanged()
    }

    func clearTransient(ids: [String]) {
        transientNotices.removeAll { ids.contains($0.id) }
    }

    func dismiss(_ notice: Notice) {
        transientNotices.removeAll { $0.id == notice.id }
        dismissedNotices.insert(notice.id)
        dumpIfChanged()
    }

    // MARK: Phone self-test

    /// The self-test body is defined by the phone build, so this reads it as loose JSON and looks for a public IP.
    func runSelftest() {
        guard egress != .running, let snapshot, let udid = snapshot.selectedUDID,
              let device = snapshot.devices.first(where: { $0.udid == udid })
        else {
            egress = .unavailable("No iPhone selected")
            return
        }
        egress = .running
        let client = PhoneClient(
            dialer: .usbmux(client: UsbmuxClient(), deviceID: device.deviceID, port: Wire.phoneProxyPort), deadline: 120
        )
        Task {
            do {
                let body = try await client.selftest()
                selftestText = Self.pretty(body)
                if let ip = Self.findPublicIP(in: body) {
                    egress = .found(ip)
                } else {
                    egress = .unavailable("The self-test reported no public IP")
                }
            } catch PhoneClientError.http(let status, _) where status == 501 {
                egress = .unavailable("This iPhone build has no self-test yet")
            } catch {
                egress = .unavailable("\(error)")
            }
        }
    }

    nonisolated static func findPublicIP(in body: [UInt8]) -> String? {
        guard let object = try? JSONSerialization.jsonObject(with: Data(body)) else { return nil }
        func search(_ value: Any) -> String? {
            if let dict = value as? [String: Any] {
                for key in dict.keys.sorted() {
                    if key.lowercased().contains("publicip"), let text = dict[key] as? String, !text.isEmpty { return text }
                }
                for key in dict.keys.sorted() { if let hit = search(dict[key]!) { return hit } }
            } else if let list = value as? [Any] {
                for item in list { if let hit = search(item) { return hit } }
            }
            return nil
        }
        return search(object)
    }

    private nonisolated static func pretty(_ body: [UInt8]) -> String {
        if let object = try? JSONSerialization.jsonObject(with: Data(body)),
           let data = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys]),
           let text = String(data: data, encoding: .utf8) { return text }
        return String(decoding: body, as: UTF8.self)
    }

    // MARK: Actions

    func copyProxyEnvironment() {
        guard let port = boundPort else { return }
        copyToPasteboard(ProxyEnvironment.text(port: port))
    }

    func copyToPasteboard(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    func openChrome() {
        guard let port = boundPort else { return }
        chromeError = nil
        Task {
            do { try await ChromeLauncher.launch(port: port) } catch { chromeError = "Could not start Chrome: \(error.localizedDescription)" }
        }
    }

    /// Removes the stored LAN pairing, so the next USB connection pairs again.
    func forgetPairing() {
        let store = Self.pairingDirectory.map { PairingStore(directory: $0) } ?? PairingStore()
        do {
            try store.remove()
            post(Notice(id: "pairing", severity: .info, title: "Pairing forgotten", body: "The next time the iPhone is attached over USB, Greed pairs again.", actions: [.dismiss]))
        } catch {
            post(Notice(id: "pairing", severity: .error, title: "Could not forget the pairing", body: "\(error)", actions: [.dismiss]))
        }
    }

    /// Runs a notice's button.
    func perform(_ action: NoticeAction, on notice: Notice) {
        switch action {
        case .dismiss: dismiss(notice)
        case .restoreStaleProxy: restoreStaleProxy()
        case .copy(_, let text): copyToPasteboard(text)
        case .switchTo(let target), .retry(let target):
            dismiss(notice)
            select(target)
        case .installHelper: prepareHelperPlan(.install)
        case .updateHelper: prepareHelperPlan(.update)
        case .openHelperWindow: prepareHelperPlan(HelperPlan.kinds(for: helperSetup, installedMatches: helperMatchesBundle).first ?? .install)
        }
    }
}
