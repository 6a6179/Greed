#if os(macOS)
import Foundation
import GreedHelperProtocol

/// A tunnel.up that did not end in a working tunnel. Everything done so far has been undone when this is thrown.
public struct TunnelFailure: Error, CustomStringConvertible, Sendable {
    public var error: HelperProtocolError
    public var conflicts: [ConflictReport]?
    public var verification: TunnelVerification?

    public init(_ error: HelperProtocolError, conflicts: [ConflictReport]? = nil, verification: TunnelVerification? = nil) {
        self.error = error
        self.conflicts = conflicts
        self.verification = verification
    }

    public var description: String { error.description }
}

public struct TunnelInfo: Equatable, Sendable {
    public var interface: String
    public var serviceID: String
    public var socksPort: UInt16
    public var generation: Int
    public var verification: TunnelVerification
    public var conflicts: [ConflictReport]
}

/// Full-tunnel mode. Nothing persistent is written: the interface and its routes live as long as the engine's
/// descriptor, and the fabricated service lives as long as this process's dynamic-store session.
public final class TunnelController: @unchecked Sendable {
    private struct Active {
        var utun: UtunDevice?
        var engine: (any EngineProcess)?
        var serviceID: String
        var keysAdded: [String] = []
        var interface: String
        var socksPort: UInt16
        var generation: Int
    }

    private let backends: HelperBackends
    private let identity: HelperIdentity
    private let sweeper: StaleStateSweeper
    private let detector: ConflictDetector
    private let log: HelperLog
    private let enginePath: String
    private var active: Active?
    private var generationCounter = 0

    public init(backends: HelperBackends, identity: HelperIdentity, enginePath: String = HelperPaths.tunBinary, log: @escaping HelperLog) {
        self.backends = backends
        self.identity = identity
        self.enginePath = enginePath
        self.log = log
        self.sweeper = StaleStateSweeper(store: backends.store, interfaces: backends.interfaces, processes: backends.processes, identity: identity, log: log)
        self.detector = ConflictDetector(commands: backends.commands, store: backends.store)
    }

    public var isUp: Bool { active != nil }
    /// The generation the next successful `up` will carry, so an exit callback can be bound to it before it exists.
    public var nextGeneration: Int { generationCounter + 1 }
    public var interface: String? { active?.interface }
    public var socksPort: UInt16? { active?.socksPort }
    public var generation: Int? { active?.generation }
    public var serviceID: String? { active?.serviceID }

    public func sweepStale() throws -> [String] {
        try sweeper.sweep(activeServiceID: active?.serviceID)
    }

    public func currentConflicts() -> [ConflictReport] {
        guard let active else { return [] }
        return detector.detect(ourInterface: active.interface)
    }

    /// Runs the post-start checks again against the live tunnel. Nil when no tunnel is up.
    public func currentVerification() -> TunnelVerification? {
        guard let active else { return nil }
        return verify(serviceID: active.serviceID, interface: active.interface)
    }

