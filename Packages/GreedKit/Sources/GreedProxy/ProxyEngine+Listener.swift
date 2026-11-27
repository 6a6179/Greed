import Dispatch
import Foundation
import GreedProtocol
import GreedSupport
import Network

extension ProxyEngine {
    func startListener() {
        guard running, listener == nil, let config else { return }
        listenerGeneration += 1
        let generation = listenerGeneration
        let params = ListenerParameters.make(bind: config.security.bindStrategy, allowLocalEndpointReuse: config.allowLocalEndpointReuse)
        let wanted = boundPort ?? config.port

        let made: NWListener
        do {
            if wanted == 0 {
                made = try NWListener(using: params)
            } else {
                guard let port = NWEndpoint.Port(rawValue: wanted) else { throw POSIXError(.EINVAL) }
                made = try NWListener(using: params, on: port)
            }
        } catch {
            listenerStatus.state = .failed
            listenerStatus.lastError = Self.describe(error)
            emit(.listener(listenerStatus))
            scheduleRestart()
            return
        }
        listener = made
        listenerStatus.bindStrategy = config.security.bindStrategy
        listenerStatus.state = .starting
        listenerStatus.lastError = nil
        emit(.listener(listenerStatus))

        made.stateUpdateHandler = { [weak self] state in
            self?.assumeIsolated { $0.listenerStateChanged(state, generation: generation) }
        }
        made.newConnectionHandler = { [weak self] connection in
            self?.assumeIsolated { $0.accepted(connection) }
        }
        made.start(queue: queue)
    }

    func listenerStateChanged(_ state: NWListener.State, generation: Int) {
        if case .cancelled = state, retiringGeneration == generation {
            retiringGeneration = nil
            if running { startListener() }
            return
        }
        guard generation == listenerGeneration, running else { return }
        switch state {
        case .ready:
            boundPort = listener?.port?.rawValue
            listenerStatus.state = .ready
            listenerStatus.port = boundPort
            listenerStatus.lastError = nil
            restartDelay = 0.5
            restartToken += 1
            restartPending = false
            log?.info("listener", "ready", fields: ["bind": config?.security.bindStrategy.rawValue ?? "?"])
        case .waiting(let error):
            // Typically the port is held by another process; keep the reason visible instead of pretending to be up.
            listenerStatus.state = .starting
            listenerStatus.lastError = Self.describe(error)
            // Network.framework retries a waiting listener on its own, but only when the network changes; a port freed by
            // another process is not a network change, so the supervisor steps in.
            if !restartPending { scheduleRestart() }
        case .failed(let error):
            listenerStatus.state = .failed
            listenerStatus.lastError = Self.describe(error)
            // Our own cancel of the failed listener must not come back as a cancellation by the system, so the bump
            // silences its callbacks and keeps the real error visible while one restart is scheduled.
            listenerGeneration += 1
            listener?.cancel()
            listener = nil
            log?.warning("listener", "failed", fields: ["error": Self.describe(error)])
            scheduleRestart()
        case .cancelled:
            // Cancellation we did not ask for. Every cancel of our own bumps the generation first, so a cancellation that
            // still carries the current generation can only be the system's. (A rebuild's cancel is picked up above by its
            // retiring generation, before the guard would drop it.)
            listenerStatus.state = .failed
            listenerStatus.lastError = "listener cancelled by the system"
            listener = nil
            scheduleRestart()
        case .setup:
            break
        @unknown default:
            break
        }
        emit(.listener(listenerStatus))
    }

    /// Supervises the listener: restart with backoff from 0.5 s to 5 s while the engine is meant to be running.
    func scheduleRestart() {
        guard running else { return }
        restartToken += 1
        restartPending = true
        let token = restartToken
        let delay = restartDelay
        restartDelay = min(5, restartDelay * 2)
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            self?.assumeIsolated { engine in
                guard engine.running, engine.restartToken == token else { return }
                engine.restartPending = false
                if let stuck = engine.listener {
                    // Still waiting or failed: abandon it (a bumped generation silences its callbacks) and bind afresh.
                    engine.listenerGeneration += 1
                    engine.listener = nil
                    stuck.cancel()
                }
                engine.listenerStatus.restarts += 1
                engine.emit(.listenerRebuilt(reason: "supervisor restart"))
                engine.startListener()
            }
        }
    }

    /// The parameters of the self-probe. A connection to 127.0.0.1 cannot leave this device, so it needs no interface
    /// requirement, and requiring the loopback type for one is refused with "address in use" for about 30 seconds
    /// after a listener in this process accepted a connection from this port. It must not go through a proxy.
    static func probeParameters() -> NWParameters {
        let parameters = NWParameters.tcp
        parameters.preferNoProxies = true
        return parameters
    }

    /// Dials our own listener on loopback and expects `GET ping` to answer within two seconds.
    func probeListener() {
        guard let port = boundPort, listenerStatus.state == .ready, let nwPort = NWEndpoint.Port(rawValue: port) else {
            rebuildListener(reason: "self-probe: not ready")
            return
        }
        let connection = NWConnection(host: "127.0.0.1", port: nwPort, using: Self.probeParameters())
        let token = restartToken
        let finished = ProbeFlag()

        let conclude: @Sendable (Bool, String) -> Void = { [weak self] ok, why in
            guard finished.setOnce() else { return }
            connection.cancel()
            self?.assumeIsolated { engine in
                guard engine.running, engine.restartToken == token else { return }
                if !ok { engine.rebuildListener(reason: "self-probe: \(why)") }
            }
        }

        connection.stateUpdateHandler = { state in
            switch state {
            case .ready:
                let request = "GET \(Wire.controlPathPrefix)ping HTTP/1.1\r\nHost: 127.0.0.1\r\n\(Wire.controlHeaderName): \(Wire.controlHeaderValue)\r\nConnection: close\r\n\r\n"
                connection.send(content: Data(request.utf8), completion: .contentProcessed { _ in })
                connection.receive(minimumIncompleteLength: 12, maximumLength: 256) { data, _, _, _ in
                    // Any HTTP status proves the accept loop is alive: at a session cap the probe is answered 503 or
                    // reset, and rebuilding a healthy listener under load would only cause an outage. Having connected,
                    // an empty read is the same proof; only a garbled answer is wrong.
                    let ok = data.map { $0.starts(with: Array("HTTP/1.".utf8)) } ?? true
                    conclude(ok, "bad answer")
                }
            case .failed, .waiting:
                conclude(false, "connect failed")
            default:
                break
            }
        }
        connection.start(queue: queue)
        queue.asyncAfter(deadline: .now() + 2) { conclude(false, "timeout") }
    }

    static func describe(_ error: any Error) -> String {
        if let e = error as? NWError {
            switch e {
            case .posix(let code): return "posix \(code.rawValue) \(code)"
            default: return "\(e)"
            }
        }
        return "\(error)"
    }
}
