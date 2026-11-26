import Foundation
import GreedLink
import GreedProtocol

enum BasicCommands {
    struct DeviceRow: Codable {
        var deviceID: Int
        var udid: String
        var connectionType: String
        var productID: Int?
    }

    struct DevicesReport: Codable {
        var socket: String
        var devices: [DeviceRow]
    }

    static func devices(_ ctx: Context) async throws -> Int32 {
        let client = ctx.usbmux
        let list: [UsbmuxDevice]
        do {
            list = try await client.listDevices(includeNetwork: ctx.args.flag("all"))
        } catch {
            throw CommandFailure("usbmuxd at \(client.socketPath): \(error)", code: 2)
        }
        let report = DevicesReport(
            socket: client.socketPath,
            devices: list.map { DeviceRow(deviceID: $0.deviceID, udid: ctx.out.udid($0.serialNumber), connectionType: $0.connectionType, productID: $0.productID) }
        )
        ctx.out.emit(report) {
            var lines = ["usbmuxd: \(client.socketPath) (reachable)", "devices: \(list.count)"]
            for row in report.devices {
                lines.append("  id \(row.deviceID)  \(row.connectionType)  udid \(row.udid)" + (row.productID.map { "  product \($0)" } ?? ""))
            }
            if list.isEmpty { lines.append("  none attached") }
            return lines.joined(separator: "\n")
        }
        return 0
    }

    static func status(_ ctx: Context) async throws -> Int32 {
        let client = try await ctx.phoneClient()
        let status: StatusResponse
        do {
            status = try await client.status()
        } catch {
            throw CommandFailure("phone did not answer: \(describe(error))")
        }
        ctx.out.emit(status) { summary(status) }
        return status.apiVersion == Wire.apiVersion ? 0 : 1
    }

    /// " (profile <date>, certificate <date>)", with whichever of the two the phone reported.
    private static func signingParts(_ s: StatusResponse) -> String {
        let parts = [s.profileExpiry.map { "profile \($0)" }, s.certificateExpiry.map { "certificate \($0)" }].compactMap { $0 }
        return parts.isEmpty ? "" : " (\(parts.joined(separator: ", ")))"
    }

    /// The line after `sessions`: why connections were refused. Empty when none were.
    static func refusalLine(_ counts: SessionCounts) -> String {
        guard counts.refused > 0 else { return "" }
        guard RefusalSummary.isReported(counts) else { return "refused by   unknown (\(RefusalSummary.notReportedNote))" }
        return "refused by   " + RefusalSummary.lines(counts).map(\.rendered).joined(separator: "  ")
    }

    static func summary(_ s: StatusResponse) -> String {
        var lines = [
            "app          \(s.appVersion) (\(s.gitSHA))  api \(s.apiVersion)\(s.apiVersion == Wire.apiVersion ? "" : "  MISMATCH, this Mac speaks \(Wire.apiVersion)")",
            "instance     \(s.instanceID)\(s.isSimulator ? "  (simulator or fake phone)" : "")",
            "app state    \(s.appState.rawValue)   uptime \(Int(s.uptimeSeconds)) s   lab mode \(s.labMode ? "on" : "off")",
            "listener     \(s.listener.state.rawValue)  bind \(s.listener.bindStrategy.rawValue)  restarts \(s.listener.restarts)\(s.listener.port.map { "  port \($0)" } ?? "")",
            "sessions     active \(s.sessions.active)  total \(s.sessions.total)  refused \(s.sessions.refused)",
            refusalLine(s.sessions),
            "bytes        up \(formatBytes(s.bytesUp))  down \(formatBytes(s.bytesDown))",
            "egress       \(s.egressPolicy.rawValue)",
            "cellular     \(s.cellular.status.rawValue)\(s.cellular.interfaceName.map { " on \($0)" } ?? "")  v4 \(s.cellular.supportsIPv4)  v6 \(s.cellular.supportsIPv6)\(s.cellular.unsatisfiedReason.map { "  reason \($0)" } ?? "")",
            "hotspot      \(s.hotspotActive ? "ACTIVE" : "off")   LAN access \(s.lanAccess.rawValue)",
            "suspensions  \(s.suspensionCount)\(s.lastSuspensionGapSeconds.map { "  last gap \(String(format: "%.1f", $0)) s" } ?? "")",
            "keepalive    hold \(s.keepalive.foregroundHold.phase.rawValue)  audio \(s.keepalive.silentAudio.phase.rawValue)  location \(s.keepalive.location.phase.rawValue)",
            "signing      \(s.signingExpiry ?? "no embedded profile")\(signingParts(s))   background modes \(s.backgroundModes.isEmpty ? "none" : s.backgroundModes.joined(separator: ","))",
        ]
        lines.removeAll { $0.isEmpty }
        if s.hotspotActive { lines.append("WARNING: Personal Hotspot is on; see device test T8 before trusting these numbers") }
        return lines.joined(separator: "\n")
    }

