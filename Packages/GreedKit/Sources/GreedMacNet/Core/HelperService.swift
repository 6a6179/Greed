#if os(macOS)
import Foundation
import GreedHelperProtocol

public typealias SessionID = Int

public struct HelperConfig: Sendable {
    /// The uid that may talk to the helper. It is the security boundary: an ad-hoc signature has no stable identity to
    /// pin, so anything running as this user can drive the helper (within the fixed verbs).
    public var allowedUID: UInt32
    public var pingTimeout: Double
    /// nil keeps the helper alive with no client (dev mode).
    public var idleExit: Double?
    public var enginePath: String

    public init(allowedUID: UInt32, pingTimeout: Double = HelperProtocolInfo.pingTimeoutSeconds, idleExit: Double? = HelperProtocolInfo.idleExitSeconds, enginePath: String = HelperPaths.tunBinary) {
        self.allowedUID = allowedUID
        self.pingTimeout = pingTimeout
        self.idleExit = idleExit
        self.enginePath = enginePath
    }
}

public struct ServiceReply: Sendable {
    public var response: HelperResponse
    /// The server closes the connection after sending the reply.
    public var closeSession: Bool
    /// Runs after the reply is on the wire (uninstall removes the files and boots the daemon out).
    public var afterReply: (@Sendable () -> Void)?
}

public enum ConnectDecision: Sendable {
    case accepted(SessionID)
    case rejected(HelperResponse)
}

public struct BootRecovery: Equatable, Sendable {
    /// A journal was replayed, a tunnel was torn down or stale keys were removed.
    public var didWork: Bool
    /// Steps that failed. A non-empty list means leftover state may remain.
    public var errors: [String]
    /// Services whose proxy settings were left alone because they were changed after Greed wrote them.
    public var leftAlone: [String] = []

    /// What `greedd --restore-and-exit` exits with: 2 when something failed, 3 when the restore finished but some services
    /// were left as the user changed them (Greed's proxy may still be on there), otherwise 0.
    public var exitCode: Int32 { !errors.isEmpty ? 2 : (leftAlone.isEmpty ? 0 : 3) }
}

/// The verb state machine. Every call must come from one serial queue (the server's); it is `@unchecked Sendable`
/// only so it can be captured by that queue's closures. All privileged work goes through `HelperBackends`.
public final class HelperService: @unchecked Sendable {
    private struct Session {
        var id: SessionID
        var peer: PeerIdentity
        var helloMajor: Int?
        var lastHeartbeat: Double
        var timer: (any ClockTimer)?
    }

    private let config: HelperConfig
    private let backends: HelperBackends
    private let identity: HelperIdentity
    private let log: HelperLog
    /// Set by a failed tunnel.up for the log line that `handle` writes right after; never part of the reply.
    private var lastFailureDetail: String?
    private let proxy: ProxyModeController
    private let tunnel: TunnelController

    private var session: Session?
    private var nextSessionID = 1
    private var mode: HelperMode = .off
    private var activePort: UInt16?
    private var lastRestore: RestoreRecord?
    private var conflicts: [ConflictReport] = []
    private var verification: TunnelVerification?
    private var idleTimer: (any ClockTimer)?
    private var retryTimer: (any ClockTimer)?
    /// The port Greed's system proxy still points at after a restore or start that did not finish, for the session that
    /// owned it. Another session never inherits it: it never owned that port.
    private var pendingPort: UInt16?

    /// Seconds between attempts to finish a restore that failed; the last value repeats until it works.
    static let restoreRetryDelays: [Double] = [5, 15, 30]

    /// The server sets this so the helper can close a connection it ended itself (ping timeout, SIGTERM).
    public var onSessionClosedByHelper: (@Sendable (SessionID) -> Void)?
    public var onIdleExit: (@Sendable () -> Void)?
    /// Hops back onto the service's queue. The engine's exit callback arrives on an arbitrary thread.
    public var executor: @Sendable (@escaping @Sendable () -> Void) -> Void = { $0() }

    public init(config: HelperConfig, backends: HelperBackends, identity: HelperIdentity, log: @escaping HelperLog) {
        self.config = config
        self.backends = backends
        self.identity = identity
        self.log = log
        proxy = ProxyModeController(backends: backends, identity: identity, log: log)
        tunnel = TunnelController(backends: backends, identity: identity, enginePath: config.enginePath, log: log)
        // Survives the idle exit: the next launchd start (or boot) still knows why the last restore happened.
        lastRestore = backends.restoreRecords.load()
    }

