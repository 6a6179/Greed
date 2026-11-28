import Foundation
import GreedLink
import GreedMacNet
import GreedProtocol

/// `lan probe`: find phone candidates the way the app does, and ask each one for its status.
enum LanCommands {
    struct CandidateReport: Codable {
        var candidate: String
        var origin: String
        var interface: String?
        var usable: Bool
        var result: String
        var milliseconds: Double
    }

    struct ProbeReport: Codable {
        var candidates: [CandidateReport]
        var usable: Int
    }

    static func lan(_ ctx: Context) async throws -> Int32 {
        guard ctx.args.positionals.dropFirst().first == "probe" else { throw CommandFailure("usage: greedctl lan probe [--manual ADDR]... [--allow-loopback]", code: 2) }
        // The phone's own addresses are read over the cable when it is there; without them the routers and manual entries still count.
        var phoneAddresses: [PhoneAddress] = []
        if let client = try? await ctx.phoneClient(deadline: 5), let survey = try? await client.survey() {
            phoneAddresses = survey.interfaces.flatMap { entry in
                entry.addresses.map { PhoneAddress(interface: entry.name, family: $0.contains(":") ? "ipv6" : "ipv4", address: String($0.split(separator: "/")[0])) }
            }
        }
        let port = try ctx.phonePort

        let routerSource: any CandidateSource
        if let backend = try? SCDynamicStoreBackend(name: "greedctl") { routerSource = RouterCandidateSource(store: backend) } else { routerSource = EmptySource() }
        let table = SystemInterfaceTable()
        let discovery = LanDiscovery(
            sources: [routerSource, UsbLearnedCandidateSource(addresses: phoneAddresses, table: table), ManualCandidateSource(entries: ctx.args.all("manual"), table: table)],
            table: table, allowLoopback: ctx.args.flag("allow-loopback")
        )
        let candidates = await discovery.candidates().map { candidate in
            var candidate = candidate
            if candidate.origin != .manual { candidate.port = port }
            return candidate
        }
        if candidates.isEmpty {
            ctx.out.emit(ProbeReport(candidates: [], usable: 0)) {
                "no candidates: the Mac has no default router or interface that can reach the phone's addresses. Add one with --manual ADDR[%iface]."
            }
            return 1
        }
        let prober = LanProber()
        let results = await prober.probeAll(candidates)
        let rows = results.map {
            CandidateReport(
                candidate: $0.candidate.description, origin: $0.candidate.origin.rawValue, interface: $0.candidate.interface,
                usable: $0.outcome.isUsable, result: $0.outcome.summary, milliseconds: $0.milliseconds
            )
        }
        let report = ProbeReport(candidates: rows, usable: rows.filter(\.usable).count)
        ctx.out.emit(report) {
            var lines = ["\(candidates.count) candidate(s) in order:"]
            for (i, row) in rows.enumerated() {
                lines.append("  \(i + 1). \(row.candidate)  \(row.usable ? "USABLE" : "no")  \(row.result)  (\(Int(row.milliseconds)) ms)")
            }
            lines.append(report.usable > 0 ? "result: \(report.usable) usable. The app would use #\(rows.firstIndex { $0.usable }! + 1) when USB is absent or silent." : "result: none usable")
            return lines.joined(separator: "\n")
        }
        return report.usable > 0 ? 0 : 1
    }

    struct EmptySource: CandidateSource {
        func candidates() async -> [LinkCandidate] { [] }
    }
}
