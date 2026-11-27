#if os(macOS)
import Foundation
import GreedProtocol
import Synchronization

public struct LinkConfiguration: Sendable {
    public var usbmux: UsbmuxClient
    public var phonePort: UInt16
    /// 0 picks any free port, which tests want; the app uses the default and falls back to the next free one.
    public var forwarderPort: UInt16
    /// The UDID remembered from an earlier choice. With none, the only attached USB device is used.
    public var preferredUDID: String?
    public var healthyInterval: Double
    /// Delays between probes while the phone is not answering, then the last one repeats. A paired phone that has not yet
    /// been found on the LAN is also retried on these, once per entry; after that the idle interval applies until a
    /// signal (a plug, an unplug, a wake, a requested probe) or a phone that answers gives the same tries again.
    public var unhealthyBackoff: [Double]
    /// How long to wait for a device to appear when none is attached and no event arrives.
    public var idleInterval: Double
    public var silenceDeadline: Double
    public var probeDeadline: Double
    /// LAN fallback and leak visibility. Off by default, so the USB behaviour is unchanged until the app asks.
    public var lan: LanOptions
    /// While a USB device is attached but silent and the LAN carries the traffic, how long to go between USB probes
    /// (a plug-in, an unplug or a wake probes at once).
    public var usbRecheckInterval: Double
    /// Failed probes in a row before a working Wi-Fi link counts as lost. A phone on the Wi-Fi link answers late far more
    /// often than one on a cable, and a lost link blocks all traffic, so it waits longer than USB's 2.
    public var lanFailureThreshold: Int
    /// Each element means "the Mac's network changed". It ends the loop's wait after a short settle (`networkSettle`), and
    /// no more often than every four settles. The closure is called on every
    /// start, because a stream cannot be restarted. Nil (the default) means nothing watches the network: the loop waits as
    /// before, and a Mac that has left the phone's network keeps retrying on `unhealthyBackoff`, so a tool that roams
    /// (greedctl) should not rely on `offNetworkInterval`.
    public var networkChanges: (@Sendable () -> AsyncStream<Void>)?
    /// How long a burst of network changes is let to settle before the loop is woken once. After a wake the next one waits
    /// four times this, so a flapping network is probed at most that often.
    public var networkSettle: Double
    /// With a network source set, how long to wait between checks once the Mac has left the phone's network and that has
    /// been confirmed. The Mac getting back onto the network is a change, which ends the wait; the phone moving onto the
    /// Mac's network is not, so this is also the longest that takes to be noticed.
    public var offNetworkInterval: Double

    public init(
        usbmux: UsbmuxClient = UsbmuxClient(), phonePort: UInt16 = Wire.phoneProxyPort,
        forwarderPort: UInt16 = Wire.macForwarderPort, preferredUDID: String? = nil, healthyInterval: Double = 5,
        unhealthyBackoff: [Double] = [0.5, 1, 2], idleInterval: Double = 10, silenceDeadline: Double = 2, probeDeadline: Double = 5,
        lan: LanOptions = LanOptions(), usbRecheckInterval: Double = 15, lanFailureThreshold: Int = 3,
        networkChanges: (@Sendable () -> AsyncStream<Void>)? = nil, networkSettle: Double = 0.5, offNetworkInterval: Double = 60
    ) {
        self.usbmux = usbmux
        self.phonePort = phonePort
        self.forwarderPort = forwarderPort
        self.preferredUDID = preferredUDID
        self.healthyInterval = healthyInterval
        self.unhealthyBackoff = unhealthyBackoff
        self.idleInterval = idleInterval
        self.silenceDeadline = silenceDeadline
        self.probeDeadline = probeDeadline
        self.lan = lan
        self.usbRecheckInterval = usbRecheckInterval
        self.lanFailureThreshold = lanFailureThreshold
        self.networkChanges = networkChanges
        self.networkSettle = networkSettle
        self.offNetworkInterval = offNetworkInterval
    }

    /// The first verdict waits for the first usbmux event, so a device that is already attached is not reported as missing.
    static let firstEventWait: Double = 2

    /// The longest the first probe pass can run before it decides: the wait for the first event, a USB probe, and (with
    /// LAN access on) a LAN cycle that tries the active address and then every candidate, plus a margin. Clients are held
    /// that long, so none is dialled over a route that has not proven itself.
    var firstDecisionBound: Double {
        let lanCycle = lan.enabled ? 2 * (lan.connectTimeout + lan.authDeadline) : 0
        return Self.firstEventWait + probeDeadline + lanCycle + 5
    }
}

