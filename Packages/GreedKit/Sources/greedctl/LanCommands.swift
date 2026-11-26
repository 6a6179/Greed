import Foundation
import GreedLink
import GreedMacNet
import GreedProtocol

/// `lan probe`: find phone candidates the way the app does, and probe each one with the HMAC handshake.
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
        var paired: Bool
        var pairedInstance: String?
        var candidates: [CandidateReport]
        var usable: Int
    }

    static func lan(_ ctx: Context) async throws -> Int32 {
        guard ctx.args.positionals.dropFirst().first == "probe" else { throw CommandFailure("usage: greedctl lan probe [--pair] [--manual ADDR]... [--store-dir DIR]", code: 2) }
        let store = ctx.args.value("store-dir").map { PairingStore(directory: URL(fileURLWithPath: $0, isDirectory: true)) } ?? PairingStore()

        if ctx.args.flag("pair") {
            do {
                let record = try await Pairing.fetchAndStore(over: try await ctx.dialer(), into: store)
                ctx.out.line("paired over the USB-trusted link: instance \(record.instanceID), \(record.addresses.count) phone address(es); token stored in \(store.fileURL.path) (mode 600)")
            } catch let failure as CommandFailure {
                throw failure
            } catch {
                throw CommandFailure("could not read the pairing from the phone: \(describe(error))")
            }
        }
        let record: PairRecord?
        do { record = try store.load() } catch { throw CommandFailure("\(error)", code: 2) }
        guard let record else {
            throw CommandFailure("not paired: no pairing file at \(store.fileURL.path). Connect the phone over USB and run `greedctl lan probe --pair`.", code: 2)
        }

        let routerSource: any CandidateSource
        if let backend = try? SCDynamicStoreBackend(name: "greedctl") { routerSource = RouterCandidateSource(store: backend) } else { routerSource = EmptySource() }
        let table = SystemInterfaceTable()
        let discovery = LanDiscovery(
            sources: [routerSource, UsbLearnedCandidateSource(addresses: record.addresses, table: table), ManualCandidateSource(entries: ctx.args.all("manual"), table: table)],
            table: table, allowLoopback: ctx.args.flag("allow-loopback")
        )
        let candidates = await discovery.candidates()
        if candidates.isEmpty {
            ctx.out.emit(ProbeReport(paired: true, pairedInstance: record.instanceID, candidates: [], usable: 0)) {
                "paired with instance \(record.instanceID)\nno candidates: the Mac has no default router or interface that can reach the phone's addresses. Add one with --manual ADDR[%iface]."
            }
            return 1
        }
        let prober = LanProber(pairing: record)
        let results = await prober.probeAll(candidates)
        let rows = results.map {
            CandidateReport(
                candidate: $0.candidate.description, origin: $0.candidate.origin.rawValue, interface: $0.candidate.interface,
                usable: $0.outcome.isUsable, result: $0.outcome.summary, milliseconds: $0.milliseconds
            )
        }
        let report = ProbeReport(paired: true, pairedInstance: record.instanceID, candidates: rows, usable: rows.filter(\.usable).count)
        ctx.out.emit(report) {
            var lines = ["paired with instance \(record.instanceID); \(candidates.count) candidate(s) in order:"]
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
