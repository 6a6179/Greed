import Dispatch
import Foundation
import GreedProtocol
import GreedSupport
import Network

/// Hooks that only tests may set. They are `package`-scoped and reachable only through the package-level initializer,
/// so no control-API path, configuration file or app code outside this package can enable them.
package struct EngineTesting: Sendable {
    /// Rewrites the peer address the engine sees, so a loopback client can play a LAN or public peer.
    package var peerAddress: (@Sendable (GreedProtocol.IPAddress?) -> GreedProtocol.IPAddress?)?
    /// Targets on these ports skip the target guard, which lets tests reach a loopback origin while the guard stays on
    /// for every other port.
    package var guardExemptPorts: Set<UInt16> = []
    /// Stands in for the whole joined-Wi-Fi decision (which is live only on an iPhone). Gets the peer, the interface its
    /// link-local scope names and the interface names the connection's path lists, nil before the path is known.
    package var joinedWifi: (@Sendable (GreedProtocol.IPAddress, String?, [String]?) -> Bool?)?
    /// Runs the real joined-Wi-Fi rule on any platform, on these stand-ins for what the connection and the phone would say:
    /// whether the connection is ready yet (the path exists only then), and what comes back is the scope interface, the
    /// path's interface names (nil when not ready) and the interface inventory. Ignored when `joinedWifi` is set.
    package var joinedWifiInputs: (@Sendable (Bool) -> (scope: String?, path: [String]?, interfaces: [NetworkInterface]))?

    package init(
        peerAddress: (@Sendable (GreedProtocol.IPAddress?) -> GreedProtocol.IPAddress?)? = nil,
        guardExemptPorts: Set<UInt16> = [],
        joinedWifi: (@Sendable (GreedProtocol.IPAddress, String?, [String]?) -> Bool?)? = nil,
        joinedWifiInputs: (@Sendable (Bool) -> (scope: String?, path: [String]?, interfaces: [NetworkInterface]))? = nil
    ) {
        self.peerAddress = peerAddress
        self.guardExemptPorts = guardExemptPorts
        self.joinedWifi = joinedWifi
        self.joinedWifiInputs = joinedWifiInputs
    }
}