    // MARK: Lifecycle

    /// Replays a leftover journal and sweeps stale keys. Run at every start, before anything connects.
    public func bootRecovery() -> BootRecovery {
        let hadJournal = backends.journal.status().present
        let report = restore(.all, reason: .bootRecovery)
        if journalPending() { scheduleRestoreRetry(reason: .bootRecovery, attempt: 0) }
        return BootRecovery(didWork: hadJournal || !report.isEmpty, errors: report.errors, leftAlone: report.proxyLeftAlone.map(\.name))
    }

    /// Watches the global IPv4 and DNS keys so conflicts are re-evaluated while a tunnel is up.
    public func startWatching() throws {
        try backends.store.watch(keys: [DynamicStoreKeys.globalIPv4, DynamicStoreKeys.globalDNS]) { [weak self] in
            guard let self else { return }
            self.executor { self.networkChanged() }
        }
    }

    public func networkChanged() {
        guard mode == .tunnel else { return }
        conflicts = tunnel.currentConflicts()
        if !conflicts.isEmpty { log("network changed: \(conflicts.count) conflict(s)") }
    }

    public func scheduleInitialIdleExit() { armIdleTimer() }

    public func terminate() {
        let id = session?.id
        endSession()
        _ = restore(.all, reason: .sigterm)
        if let id { onSessionClosedByHelper?(id) }
    }

    // MARK: Sessions

    public func connect(peer: PeerIdentity) -> ConnectDecision {
        guard peer.uid == config.allowedUID else {
            log("refused a connection from uid \(peer.uid)")
            return .rejected(HelperResponse(id: nil, error: HelperErrorBody(code: .unauthorized, message: "this user may not use the helper")))
        }
        guard session == nil else {
            return .rejected(HelperResponse(id: nil, error: HelperErrorBody(code: .busy, message: "another client is connected")))
        }
        idleTimer?.cancel()
        idleTimer = nil
        pendingPort = nil
        let id = nextSessionID
        nextSessionID += 1
        session = Session(id: id, peer: peer, helloMajor: nil, lastHeartbeat: backends.clock.now())
        armHeartbeatTimer()
        return .accepted(id)
    }

    /// The socket closed: the app quit, crashed or was killed. This is the primary dead-man signal.
    public func disconnect(session id: SessionID) {
        guard session?.id == id else { return }
        endSession()
        _ = restore(.all, reason: .clientDisconnected)
        settleAfterAutomaticRestore(reason: .clientDisconnected)
    }

    private func endSession() {
        session?.timer?.cancel()
        session = nil
    }

    private func touch() {
        session?.lastHeartbeat = backends.clock.now()
    }

    private func armHeartbeatTimer() {
        guard let current = session else { return }
        let id = current.id
        let remaining = max(0, current.lastHeartbeat + config.pingTimeout - backends.clock.now())
        session?.timer = backends.clock.schedule(after: remaining) { [weak self] in self?.heartbeatFired(id) }
    }

    private func heartbeatFired(_ id: SessionID) {
        guard let current = session, current.id == id else { return }
        if backends.clock.now() >= current.lastHeartbeat + config.pingTimeout {
            log("no ping for \(Int(config.pingTimeout)) s; restoring")
            endSession()
            _ = restore(.all, reason: .pingTimeout)
            onSessionClosedByHelper?(id)
            settleAfterAutomaticRestore(reason: .pingTimeout)
        } else {
            armHeartbeatTimer()
        }
    }

    private func journalPending() -> Bool { backends.journal.status().present }

    /// After a restore the helper did on its own: exit when everything is back, otherwise keep trying. A journal that is
    /// still on disk means the proxy settings still point at a port nobody serves, and launchd will not restart a helper
    /// that has exited until a client connects.
    private func settleAfterAutomaticRestore(reason: RestoreReason) {
        if journalPending() {
            scheduleRestoreRetry(reason: reason, attempt: 0)
        } else {
            retryTimer?.cancel()
            retryTimer = nil
            armIdleTimer()
        }
    }

