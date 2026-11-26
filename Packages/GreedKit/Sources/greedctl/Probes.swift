import Foundation
import GreedLink
import GreedProtocol
import Network

/// The device-test measurements. Each one prints what it saw, states a pass or fail against the threshold in
/// docs/DEVICE-TESTS.md, and exits 0 only on a pass.
enum Probes {
    static func run(_ ctx: Context) async throws -> Int32 {
        guard let which = ctx.args.positionals.dropFirst().first else {
            throw CommandFailure("usage: greedctl probe link|speed|nat64|pin|load [options]", code: 2)
        }
        switch which {
        case "link": return try await link(ctx)
        case "speed": return try await speed(ctx)
        case "nat64": return try await nat64(ctx)
        case "pin": return try await pin(ctx)
        case "load": return try await load(ctx)
        default: throw CommandFailure("unknown probe \(which); expected link, speed, nat64, pin or load", code: 2)
        }
    }

    // MARK: link (T2)

    struct LinkReport: Codable {
        var pass: Bool
        var attempts: Int
        var failures: [String: Int]
        var connectMilliseconds: Stats
        var statusMilliseconds: Stats
        var thresholdMilliseconds: Double
        var status: StatusResponse?
    }

    struct Stats: Codable {
        var min: Double
        var median: Double
        var p95: Double
        var max: Double

        init(_ values: [Double]) {
            let s = values.sorted()
            min = s.first ?? 0
            max = s.last ?? 0
            median = percentile(s, 0.5)
            p95 = percentile(s, 0.95)
        }

        var text: String { String(format: "min %.0f  median %.0f  p95 %.0f  max %.0f ms", min, median, p95, max) }
    }