    /// The phone-direct speed test as the command line asks for it. Nil when `defaultOn` is false.
    static func speedRequest(_ ctx: Context, defaultOn: Bool) throws -> SelftestRequest? {
        guard defaultOn else { return nil }
        let seconds = try ctx.args.double("phone-seconds") ?? Double(SelftestRequest.defaultSpeedSeconds)
        guard seconds.isFinite else { throw Arguments.UsageError(description: "--phone-seconds must be a finite number, got \(seconds)") }
        let range = SelftestRequest.speedSecondsRange
        return SelftestRequest(
            speed: true,
            speedBytes: try ctx.args.int("phone-bytes") ?? SelftestRequest.defaultSpeedBytes,
            speedSeconds: Int(min(max(seconds, Double(range.lowerBound)), Double(range.upperBound)))
        )
    }

    /// `get <route> [--query q]`, `selftest`, `mark <label>`, `config`: thin wrappers that print what the phone says.
    static func control(_ name: String, _ ctx: Context) async throws -> Int32 {
        let client = try await ctx.phoneClient(deadline: 130)
        do {
            switch name {
            case "selftest":
                // The speed test downloads over cellular, so it only runs when asked for.
                let body = try await client.selftest(speed: try speedRequest(ctx, defaultOn: ctx.args.flag("speed")))
                print(String(decoding: body, as: UTF8.self))
            case "mark":
                guard let label = ctx.args.positionals.dropFirst().first else { throw CommandFailure("usage: greedctl mark <label>", code: 2) }
                try await client.mark(label)
                ctx.out.line("marked: \(label)")
            case "get":
                guard let routeName = ctx.args.positionals.dropFirst().first, let route = ControlRoute(rawValue: routeName) else {
                    throw CommandFailure("usage: greedctl get <\(ControlRoute.allCases.map(\.rawValue).joined(separator: "|"))>", code: 2)
                }
                let response = try await client.send(.get, route, query: ctx.args.value("query"))
                FileHandle.standardOutput.write(Data(response.body))
                if response.body.last != 10 { print("") }
            default:
                break
            }
        } catch let failure as CommandFailure {
            throw failure
        } catch {
            throw CommandFailure(describe(error))
        }
        return 0
    }

    /// `config` prints the phone's config. With `--egress` or `--ipv4-literal` it changes that part of the lab config (Lab mode must be on).
    static func config(_ ctx: Context) async throws -> Int32 {
        let client = try await ctx.phoneClient()
        do {
            var current = try await client.config()
            let egress = try ctx.args.value("egress").map { name -> EgressPolicy in
                guard let p = EgressPolicy(rawValue: name) else {
                    throw CommandFailure("--egress must be one of \(EgressPolicy.allCases.map(\.rawValue).joined(separator: ", "))", code: 2)
                }
                return p
            }
            let literal = try ctx.args.value("ipv4-literal").map { name -> IPv4LiteralStrategy in
                guard let s = IPv4LiteralStrategy(rawValue: name) else {
                    throw CommandFailure("--ipv4-literal must be one of \(IPv4LiteralStrategy.allCases.map(\.rawValue).joined(separator: ", "))", code: 2)
                }
                return s
            }
            if egress != nil || literal != nil {
                guard current.labMode else { throw CommandFailure("Lab mode is off on the phone; switch it on in the app first") }
                var lab = current.lab
                if let egress { lab.egressPolicy = egress }
                if let literal { lab.ipv4LiteralStrategy = literal }
                current = try await client.putConfig(lab)
            }
            ctx.out.emit(current) {
                "lab mode \(current.labMode ? "on" : "off")\negress \(current.lab.egressPolicy.rawValue)   ipv4 literals \(current.lab.ipv4LiteralStrategy.rawValue)   verify cellular on ready \(current.lab.verifyCellularOnReady)\nbind \(current.security.bindStrategy.rawValue)   LAN access \(current.security.lanAccess.rawValue)   target guard \(current.security.targetGuardEnabled ? "on" : "off")"
            }
        } catch let failure as CommandFailure {
            throw failure
        } catch {
            throw CommandFailure(describe(error))
        }
        return 0
    }

