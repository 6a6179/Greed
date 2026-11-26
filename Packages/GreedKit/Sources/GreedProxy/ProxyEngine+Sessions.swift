import Dispatch
import Foundation
import GreedProtocol
import GreedSupport
import Network
import Synchronization

/// Per-connection state. It is not `Sendable`: it is created, read and mutated only on the engine's queue.
final class Session {
    enum Phase {
        case starting, lanAuth, handshake, preparing, dialing, relaying, control, draining
    }

    let id: Int
    let client: NWConnection
    let peer: GreedProtocol.IPAddress
    let peerClass: PeerClass
    let needsChallenge: Bool
    /// Set for a connection accepted over a cap: it learns its protocol, gets a matching refusal, and closes.
    let refusing: RefusalReason?
    /// Set once a LAN peer has answered the challenge. Only with a token, so it is the paired Mac.
    var lanAuthenticated = false
    var phase = Phase.starting
    var deadline: UInt64?
    var machine = HandshakeMachine()
    var lanAuth: LANAuthServer?
    var request: ProxyRequest?
    var dial: (any DialHandle)?
    var relay: Relay?
    var drained = 0
    /// A name on an IPv6-only path whose NAT64 prefix is not known (discovery failed, was skipped or lost a race).
    var nat64Unknown = false
    /// The prefix discovery delivered for this session, even if the resolver did not remember it.
    var deliveredPrefix: NAT64Prefix?

    init(id: Int, client: NWConnection, peer: GreedProtocol.IPAddress, peerClass: PeerClass, needsChallenge: Bool, refusing: RefusalReason?) {
        self.id = id
        self.client = client
        self.peer = peer
        self.peerClass = peerClass
        self.needsChallenge = needsChallenge
        self.refusing = refusing
    }

    var isRefusing: Bool { refusing != nil }
    /// A LAN peer that has not proved it holds the token: still in the challenge, or admitted without one (open LAN).
    var isUnauthenticatedLAN: Bool { peerClass != .loopback && !lanAuthenticated }
}

extension ProxyEngine {
    // MARK: Accept and admission

    func accepted(_ connection: NWConnection) {
        guard running, let config else {
            connection.cancel()
            return
        }
        var peerAddress = GreedProtocol.IPAddress(endpoint: connection.endpoint)
        if let rewrite = testing.peerAddress { peerAddress = rewrite(peerAddress) }
        guard let peer = peerAddress else {
            count(.nonLocalPeer)
            connection.cancel()
            return
        }

        let lanAccess = config.security.lanAccess
        let decision = PeerAdmission.decide(peer: peer, lanAccess: lanAccess)
        let peerClass = PeerAdmission.classify(peer)
        var needsChallenge = false
        switch decision {
        case .refuse(let why):
            count(Self.reason(for: why))
            connection.cancel()
            return
        case .admitAfterChallenge:
            guard config.token != nil else {
                count(.lanAccessOff)
                connection.cancel()
                return
            }
            needsChallenge = true
        case .admit:
            break
        }

        var refusing: RefusalReason?
        let live = sessions.values.filter { !$0.isRefusing }
        let handshaking = live.filter { $0.phase == .starting || $0.phase == .lanAuth || $0.phase == .handshake }.count
        // One cap for everything that holds descriptors, which the file-descriptor clamp bounds. Within it, a LAN peer
        // that has not authenticated (a stranger on an open LAN, or any peer still in the challenge) has its own small
        // allowance; once it answers the challenge it is the paired Mac and leaves that allowance.
        if live.count >= limits.sessionCap {
            refusing = .overCapacity
        } else if peerClass != .loopback, live.filter(\.isUnauthenticatedLAN).count >= limits.nonLoopbackSessionCap {
            refusing = .overCapacity
        }
        if refusing == nil, handshaking >= limits.handshakingCap { refusing = .overCapacity }

        if refusing != nil {
            guard sessions.values.filter(\.isRefusing).count < limits.refusingCap else {
                count(.overCapacity)
                connection.cancel()
                return
            }
            count(.overCapacity)
        } else {
            sessionsTotal += 1
        }

        nextSessionID += 1
        let session = Session(id: nextSessionID, client: connection, peer: peer, peerClass: peerClass, needsChallenge: needsChallenge, refusing: refusing)
        // A connection that never says anything is cut at the handshake deadline.
        session.deadline = Self.now() + Self.nanos(refusing == nil ? limits.handshakeDeadline : limits.lanAuthDeadline)
        sessions[session.id] = session

        let id = session.id
        connection.stateUpdateHandler = { [weak self] state in
            self?.assumeIsolated { $0.clientStateChanged(id, state) }
        }
        connection.start(queue: queue)
    }