    static func link(_ ctx: Context) async throws -> Int32 {
        let dialer = try await ctx.dialer()
        let count = try ctx.args.int("count") ?? 20
        let threshold = 1000.0
        ctx.out.line("link probe via \(dialer.label), \(count) attempts")

        var connectTimes: [Double] = []
        var statusTimes: [Double] = []
        var failures: [String: Int] = [:]
        var lastStatus: StatusResponse?
        let queue = DispatchQueue(label: "app.greed.greedctl.link")
        let client = PhoneClient(dialer: dialer, deadline: 5)
        for _ in 0..<count {
            let t0 = ContinuousClock.now
            do {
                let connection = try await dialer.dial(queue)
                connection.cancel()
                connectTimes.append(milliseconds(since: t0))
            } catch {
                failures["dial: \(describe(error))", default: 0] += 1
            }
            let t1 = ContinuousClock.now
            do {
                lastStatus = try await client.status()
                statusTimes.append(milliseconds(since: t1))
            } catch {
                failures["status: \(describe(error))", default: 0] += 1
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
        var pass = failures.isEmpty && !statusTimes.isEmpty
        let stats = Stats(statusTimes)
        if stats.max > threshold { pass = false }
        if let s = lastStatus, s.apiVersion != Wire.apiVersion { pass = false }
        let report = LinkReport(
            pass: pass, attempts: count, failures: failures, connectMilliseconds: Stats(connectTimes), statusMilliseconds: stats,
            thresholdMilliseconds: threshold, status: lastStatus
        )
        ctx.out.emit(report) {
            var lines = [
                "usbmux Connect   \(Stats(connectTimes).text)",
                "GET status       \(stats.text)",
            ]
            if !failures.isEmpty { for (why, n) in failures.sorted(by: { $0.key < $1.key }) { lines.append("FAILED x\(n): \(why)") } }
            if let s = lastStatus { lines.append(""); lines.append(BasicCommands.summary(s)) }
            lines.append("")
            lines.append(pass ? "PASS: every status answered, slowest \(Int(stats.max)) ms (limit \(Int(threshold)) ms)" : "FAIL: see docs/DEVICE-TESTS.md T2")
            return lines.joined(separator: "\n")
        }
        return pass ? 0 : 1
    }

    // MARK: speed (T3)

    struct SpeedReport: Codable {
        var pass: Bool
        var phoneDirectMbps: Double?
        var phoneDirectSource: String?
        var throughProxy: FetchResult
        var throughProxyMbps: Double
        var requiredMbps: Double
        var windowSeconds: Double
        var warmupSeconds: Double
        var phoneSelftest: JSONValue?
        var phoneDirectBytes: Int?
    }

    static func speed(_ ctx: Context) async throws -> Int32 {
        guard let url = ctx.args.value("url") else {
            throw CommandFailure("probe speed needs --url http://host/large-file (plain HTTP; the Mac side of T3)", code: 2)
        }
        let target = try HTTPFetch.Target(url: url)
        let seconds = try ctx.args.double("seconds") ?? 60
        let warmup = try ctx.args.double("warmup") ?? 15
        let floor = try ctx.args.double("min-mbps") ?? 3.0
        let agent = ctx.args.value("user-agent") ?? "greedctl"

        var direct: Double? = try ctx.args.double("phone-mbps")
        var source: String? = direct == nil ? nil : "--phone-mbps"
        var selftest: JSONValue?
        var directDetail: String?
        var directMissing = "no --phone-mbps given and --skip-selftest was set"
        var phoneBytes: Int?
        if direct == nil, !ctx.args.flag("skip-selftest") {
            let request = try BasicCommands.speedRequest(ctx, defaultOn: true)!
            ctx.out.line("phone-direct leg: asking the phone to download up to \(formatBytes(UInt64(request.speedBytes))) (at most \(request.speedSeconds) s) over cellular; this counts against your data plan. Run it with the Mac idle, or the live traffic lowers the number.")
            do {
                let body = try await ctx.phoneClient(deadline: 130).selftest(speed: request)
                selftest = JSONValue.parse(body)
                switch PhoneSpeedReading(selftestBody: body) {
                case .measured(let mbps, let bytes, let took, let interface, let truncated):
                    direct = mbps
                    source = "selftest speed.bytesPerSecond"
                    phoneBytes = bytes
                    directDetail = "the phone downloaded \(formatBytes(UInt64(bytes))) in \(String(format: "%.1f", took)) s\(interface.map { " on \($0)" } ?? "")\(truncated ? ", stopped at the time limit" : "")"
                case .failed(let why):
                    directMissing = "the phone's own speed test failed: \(why)"
                case .absent:
                    directMissing = "the phone's answer has no speed result: its app is too old to run a speed test over the control API, or a self-test was already running without one. Update the phone app, or read the Speed line on its Diagnostics screen and pass --phone-mbps"
                case .unreadable:
                    directMissing = "the phone's self-test answer could not be read"
                }
            } catch {
                ctx.out.line("  selftest failed: \(describe(error))")
                directMissing = "the selftest request failed"
            }
        }

        ctx.out.line("through-proxy leg: \(Int(warmup)) s warm-up, then \(Int(seconds)) s window from \(target.host)")
        let result = try await ctx.withProxy { port in
            await HTTPFetch.get(target, proxyPort: port, duration: warmup + seconds, warmup: warmup, userAgent: agent)
        }
        let mbps = result.bytesPerSecond * 8 / 1_000_000
        let required = max(floor, (direct ?? 0) / 2)
        let pass = result.ok && mbps >= required
        let report = SpeedReport(
            pass: pass, phoneDirectMbps: direct, phoneDirectSource: source, throughProxy: result, throughProxyMbps: mbps,
            requiredMbps: required, windowSeconds: seconds, warmupSeconds: warmup, phoneSelftest: selftest,
            phoneDirectBytes: phoneBytes
        )
        ctx.out.emit(report) {
            var lines: [String] = []
            if let direct { lines.append(String(format: "phone direct   %.2f Mbit/s  (%@%@)", direct, source ?? "", directDetail.map { "; \($0); this used cellular data" } ?? "")) }
            else { lines.append("phone direct   not available: \(directMissing)") }
            if let phoneBytes { lines.append("phone data used by the probe: \(formatBytes(UInt64(phoneBytes)))") }
            lines.append(String(format: "through proxy  %.2f Mbit/s over the window  (%@ in %.1f s, connect %.0f ms)", mbps, formatBytes(UInt64(result.bytes)), result.seconds, result.connectMilliseconds ?? 0))
            if let error = result.error { lines.append("transfer error: \(error)") }
            lines.append(String(format: "requirement    at least %.2f Mbit/s%@", required, direct == nil ? "" : " (the larger of \(floor) and half of phone direct)"))
            lines.append(pass ? "PASS" : (result.ok ? "FAIL: slower than required; read docs/DEVICE-TESTS.md T3 before drawing a conclusion" : "FAIL: the transfer did not complete"))
            if direct == nil { lines.append("NOTE: compare against the phone-direct number by hand before treating a pass as final") }
            return lines.joined(separator: "\n")
        }
        return pass ? 0 : 1
    }

    // MARK: nat64 (T4)

    struct NAT64Attempt: Codable {
        var strategy: String
        var target: String
        var connected: Bool
        var milliseconds: Double?
        var error: String?
    }

    struct NAT64Report: Codable {
        var pass: Bool
        var labMode: Bool
        var strategiesTested: [String]
        var attempts: [NAT64Attempt]
        var cellular: CellularStatus?
        var phoneSelftest: JSONValue?
    }

    static func nat64(_ ctx: Context) async throws -> Int32 {
        let client = try await ctx.phoneClient()
        let targets = (ctx.args.value("targets") ?? "1.1.1.1:443,8.8.8.8:443").split(separator: ",").map(String.init)
        let timeout = try ctx.args.double("timeout") ?? 5
        let config: ConfigResponse
        let status: StatusResponse
        do {
            config = try await client.config()
            status = try await client.status()
        } catch {
            throw CommandFailure("phone did not answer: \(describe(error))")
        }
        let wanted = ctx.args.value("strategies")?.split(separator: ",").compactMap { IPv4LiteralStrategy(rawValue: String($0)) }
            ?? IPv4LiteralStrategy.allCases
        let strategies = config.labMode ? wanted : [config.lab.ipv4LiteralStrategy]
        if !config.labMode {
            ctx.out.line("Lab mode is OFF on the phone, so strategies cannot be switched; testing only the current one (\(config.lab.ipv4LiteralStrategy.rawValue)). Turn Lab mode on in the app to test them all.")
        }
        ctx.out.line("cellular: \(status.cellular.status.rawValue) v4 \(status.cellular.supportsIPv4) v6 \(status.cellular.supportsIPv6)")

        var attempts: [NAT64Attempt] = []
        try await ctx.withProxy { port in
            for strategy in strategies {
                if config.labMode {
                    var lab = config.lab
                    lab.ipv4LiteralStrategy = strategy
                    _ = try await client.putConfig(lab)
                }
                for target in targets {
                    let parts = target.split(separator: ":")
                    guard parts.count == 2, let tport = UInt16(parts[1]) else { throw CommandFailure("bad target \(target)", code: 2) }
                    var attempt = NAT64Attempt(strategy: strategy.rawValue, target: target, connected: false)
                    do {
                        let (connection, ms) = try await Socks5.connect(proxyPort: port, host: String(parts[0]), port: tport, timeout: timeout)
                        connection.cancel()
                        attempt.connected = true
                        attempt.milliseconds = ms
                    } catch {
                        attempt.error = "\(error)"
                    }
                    attempts.append(attempt)
                    ctx.out.line("  \(strategy.rawValue.padding(toLength: 13, withPad: " ", startingAt: 0)) \(target.padding(toLength: 16, withPad: " ", startingAt: 0)) \(attempt.connected ? String(format: "connected in %.0f ms", attempt.milliseconds ?? 0) : "FAILED: \(attempt.error ?? "")")")
                }
            }
        }
        if config.labMode { _ = try? await client.putConfig(config.lab) }
        var selftest: JSONValue?
        if !ctx.args.flag("skip-selftest"), let body = try? await client.selftest() { selftest = JSONValue.parse(body) }

        let winners = Set(attempts.filter { $0.connected && ($0.milliseconds ?? .infinity) <= 3000 }.map(\.strategy))
        let pass = !winners.isEmpty
        let report = NAT64Report(
            pass: pass, labMode: config.labMode, strategiesTested: strategies.map(\.rawValue), attempts: attempts,
            cellular: status.cellular, phoneSelftest: selftest
        )
        ctx.out.emit(report) {
            pass ? "PASS: connected within 3 s with: \(winners.sorted().joined(separator: ", "))"
                : "FAIL: no strategy reached a literal IPv4 target within 3 s; see docs/DEVICE-TESTS.md T4"
        }
        return pass ? 0 : 1
    }

    // MARK: pin (T5)

    struct PinReport: Codable {
        var egressPolicy: String
        var cellular: CellularStatus
        var interfaces: [InterfaceSurveyEntry]
        var cellularInterfaces: [String]
        var phoneSelftest: JSONValue?
        var automaticChecksPass: Bool
        var notes: [String]
    }

    static func pin(_ ctx: Context) async throws -> Int32 {
        let client = try await ctx.phoneClient()
        let status: StatusResponse
        let survey: SurveyResponse
        do {
            status = try await client.status()
            survey = try await client.survey()
        } catch {
            throw CommandFailure("phone did not answer: \(describe(error))")
        }
        let cellularInterfaces = survey.interfaces.filter { $0.functionalType == "cellular" && $0.flags.contains("up") }.map(\.name)
        var notes: [String] = []
        var ok = true
        if status.egressPolicy == .systemDefault { ok = false; notes.append("egress policy is systemDefault: traffic is not pinned") }
        if status.cellular.status != .satisfied { ok = false; notes.append("cellular path is \(status.cellular.status.rawValue)\(status.cellular.unsatisfiedReason.map { " (\($0))" } ?? "")") }
        if cellularInterfaces.isEmpty { ok = false; notes.append("the interface survey shows no cellular interface that is up") }
        if status.hotspotActive { notes.append("Personal Hotspot is active; run T5 before T8") }

        var selftest: JSONValue?
        if !ctx.args.flag("skip-selftest") {
            if let body = try? await client.selftest() { selftest = JSONValue.parse(body) } else { notes.append("selftest did not answer") }
        }
        let report = PinReport(
            egressPolicy: status.egressPolicy.rawValue, cellular: status.cellular, interfaces: survey.interfaces,
            cellularInterfaces: cellularInterfaces, phoneSelftest: selftest,
            automaticChecksPass: ok, notes: notes
        )
        ctx.out.emit(report) {
            var lines = [
                "egress policy   \(status.egressPolicy.rawValue)",
                "cellular path   \(status.cellular.status.rawValue)\(status.cellular.interfaceName.map { " on \($0)" } ?? "")",
                "cellular up     \(cellularInterfaces.isEmpty ? "none" : cellularInterfaces.joined(separator: ", "))",
            ]
            for e in survey.interfaces where e.flags.contains("up") && e.functionalType != "loopback" {
                lines.append("  \(e.name.padding(toLength: 8, withPad: " ", startingAt: 0)) \(e.functionalType.padding(toLength: 9, withPad: " ", startingAt: 0)) \(e.addresses.joined(separator: " "))")
            }
            if let selftest {
                lines.append("selftest (compare the public IP on the default route with the one on the pinned path):")
                for leaf in selftest.leaves() { lines.append("  \(leaf.path) = \(leaf.value.text)") }
            }
            for n in notes { lines.append("NOTE: \(n)") }
            lines.append(ok ? "AUTOMATIC CHECKS PASS: the pin is configured and a cellular interface is up." : "FAIL: see the notes above and docs/DEVICE-TESTS.md T5")
            lines.append("The final T5 verdict is yours: the pinned public IP must equal the cellular IP, not the Wi-Fi IP.")
            return lines.joined(separator: "\n")
        }
        return ok ? 0 : 1
    }

    // MARK: load (T7)

    struct LoadReport: Codable {
        var pass: Bool
        var connections: Int
        var succeeded: Int
        var successPercent: Double
        var failures: [String: Int]
        var durationMilliseconds: Stats
        var bulk: FetchResult?
        var bulkMbps: Double?
        var requiredBulkMbps: Double
        var phoneBefore: Counters?
        var phoneAfter: Counters?
    }

    struct Counters: Codable {
        var active: Int
        var total: UInt64
        var refused: UInt64
    }

    static func load(_ ctx: Context) async throws -> Int32 {
        guard let url = ctx.args.value("url") else {
            throw CommandFailure("probe load needs --url http://host/file-of-at-least---bytes", code: 2)
        }
        let target = try HTTPFetch.Target(url: url)
        let connections = try ctx.args.int("connections") ?? 300
        let bytes = try ctx.args.int("bytes") ?? 1_048_576
        let concurrency = try ctx.args.int("concurrency") ?? min(connections, 100)
        let bulkSeconds = try ctx.args.double("bulk-seconds") ?? 60
        let bulkTarget = try ctx.args.value("bulk-url").map { try HTTPFetch.Target(url: $0) } ?? target
        let required = try ctx.args.double("min-mbps") ?? 50

        let client = try? await ctx.phoneClient()
        let before = try? await client?.status()
        ctx.out.line("load: \(connections) connections (\(concurrency) at a time) of \(formatBytes(UInt64(bytes))) each, then \(Int(bulkSeconds)) s bulk")

        let (results, bulk) = try await ctx.withProxy { port -> ([FetchResult], FetchResult?) in
            let results = await withTaskGroup(of: FetchResult.self, returning: [FetchResult].self) { group in
                var started = 0
                var collected: [FetchResult] = []
                while started < min(concurrency, connections) {
                    group.addTask { await HTTPFetch.get(target, proxyPort: port, maxBytes: bytes, duration: 120) }
                    started += 1
                }
                while let finished = await group.next() {
                    collected.append(finished)
                    if started < connections {
                        group.addTask { await HTTPFetch.get(target, proxyPort: port, maxBytes: bytes, duration: 120) }
                        started += 1
                    }
                }
                return collected
            }
            var bulk: FetchResult?
            if bulkSeconds > 0 {
                bulk = await HTTPFetch.get(bulkTarget, proxyPort: port, duration: bulkSeconds, warmup: min(5, bulkSeconds / 4))
            }
            return (results, bulk)
        }
        let after = try? await client?.status()

        let ok = results.filter(\.ok)
        var failures: [String: Int] = [:]
        for r in results where !r.ok { failures[r.error ?? "unknown", default: 0] += 1 }
        let percent = connections == 0 ? 0 : Double(ok.count) / Double(connections) * 100
        let bulkMbps = bulk.map { $0.bytesPerSecond * 8 / 1_000_000 }
        let bulkOK = bulkSeconds == 0 || ((bulk?.ok ?? false) && (bulkMbps ?? 0) >= required)
        let pass = percent >= 99 && bulkOK
        func counters(_ s: StatusResponse?) -> Counters? { s.map { Counters(active: $0.sessions.active, total: $0.sessions.total, refused: $0.sessions.refused) } }
        let report = LoadReport(
            pass: pass, connections: connections, succeeded: ok.count, successPercent: percent, failures: failures,
            durationMilliseconds: Stats(ok.map { $0.seconds * 1000 }), bulk: bulk, bulkMbps: bulkMbps, requiredBulkMbps: required,
            phoneBefore: counters(before), phoneAfter: counters(after)
        )
        ctx.out.emit(report) {
            var lines = [
                String(format: "short transfers  %d of %d succeeded (%.1f%%)", ok.count, connections, percent),
                "transfer time    \(Stats(ok.map { $0.seconds * 1000 }).text)",
            ]
            for (why, n) in failures.sorted(by: { $0.value > $1.value }) { lines.append("  failed x\(n): \(why)") }
            if let bulk, let bulkMbps {
                lines.append(String(format: "bulk             %.2f Mbit/s (%@)%@", bulkMbps, formatBytes(UInt64(bulk.bytes)), bulk.error.map { "  error: \($0)" } ?? ""))
            }
            if let a = counters(before), let b = counters(after) {
                lines.append("phone sessions   total \(a.total) -> \(b.total), refused \(a.refused) -> \(b.refused), active now \(b.active)")
            }
            lines.append(pass ? "PASS" : "FAIL: need at least 99% short transfers and bulk of \(required) Mbit/s; see docs/DEVICE-TESTS.md T7")
            lines.append("Thermal state and CPU are not in the control API: read them from the phone's screen during the run.")
            return lines.joined(separator: "\n")
        }
        return pass ? 0 : 1
    }

    static func milliseconds(since start: ContinuousClock.Instant) -> Double {
        let d = start.duration(to: .now)
        return Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15
    }
}