public struct LinkDevice: Sendable, Equatable, Codable {
    public var deviceID: Int
    public var udid: String
    public var productID: Int?
}

/// Everything a menu bar UI needs, in one value.
public struct LinkSnapshot: Sendable, Equatable, Codable {
    /// False while usbmuxd cannot be reached.
    public var usbmuxReachable: Bool
    public var devices: [LinkDevice]
    public var selectedUDID: String?
    /// More than one device is attached and none is chosen.
    public var needsDeviceChoice: Bool
    /// A remembered choice names a phone that is not attached while another is. It is never swapped in silently, so
    /// the UI has to say why nothing is selected.
    public var chosenDeviceMissing = false
    public var state: PhoneState
    public var detail: String?
    /// The phone's last good status. Cleared once the phone stops answering.
    public var phone: StatusResponse?
    public var forwarder: LinkForwarder.Snapshot
    public var lastProbeAt: Date?
    public var lastProbeMilliseconds: Double?
    /// Which link carries traffic now: USB when a device is attached, else the LAN when paired and answering.
    public var link = LinkKind.none
    public var lan = LanStatus.disabled
    /// Hotspot and bypass warnings, computed from the phone's last status and the interface counters.
    public var warnings: [LinkWarning] = []
    /// The attached device `phone` was read from, or nil when there is no status or it came over the LAN. A status is only
    /// ever tied to a device through this, never through `selectedUDID`, which can already name another phone.
    public var phoneUDID: String?
    /// A USB device is attached but did not answer, and the LAN is carrying the traffic instead.
    public var usbSilent = false
    /// What the silent USB probe said, when it said anything.
    public var usbSilentDetail: String?
    /// The phone refused the LAN health check because it is at its connection limit. It is serving, so the link is kept.
    public var phoneAtConnectionLimit = false

    public var isSimulator: Bool { phone?.isSimulator ?? false }
}