    private func scheduleRestoreRetry(reason: RestoreReason, attempt: Int) {
        retryTimer?.cancel()
        retryTimer = nil
        idleTimer?.cancel()
        idleTimer = nil
        // A journal another version wrote cannot be read here, so a retry never changes anything. Say so once and let the
        // helper exit when idle; enable, tunnel.up and a plain uninstall keep refusing with the specific message.
        if backends.journal.hasForeignVersion() {
            log("the proxy journal was written by a different version of Greed; not retrying")
            armIdleTimer()
            return
        }
        let delays = Self.restoreRetryDelays
        let delay = delays[min(attempt, delays.count - 1)]
        log("proxy settings are still not restored; retrying in \(Int(delay)) s")
        retryTimer = backends.clock.schedule(after: delay) { [weak self] in self?.restoreRetryFired(reason: reason, attempt: attempt) }
    }

    private func restoreRetryFired(reason: RestoreReason, attempt: Int) {
        retryTimer = nil
        // A client that has switched a mode on since owns the journal now.
        guard mode == .off else { return }
        _ = restore(.all, reason: reason)
        if journalPending() {
            scheduleRestoreRetry(reason: reason, attempt: attempt + 1)
        } else {
            armIdleTimer()
        }
    }

    private func armIdleTimer() {
        guard let idle = config.idleExit, session == nil, retryTimer == nil, !journalPending() || backends.journal.hasForeignVersion() else { return }
        idleTimer?.cancel()
        idleTimer = backends.clock.schedule(after: idle) { [weak self] in
            guard let self, self.session == nil else { return }
            self.onIdleExit?()
        }
    }

    // MARK: Verbs

    public func handle(session id: SessionID, envelope: HelperEnvelope) -> ServiceReply {
        guard let current = session, current.id == id else {
            return ServiceReply(response: errorResponse(envelope.id, .busy, "no such session"), closeSession: true, afterReply: nil)
        }
        touch()
        let reply = dispatch(envelope, session: current)
        logFailure(envelope.request.verb, reply.response)
        lastFailureDetail = nil
        if session?.id == id { touch() }
        return reply
    }

    /// One line per failed request, so a refused start leaves its code in the log. Ping and status stay quiet. The
    /// message is not logged: it can name network services, which users name after themselves or their phone.
    private func logFailure(_ verb: HelperVerb, _ response: HelperResponse) {
        guard let error = response.error, verb != .ping, verb != .status else { return }
        log(Self.failureLine(verb: verb, code: error.code, detail: lastFailureDetail))
    }

    /// `detail` is already log-safe text from the helper itself (a fixed step name and the code, or a utun name); it
    /// replaces the bare code.
    static func failureLine(verb: HelperVerb, code: HelperErrorCode, detail: String? = nil) -> String {
        "request \(verb.rawValue) failed: \(detail ?? code.rawValue)"
    }

