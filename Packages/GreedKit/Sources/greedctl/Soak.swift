import Foundation
import GreedLink
import GreedProtocol

/// `soak <duration>`: probes the phone every few seconds and records how each probe went, for the overnight run (T9).
enum Soak {
    struct Line: Codable {
        var time: Date
        var outcome: String
        var milliseconds: Double
        var detail: String?
        var state: String
    }

    struct Summary: Codable {
        var pass: Bool
        var probes: Int
        var ok: Int
        var okPercent: Double
        var requiredPercent: Double
        var byClass: [String: Int]
        var longestFailureSeconds: Double
        var seconds: Double
    }

    static func run(_ ctx: Context) async throws -> Int32 {
        guard let text = ctx.args.positionals.dropFirst().first, let total = parseDuration(text), total > 0 else {
            throw CommandFailure("usage: greedctl soak <duration, e.g. 90s, 30m, 8h> [--interval 2] [--out soak.jsonl] [--min-ok 99.5]", code: 2)
        }
        let interval = try ctx.args.double("interval") ?? 2
        let required = try ctx.args.double("min-ok") ?? 99.5
        var sink: FileHandle?
        if let path = ctx.args.value("out") {
            FileManager.default.createFile(atPath: path, contents: nil)
            sink = FileHandle(forWritingAtPath: path)
        }
        defer { try? sink?.close() }

        let useTCP = ctx.args.value("tcp") != nil
        var tracker = HealthTracker()
        var byClass: [String: Int] = [:]
        var okCount = 0
        var probes = 0
        var failureStart: Date?
        var longestFailure = 0.0
        let begin = Date()
        let activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled], reason: "Greed soak")
        defer { ProcessInfo.processInfo.endActivity(activity) }
        ctx.out.line("soak: probing every \(interval) s for \(text)")

        let interrupted = StopFlag()
        Task { await waitForInterrupt(limit: total); interrupted.set() }
        while Date().timeIntervalSince(begin) < total, !interrupted.isSet {
            let started = ContinuousClock.now
            var outcome: ProbeOutcome
            do {
                let dialer: PhoneDialer
                if useTCP {
                    dialer = try await ctx.dialer()
                } else {
                    // Resolved every time, so a detach and reattach (a new device ID) shows up as a gap and a recovery.
                    let device = try await ctx.resolveDevice()
                    dialer = .usbmux(client: ctx.usbmux, deviceID: device.deviceID, port: try ctx.phonePort)
                }
                outcome = await PhoneProbe(dialer: dialer, silenceDeadline: 2, deadline: 5).probe()
            } catch {
                outcome = .noDevice
            }
            let ms = Probes.milliseconds(since: started)
            tracker.record(outcome)
            probes += 1
            byClass[outcome.className, default: 0] += 1
            let now = Date()
            if outcome.isSuccess {
                okCount += 1
                if let start = failureStart { longestFailure = max(longestFailure, now.timeIntervalSince(start)); failureStart = nil }
            } else if failureStart == nil {
                failureStart = now
            }
            let line = Line(time: now, outcome: outcome.className, milliseconds: ms, detail: outcome.detail, state: tracker.state.rawValue)
            if let sink { sink.write(Data((Output.encode(line, pretty: false) + "\n").utf8)) }
            if !outcome.isSuccess || probes % 30 == 1 {
                ctx.out.line("[\(BasicCommands.timestamp())] \(outcome.className)  \(String(format: "%.0f ms", ms))  state \(tracker.state.rawValue)  (\(okCount)/\(probes) ok)")
            }
            let elapsed = Probes.milliseconds(since: started) / 1000
            if elapsed < interval { try? await Task.sleep(for: .seconds(interval - elapsed)) }
        }
        if let start = failureStart { longestFailure = max(longestFailure, Date().timeIntervalSince(start)) }
        let percent = probes == 0 ? 0 : Double(okCount) / Double(probes) * 100
        let pass = percent >= required
        let summary = Summary(
            pass: pass, probes: probes, ok: okCount, okPercent: percent, requiredPercent: required, byClass: byClass,
            longestFailureSeconds: longestFailure, seconds: Date().timeIntervalSince(begin)
        )
        ctx.out.emit(summary) {
            var lines = [String(format: "%d probes in %.0f s, %d ok (%.2f%%), longest failure run %.1f s", probes, summary.seconds, okCount, percent, longestFailure)]
            for (name, n) in byClass.sorted(by: { $0.key < $1.key }) { lines.append("  \(name): \(n)") }
            lines.append(pass ? "PASS (at least \(required)% ok)" : "FAIL (needed at least \(required)% ok); see docs/DEVICE-TESTS.md T9")
            return lines.joined(separator: "\n")
        }
        return pass ? 0 : 1
    }
}
