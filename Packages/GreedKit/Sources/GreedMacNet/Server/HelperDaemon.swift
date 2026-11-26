#if os(macOS)
import Darwin
import Dispatch
import Foundation
import GreedHelperProtocol

/// The daemon's wiring. The real path is only ever started by launchd as root and has never been executed by the
/// people who wrote it; the dev path wires recording fakes and refuses to run as root.
public enum HelperDaemon {
    static func stderrLog() -> HelperLog {
        { line in
            let stamp = ISO8601DateFormatter().string(from: Date())
            FileHandle.standardError.write(Data("\(stamp) greedd: \(line)\n".utf8))
        }
    }

    public static func main(arguments: [String]) -> Never {
        let log = stderrLog()
        // A write to a pipe or socket whose reader is gone must return EPIPE so the error paths run; the default action
        // would end the root daemon without restoring anything.
        signal(SIGPIPE, SIG_IGN)
        switch DaemonLaunchPlan.decide(arguments: Array(arguments.dropFirst()), effectiveUID: geteuid()) {
        case .printVersion:
            print(HelperProtocolInfo.version)
            exit(0)
        case .refuse(let reason):
            log("refused: \(reason)")
            exit(64)
        case .runReal(let ignored):
            if let ignored { log(ignored) }
            runReal(log: log)
        case .runDev(let socket, let pingTimeout):
            runDev(socketPath: socket, pingTimeout: pingTimeout, log: log)
        case .restoreAndExit:
            restoreAndExit(log: log)
        }
    }

    // MARK: Restore only

    private static func restoreAndExit(log: @escaping HelperLog) -> Never {
        let queue = DispatchQueue(label: "app.greed.helper.restore")
        let backends: HelperBackends
        do { backends = try RealBackends.make(queue: queue) } catch {
            log("cannot restore: \(error)")
            exit(78)
        }
        let identity = HelperIdentity(bootID: UUID().uuidString, pid: getpid(), makeServiceID: { UUID().uuidString })
        let service = HelperService(config: HelperConfig(allowedUID: 0, idleExit: nil), backends: backends, identity: identity, log: log)
        let recovery = queue.sync { service.bootRecovery() }
        for error in recovery.errors { log("restore problem: \(error)") }
        log(recovery.didWork ? "restored leftover state" : "nothing to restore")
        for name in recovery.leftAlone { log("left alone (changed since Greed wrote it): \(name)") }
        // 3: the restore finished but some services were left as the user changed them, so Greed's proxy may still be on there.
        exit(!recovery.errors.isEmpty ? 2 : (recovery.leftAlone.isEmpty ? 0 : 3))
    }

    // MARK: Real

    private static func runReal(log: @escaping HelperLog) -> Never {
        let queue = DispatchQueue(label: "app.greed.helper")
        let config: HelperConfigFile
        let listenFD: Int32
        let backends: HelperBackends
        do {
            config = try HelperConfigFile.load(path: HelperPaths.helperConfig, requiredOwner: 0)
            backends = try RealBackends.make(queue: queue)
            listenFD = try ListenSocket.launchd(name: HelperPaths.launchdSocketName)
        } catch {
            log("cannot start: \(error)")
            exit(78)
        }

        let identity = HelperIdentity(bootID: UUID().uuidString, pid: getpid(), makeServiceID: { UUID().uuidString })
        let service = HelperService(config: HelperConfig(allowedUID: config.allowedUID), backends: backends, identity: identity, log: log)
        service.executor = { work in queue.async(execute: work) }
        let server = HelperSocketServer(listenFD: listenFD, queue: queue, service: service, credentials: RealPeerCredentialReader(), log: log)

        queue.sync {
            let recovery = service.bootRecovery()
            if recovery.didWork { log("start-up recovery restored leftover state") }
            do { try service.startWatching() } catch { log("not watching network changes: \(error)") }
            if StartupDisposition.decide(didRecoveryWork: recovery.didWork, connectionPending: server.hasPendingConnection()) == .exitNow {
                exit(0)
            }
            service.onIdleExit = { exit(0) }
            service.scheduleInitialIdleExit()
            server.start()
        }
        installSignalHandlers(signals: [SIGTERM], queue: queue, service: service)
        log("serving for uid \(config.allowedUID)")
        dispatchMain()
    }

    // MARK: Dev

    private static func runDev(socketPath: String, pingTimeout: Double?, log: @escaping HelperLog) -> Never {
        let queue = DispatchQueue(label: "app.greed.helper.dev")
        let operations = OperationLog(sink: { line in log("op \(line)") })
        let fakes = FakeBackendSet(log: operations)
        fakes.store.seedPrimaryService()
        var backends = fakes.backends
        // Real time, so pings and timeouts behave; the real ownership check, which only reads; fakes for everything
        // that would change the Mac.
        backends.clock = RealClock(queue: queue)
        backends.ports = RealPortOwnership()
        backends.processes = RealProcessLiveness()

        let listenFD: Int32
        do { listenFD = try ListenSocket.bindUnix(path: socketPath) } catch {
            log("cannot listen: \(error)")
            exit(78)
        }

        let identity = HelperIdentity(bootID: UUID().uuidString, pid: getpid(), makeServiceID: { UUID().uuidString })
        var config = HelperConfig(allowedUID: UInt32(geteuid()), idleExit: nil)
        if let pingTimeout { config.pingTimeout = pingTimeout }
        let service = HelperService(config: config, backends: backends, identity: identity, log: log)
        service.executor = { work in queue.async(execute: work) }
        let server = HelperSocketServer(listenFD: listenFD, queue: queue, service: service, credentials: RealPeerCredentialReader(), log: log)
        queue.sync {
            _ = service.bootRecovery()
            try? service.startWatching()
            server.start()
        }
        installSignalHandlers(signals: [SIGTERM, SIGINT], queue: queue, service: service)
        log("dev mode (dry run): listening on \(socketPath)")
        dispatchMain()
    }

    private static func installSignalHandlers(signals: [Int32], queue: DispatchQueue, service: HelperService) {
        for number in signals {
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: queue)
            source.setEventHandler {
                service.terminate()
                exit(0)
            }
            source.resume()
            signalSources.append(source)
        }
    }

    nonisolated(unsafe) private static var signalSources: [any DispatchSourceSignal] = []
}

public enum RealBackends {
    /// Every privileged operation, for real. Nothing in here has been run by its authors.
    public static func make(queue: DispatchQueue) throws -> HelperBackends {
        HelperBackends(
            commands: ProcessCommandRunner(scope: .helper), utun: RealUtunOpener(), engine: RealEngineSpawner(),
            store: try SCDynamicStoreBackend(queue: queue), preferences: SCPreferencesBackend(), journal: FileJournalStore(),
            ports: RealPortOwnership(), interfaces: RealInterfaceChecker(), processes: RealProcessLiveness(), dns: UDPDNSProbe(),
            uninstaller: RealHelperUninstaller(), clock: RealClock(queue: queue), restoreRecords: FileRestoreRecordStore())
    }
}
#endif