    private func dispatch(_ envelope: HelperEnvelope, session current: Session) -> ServiceReply {
        let id = envelope.id
        switch envelope.request {
        case .hello(let clientVersion):
            let major = HelperValidation.majorVersion(of: clientVersion)
            session?.helloMajor = major
            let compatible = major == HelperProtocolInfo.major
            if !compatible { log("client version \(clientVersion) does not match helper \(HelperProtocolInfo.version)") }
            return reply(id, HelperResult(helperVersion: HelperProtocolInfo.version, protocolMajor: HelperProtocolInfo.major, compatible: compatible, state: snapshot()))

        case .status:
            // The store watch may not have fired yet (right after wake), and `verification` is otherwise from tunnel.up.
            if mode == .tunnel {
                conflicts = tunnel.currentConflicts()
                if let fresh = tunnel.currentVerification() { verification = fresh }
            }
            return reply(id, HelperResult(helperVersion: HelperProtocolInfo.version, protocolMajor: HelperProtocolInfo.major, state: snapshot()))

        case .ping:
            if let port = activePort ?? (journalPending() ? pendingPort : nil), !backends.ports.ownsLoopbackListener(pid: current.peer.pid, port: port) {
                log("client no longer owns 127.0.0.1:\(port); restoring")
                _ = restore(.all, reason: .portOwnershipLost)
                endSession()
                settleAfterAutomaticRestore(reason: .portOwnershipLost)
                return ServiceReply(
                    response: errorResponse(id, .portNotOwned, "the connected app no longer owns the proxy port; Greed restored your network"),
                    closeSession: true, afterReply: nil)
            }
            return reply(id, HelperResult(state: snapshot()))

        case .proxyEnable(let params):
            if let refusal = gateMutation(id, session: current, port: params.socksPort) { return refusal }
            pendingPort = nil
            do {
                try proxy.enable(socksPort: params.socksPort, extraBypass: params.extraBypass)
                mode = .proxy
                activePort = params.socksPort
                forgetLastRestore()
                return reply(id, HelperResult(state: snapshot()))
            } catch {
                // Only a rollback that did not finish is a failed start. A refusal because an earlier journal could not
                // be restored started nothing; its own retry is already running.
                if proxy.startWroteJournal, journalPending() {
                    pendingPort = params.socksPort
                    noteFailedStart(error)
                }
                return failure(id, error)
            }

        case .proxyDisable:
            guard mode != .tunnel else { return refuse(id, .wrongMode, "the tunnel is up; use tunnel.down") }
            let report = restore(.proxy, reason: .requested)
            return reply(id, HelperResult(state: snapshot(), restore: report))

        case .tunnelUp(let params):
            if let refusal = gateMutation(id, session: current, port: params.socksPort) { return refusal }
            do {
                // Old system-proxy settings from an earlier run would otherwise stay on beside the tunnel.
                if journalPending() { try proxy.restore() }
                try proxy.checkQuarantineCleared()
                let generation = tunnel.nextGeneration
                let info = try tunnel.up(socksPort: params.socksPort) { [weak self] status in
                    guard let self else { return }
                    self.executor { self.engineExited(generation: generation, status: status) }
                }
                mode = .tunnel
                activePort = params.socksPort
                forgetLastRestore()
                conflicts = info.conflicts
                verification = info.verification
                return reply(id, HelperResult(state: snapshot()))
            } catch {
                // The tunnel writes no proxy journal, so a journal still here is the leftover one that could not be
                // restored; the retry already armed for it keeps going.
                lastFailureDetail = (error as? TunnelFailure)?.logDetail
                return failure(id, error)
            }

        case .tunnelDown:
            guard mode != .proxy else { return refuse(id, .wrongMode, "system proxy is on; use proxy.disable") }
            let report = restore(.tunnel, reason: .requested)
            return reply(id, HelperResult(state: snapshot(), restore: report))

        case .restore:
            let report = restore(.all, reason: .requested)
            return reply(id, HelperResult(state: snapshot(), restore: report))

        case .uninstall:
            let report = restore(.all, reason: .requested)
            // The journal is the only way back to the original proxy settings. If the restore did not finish, keep it,
            // the helper and the session, so the app can show why and the user can retry.
            if !report.errors.isEmpty || journalPending() {
                log("uninstall refused: the restore did not finish")
                let why = report.errors.isEmpty ? "the saved proxy settings are still on disk" : report.errors.joined(separator: "; ")
                return refuse(id, .backendFailure, "your network settings could not be put back, so nothing was removed: \(why). From Terminal: sudo sh scripts/uninstall-helper.sh --force")
            }
            let files = backends.uninstaller
            let commands = backends.commands
            let log = self.log
            let response = HelperResponse(id: id, result: HelperResult(state: snapshot(), restore: report))
            endSession()
            return ServiceReply(response: response, closeSession: true) {
                do { _ = try files.removeInstalledFiles() } catch { log("uninstall: could not remove files: \(error)") }
                // bootout can wait for this very process to exit, and this queue also serves SIGTERM.
                DispatchQueue.global().async { _ = try? commands.run(CommandPolicy.launchctl, ["bootout", "system/\(HelperPaths.label)"]) }
            }
        }
    }

    private func gateMutation(_ id: Int, session current: Session, port: UInt16) -> ServiceReply? {
        guard let major = current.helloMajor else { return refuse(id, .helloRequired, "send hello before changing the network") }
        guard major == HelperProtocolInfo.major else {
            return refuse(id, .versionMismatch, "the app and the helper are different versions; update the helper")
        }
        guard mode == .off else { return refuse(id, .wrongMode, "a mode is already active; turn it off first") }
        guard backends.ports.ownsLoopbackListener(pid: current.peer.pid, port: port) else {
            return refuse(id, .portNotOwned, "the connected app does not own 127.0.0.1:\(port)")
        }
        return nil
    }

