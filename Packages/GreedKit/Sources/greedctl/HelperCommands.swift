import Foundation
import GreedHelperProtocol
import GreedLink
import GreedProtocol

/// `helper status|restore`, `tunnel up|down`, `proxy on|off`, `verify-clean`.
///
/// The helper restores the Mac's network the moment the connection that asked for a mode closes, so `tunnel up` and
/// `proxy on` stay in the foreground and undo themselves on Ctrl-C. `tunnel down` and `proxy off` are for a second
/// terminal or a stale state.
enum HelperCommands {
    static func socketPath(_ ctx: Context) -> String {
        ctx.args.value("helper-socket") ?? ProcessInfo.processInfo.environment["GREED_HELPER_SOCKET"] ?? HelperPaths.socket
    }

    // MARK: helper status / restore

    struct StatusReport: Codable {
        var socket: String
        var installation: String
        var reachable: Bool
        var helperVersion: String?
        var compatible: Bool?
        var state: HelperState?
        var error: String?
    }

    static func helper(_ ctx: Context) async throws -> Int32 {
        guard let sub = ctx.args.positionals.dropFirst().first, ["status", "restore"].contains(sub) else {
            throw CommandFailure("usage: greedctl helper status | restore", code: 2)
        }
        let path = socketPath(ctx)
        let installation = HelperInstallation.detect()
        let client = HelperClient(socketPath: path, pingInterval: nil)
        defer { client.close() }
        var report = StatusReport(socket: path, installation: installationText(installation), reachable: false)
        let hello: HelperHello
        do {
            hello = try await client.connect()
        } catch {
            report.error = describe(error)
            var refused = false
            if case HelperClientError.helper = error { refused = true }
            ctx.out.emit(report) {
                "helper socket  \(path)\ninstalled      \(report.installation)\nconnection     \(refused ? "REFUSED" : "NOT REACHABLE"): \(report.error ?? "")" + (refused ? busyHint(error) : hint(installation, path))
            }
            return refused ? 1 : 2
        }
        report.reachable = true
        report.helperVersion = hello.helperVersion
        report.compatible = hello.compatible
        report.state = hello.state

        var restoreReport: RestoreReport?
        if sub == "restore" {
            do {
                let result = try await client.restore()
                restoreReport = result.restore
                if let state = result.state { report.state = state }
            } catch {
                throw CommandFailure("restore failed: \(describe(error))")
            }
        }
        ctx.out.emit(report) {
            var lines = [
                "helper socket  \(path)",
                "installed      \(report.installation)",
                "connection     reachable, helper \(hello.helperVersion), this tool speaks \(HelperProtocolInfo.version)\(hello.compatible ? "" : "  INCOMPATIBLE: update the helper (enable and up are refused; restore still works)")",
            ]
            if let state = report.state { lines += stateLines(state) }
            if let restoreReport { lines.append("restore        \(summary(restoreReport))") }
            return lines.joined(separator: "\n")
        }
        return hello.compatible ? 0 : 1
    }

    static func hint(_ installation: HelperInstallation, _ path: String) -> String {
        switch installation {
        case .notInstalled: "\nThe helper is not installed. Greed works without it in Direct mode; see scripts/install-helper.sh for System proxy and Full tunnel."
        case .orphaned: "\nSome helper files are present and others missing. scripts/uninstall-helper.sh --force removes what is left."
        default: "\nThe helper is installed but nothing answers on \(path). launchd starts it on the first connection; check /var/log/app.greed.helper.log."
        }
    }

    static func installationText(_ installation: HelperInstallation) -> String {
        switch installation {
        case .notInstalled: "no"
        case .installed(let v): "yes, version \(v)"
        case .outdated(let v): "yes, but outdated (version \(v), this tool speaks \(HelperProtocolInfo.version))"
        case .orphaned(let why): "partly (\(why))"
        }
    }