/// Ties device selection, usbmux events, probing and the forwarder together and publishes the result.
///
/// Usable from a `@MainActor` app: `snapshots()` is an `AsyncStream` to iterate in a task, and every method can be
/// awaited from any actor.
public actor LinkSupervisor {
    private let configuration: LinkConfiguration
    nonisolated let forwarder: LinkForwarder
    /// Read by the forwarder's dial closure on another thread, so it lives outside the actor.
    private let dialTarget = DialTarget()
    private let lanState: LanState?
    private var linkKind = LinkKind.none

    private var devices: [Int: UsbmuxDevice] = [:]
    private var preferredUDID: String?
    private var usbmuxReachable = false
    private var tracker = HealthTracker()
    /// Where `tracker`'s outcomes come from: a USB device's UDID or "lan". A different source starts a fresh tracker.
    private var trackedSource: String?
    private var statusUDID: String?
    private static let lanSource = "lan"
    private var lastProbeAt: Date?
    private var lastProbeMilliseconds: Double?
    private var usbSilent = false
    private var usbSilentDetail: String?
    private var phoneAtLimit = false
    /// The last USB probe that failed while the LAN took over, so the LAN is not interrupted by a probe of a dead cable
    /// on every cycle.
    private var usbFailure: (deviceID: Int, outcome: ProbeOutcome, at: ContinuousClock.Instant)?
    private var subscribers: [Int: AsyncStream<LinkSnapshot>.Continuation] = [:]
    private var nextSubscriber = 0
    private var publishObserver: (@Sendable (LinkSnapshot) -> Void)?
    private var eventsTask: Task<Void, Never>?
    private var probeTask: Task<Void, Never>?
    private var networkTask: Task<Void, Never>?
    /// Whether the network source of the current start is still delivering. Replaced on every start.
    private var networkWatch = NetworkWatch()
    private let wakeup = Wakeup()
    private var started = false
    private var lastBoundPort: UInt16?
    private var startTask: Task<UInt16, any Error>?
    private var settled = false

    public init(configuration: LinkConfiguration = LinkConfiguration()) {
        self.configuration = configuration
        preferredUDID = configuration.preferredUDID
        lanState = configuration.lan.isActive ? LanState(options: configuration.lan) : nil
        let target = dialTarget
        let client = configuration.usbmux
        let port = configuration.phonePort
        // Until the first probe pass picks a route, a client would be accepted and then dropped by a dial with no route.
        forwarder = LinkForwarder(dialer: PhoneDialer(label: "selected link") { queue in
            switch target.value {
            case .none: throw UsbmuxError.badDevice
            case .usb(let id): return try await client.connect(deviceID: id, port: port, queue: queue)
            case .lan(let dialer): return try await dialer.dial(queue)
            }
        }, startUndecided: true)
        forwarder.holdLimit = configuration.firstDecisionBound
    }

    /// Starts the forwarder and the background work. Returns the forwarder's bound port.
    @discardableResult
    public func start() async throws -> UInt16 {
        // A second call must not reach the forwarder, which would refuse to bind again. One that arrives while the
        // first is still binding waits for it instead of binding a second listener.
        if started { return forwarder.snapshot().port ?? configuration.forwarderPort }
        if let startTask { return try await startTask.value }
        let task = Task { try await performStart() }
        startTask = task
        defer { startTask = nil }
        return try await task.value
    }

    private func performStart() async throws -> UInt16 {
        let bound = try await forwarder.start(preferredPort: configuration.forwarderPort)
        started = true
        lastBoundPort = bound
        let client = configuration.usbmux
        eventsTask = Task { [self] in
            for await event in client.events() { handle(event) }
        }
        networkWatch = NetworkWatch(live: configuration.networkChanges != nil)
        probeTask = Task { [self] in await probeLoop() }
        publish()
        return bound
    }

    public func stop() {
        eventsTask?.cancel()
        probeTask?.cancel()
        networkTask?.cancel()
        eventsTask = nil
        probeTask = nil
        networkTask = nil
        started = false
        forwarder.stop()
        // The next start() has no link decision either.
        forwarder.holdUntilDecided()
        // Stale device lists and health would otherwise be shown after a restart until the first event arrives.
        devices = [:]
        settled = false
        usbmuxReachable = false
        tracker = HealthTracker()
        trackedSource = nil
        statusUDID = nil
        lastProbeAt = nil
        lastProbeMilliseconds = nil
        linkKind = .none
        usbSilent = false
        usbSilentDetail = nil
        phoneAtLimit = false
        usbFailure = nil
        dialTarget.value = .none
        for continuation in subscribers.values { continuation.finish() }
        subscribers.removeAll()
    }

    public func snapshots() -> AsyncStream<LinkSnapshot> {
        let (stream, continuation) = AsyncStream.makeStream(of: LinkSnapshot.self, bufferingPolicy: .bufferingNewest(1))
        let id = nextSubscriber
        nextSubscriber += 1
        subscribers[id] = continuation
        continuation.onTermination = { [weak self] _ in
            Task { await self?.unsubscribe(id) }
        }
        continuation.yield(current())
        return stream
    }

    private func unsubscribe(_ id: Int) { subscribers[id] = nil }

    public func current() -> LinkSnapshot {
        let selection = selectedDevice()
        let choice = selection == nil && devices.count > 1
        let missing = preferredUDID != nil && selection == nil && !devices.isEmpty
        let lanStatus = lanState?.status() ?? .disabled
        return LinkSnapshot(
            usbmuxReachable: usbmuxReachable,
            devices: devices.values.sorted { $0.deviceID < $1.deviceID }.map {
                LinkDevice(deviceID: $0.deviceID, udid: $0.serialNumber, productID: $0.productID)
            },
            selectedUDID: selection?.serialNumber, needsDeviceChoice: choice, chosenDeviceMissing: missing, state: tracker.state,
            detail: missing ? "the iPhone you chose is not attached; pick Automatic or another device"
                : choice ? "several devices are attached; choose one" : tracker.detail,
            phone: tracker.status,
            forwarder: forwarder.snapshot(), lastProbeAt: lastProbeAt, lastProbeMilliseconds: lastProbeMilliseconds,
            link: linkKind, lan: lanStatus,
            warnings: LinkWarnings.compute(
                phone: tracker.status, link: linkKind, lanEnabled: configuration.lan.enabled, bypassedBytes: lanStatus.bypassedBytes,
                bypassWindowMinutes: lanStatus.bypassWindowMinutes
            ),
            phoneUDID: tracker.status == nil ? nil : statusUDID,
            usbSilent: usbSilent && linkKind == .lan, usbSilentDetail: usbSilent && linkKind == .lan ? usbSilentDetail : nil,
            phoneAtConnectionLimit: phoneAtLimit && linkKind == .lan
        )
    }

    /// Chooses the device to use (nil goes back to automatic selection) and re-probes at once.
    public func selectDevice(udid: String?) {
        preferredUDID = udid
        // The last status belongs to the phone that sent it; it must not be shown for the one chosen now.
        if let source = trackedSource, source != Self.lanSource, selectedDevice()?.serialNumber != source {
            tracker = HealthTracker()
            trackedSource = nil
            statusUDID = nil
        }
        wakeup.signal()
    }

    /// Re-lists devices and probes straight away. Call it when the Mac wakes.
    public func noteWake() {
        wakeup.signal()
    }

    public func probeNow() { wakeup.signal() }

    // MARK: Selection and events

    private func selectedDevice() -> UsbmuxDevice? {
        if let preferredUDID { return devices.values.first { $0.serialNumber == preferredUDID } }
        return devices.count == 1 ? devices.values.first : nil
    }

    private func usbAvailability() -> UsbAvailability {
        if let device = selectedDevice() { return .selected(deviceID: device.deviceID) }
        if preferredUDID == nil, devices.count > 1 { return .needsChoice }
        return .absent
    }

    private func handle(_ event: UsbmuxEvent) {
        switch event {
        case .listening:
            usbmuxReachable = true
            // usbmuxd replays its devices right after this; give them a moment before concluding there are none.
            if !settled {
                settled = true
                Task { [wakeup] in
                    try? await Task.sleep(for: .milliseconds(300))
                    wakeup.signal()
                }
            }
        case .lost:
            usbmuxReachable = false
            devices.removeAll()
            settled = true
        case .attached(let device):
            if device.isUSB { devices[device.deviceID] = device }
        case .detached(let id):
            devices[id] = nil
        case .paired:
            break
        }
        if case .listening = event {} else { wakeup.signal() }
        publish()
    }

    // MARK: Probing

    private func probeLoop() async {
        var failures = 0
        // Set once the forwarder has been told whether to serve; before that it holds the clients it accepts.
        var decided = false
        // Whether the last wait ended on a signal (a plug, an unplug, a wake) rather than on its timeout.
        var signaled = true
        // Quick retries left for a LAN that has not worked yet; a signal (not a timeout) refills them.
        var quick = QuickRetryBudget(steps: configuration.unhealthyBackoff)
        await wakeup.wait(timeout: LinkConfiguration.firstEventWait)
        // Only now: a network change during the first wait would end it before usbmux has reported the attached devices.
        startNetworkTask()
        while !Task.isCancelled {
            await rebindForwarderIfFailed()
            // stop() landed during the rebind: the forwarder it stopped must not be touched again.
            if Task.isCancelled { break }
            let device = selectedDevice()
            var outcome = ProbeOutcome.noDevice
            // This pass was a LAN miss with a pairing before the LAN ever worked, so the phone may only be slow to appear.
            var firstLanMiss = false
            var source: String?
            // The device `outcome` was read from, nil when it came from the LAN or there is none.
            var usbDevice: UsbmuxDevice?
            var silentUsb: ProbeOutcome?
            if let device {
                if usbFailure?.deviceID != device.deviceID { usbFailure = nil }
                var usbOutcome: ProbeOutcome
                if let failure = usbFailure, linkKind == .lan, !signaled,
                   failure.at.duration(to: .now) < .seconds(configuration.usbRecheckInterval) {
                    usbOutcome = failure.outcome
                } else {
                    // A working LAN link stays the route until the USB probe has answered, and until some verdict has been
                    // given no route is committed at all: the cable may be silent, and held clients wait for the answer.
                    if linkKind != .lan, decided {
                        dialTarget.value = .usb(device.deviceID)
                        linkKind = .usb
                    }
                    // Clients held at startup stay held through the probe: the route is not known until it and any LAN fallback answer.
                    let probe = PhoneProbe(
                        dialer: .usbmux(client: configuration.usbmux, deviceID: device.deviceID, port: configuration.phonePort),
                        silenceDeadline: configuration.silenceDeadline, deadline: configuration.probeDeadline
                    )
                    let started = ContinuousClock.now
                    usbOutcome = await probe.probe()
                    // stop() landed during the probe: its reset state must not be overwritten.
                    if Task.isCancelled { break }
                    let elapsed = started.duration(to: .now)
                    lastProbeMilliseconds = Double(elapsed.components.seconds) * 1000 + Double(elapsed.components.attoseconds) / 1e15
                    lastProbeAt = Date()
                    // The device may have changed while the probe ran; its answer then says nothing about the new one.
                    if selectedDevice()?.deviceID != device.deviceID { continue }
                    usbFailure = usbOutcome.isSuccess ? nil : (device.deviceID, usbOutcome, .now)
                }
                // A cable that is attached but silent (a locked phone may pass nothing) must not hide a LAN link that works.
                if !usbOutcome.isSuccess, let lanState, configuration.lan.enabled, lanState.hasPairing() {
                    // Nil means the device changed while the LAN was probed; the loop starts over.
                    guard let found = await lanCycle(lanState, fallbackFor: device.deviceID) else { continue }
                    if Task.isCancelled { break }
                    if found.isSuccess {
                        source = Self.lanSource
                        outcome = found
                        silentUsb = usbOutcome
                    } else if lanMissIsHeld(found) {
                        // Only when the LAN's own hysteresis says it is gone does the silent cable's outcome stand.
                        source = Self.lanSource
                        outcome = found
                        silentUsb = usbOutcome
                    }
                }
                if source == nil {
                    source = device.serialNumber
                    usbDevice = device
                    outcome = usbOutcome
                    dialTarget.value = .usb(device.deviceID)
                    linkKind = .usb
                }
            } else if let lanState, configuration.lan.enabled, usbAvailability() == .absent {
                // Nil means USB came back while the LAN was probed; the loop starts over on the USB path.
                guard let found = await lanCycle(lanState) else { continue }
                source = Self.lanSource
                if Task.isCancelled { break }
                outcome = found
                if case .noDevice = found, lanState.pairing != nil, !lanState.everActive { firstLanMiss = true }
                if !found.isSuccess, !lanMissIsHeld(found) {
                    dialTarget.value = .none
                    linkKind = .none
                }
            } else {
                dialTarget.value = .none
                linkKind = .none
                lastProbeMilliseconds = nil
            }
            usbSilent = silentUsb != nil
            usbSilentDetail = silentUsb.flatMap { $0.detail ?? $0.className }
            // One phone's last status must not be shown (or remembered) for another phone or for the other link.
            if source != trackedSource {
                tracker = HealthTracker(failureThreshold: source == Self.lanSource ? configuration.lanFailureThreshold : 2)
                trackedSource = source
            }
            tracker.record(outcome)
            statusUDID = tracker.status == nil ? nil : usbDevice?.serialNumber
            forwarder.setFastReject(!tracker.state.phoneIsServing)
            decided = true
            lanState?.notePhone(tracker.status)
            if let usbDevice, case .status(let status) = outcome, let lanState { await refreshPairing(lanState, device: usbDevice, status: status) }
            await sampleLeak()
            publish()

            let delay: Double
            if case .noDevice = outcome {
                failures = 0
                // The ladder's own counter is not used: it restarts here, and this budget must not.
                delay = (firstLanMiss ? quick.next() : nil) ?? configuration.idleInterval
            } else if outcome.isSuccess {
                failures = 0
                // A phone that answered is a real event too. One that answered only "full" has not made the LAN count as
                // having worked, so a miss right after it is still a first miss and gets its quick retries.
                quick.rearm()
                delay = configuration.healthyInterval
            } else if case .offNetwork = outcome, tracker.state == .offNetwork, networkWatch.isLive {
                // The Mac is on someone else's network, and coming back onto the phone's is a change that wakes the loop. The
                // quick retries cover a wake that ran before the router was known; after them only a change (or the long
                // wait) brings the next check, so that router is not dialled every couple of seconds.
                delay = quick.next() ?? configuration.offNetworkInterval
                failures += 1
            } else {
                let steps = configuration.unhealthyBackoff
                delay = steps.isEmpty ? 2 : steps[min(failures, steps.count - 1)]
                failures += 1
            }
            let woke = await wakeup.waitForWake(timeout: delay)
            // A network change is not a reason to re-probe a USB cable that was found silent a moment ago.
            signaled = woke == .signal
            if woke != .timeout { quick.rearm() }
            if Task.isCancelled { break }
        }
    }

    /// Wakes the loop when the Mac's network changes. The task needs nothing from the actor, so it holds only what it uses.
    /// A wake only ends a wait: the pass that follows reads the network and never changes it, so a wake cannot cause one.
    private func startNetworkTask() {
        guard started, !Task.isCancelled, networkTask == nil, let makeStream = configuration.networkChanges else { return }
        let settle = configuration.networkSettle
        let watch = networkWatch
        networkTask = Task { [wakeup] in
            // Made here, after the cancellation check, so a stream (and its monitor) nobody reads is never created.
            guard !Task.isCancelled else { return }
            await NetworkWakes.forward(makeStream(), settle: settle, into: wakeup)
            watch.end()
            // A loop in a long wait must look again, now that nothing will wake it.
            if !Task.isCancelled { wakeup.signalNetworkChange() }
        }
    }

    /// One missed LAN check is not a lost link: while the LAN is the route, its route, link kind and tracker stay until its
    /// own hysteresis says it is gone. True when `miss`, recorded now, would still leave the LAN serving.
    private func lanMissIsHeld(_ miss: ProbeOutcome) -> Bool {
        guard linkKind == .lan, trackedSource == Self.lanSource else { return false }
        var lanTracker = tracker
        lanTracker.record(miss)
        return lanTracker.state.phoneIsServing
    }

    /// Looks for the paired phone on the LAN. Returns what the probe loop records. With `fallbackFor` set, that USB device
    /// is attached but did not answer. The caller decides what a miss does to the route and the link kind.
    private func lanCycle(_ lan: LanState, fallbackFor deviceID: Int? = nil) async -> ProbeOutcome? {
        lan.loadPairing()
        guard let pairing = lan.pairing else {
            lan.noteNotPaired()
            phoneAtLimit = false
            return .noDevice
        }
        let started = ContinuousClock.now
        let result = await LanCycle.run(LanCycleInput(pairing: pairing, active: lan.active, options: configuration.lan))
        // stop() landed during the cycle: its reset state must not be overwritten.
        if Task.isCancelled { return nil }
        let elapsed = started.duration(to: .now)
        lastProbeMilliseconds = Double(elapsed.components.seconds) * 1000 + Double(elapsed.components.attoseconds) / 1e15
        lastProbeAt = Date()
        if let deviceID {
            // A different device now says nothing about the one that was silent.
            guard selectedDevice()?.deviceID == deviceID else { return nil }
        } else {
            // USB may have come back while the LAN was being probed; USB wins, so this answer is dropped.
            guard usbAvailability() == .absent else { return nil }
        }
        lan.noteCycle(result)
        let choice = LinkSelector.choose(usb: .absent, lanEnabled: true, paired: true, usableCandidate: result.chosen?.candidate)
        guard choice.kind == .lan, let chosen = result.chosen, case .authenticated(let status) = chosen.outcome else {
            // A phone that answered "too many connections" after the challenge is the paired phone, serving and only full: that
            // is no missed check, and it brings the route back even when the link had been given up.
            if let full = result.failures.first(where: { $0.outcome == .atCapacity }) {
                lan.noteAtCapacity(full.candidate)
                dialTarget.value = .lan(.lan(
                    candidate: full.candidate, pairing: pairing, resolver: configuration.lan.resolver,
                    connectTimeout: configuration.lan.connectTimeout, authDeadline: configuration.lan.authDeadline
                ))
                linkKind = .lan
                phoneAtLimit = true
                return .phoneFull
            }
            phoneAtLimit = false
            // A link that worked and is now gone counts as a failure with hysteresis, not as "nothing attached".
            return lan.missOutcome(result)
        }
        phoneAtLimit = false
        dialTarget.value = .lan(.lan(
            candidate: chosen.candidate, pairing: pairing, resolver: configuration.lan.resolver,
            connectTimeout: configuration.lan.connectTimeout, authDeadline: configuration.lan.authDeadline
        ))
        linkKind = .lan
        return .status(status)
    }

    /// Over USB, keeps the stored token and the phone's own addresses fresh (the addresses are how the LAN leg and the
    /// hotspot bypass counter learn which Mac interface faces the phone).
    private func refreshPairing(_ lan: LanState, device: UsbmuxDevice, status: StatusResponse) async {
        let now = configuration.lan.clock()
        guard lan.needsRefresh(now: now, status: status) else { return }
        lan.noteRefreshAttempt(now: now)
        let dialer = PhoneDialer.usbmux(client: configuration.usbmux, deviceID: device.deviceID, port: configuration.phonePort)
        do {
            if configuration.lan.enabled {
                lan.noteFetched(try await Pairing.fetchAndStore(over: dialer, into: configuration.lan.store))
            } else {
                let survey = try await PhoneClient(dialer: dialer, deadline: 5).survey()
                lan.noteSurvey(survey.interfaces.flatMap { entry in
                    entry.addresses.map { PairAddress(interface: entry.name, family: $0.contains(":") ? "ipv6" : "ipv4", address: String($0.split(separator: "/")[0])) }
                })
            }
        } catch {
            lan.noteError("could not read the pairing over USB: \(error)")
        }
    }

    private func sampleLeak() async {
        guard let lanState else { return }
        let routers = await configuration.lan.routers.candidates()
        let snap = forwarder.snapshot()
        lanState.sampleLeak(routers: routers, link: linkKind, ownPayload: snap.bytesUp &+ snap.bytesDown)
    }

    /// The forwarder reports a listener that died after it was bound but cannot rebind itself.
    private func rebindForwarderIfFailed() async {
        let snap = forwarder.snapshot()
        // Idle with `started` set means an earlier rebind failed and left no listener: try again.
        guard started, snap.phase == .failed || snap.phase == .idle else { return }
        let wanted = snap.port ?? lastBoundPort ?? configuration.forwarderPort
        if snap.phase == .failed { forwarder.stop() }
        // stop() cancels the listener asynchronously, so the old port can be busy for a moment. The helper's proxy
        // settings and the tunnel point at this exact port, so it is worth waiting for rather than taking the next one.
        // stop() may land during any wait or bind below. Whatever a late bind produced must not outlive it: nothing else
        // would tear that listener down, and the next start() would fail with alreadyStarted.
        for attempt in 0..<10 {
            if Task.isCancelled || !started { return }
            if let bound = try? await forwarder.start(preferredPort: wanted, portAttempts: 1) {
                if Task.isCancelled || !started {
                    forwarder.stop()
                    return
                }
                lastBoundPort = bound
                publish()
                return
            }
            do { try await Task.sleep(for: .milliseconds(100 * (attempt + 1))) } catch { return }
        }
        // The port is not coming back: any free one is better than none. The helper notices the change (its port
        // ownership check fails) and restores the network.
        if Task.isCancelled || !started { return }
        if let bound = try? await forwarder.start(preferredPort: wanted) {
            if Task.isCancelled || !started {
                forwarder.stop()
                return
            }
            lastBoundPort = bound
        }
        publish()
    }

    private func publish() {
        guard !subscribers.isEmpty || publishObserver != nil else { return }
        let snapshot = current()
        publishObserver?(snapshot)
        for continuation in subscribers.values { continuation.yield(snapshot) }
    }

    /// Test seam: sees every published snapshot. A subscriber's stream keeps only the newest, so it can skip states.
    func observePublishedForTesting(_ observer: @escaping @Sendable (LinkSnapshot) -> Void) { publishObserver = observer }
}