    /// The 9-step sequence. Each failure unwinds what came before it.
    public func up(socksPort: UInt16, onEngineExit: @escaping @Sendable (Int32) -> Void) throws -> TunnelInfo {
        guard active == nil else { throw TunnelFailure(HelperProtocolError(.wrongMode, "tunnel is already up")) }

        // 1. Stale state first, so AddTemporaryValue cannot be refused by a leftover key.
        do { _ = try sweeper.sweep(activeServiceID: nil) } catch {
            throw TunnelFailure(HelperProtocolError(.backendFailure, "stale-state sweep failed: \(error)"))
        }
        let before = detector.detect(ourInterface: nil)
        if !before.isEmpty {
            throw TunnelFailure(HelperProtocolError(.conflict, before[0].detail), conflicts: before)
        }

        generationCounter += 1
        var state = Active(utun: nil, engine: nil, serviceID: identity.makeServiceID(), interface: "", socksPort: socksPort, generation: generationCounter)
        do {
            // 2. The interface.
            let utun = try step("open utun") { try backends.utun.open() }
            state.utun = utun
            state.interface = utun.name
            active = state

            // 3. Addresses.
            try step("configure \(utun.name)") {
                try backends.commands.runChecked(CommandPolicy.ifconfig, [
                    utun.name, "inet", TunnelAddressing.localV4, TunnelAddressing.localV4, "netmask", "255.255.255.255",
                    "mtu", String(TunnelAddressing.mtu), "up",
                ])
                try backends.commands.runChecked(CommandPolicy.ifconfig, [utun.name, "inet6", TunnelAddressing.localV6, "prefixlen", "128", "alias"])
            }

            // 4. The engine takes the descriptor; the helper's copy is closed so the interface dies with the engine.
            let engine = try step("start engine") {
                try backends.engine.spawn(executable: enginePath, utun: utun, onExit: onEngineExit)
            }
            active?.engine = engine
            try step("send engine config") { try engine.writeConfig(Data(EngineConfig.frame(EngineConfig.render(socksPort: socksPort)))) }
            backends.utun.close(utun)
            active?.utun = nil

            // 5. Routes bound to the interface; they vanish with it.
            try step("add routes") {
                for (family, destination) in [("-inet", "0.0.0.0/1"), ("-inet", "128.0.0.0/1"), ("-inet6", "::/1"), ("-inet6", "8000::/1")] {
                    try backends.commands.runChecked(CommandPolicy.route, ["-q", "-n", "add", family, destination, "-interface", utun.name])
                }
                try backends.commands.runChecked(CommandPolicy.route, ["-q", "-n", "add", "-inet", "-host", TunnelAddressing.dnsV4, "-interface", utun.name])
            }

            // 6. The engine must answer before the system is pointed at it.
            let answer = try step("DNS readiness") { try backends.dns.queryFakeIP(server: TunnelAddressing.dnsV4, timeout: 2) }
            guard answer.hasPrefix(TunnelAddressing.fakeIPPrefix) else {
                throw HelperProtocolError(.backendFailure, "DNS readiness: the engine answered \(answer), not a fake IP")
            }

            // 7. The fabricated primary service. A refused add is an error, never ignored.
            let marker = PlistValue.string(identity.marker)
            let services: [(String, PlistValue)] = [
                ("IPv4", .dict([
                    "Addresses": .array([.string(TunnelAddressing.localV4)]), "InterfaceName": .string(utun.name),
                    "Router": .string(TunnelAddressing.localV4), "OverridePrimary": .int(1), DynamicStoreKeys.markerField: marker,
                ])),
                ("IPv6", .dict([
                    "Addresses": .array([.string(TunnelAddressing.localV6)]), "InterfaceName": .string(utun.name),
                    "Router": .string(TunnelAddressing.localV6), "OverridePrimary": .int(1), DynamicStoreKeys.markerField: marker,
                ])),
                ("DNS", .dict(["ServerAddresses": .array([.string(TunnelAddressing.dnsV4)]), DynamicStoreKeys.markerField: marker])),
            ]
            for (proto, value) in services {
                let key = DynamicStoreKeys.serviceKey(state.serviceID, proto)
                try step("publish \(key)") { try backends.store.addTemporary(key: key, value: value) }
                active?.keysAdded.append(key)
            }

            // 8. Caches.
            flushCaches()

            // 9. Verify. configd reacts asynchronously, so give it a moment before calling it a failure.
            var verification = verify(serviceID: state.serviceID, interface: utun.name)
            var attempts = 1
            while !verification.ok && attempts < 10 {
                backends.clock.sleep(0.2)
                verification = verify(serviceID: state.serviceID, interface: utun.name)
                attempts += 1
            }
            let conflicts = detector.detect(ourInterface: utun.name)
            guard verification.ok else {
                teardown(flush: true, cause: "verification failed")
                throw TunnelFailure(
                    HelperProtocolError(.verifyFailed, verifyMessage(verification, conflicts)), conflicts: conflicts.isEmpty ? nil : conflicts, verification: verification)
            }
            log("tunnel up on \(utun.name)")
            return TunnelInfo(interface: utun.name, serviceID: state.serviceID, socksPort: socksPort, generation: state.generation, verification: verification, conflicts: conflicts)
        } catch let failure as TunnelFailure {
            throw failure
        } catch {
            let wrapped = error as? HelperProtocolError ?? HelperProtocolError(.backendFailure, "\(error)")
            teardown(flush: true, cause: "step failed: \(wrapped.code.rawValue)")
            throw TunnelFailure(wrapped)
        }
    }

    /// Reverse of `up`. Returns whether there was a tunnel.
    @discardableResult
    public func down(cause: String = "requested") -> Bool {
        guard active != nil else { return false }
        teardown(flush: true, cause: cause)
        return true
    }

    /// Keys first, so the system picks its real network again; then the engine, which takes the interface and its
    /// routes with it; then the caches.
    private func teardown(flush: Bool, cause: String) {
        guard let state = active else { return }
        active = nil
        for key in state.keysAdded.reversed() {
            do { try backends.store.remove(key: key) } catch { log("could not remove \(key): \(error)") }
        }
        state.engine?.terminate()
        if let utun = state.utun { backends.utun.close(utun) }
        if flush { flushCaches() }
        log("tunnel down (\(cause))")
    }

    private func flushCaches() {
        _ = try? backends.commands.run(CommandPolicy.dscacheutil, ["-flushcache"])
        _ = try? backends.commands.run(CommandPolicy.killall, ["-HUP", "mDNSResponder"])
    }

    func verify(serviceID: String, interface: String) -> TunnelVerification {
        let primary = (try? backends.store.value(forKey: DynamicStoreKeys.globalIPv4))?.dictValue?["PrimaryService"]?.stringValue == serviceID
        var resolver = false
        if let out = try? backends.commands.run(CommandPolicy.scutil, ["--dns"]), out.status == 0 {
            resolver = NetParsers.parseDNSResolvers(out.stdout).first(where: \.isDefault)?.nameservers.first == TunnelAddressing.dnsV4
        }
        var route = false
        if let out = try? backends.commands.run(CommandPolicy.route, ["-n", "get", "1.1.1.1"]), out.status == 0 {
            route = NetParsers.parseRouteGetInterface(out.stdout) == interface
        }
        return TunnelVerification(primaryServiceIsGreed: primary, firstResolverIsGreed: resolver, publicRouteUsesTunnel: route)
    }

    private func verifyMessage(_ v: TunnelVerification, _ conflicts: [ConflictReport]) -> String {
        var problems: [String] = []
        if !v.primaryServiceIsGreed { problems.append("Greed's service did not become the primary one") }
        if !v.firstResolverIsGreed { problems.append("the first DNS resolver is not Greed's") }
        if !v.publicRouteUsesTunnel { problems.append("a public address does not route through the tunnel") }
        let culprit = conflicts.first?.culprit.map { " (\($0) is in the way)" } ?? ""
        return "The tunnel started but does not control the network: \(problems.joined(separator: "; "))\(culprit)."
    }

    private func step<T>(_ name: String, _ body: () throws -> T) throws -> T {
        do {
            return try body()
        } catch let error as HelperProtocolError {
            throw HelperProtocolError(error.code, "\(name): \(error.message)")
        } catch {
            throw HelperProtocolError(.backendFailure, "\(name): \(error)")
        }
    }
}
#endif