    private func uncountOverCapacity() {
        guard let n = refused[.overCapacity] else { return }
        refused[.overCapacity] = n > 1 ? n - 1 : nil
    }

    static func reason(for refusal: AdmissionRefusal) -> RefusalReason {
        switch refusal {
        case .nonLocalPeer: .nonLocalPeer
        case .lanAccessOff: .lanAccessOff
        case .spoofedLoopback: .spoofedLoopback
        }
    }

    static func nanos(_ seconds: Double) -> UInt64 { UInt64(max(0, seconds) * 1e9) }

    func clientStateChanged(_ id: Int, _ state: NWConnection.State) {
        guard let s = sessions[id] else { return }
        switch state {
        case .ready:
            if s.phase == .starting { clientReady(s) }
        case .failed, .cancelled:
            // Once the relay runs it owns the connection's state handler and reports the failure itself.
            if s.phase != .relaying { closeSession(id, force: true) }
        default:
            break
        }
    }

    private func arrivedOnLoopback(_ connection: NWConnection) -> Bool? {
        guard let path = connection.currentPath else { return nil }
        if path.usesInterfaceType(.loopback) { return true }
        return path.availableInterfaces.isEmpty ? nil : false
    }

    private func clientReady(_ s: Session) {
        guard let config else { return }
        if s.peerClass == .loopback, testing.peerAddress == nil,
           case .refuse(let why) = PeerAdmission.decide(peer: s.peer, lanAccess: config.security.lanAccess, arrivedOnLoopbackInterface: arrivedOnLoopback(s.client)) {
            log?.warning("admission", "loopback peer on a non-loopback interface")
            count(Self.reason(for: why))
            closeSession(s.id, force: true)
            return
        }
        if s.needsChallenge, let token = config.token {
            let auth = LANAuthServer(token: token, instanceID: config.instanceID)
            s.lanAuth = auth
            s.phase = .lanAuth
            s.deadline = Self.now() + Self.nanos(limits.lanAuthDeadline)
            s.client.send(content: Data(auth.challengeBytes), completion: .contentProcessed { _ in })
        } else {
            s.phase = .handshake
        }
        readClient(s.id)
    }

    // MARK: Reading the handshake