enum DialRoute: Sendable {
    case none
    case usb(Int)
    case lan(PhoneDialer)
}

final class DialTarget: Sendable {
    private let storage = Mutex<DialRoute>(.none)

    var value: DialRoute {
        get { storage.withLock { $0 } }
        set { storage.withLock { $0 = newValue } }
    }
}

/// Why a wait ended.
enum Wake: Sendable, Equatable {
    case timeout
    /// Something that asks for a full look: a usbmux event, a wake of the Mac, a requested probe.
    case signal
    /// The network changed. Ends the wait like a signal, but asks for nothing about USB.
    case network
}

/// A one-slot signal that cuts a sleep short. A signal that arrives while nobody waits is remembered for the next wait.
final class Wakeup: Sendable {
    private struct State {
        /// What arrived while nobody waited. A `.signal` is never downgraded to `.network`.
        var pending: Wake?
        var waiter: CheckedContinuation<Wake, Never>?
        /// Identifies the current wait, so a timer that outlives its wait cannot wake a later one.
        var generation = 0
    }

    private let state = Mutex(State())

    func signal() { deliver(.signal) }

    func signalNetworkChange() { deliver(.network) }

    private func deliver(_ kind: Wake) {
        let waiter = state.withLock { s -> CheckedContinuation<Wake, Never>? in
            if let w = s.waiter {
                s.waiter = nil
                return w
            }
            if s.pending != .signal { s.pending = kind }
            return nil
        }
        waiter?.resume(returning: kind)
    }