/// The proxy: one listener, one `Session` per accepted connection, driven by the socket-free `HandshakeMachine`.
///
/// The actor runs on a serial dispatch queue. Every Network.framework object is started on that queue, so each callback
/// is already on the actor's executor and re-enters with `assumeIsolated`. No method awaits, which means no reentrancy:
/// state cannot change under a method halfway through. Timers are dispatch sources on the same queue.
public actor ProxyEngine {
    nonisolated let queue: DispatchSerialQueue
    public nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    public nonisolated let events: AsyncStream<EngineEvent>
    let eventSink: AsyncStream<EngineEvent>.Continuation

    let dialer: any Dialer
    let cellularSource: any CellularPathSource
    let nat64: NAT64Resolver
    let synthesizer: any AddressSynthesizer
    let router: ControlRouter
    let log: LogStore?
    let testing: EngineTesting

    var config: ProxyConfiguration?
    var limits = ProxyLimits()
    var running = false
    var startedAt: UInt64 = 0

    var listener: NWListener?
    var listenerGeneration = 0
    var listenerStatus = ListenerStatus(state: .idle, bindStrategy: .loopbackOnly, restarts: 0)
    var boundPort: UInt16?
    var restartDelay = 0.5
    var restartToken = 0
    var retiringGeneration: Int?
    var restartPending = false

    var sessions: [Int: Session] = [:]
    var nextSessionID = 0
    var sessionsTotal: UInt64 = 0
    var refused: [RefusalReason: UInt64] = [:]
    /// The `targetGuard` share of `refused`, by `TargetGuard.Reason.key`.
    var guardRefused: [String: UInt64] = [:]
    var dialFailures: [ConnectFailure: UInt64] = [:]
    var egressInterfaces: [String: UInt64] = [:]
    var finishedUp: UInt64 = 0
    var finishedDown: UInt64 = 0
    var upMeter = ByteRateMeter(window: 5)
    var downMeter = ByteRateMeter(window: 5)
    var lastUpTotal: UInt64 = 0
    var lastDownTotal: UInt64 = 0
    var pingSequence: UInt64 = 0

    var cellular = CellularPathSnapshot.unknown
    var heartbeat: HeartbeatMonitor
    var tickTimer: (any DispatchSourceTimer)?

    public init(
        dialer: any Dialer = NetworkDialer(),
        cellular: any CellularPathSource = NWCellularPathSource(),
        nat64Source: any NAT64PrefixSource = DNSServiceNAT64Source(),
        synthesizer: any AddressSynthesizer = SystemAddressSynthesizer(),
        provider: any ControlProvider = StandaloneControlProvider(),
        log: LogStore? = nil,
        heartbeatClock: any HeartbeatClock = SystemHeartbeatClock()
    ) {
        self.init(
            dialer: dialer, cellular: cellular, nat64Source: nat64Source, synthesizer: synthesizer,
            provider: provider, log: log, heartbeatClock: heartbeatClock, testing: EngineTesting()
        )
    }

    package init(
        dialer: any Dialer,
        cellular: any CellularPathSource,
        nat64Source: any NAT64PrefixSource,
        synthesizer: any AddressSynthesizer,
        provider: any ControlProvider,
        log: LogStore?,
        heartbeatClock: any HeartbeatClock,
        testing: EngineTesting
    ) {
        let queue = DispatchSerialQueue(label: "app.greed.proxy-engine")
        self.queue = queue
        (events, eventSink) = AsyncStream.makeStream(of: EngineEvent.self, bufferingPolicy: .bufferingNewest(256))
        self.dialer = dialer
        self.cellularSource = cellular
        self.nat64 = NAT64Resolver(source: nat64Source, queue: queue)
        self.synthesizer = synthesizer
        self.router = ControlRouter(provider: provider)
        self.log = log
        self.testing = testing
        self.heartbeat = HeartbeatMonitor(clock: heartbeatClock)
    }

    // MARK: Lifecycle

    /// Starts listening. Returns at once; watch `events` or poll `snapshot()` for the listener becoming ready.
    public func start(_ configuration: ProxyConfiguration) throws {
        guard !running else { throw ProxyEngineError.alreadyStarted }
        running = true
        restartPending = false
        startedAt = Self.now()
        config = configuration
        limits = configuration.limits
        let fds = FileDescriptorLimit.raise(toward: 4096)
        // Two descriptors per relayed session, with headroom for the listener, logs and the control probe.
        let affordable = max(8, Int(fds / 2) - 32)
        if limits.sessionCap > affordable { limits.sessionCap = affordable }
        boundPort = nil
        restartDelay = 0.5
        heartbeat.rebaseline()
        listenerStatus = ListenerStatus(state: .idle, bindStrategy: configuration.security.bindStrategy, restarts: 0)

        cellularSource.start(queue: queue) { [weak self] snapshot in
            self?.assumeIsolated { $0.cellularChanged(snapshot) }
        }
        startTick()
        startListener()
    }

    /// Stops listening and closes every session at once.
    public func stop() {
        guard running else { return }
        running = false
        restartToken += 1
        restartPending = false
        retiringGeneration = nil
        tickTimer?.cancel()
        tickTimer = nil
        cellularSource.cancel()
        listenerGeneration += 1
        listener?.cancel()
        listener = nil
        for id in Array(sessions.keys) { closeSession(id, force: true) }
        listenerStatus.state = .idle
        listenerStatus.port = nil
        emit(.listener(listenerStatus))
    }

    /// Applies a new configuration without dropping sessions, except where the change withdraws access.
    public func update(_ new: ProxyConfiguration) {
        guard running, let old = config else {
            config = new
            return
        }
        config = new
        limits = new.limits
        let bindChanged = new.security.bindStrategy != old.security.bindStrategy
            || new.allowLocalEndpointReuse != old.allowLocalEndpointReuse
            || (new.port != 0 && new.port != (boundPort ?? old.port))
        let lanBefore = old.security.lanAccess
        let lanAfter = new.security.lanAccess
        // A session admitted once is never re-checked, so every change that withdraws access has to cut LAN sessions
        // here: a different phone identity, the switch going off, or a bind that no longer admits the LAN.
        let instanceChanged = new.instanceID != old.instanceID
        let lanNarrowed = lanAfter == .off && lanBefore == .on
        let bindNarrowed = new.security.bindStrategy == .loopbackOnly && old.security.bindStrategy != .loopbackOnly
        if instanceChanged || lanNarrowed || bindNarrowed {
            for (id, s) in sessions where s.peerClass != .loopback { closeSession(id, force: true) }
        }
        if new.lab.egressPolicy != old.lab.egressPolicy || new.lab.ipv4LiteralStrategy != old.lab.ipv4LiteralStrategy {
            nat64.invalidate()
        }
        if bindChanged {
            listenerStatus.bindStrategy = new.security.bindStrategy
            rebuildListener(reason: "configuration changed")
        }
    }

    public func snapshot() -> EngineSnapshot {
        var up = finishedUp
        var down = finishedDown
        for s in sessions.values {
            if let r = s.relay {
                up &+= r.bytesToUpstream
                down &+= r.bytesToClient
            }
        }
        let now = Self.now()
        let seconds = Double(now) / 1e9
        let refusedTotal = refused.values.reduce(0, +)
        let refusedByReason = Dictionary(uniqueKeysWithValues: refused.map { ($0.key.rawValue, $0.value) })
        let cfg = config
        return EngineSnapshot(
            listener: listenerStatus,
            sessions: SessionCounts(
                active: sessions.values.filter { !$0.isRefusing }.count, total: sessionsTotal, refused: refusedTotal,
                refusedByReason: refusedByReason.isEmpty ? nil : refusedByReason,
                guardRefusedByClass: guardRefused.isEmpty ? nil : guardRefused
            ),
            refusedByReason: refusedByReason,
            dialFailures: Dictionary(uniqueKeysWithValues: dialFailures.map { ("\($0.key)", $0.value) }),
            egressInterfaces: egressInterfaces,
            bytesUp: up, bytesDown: down,
            upBytesPerSecond: upMeter.bytesPerSecond(at: seconds),
            downBytesPerSecond: downMeter.bytesPerSecond(at: seconds),
            cellular: cellular.status,
            lab: cfg?.lab ?? .simulatorDefault,
            security: cfg?.security ?? .simulatorDefault,
            uptimeSeconds: running ? Double(now &- startedAt) / 1e9 : 0,
            suspensionCount: heartbeat.suspensionCount,
            deviceSleepCount: heartbeat.deviceSleepCount,
            lastSuspensionGapSeconds: heartbeat.lastSuspensionGapSeconds,
            learnedNAT64Prefixes: nat64.learnedPrefixes.map { "\($0.prefix)/\($0.length)" }
        )
    }

    /// Call when the app returns to the foreground: confirms the listener still answers and rebuilds it if not.
    public func noteAppBecameActive() {
        guard running else { return }
        probeListener()
    }

    /// Replaces the listener on the same port. Existing sessions are left to finish or fail on their own.
    public func rebuildListener(reason: String) {
        guard running, retiringGeneration == nil else { return }
        restartToken += 1
        restartPending = false
        let token = restartToken
        let oldGeneration = listenerGeneration
        listenerGeneration += 1
        listenerStatus.restarts += 1
        log?.info("listener", "rebuild", fields: ["reason": reason])
        emit(.listenerRebuilt(reason: reason))
        guard let old = listener else {
            startListener()
            return
        }
        listener = nil
        listenerStatus.state = .starting
        emit(.listener(listenerStatus))
        // The replacement binds the same port, so it waits until the old socket is really gone; a bind that races the
        // close would fail and cost a supervisor round trip. The timer covers a cancellation that never reports.
        retiringGeneration = oldGeneration
        old.cancel()
        queue.asyncAfter(deadline: .now() + 1) { [weak self] in
            self?.assumeIsolated { engine in
                guard engine.running, engine.restartToken == token, engine.retiringGeneration == oldGeneration else { return }
                engine.retiringGeneration = nil
                engine.startListener()
            }
        }
    }

    // MARK: Helpers

    nonisolated static func now() -> UInt64 { DispatchTime.now().uptimeNanoseconds }

    /// Keeps counting while the device sleeps. The open-LAN lifetime is wall time, so it cannot use the suspending
    /// clock that session and idle deadlines use.
    nonisolated static func continuousNow() -> UInt64 { MonotonicClock.continuousNanoseconds() }

    func emit(_ event: EngineEvent) { eventSink.yield(event) }

    func count(_ reason: RefusalReason) {
        refused[reason, default: 0] += 1
    }

    func countGuard(_ why: TargetGuard.Reason) {
        count(.targetGuard)
        guardRefused[why.key, default: 0] += 1
    }

    func cellularChanged(_ snapshot: CellularPathSnapshot) {
        let pathChanged = snapshot.status.interfaceName != cellular.status.interfaceName
            || snapshot.status.status != cellular.status.status
        cellular = snapshot
        if pathChanged { nat64.invalidate() }
        // Learn the carrier's prefix up front: the target guard can only see through prefixes it has learned, and a
        // name that resolves to a synthesised private address would otherwise pass until some IPv4 literal was proxied.
        if let index = snapshot.interfaceIndex, !snapshot.status.supportsIPv4 {
            nat64.prefix(key: snapshot.status.interfaceName ?? "cellular", interfaceIndex: index) { _ in }
        }
        emit(.cellular(snapshot.status))
    }

    private func startTick() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        let interval = max(0.01, limits.tickInterval)
        timer.schedule(deadline: .now() + interval, repeating: interval)
        timer.setEventHandler { [weak self] in
            self?.assumeIsolated { $0.tick() }
        }
        timer.resume()
        tickTimer = timer
    }

    func tick() {
        guard running else { return }
        let now = Self.now()

        switch heartbeat.tick() {
        case .normal:
            break
        case .processSuspended(let duration):
            emit(.suspension(gapSeconds: duration.totalSeconds, deviceSlept: false))
            rebuildListener(reason: "process suspended")
        case .deviceSlept(let asleep, _):
            emit(.suspension(gapSeconds: asleep.totalSeconds, deviceSlept: true))
            rebuildListener(reason: "device slept")
        }

        for id in Array(sessions.keys) {
            guard let s = sessions[id] else { continue }
            if let relay = s.relay, s.phase == .relaying {
                let timeout = relay.isHalfClosed ? limits.halfClosedLinger : limits.idleTimeout
                // The relay's own finish callback removes the session.
                relay.cancelIfIdle(for: timeout, now: now)
            } else if let deadline = s.deadline, now >= deadline {
                expire(s)
            }
        }

        var up = finishedUp
        var down = finishedDown
        for s in sessions.values {
            if let r = s.relay {
                up &+= r.bytesToUpstream
                down &+= r.bytesToClient
            }
        }
        let seconds = Double(now) / 1e9
        upMeter.record(up &- lastUpTotal, at: seconds)
        downMeter.record(down &- lastDownTotal, at: seconds)
        lastUpTotal = up
        lastDownTotal = down
    }
}