    // MARK: forward

    struct ForwardLine: Codable {
        var time: Date
        var snapshot: LinkSnapshot
    }

    static func forward(_ ctx: Context) async throws -> Int32 {
        var configuration = LinkConfiguration(usbmux: ctx.usbmux, phonePort: try ctx.phonePort, preferredUDID: ctx.args.value("udid"))
        configuration.lan.enabled = ctx.args.flag("lan")
        configuration.lan.monitorBypass = ctx.args.flag("monitor-bypass") || configuration.lan.enabled
        configuration.lan.manualEntries = ctx.args.all("manual")
        if let dir = ctx.args.value("store-dir") { configuration.lan.store = PairingStore(directory: URL(fileURLWithPath: dir, isDirectory: true)) }
        if let port = try ctx.args.port("port") { configuration.forwarderPort = port }
        if let forwarderPort = try ctx.args.port("forwarder-port") { configuration.forwarderPort = forwarderPort }
        let supervisor = LinkSupervisor(configuration: configuration)
        let stream = await supervisor.snapshots()
        let port: UInt16
        do {
            port = try await supervisor.start()
        } catch {
            throw CommandFailure("could not start the forwarder: \(error)", code: 2)
        }
        let out = ctx.out
        out.line("forwarding 127.0.0.1:\(port) -> phone port \(configuration.phonePort) over usbmux (\(configuration.usbmux.socketPath))")
        out.line("use: curl --socks5-hostname 127.0.0.1:\(port) http://example.com/")

        let printer = Task {
            var last: PhoneState?
            var lastDevice: String?
            var lastStats = Date.distantPast
            var lastLink: LinkKind?
            var lastWarnings: [LinkWarning] = []
            var lastSilent: String?
            for await snap in stream {
                if out.json {
                    print(Output.encode(ForwardLine(time: Date(), snapshot: snap), pretty: false))
                    continue
                }
                if snap.link != lastLink {
                    print("[\(timestamp())] link \(snap.link.rawValue)\(snap.lan.activeCandidate.map { "  \($0)" } ?? "")")
                    lastLink = snap.link
                }
                let silent = snap.usbSilent ? (snap.usbSilentDetail ?? "no answer") : nil
                if silent != lastSilent {
                    print("[\(timestamp())] " + (silent.map { "USB attached but not answering: \($0)" } ?? "USB is no longer silent"))
                    lastSilent = silent
                }
                if snap.warnings != lastWarnings {
                    for w in snap.warnings where !lastWarnings.contains(w) { print("[\(timestamp())] WARNING \(w.kind.rawValue): \(w.message)") }
                    lastWarnings = snap.warnings
                }
                let device = snap.selectedUDID.map(out.udid) ?? (snap.needsDeviceChoice ? "choose one of \(snap.devices.count)" : "none")
                if snap.state != last || device != lastDevice {
                    print("[\(timestamp())] \(snap.state.rawValue)  device \(device)\(snap.detail.map { "  (\($0))" } ?? "")")
                    last = snap.state
                    lastDevice = device
                }
                if Date().timeIntervalSince(lastStats) > 10, snap.forwarder.totalSessions > 0 {
                    lastStats = Date()
                    let f = snap.forwarder
                    print("[\(timestamp())] sessions active \(f.activeSessions) total \(f.totalSessions)  up \(formatBytes(f.bytesUp)) down \(formatBytes(f.bytesDown))  \(formatRate(f.upBytesPerSecond)) up / \(formatRate(f.downBytesPerSecond)) down")
                }
            }
        }
        let activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled], reason: "Greed forwarding")
        await waitForInterrupt(limit: try ctx.args.double("duration"))
        ProcessInfo.processInfo.endActivity(activity)
        await supervisor.stop()
        printer.cancel()
        return 0
    }

    static func timestamp() -> String {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f.string(from: Date())
    }
}