    static func stateLines(_ state: HelperState) -> [String] {
        var lines = ["mode           \(state.mode.rawValue)\(state.tunnelInterface.map { "  interface \($0)" } ?? "")\(state.socksPort.map { "  socks port \($0)" } ?? "")"]
        lines.append("journal        \(state.journal.present ? "present, \(state.journal.serviceCount) service(s)" : "none")")
        if let v = state.verification {
            lines.append("verification   primary service \(v.primaryServiceIsGreed ? "ours" : "NOT ours"), first resolver \(v.firstResolverIsGreed ? "ours" : "NOT ours"), public route \(v.publicRouteUsesTunnel ? "uses the tunnel" : "does NOT use the tunnel")")
        }
        if state.conflicts.isEmpty {
            lines.append("conflicts      none")
        } else {
            for c in state.conflicts {
                lines.append("conflict       \(c.kind.rawValue)\(c.interface.map { " on \($0)" } ?? "")\(c.culprit.map { " (\($0))" } ?? ""): \(c.detail)")
            }
        }
        if let last = state.lastRestore {
            lines.append("last restore   \(last.reason.rawValue) at \(last.at)\(last.reason.isAutomatic ? "  (the helper did this on its own)" : "")  \(summary(last.report))")
        } else {
            lines.append("last restore   none recorded since the helper started")
        }
        return lines
    }

    static func summary(_ r: RestoreReport) -> String {
        if r.isEmpty { return "nothing needed restoring" }
        var parts: [String] = []
        if !r.proxyRestored.isEmpty { parts.append("proxy restored on \(r.proxyRestored.map(\.name).joined(separator: ", "))") }
        if !r.proxyLeftAlone.isEmpty { parts.append("left alone because you changed them: \(r.proxyLeftAlone.map(\.name).joined(separator: ", "))") }
        if !r.proxyMissing.isEmpty { parts.append("services gone: \(r.proxyMissing.map(\.name).joined(separator: ", "))") }
        if r.tunnelTornDown { parts.append("tunnel torn down") }
        if !r.staleStateRemoved.isEmpty { parts.append("stale state removed: \(r.staleStateRemoved.count) key(s)") }
        if !r.errors.isEmpty { parts.append("errors: \(r.errors.joined(separator: "; "))") }
        return parts.joined(separator: "; ")
    }

    // MARK: tunnel / proxy

    enum Mode: String { case tunnel, proxy }

    static func tunnel(_ ctx: Context) async throws -> Int32 { try await modeCommand(ctx, .tunnel, up: "up", down: "down") }
    static func proxy(_ ctx: Context) async throws -> Int32 { try await modeCommand(ctx, .proxy, up: "on", down: "off") }

    static func modeCommand(_ ctx: Context, _ mode: Mode, up: String, down: String) async throws -> Int32 {
        guard let sub = ctx.args.positionals.dropFirst().first, sub == up || sub == down else {
            throw CommandFailure("usage: greedctl \(mode.rawValue) \(up) | \(down)", code: 2)
        }
        if sub == up {
            return try await hold(ctx, mode) { _, _ in
                await waitForInterrupt(limit: try ctx.args.double("duration"))
            }
        }
        let client = HelperClient(socketPath: socketPath(ctx), pingInterval: nil)
        defer { client.close() }
        try await connect(client)
        do {
            let result = mode == .tunnel ? try await client.tunnelDown() : try await client.disableProxy()
            ctx.out.emit(result) { "\(mode.rawValue) \(down): \(result.restore.map(summary) ?? "done")" }
        } catch {
            throw CommandFailure("\(mode.rawValue) \(down) failed: \(describe(error))\(busyHint(error))")
        }
        return 0
    }

    static func busyHint(_ error: any Error) -> String {
        if case HelperClientError.helper(let body) = error, body.code == .busy {
            return "\nAnother client holds the helper. If it is a running `greedctl \(CommandLine.arguments.dropFirst().first ?? "")`, stop it with Ctrl-C: the helper restores when that connection closes."
        }
        return ""
    }

