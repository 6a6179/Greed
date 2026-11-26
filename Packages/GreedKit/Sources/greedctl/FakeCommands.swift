import Foundation
import GreedProtocol
import GreedProxy
import GreedSupport
import GreedTestSupport

enum FakeCommands {
    /// `fake-phone --lan-auth`: the real engine with LAN access `authenticated`, where a client that connects over `::1`
    /// is rewritten to look like a LAN peer (`fd00::1`) and a client over `127.0.0.1` stays loopback. That is how the LAN
    /// handshake is exercised on one machine without a wildcard listener, which the firewall here would prompt for.
    static func fakeLanPhone(_ ctx: Context) async throws -> Int32 {
        let provider = FakePhoneProvider(labMode: ctx.args.value("lab") != "off", hotspotActive: ctx.args.flag("hotspot"))
        let rewrite: @Sendable (GreedProtocol.IPAddress?) -> GreedProtocol.IPAddress? = { peer in
            if case .v6(let a)? = peer, a == IPv6Address.loopback { return IPAddress(string: "fd00::1") }
            return peer
        }
        let engine = ProxyEngine(
            dialer: NetworkDialer(), cellular: FakeCellularSource(status: .unknown), nat64Source: DNSServiceNAT64Source(),
            synthesizer: SystemAddressSynthesizer(), provider: provider, log: nil, heartbeatClock: SystemHeartbeatClock(),
            testing: EngineTesting(peerAddress: rewrite)
        )
        let instanceID = "fake-lan-" + String(UInt32.random(in: 0...UInt32.max), radix: 16)
        let security = SecurityConfig(bindStrategy: .loopbackOnly, lanAccess: .authenticated, targetGuardEnabled: false)
        try await engine.start(ProxyConfiguration(
            port: try ctx.args.port("port") ?? Wire.phoneProxyPort, lab: LabConfig.simulatorDefault, security: security, instanceID: instanceID,
            token: AuthToken.generate(), limits: ProxyLimits()
        ))
        var bound: UInt16?
        for _ in 0..<500 {
            let snap = await engine.snapshot()
            if snap.listener.state == .ready, let p = snap.listener.port { bound = p; break }
            if snap.listener.state == .failed { throw CommandFailure("listener failed: \(snap.listener.lastError ?? "unknown")", code: 2) }
            try await Task.sleep(for: .milliseconds(10))
        }
        guard let bound else { throw CommandFailure("listener did not become ready", code: 2) }
        print("fake LAN phone on port \(bound): 127.0.0.1 is trusted (pairing works), ::1 is treated as a LAN peer (challenge required)")
        print("instance \(instanceID)")
        await waitForInterrupt(limit: try ctx.args.double("duration"))
        await engine.stop()
        return 0
    }

    static func fakePhone(_ ctx: Context) async throws -> Int32 {
        if ctx.args.flag("lan-auth") { return try await fakeLanPhone(ctx) }
        var options = FakePhone.Options()
        options.port = try ctx.args.port("port") ?? Wire.phoneProxyPort
        options.labMode = ctx.args.value("lab") != "off"
        options.guardEnabled = ctx.args.flag("guard")
        options.hotspotActive = ctx.args.flag("hotspot")
        if let cellular = ctx.args.value("cellular") {
            guard let status = CellularPathStatus(rawValue: cellular) else {
                throw CommandFailure("--cellular must be one of \(CellularPathStatus.allCases.map(\.rawValue).joined(separator: ", "))", code: 2)
            }
            options.cellular = status
        }
        let phone: FakePhone
        do {
            phone = try await FakePhone.start(options)
        } catch {
            throw CommandFailure("could not start the fake phone: \(error)", code: 2)
        }
        print("fake phone listening on 127.0.0.1:\(phone.port) (real ProxyEngine, systemDefault egress, target guard \(options.guardEnabled ? "on" : "OFF"), lab mode \(options.labMode ? "on" : "off"))")
        print("instance \(phone.instanceID)")
        await waitForInterrupt(limit: try ctx.args.double("duration"))
        await phone.stop()
        return 0
    }

    static func fakeOrigin(_ ctx: Context) async throws -> Int32 {
        let origin = try await LocalOrigin.start(.http)
        print("local origin on 127.0.0.1:\(origin.port)   routes: /hello /ip /headers /bytes/<n>?seed=<s> /sink")
        await waitForInterrupt(limit: try ctx.args.double("duration"))
        origin.stop()
        return 0
    }

    /// `fake-usbmuxd --socket PATH --map 41080:N`, plus fault flags and, with `--control-stdin`, a line-based console.
    static func fakeUsbmuxd(_ ctx: Context) async throws -> Int32 {
        guard let path = ctx.args.value("socket") else { throw CommandFailure("fake-usbmuxd needs --socket PATH", code: 2) }
        var map: [UInt16: UInt16] = [:]
        for entry in ctx.args.all("map") {
            let parts = entry.split(separator: ":")
            guard parts.count == 2, let phonePort = UInt16(parts[0]), let tcpPort = UInt16(parts[1]) else {
                throw CommandFailure("--map expects PHONEPORT:TCPPORT, got \(entry)", code: 2)
            }
            map[phonePort] = tcpPort
        }
        if map.isEmpty { throw CommandFailure("fake-usbmuxd needs at least one --map PHONEPORT:TCPPORT", code: 2) }
        var devices = [FakeUsbmuxd.Device(deviceID: 1, udid: ctx.args.value("udid") ?? "00000000-FAKEDEVICE0001")]
        if ctx.args.flag("no-device") { devices = [] }
        let mux = FakeUsbmuxd(socketPath: path, devices: devices, portMap: map)
        var faults = FakeUsbmuxd.Faults()
        faults.connectDelay = try ctx.args.double("connect-delay") ?? 0
        faults.dropAfterDeviceBytes = try ctx.args.int("drop-after")
        faults.connectResult = try ctx.args.int("connect-result")
        faults.acceptThenSilent = ctx.args.flag("silent")
        mux.faults = faults
        do {
            try mux.start()
        } catch {
            throw CommandFailure("could not listen on \(path): \(error)", code: 2)
        }
        print("fake usbmuxd on \(path); export GREED_USBMUXD_SOCKET=\(path)")
        for (phonePort, tcpPort) in map.sorted(by: { $0.key < $1.key }) { print("  device port \(phonePort) -> 127.0.0.1:\(tcpPort)") }

        let console: Task<Void, Never>? = ctx.args.flag("control-stdin")
            ? Task.detached {
                print("console: attach <id> | detach <id> | silent on|off | refuse on|off | drop-listeners | drop-streams")
                while let line = readLine() {
                    let words = line.split(separator: " ").map(String.init)
                    switch words.first {
                    case "attach": if let id = words.dropFirst().first.flatMap(Int.init) { mux.attach(.init(deviceID: id, udid: "00000000-FAKEDEVICE\(String(format: "%04d", id))")) }
                    case "detach": if let id = words.dropFirst().first.flatMap(Int.init) { mux.detach(deviceID: id) }
                    case "silent": mux.faults.acceptThenSilent = words.dropFirst().first == "on"
                    case "refuse": mux.faults.connectResult = words.dropFirst().first == "on" ? 3 : nil
                    case "drop-listeners": mux.dropListeners()
                    case "drop-streams": mux.dropStreams()
                    default: print("unknown command")
                    }
                }
            }
            : nil
        await waitForInterrupt(limit: try ctx.args.double("duration"))
        console?.cancel()
        mux.stop()
        return 0
    }
}