    /// Wakes the wait numbered `generation`, if it is still the current one.
    private func expire(_ generation: Int) {
        state.withLock { s -> CheckedContinuation<Wake, Never>? in
            guard s.generation == generation else { return nil }
            defer { s.waiter = nil }
            return s.waiter
        }?.resume(returning: .timeout)
    }

    /// Returns true when a signal ended the wait, false when it timed out or was cancelled.
    @discardableResult
    func wait(timeout: Double) async -> Bool {
        await waitForWake(timeout: timeout) != .timeout
    }

    /// Returns what ended the wait: `.timeout` also when the task was cancelled.
    func waitForWake(timeout: Double) async -> Wake {
        let generation = state.withLock { s -> Int in
            s.generation += 1
            return s.generation
        }
        let timer = Task { [self] in
            do { try await Task.sleep(for: .seconds(timeout)) } catch { return }
            expire(generation)
        }
        let woke = await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Wake, Never>) in
                // onCancel has already run (and found no waiter) when the task was cancelled before it got here.
                let cancelled = Task.isCancelled
                let immediate = state.withLock { s -> Wake? in
                    if let pending = s.pending {
                        s.pending = nil
                        return pending
                    }
                    if cancelled { return .timeout }
                    s.waiter = continuation
                    return nil
                }
                if let immediate { continuation.resume(returning: immediate) }
            }
        } onCancel: {
            expire(generation)
        }
        timer.cancel()
        return woke
    }
}