    @discardableResult
    static func connect(_ client: HelperClient) async throws -> HelperHello {
        do {
            let hello = try await client.connect()
            guard hello.compatible else {
                throw CommandFailure("helper is version \(hello.helperVersion) but this tool speaks \(HelperProtocolInfo.version); update the helper (restore still works: greedctl helper restore)")
            }
            return hello
        } catch let failure as CommandFailure {
            throw failure
        } catch {
            throw CommandFailure("\(describe(error))\(busyHint(error))", code: 2)
        }
    }

    /// Starts a loopback forwarder, asks the helper for `mode`, runs `body`, then undoes the mode. Helper events (a restore it
    /// did on its own, a lost connection) end the wait early and are printed.
    static func hold(_ ctx: Context, _ mode: Mode, _ body: @escaping @Sendable (HelperClient, UInt16) async throws -> Void) async throws -> Int32 {
        let dialer: PhoneDialer
        if ctx.args.flag("no-phone") {
            dialer = PhoneDialer(label: "no phone") { _ in throw UsbmuxError.badDevice }
        } else {
            dialer = try await ctx.dialer()
        }
        let forwarder = LinkForwarder(dialer: dialer)
        let preferred = try ctx.args.port("socks-port") ?? Wire.macForwarderPort
        let port: UInt16
        do {
            port = try await forwarder.start(preferredPort: preferred)
        } catch {
            throw CommandFailure("could not start the forwarder: \(error)", code: 2)
        }
        defer { forwarder.stop() }

        let client = HelperClient(socketPath: socketPath(ctx))
        defer { client.close() }
        try await connect(client)

        do {
            let result: HelperResult
            switch mode {
            case .tunnel:
                result = try await client.tunnelUp(socksPort: port)
            case .proxy:
                let bypass = (ctx.args.value("bypass") ?? "").split(separator: ",").map { String($0).trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                result = try await client.enableProxy(socksPort: port, extraBypass: bypass)
            }
            ctx.out.emit(result) { (["\(mode.rawValue) is up, forwarding 127.0.0.1:\(port)"] + (result.state.map(stateLines) ?? [])).joined(separator: "\n") }
        } catch {
            throw CommandFailure("\(mode.rawValue) did not start: \(describe(error))\(conflictDetail(error))")
        }

        // Print helper events; a lost connection or a helper-side restore ends the wait.
        let lostEarly = StopFlag()
        let out = ctx.out
        let watcher = Task {
            for await event in client.events {
                switch event {
                case .state(let state): out.line("[helper] state changed: mode \(state.mode.rawValue)")
                case .modeEndedByHelper(let record):
                    out.line("[helper] the helper ended the mode on its own: \(record.map { "\($0.reason.rawValue) (\(summary($0.report)))" } ?? "no reason recorded")")
                    lostEarly.set()
                case .helperError(let body): out.line("[helper] error: \(body.code.rawValue): \(body.message)")
                case .connectionLost(let why):
                    out.line("[helper] connection lost: \(why). The helper restores your network on its own.")
                    lostEarly.set()
                }
                if lostEarly.isSet { return }
            }
        }
        var failure: (any Error)?
        await withTaskGroup(of: Void.self) { group in
            group.addTask { do { try await body(client, port) } catch { /* reported by the caller's own checks */ } }
            group.addTask { await watcher.value }
            await group.next()
            // The watcher is not a child of the group, so it has to be cancelled for the group to finish.
            watcher.cancel()
            group.cancelAll()
        }
        if lostEarly.isSet {
            if let record = await HelperClient.lastRestore(socketPath: socketPath(ctx)) {
                out.line("[helper] last restore: \(record.reason.rawValue) at \(record.at): \(summary(record.report))")
            }
            return 1
        }
        watcher.cancel()
        do {
            let result = mode == .tunnel ? try await client.tunnelDown() : try await client.disableProxy()
            out.line("\(mode.rawValue) is down: \(result.restore.map(summary) ?? "done")")
        } catch {
            failure = error
        }
        if let failure { throw CommandFailure("could not undo \(mode.rawValue): \(describe(failure)); run `greedctl helper restore`") }
        return 0
    }

    static func conflictDetail(_ error: any Error) -> String {
        guard case HelperClientError.helper(let body) = error else { return "" }
        var text = ""
        for c in body.conflicts ?? [] {
            text += "\n  conflict: \(c.kind.rawValue)\(c.interface.map { " on \($0)" } ?? "")\(c.culprit.map { " (\($0))" } ?? ""): \(c.detail)"
        }
        if let v = body.verification {
            text += "\n  verification: primary service \(v.primaryServiceIsGreed ? "ours" : "NOT ours"), first resolver \(v.firstResolverIsGreed ? "ours" : "NOT ours"), public route \(v.publicRouteUsesTunnel ? "uses the tunnel" : "does NOT use the tunnel")"
        }
        return text
    }

    // MARK: verify-clean

    struct VerifyReport: Codable {
        var clean: Bool
        var differences: [String]
        var before: String?
    }

    /// `verify-clean`: read-only. With no option it captures and summarises. `--save FILE` stores a capture, `--check FILE`
    /// captures now and compares with it, `--cycle tunnel|proxy` does capture, up, down, capture, compare in one go.
    static func verifyClean(_ ctx: Context) async throws -> Int32 {
        func capture() throws -> NetStateSnapshot {
            do { return try VerifyClean.capture() } catch { throw CommandFailure("could not read the network state: \(error)", code: 2) }
        }
        if let file = ctx.args.value("save") {
            let snap = try capture()
            try VerifyClean.write(snap, to: file)
            ctx.out.emit(snap) { "saved the network state to \(file) (mode 600): \(snap.routes.count) routes, \(snap.greedKeys.count) Greed key(s)" }
            return 0
        }
        if let file = ctx.args.value("check") {
            let before: NetStateSnapshot
            do { before = try VerifyClean.read(from: file) } catch { throw CommandFailure("cannot read \(file): \(error)", code: 2) }
            return finish(ctx, before: before, after: try capture(), baseline: file)
        }
        if let cycle = ctx.args.value("cycle") {
            guard let mode = Mode(rawValue: cycle) else { throw CommandFailure("--cycle must be tunnel or proxy", code: 2) }
            let before = try capture()
            let settle = try ctx.args.double("settle") ?? 1
            let code = try await hold(ctx, mode) { _, _ in try await Task.sleep(for: .seconds(settle)) }
            if code != 0 { return code }
            return finish(ctx, before: before, after: try capture(), baseline: "the state before \(mode.rawValue) up")
        }
        let snap = try capture()
        ctx.out.emit(snap) {
            "captured: proxy settings \(snap.proxy.split(separator: "\n").count) lines, DNS \(snap.dns.split(separator: "\n").count) lines, \(snap.routes.count) routes, \(snap.greedKeys.count) Greed-marked dynamic-store key(s)\n(read-only; use --save FILE before and --check FILE after, or --cycle tunnel|proxy)"
        }
        return snap.greedKeys.isEmpty ? 0 : 1
    }

    static func finish(_ ctx: Context, before: NetStateSnapshot, after: NetStateSnapshot, baseline: String) -> Int32 {
        let report = VerifyClean.compare(before: before, after: after)
        let out = VerifyReport(clean: report.isClean, differences: report.differences, before: baseline)
        ctx.out.emit(out) {
            if report.isClean { return "CLEAN: proxy, DNS, routes and Greed keys match \(baseline)" }
            var lines = ["NOT CLEAN: \(report.differences.count) difference(s) from \(baseline)"]
            lines += report.differences.map { "  \($0)" }
            if report.differences.contains(where: { $0.hasPrefix("Greed dynamic-store key") }) {
                lines.append("A Greed key is still present; `greedctl helper restore` sweeps it.")
            }
            return lines.joined(separator: "\n")
        }
        return report.isClean ? 0 : 1
    }
}