    func engineExited(generation: Int, status: Int32) {
        guard mode == .tunnel, tunnel.generation == generation else { return }
        log("tunnel engine exited with status \(status); restoring")
        _ = restore(.tunnel, reason: .engineExited)
    }

    // MARK: Restore

    private enum Scope { case all, proxy, tunnel }

    /// Best effort and idempotent: every step runs, failures are collected in the report.
    @discardableResult
    private func restore(_ scope: Scope, reason: RestoreReason) -> RestoreReport {
        var report = RestoreReport()
        let wasActive = mode != .off

        if scope != .proxy, tunnel.isUp {
            tunnel.down(cause: reason.rawValue)
            report.tunnelTornDown = true
        }
        if scope != .tunnel {
            do {
                let outcome = try proxy.restore()
                report.proxyRestored = outcome.restored
                report.proxyLeftAlone = outcome.leftAlone
                report.proxyMissing = outcome.missing
            } catch {
                report.errors.append("proxy restore: \(error)")
                log("proxy restore failed: \(error)")
            }
        }
        if scope == .all {
            do { report.staleStateRemoved = try tunnel.sweepStale() } catch {
                report.errors.append("stale-state sweep: \(error)")
                log("stale-state sweep failed: \(error)")
            }
        }

        if scope != .tunnel {
            pendingPort = journalPending() ? (activePort ?? pendingPort) : nil
        }
        mode = .off
        activePort = nil
        conflicts = []
        verification = nil
        if wasActive || !report.isEmpty {
            let record = RestoreRecord(reason: reason, at: isoTimestamp(backends.clock.wallClock()), report: report)
            lastRestore = record
            do { try backends.restoreRecords.save(record) } catch { log("could not keep the restore record: \(error)") }
            log("restored (\(reason.rawValue))")
        }
        // A client that stays connected never triggers the disconnect path, so its failed restore needs its own retry.
        if scope != .tunnel, session != nil, journalPending() { scheduleRestoreRetry(reason: reason, attempt: 0) }
        return report
    }

    /// An enable or up failed and the rollback left Greed's settings on: say so and keep trying.
    private func noteFailedStart(_ error: any Error) {
        var report = RestoreReport()
        report.errors.append("start failed and the rollback did not finish: \(error)")
        let record = RestoreRecord(reason: .startFailed, at: isoTimestamp(backends.clock.wallClock()), report: report)
        lastRestore = record
        do { try backends.restoreRecords.save(record) } catch { log("could not keep the restore record: \(error)") }
        scheduleRestoreRetry(reason: .startFailed, attempt: 0)
    }

    /// A new mode supersedes the old explanation.
    private func forgetLastRestore() {
        lastRestore = nil
        backends.restoreRecords.clear()
    }

    // MARK: Replies

    private func snapshot() -> HelperState {
        HelperState(
            mode: mode, tunnelInterface: tunnel.interface, socksPort: activePort.map(Int.init), journal: proxy.journalStatus(),
            conflicts: conflicts, lastRestore: lastRestore, verification: verification)
    }

    private func reply(_ id: Int, _ result: HelperResult) -> ServiceReply {
        ServiceReply(response: HelperResponse(id: id, result: result), closeSession: false, afterReply: nil)
    }

    private func errorResponse(_ id: Int?, _ code: HelperErrorCode, _ message: String) -> HelperResponse {
        HelperResponse(id: id, error: HelperErrorBody(code: code, message: message))
    }

    private func refuse(_ id: Int, _ code: HelperErrorCode, _ message: String) -> ServiceReply {
        ServiceReply(response: errorResponse(id, code, message), closeSession: false, afterReply: nil)
    }

    private func failure(_ id: Int, _ error: any Error) -> ServiceReply {
        let body: HelperErrorBody
        switch error {
        case let f as TunnelFailure:
            body = HelperErrorBody(code: f.error.code, message: f.error.message, conflicts: f.conflicts, verification: f.verification)
        case let e as HelperProtocolError:
            body = HelperErrorBody(code: e.code, message: e.message)
        default:
            body = HelperErrorBody(code: .internalError, message: "\(error)")
        }
        return ServiceReply(response: HelperResponse(id: id, error: body), closeSession: false, afterReply: nil)
    }
}
#endif