/// Whether a network source is still delivering. Once it has ended, nothing will wake the loop, so the loop must not
/// pace itself as if it would.
final class NetworkWatch: Sendable {
    private let live: Mutex<Bool>

    init(live: Bool = false) { self.live = Mutex(live) }

    var isLive: Bool { live.withLock { $0 } }

    func end() { live.withLock { $0 = false } }
}

enum NetworkWakes {
    /// The longest a burst is held back, in settle times, so a network that never goes quiet still wakes the loop.
    static let burstCap = 5.0

    /// Wakes `wakeup` once per burst of elements: it waits until none has arrived for `settle` (or the cap), then signals,
    /// then holds off for four settle times before the next. Returns when the stream ends or the task is cancelled, and
    /// never signals after a cancellation.
    static func forward(_ stream: AsyncStream<Void>, settle: Double, into wakeup: Wakeup) async {
        let arrivals = Wakeup()
        let reading = NetworkWatch(live: true)
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                for await _ in stream { arrivals.signal() }
                reading.end()
                arrivals.signal()
            }
            while !Task.isCancelled, reading.isLive {
                // An hour is only the longest the wait is held; it is re-entered when it runs out.
                guard await arrivals.waitForWake(timeout: 3600) == .signal, reading.isLive else { continue }
                let began = ContinuousClock.now
                while await arrivals.waitForWake(timeout: settle) == .signal, reading.isLive,
                      began.duration(to: .now) < .seconds(settle * burstCap) {}
                if Task.isCancelled { break }
                wakeup.signalNetworkChange()
                do { try await Task.sleep(for: .seconds(settle * 4)) } catch { break }
            }
            group.cancelAll()
        }
    }
}

/// How many quick retries a LAN that has not worked yet (or has just been left behind) gets after a miss: one per backoff
/// step, spaced by those steps. It is refilled by a real event (a signal, a network change, a success) and never by a wait
/// running out, so an absent phone is tried a few times and then left to the idle interval.
struct QuickRetryBudget {
    let steps: [Double]
    private(set) var left: Int

    init(steps: [Double]) {
        self.steps = steps
        left = steps.count
    }

    mutating func rearm() { left = steps.count }

    /// The delay before the next quick retry, nil when the budget is spent.
    mutating func next() -> Double? {
        guard left > 0 else { return nil }
        let delay = steps[steps.count - left]
        left -= 1
        return delay
    }
}

#endif