    private func readClient(_ id: Int) {
        guard let s = sessions[id], s.phase == .lanAuth || s.phase == .handshake else { return }
        // Reading stops once the request is complete and resumes only when the relay starts, so memory before the
        // connect is bounded by the handshake cap plus one read.
        s.client.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] data, _, isComplete, error in
            self?.assumeIsolated { $0.clientData(id, data, isComplete: isComplete, error: error) }
        }
    }

    private func clientData(_ id: Int, _ data: Data?, isComplete: Bool, error: NWError?) {
        guard let s = sessions[id], s.phase == .lanAuth || s.phase == .handshake else { return }
        if error != nil {
            closeSession(id, force: true)
            return
        }
        var wantMore = true
        if let data, !data.isEmpty { wantMore = feed(s, data) }
        if isComplete, sessions[id]?.phase == .lanAuth || sessions[id]?.phase == .handshake {
            closeSession(id, force: false)
        } else if wantMore {
            readClient(id)
        }
    }

    /// Returns whether more client bytes are wanted.
    private func feed(_ s: Session, _ bytes: Data) -> Bool {
        if s.phase == .lanAuth, var auth = s.lanAuth {
            let outcome = auth.receive(bytes)
            s.lanAuth = auth
            switch outcome {
            case .needMore:
                return true
            case .failed:
                // An over-capacity connection was counted once on arrival.
                if !s.isRefusing { count(.lanAuthFailed) }
                closeSession(s.id, force: true)
                return false
            case .authenticated(let residual):
                s.lanAuth = nil
                s.lanAuthenticated = true
                s.phase = .handshake
                s.deadline = Self.now() + Self.nanos(limits.handshakeDeadline)
                return residual.isEmpty ? true : feedHandshake(s, residual)
            }
        }
        return feedHandshake(s, bytes)
    }

    private func feedHandshake(_ s: Session, _ bytes: some Collection<UInt8>) -> Bool {
        switch s.machine.receive(bytes) {
        case .needMore:
            return true
        case .sendAndContinue(let reply):
            s.client.send(content: Data(reply), completion: .contentProcessed { _ in })
            return true
        case .proxy(let request):
            proxyRequested(s, request)
            return false
        case .control(let request):
            controlRequested(s, request)
            return false
        case .reject(let rejection):
            if !s.isRefusing { count(.handshakeRejected) }
            log?.debug("session", "handshake rejected", fields: ["reason": "\(rejection.reason)"])
            respond(s, rejection.response)
            return false
        }
    }

    // MARK: Replies and closing

    /// Writes `bytes`, sends FIN, then drains anything the client still sends so closing does not turn into a reset
    /// that destroys the reply on its way.
    func respond(_ s: Session, _ bytes: [UInt8]) {
        s.dial?.cancel()
        s.dial = nil
        s.phase = .draining
        s.deadline = Self.now() + Self.nanos(limits.drainDeadline)
        guard !bytes.isEmpty else {
            closeSession(s.id, force: false)
            return
        }
        let id = s.id
        s.client.send(content: Data(bytes), contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { [weak self] error in
            self?.assumeIsolated { engine in
                if error != nil { engine.closeSession(id, force: true) } else { engine.drain(id) }
            }
        })
    }

    private func drain(_ id: Int) {
        guard let s = sessions[id], s.phase == .draining else { return }
        s.client.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] data, _, isComplete, error in
            self?.assumeIsolated { engine in
                guard let s = engine.sessions[id] else { return }
                s.drained += data?.count ?? 0
                if isComplete || error != nil || s.drained > 64 * 1024 {
                    engine.closeSession(id, force: error != nil)
                } else {
                    engine.drain(id)
                }
            }
        }
    }

    func closeSession(_ id: Int, force: Bool) {
        guard let s = sessions.removeValue(forKey: id) else { return }
        s.dial?.cancel()
        s.dial = nil
        if let relay = s.relay {
            finishedUp &+= relay.bytesToUpstream
            finishedDown &+= relay.bytesToClient
            if !relay.isFinished { relay.forceCancel() }
        }
        s.client.stateUpdateHandler = nil
        if force { s.client.forceCancel() } else { s.client.cancel() }
    }

    func expire(_ s: Session) {
        switch s.phase {
        case .starting, .handshake, .lanAuth:
            if !s.isRefusing { count(s.phase == .lanAuth ? .lanAuthTimeout : .handshakeTimeout) }
            closeSession(s.id, force: true)
        case .preparing, .dialing:
            s.dial?.cancel()
            s.dial = nil
            dialFinished(s.id, .failed(.timedOut, detail: "engine deadline"))
        case .control, .draining, .relaying:
            closeSession(s.id, force: true)
        }
    }

    // MARK: Proxy requests

    /// The guard in force for a target, honouring the test-only port exemption.
    func guardVerdict(port: UInt16, session: Session? = nil, viaCellular: Bool = false, _ check: (TargetGuard) -> TargetGuard.Verdict) -> TargetGuard.Verdict {
        guard let config, !testing.guardExemptPorts.contains(port) else { return .allow }
        var prefixes = nat64.learnedPrefixes
        if let delivered = session?.deliveredPrefix, !prefixes.contains(delivered) { prefixes.append(delivered) }
        let guardian = TargetGuard(enabled: config.security.targetGuardEnabled, nat64Prefixes: prefixes, suspectUnknownNAT64: (session?.nat64Unknown ?? false) && viaCellular)
        return check(guardian)
    }

    private func proxyRequested(_ s: Session, _ request: ProxyRequest) {
        s.request = request
        if s.isRefusing {
            respond(s, request.clientPrefix + Replies.failure(for: request.proxyProtocol, .overCapacity))
            return
        }
        if case .deny(let why) = guardVerdict(port: request.target.port, { $0.evaluate(request.target) }) {
            countGuard(why)
            respond(s, request.clientPrefix + Replies.failure(for: request.proxyProtocol, .policyDenied))
            return
        }
        s.phase = .preparing
        s.deadline = Self.now() + Self.nanos(limits.connectTimeout + 1)
        // A name may resolve to a NAT64-synthesised private address. The post-connect guard can only recognise that
        // with the carrier's prefix in hand, so a name waits for discovery (cached after the first answer).
        // Only a cellular path that is up and has no IPv4 can be NAT64; anything else (no cellular, Wi-Fi, the simulator)
        // reaches names natively and has nothing to discover.
        if case .domain = request.target.host, cellular.status.status == .satisfied, !cellular.status.supportsIPv4 {
            // Until a prefix is in hand the post-connect guard cannot see through a carrier synthesis.
            s.nat64Unknown = true
            if let index = cellular.interfaceIndex {
                let id = s.id
                nat64.prefix(key: cellular.status.interfaceName ?? "cellular", interfaceIndex: index) { [weak self] prefix in
                    guard let engine = self else { return }
                    engine.queue.async {
                        engine.assumeIsolated { engine in
                            if let session = engine.sessions[id] {
                                session.deliveredPrefix = prefix
                                session.nat64Unknown = prefix == nil
                            }
                            engine.planDial(id)
                        }
                    }
                }
                return
            }
        }
        planDial(s.id)
    }

    private func planDial(_ id: Int) {
        guard let s = sessions[id], s.phase == .preparing, let request = s.request, let config else { return }
        let methods = DialPlanner.synthesisMethods(
            for: request.target, strategy: config.lab.ipv4LiteralStrategy, egress: config.lab.egressPolicy,
            supportsIPv4: cellular.status.supportsIPv4
        )
        guard case .ip(.v4(let v4)) = request.target.host, !methods.isEmpty else {
            startDial(s.id, synthesized: [])
            return
        }
        gather(s.id, v4, methods[...])
    }

    /// Tries synthesis methods in order until one yields an address; the literal is always the last attempt.
    private func gather(_ id: Int, _ v4: GreedProtocol.IPv4Address, _ methods: ArraySlice<DialPlanner.SynthesisMethod>) {
        guard sessions[id]?.phase == .preparing else { return }
        guard let method = methods.first else {
            startDial(id, synthesized: [])
            return
        }
        let rest = methods.dropFirst()
        switch method {
        case .pref64:
            guard let index = cellular.interfaceIndex else {
                gather(id, v4, rest)
                return
            }
            let key = cellular.status.interfaceName ?? "cellular"
            nat64.prefix(key: key, interfaceIndex: index) { [weak self] prefix in
                guard let engine = self else { return }
                engine.queue.async {
                    engine.assumeIsolated { engine in
                        if let prefix {
                            engine.startDial(id, synthesized: [prefix.synthesize(v4)])
                        } else {
                            engine.gather(id, v4, rest)
                        }
                    }
                }
            }
        case .gai:
            // getaddrinfo cannot be cancelled and has no timer: without this, the wait is bounded only by the session's
            // first deadline, and the dial then gets a whole new budget on top of it.
            let answered = OneShot()
            queue.asyncAfter(deadline: .now() + limits.synthesisTimeout) { [weak self] in
                guard answered.claim() else { return }
                self?.assumeIsolated { $0.gather(id, v4, rest) }
            }
            synthesizer.synthesize(v4, queue: queue) { [weak self] addresses in
                guard answered.claim() else { return }
                self?.assumeIsolated { engine in
                    if addresses.isEmpty { engine.gather(id, v4, rest) } else { engine.startDial(id, synthesized: Array(addresses.prefix(2))) }
                }
            }
        }
    }

    private func startDial(_ id: Int, synthesized: [GreedProtocol.IPv6Address]) {
        guard let s = sessions[id], s.phase == .preparing, let request = s.request, let config else { return }
        // Discovery and synthesis waits are not part of the dial's own budget.
        s.deadline = Self.now() + Self.nanos(limits.connectTimeout + 1)
        var attempts = DialPlanner.attempts(for: request.target, synthesized: synthesized)
        // Synthesised addresses of a private literal never reach here, but a learned prefix could still embed one.
        attempts.removeAll { attempt in
            if case .ipv6(let a) = attempt.host, attempt.label == "nat64", let ip = GreedProtocol.IPv6Address(bytes: a.rawValue) {
                return !guardVerdict(port: request.target.port, { $0.evaluate(address: .v6(ip)) }).isAllowed
            }
            return false
        }
        s.phase = .dialing
        let dialRequest = DialRequest(
            target: request.target, attempts: attempts, egress: config.lab.egressPolicy,
            cellularInterface: cellular.interface, verifyCellularOnReady: config.lab.verifyCellularOnReady,
            connectTimeout: limits.connectTimeout
        )
        let handle = dialer.dial(dialRequest, queue: queue) { [weak self] outcome in
            self?.assumeIsolated { $0.dialFinished(id, outcome) }
        }
        // A fake dialer may have completed synchronously, in which case the session has already moved on.
        if let s = sessions[id], s.phase == .dialing { s.dial = handle }
    }

    func dialFinished(_ id: Int, _ outcome: DialOutcome) {
        guard let s = sessions[id], s.phase == .dialing || s.phase == .preparing, let request = s.request else { return }
        s.dial = nil
        switch outcome {
        case .failed(let failure, let detail):
            dialFailures[failure, default: 0] += 1
            log?.info("session", "connect failed", fields: ["failure": "\(failure)", "detail": detail ?? "", "target": log?.redaction.targetLabel(request.target) ?? ""])
            respond(s, request.clientPrefix + Replies.failure(for: request.proxyProtocol, failure))

        case .connected(let upstream, let info):
            // Before any success reply or payload byte: where did the name really resolve to?
            // The synthesis heuristic only applies to a connection that really used the cellular interface: an address that
            // reached the app over Wi-Fi is native, whatever its low 32 bits look like.
            let viaCellular = info.interfaceType == "cellular" || (info.interfaceName != nil && info.interfaceName == cellular.status.interfaceName)
            let remoteVerdict: TargetGuard.Verdict = guardVerdict(port: request.target.port, session: s, viaCellular: viaCellular) { guardian in
                guard guardian.enabled else { return .allow }
                guard let remote = info.remoteAddress else { return .deny(.noRemoteAddress) }
                return guardian.evaluate(address: remote)
            }
            if case .deny(let why) = remoteVerdict {
                upstream.cancel()
                countGuard(why)
                respond(s, request.clientPrefix + Replies.failure(for: request.proxyProtocol, .policyDenied))
                return
            }
            egressInterfaces[info.interfaceName ?? "unknown", default: 0] += 1
            let id = s.id
            let relay = Relay(client: s.client, upstream: upstream, queue: queue, chunk: limits.relayChunk) { [weak self] _ in
                self?.assumeIsolated { $0.closeSession(id, force: false) }
            }
            s.relay = relay
            s.phase = .relaying
            s.deadline = nil
            relay.start(
                initialToUpstream: request.initialUpstreamBytes,
                initialToClient: request.clientPrefix + Replies.success(for: request.proxyProtocol)
            )
        }
    }

    // MARK: Control requests

    private func controlRequested(_ s: Session, _ request: ControlRequest) {
        guard let config else { return }
        // A control request needs no outbound connection, so a connection held over a cap is served instead of refused.
        // It was counted as a refusal on arrival; it is not one.
        if s.isRefusing { uncountOverCapacity() }
        s.phase = .control
        s.deadline = Self.now() + Self.nanos(limits.controlDeadline)
        pingSequence += 1
        let context = ControlContext(
            snapshot: snapshot(), instanceID: config.instanceID, token: config.token,
            pingSequence: pingSequence, uptimeNanos: Self.now() &- startedAt
        )
        let id = s.id
        router.handle(request, peer: s.peerClass, context: context, applyLab: { [self] lab in
            applyLab(lab)
        }, reply: { [weak self] bytes in
            // The provider may answer from any thread (a selftest), so hop onto the engine's queue.
            guard let engine = self else { return }
            engine.queue.async {
                engine.assumeIsolated { engine in
                    guard let s = engine.sessions[id], s.phase == .control else { return }
                    engine.respond(s, bytes)
                }
            }
        })
    }

    private func applyLab(_ lab: LabConfig) {
        guard var cfg = config else { return }
        let strategyChanged = lab.egressPolicy != cfg.lab.egressPolicy || lab.ipv4LiteralStrategy != cfg.lab.ipv4LiteralStrategy
        cfg.lab = lab
        config = cfg
        if strategyChanged { nat64.invalidate() }
        emit(.labConfig(lab))
    }
}

/// Whichever of two competing callbacks claims it first acts; the other does nothing.
private final class OneShot: Sendable {
    private let taken = Mutex(false)
    func claim() -> Bool { taken.withLock { value in
        if value { return false }
        value = true
        return true
    } }
}
