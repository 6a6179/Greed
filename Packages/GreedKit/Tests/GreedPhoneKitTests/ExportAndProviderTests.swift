import Foundation
import GreedPhoneKit
import GreedProtocol
import GreedProxy
import GreedSupport
import Synchronization
import Testing

@Suite("Log export and control provider")
struct ExportAndProviderTests {
    func makeReport(ip: String = "203.0.113.9") -> SelftestReport {
        SelftestReport(
            generatedAt: "2026-01-01T00:00:00Z", durationSeconds: 1.5, isSimulator: true, egressPolicy: .systemDefault,
            cellular: .unknown, radioTechnology: nil, hotspotActive: false, interfaces: [], contexts: [
                ContextProbe(name: "defaultRoute", policy: .systemDefault, localAddress: ip, expectsCellular: false, violatesPin: false)
            ], defaultAndPinnedDiffer: nil, nat64: nil, speed: nil, notes: []
        )
    }

    @Test func exportHasHeaderLogLinesThenSelftest() throws {
        let log = Data(#"{"seq":1}"#.utf8) + Data("\n".utf8) + Data(#"{"seq":2}"#.utf8)
        let header = LogExport.Header(appVersion: "1.2", gitSHA: "abc", generatedAt: "2026-01-01T00:00:00Z", isSimulator: false)
        let data = LogExport.build(header: header, logJSONL: log, selftest: makeReport())
        let lines = String(decoding: data, as: UTF8.self).split(separator: "\n").map(String.init)
        #expect(lines.count == 4)
        #expect(lines[0].contains(#""export":"greed-log""#))
        #expect(lines[0].contains("public IP"))
        #expect(lines[1] == #"{"seq":1}"#)
        #expect(lines[2] == #"{"seq":2}"#)
        #expect(lines[3].hasPrefix(#"{"selftest":"#))
        for line in lines { _ = try JSONSerialization.jsonObject(with: Data(line.utf8)) }
        #expect(data.last == 0x0A)
    }

    @Test func exportWithoutSelftestOrLogIsJustTheHeader() {
        let header = LogExport.Header(appVersion: "1", gitSHA: "x", generatedAt: "t", isSimulator: true)
        let data = LogExport.build(header: header, logJSONL: Data(), selftest: nil)
        #expect(String(decoding: data, as: UTF8.self).split(separator: "\n").count == 1)
    }

    @Test func fileNamesAreSortableAndPathSafe() {
        let name = LogExport.fileName(generatedAt: Date(timeIntervalSince1970: 1_800_000_000))
        #expect(name == "greed-log-20270115T080000Z.jsonl")
        #expect(!name.contains(":") && !name.contains("/"))
    }

    @Test func selftestReportRoundTripsThroughJSON() throws {
        let report = makeReport()
        let decoded = try GreedJSON.decode(SelftestReport.self, from: try GreedJSON.encode(report))
        #expect(decoded == report)
        #expect(decoded.containsPublicIP)
    }

    func makeProvider(labMode: Bool = false) -> (PhoneControlProvider, LogStore, TempDirectory) {
        let dir = TempDirectory()
        let log = LogStore(directory: dir.url)
        let fields = PhoneStatusFields(appVersion: "9.9", gitSHA: "deadbeef", isSimulator: true, bundleID: "x.y", signingExpiry: "2027-01-01T00:00:00Z", backgroundModes: ["audio"])
        return (PhoneControlProvider(log: log, fields: fields, labMode: labMode), log, dir)
    }

    @Test func providerServesStatusFieldsAndLabMode() {
        let (provider, _, _) = makeProvider()
        #expect(!provider.labMode)
        provider.setLabMode(true)
        #expect(provider.labMode)
        #expect(provider.phoneStatus().appVersion == "9.9")
        var f = provider.phoneStatus()
        f.hotspotActive = true
        provider.setFields(f)
        #expect(provider.phoneStatus().hotspotActive)
    }

    @Test func providerLogsMarksAndPagesTheLog() {
        let (provider, _, _) = makeProvider()
        provider.recordMark("first")
        provider.recordMark("second")
        let all = provider.logEntries(since: 0, limit: 10)
        #expect(all.entries.map(\.fields).contains { $0["label"] == "second" })
        let after = provider.logEntries(since: all.entries[0].seq, limit: 10)
        #expect(after.entries.count == all.entries.count - 1)
        #expect(provider.logEntries(since: all.lastSequence, limit: 10).entries.isEmpty)
        #expect(provider.logEntries(since: all.lastSequence, limit: 10).lastSequence == all.lastSequence)
    }

    @Test func providerExportIncludesTheLatestSelftest() {
        let (provider, _, _) = makeProvider()
        provider.recordMark("m")
        #expect(!String(decoding: provider.exportLog(), as: UTF8.self).contains("selftest"))
        provider.setLastSelftest(makeReport())
        let text = String(decoding: provider.exportLog(), as: UTF8.self)
        #expect(text.contains("203.0.113.9"))
        #expect(text.hasPrefix(#"{"apiVersion":1,"appVersion":"9.9""#) || text.contains(#""appVersion":"9.9""#))
    }

    @Test func labConfigHookIsCalled() {
        let (provider, _, _) = makeProvider()
        let seen = Mutex<[LabConfig]>([])
        var hooks = PhoneControlProvider.Hooks()
        hooks.labConfigApplied = { lab in seen.withLock { $0.append(lab) } }
        provider.setHooks(hooks)
        provider.labConfigApplied(.deviceDefault)
        #expect(seen.withLock { $0 } == [.deviceDefault])
    }

    @Test func selftestWithoutAHookIs501() {
        let (provider, _, _) = makeProvider()
        let got = Mutex<ControlResponse?>(nil)
        provider.runSelftest { r in got.withLock { $0 = r } }
        #expect(got.withLock { $0 }?.status == 501)
    }

    @Test func selftestHookReplyIsEncodedAndRemembered() throws {
        let (provider, _, _) = makeProvider()
        var hooks = PhoneControlProvider.Hooks()
        let report = makeReport()
        hooks.selftest = { _, reply in reply(report) }
        provider.setHooks(hooks)
        let got = Mutex<ControlResponse?>(nil)
        provider.runSelftest { r in got.withLock { $0 = r } }
        let response = try #require(got.withLock { $0 })
        #expect(response.status == 200)
        #expect(try GreedJSON.decode(SelftestReport.self, from: response.body) == report)
        #expect(provider.lastSelftest == report)
    }

    @Test func selftestHookReceivesTheRequestAndABarePostMeansNoSpeed() {
        let (provider, _, _) = makeProvider()
        let seen = Mutex<[SelftestRequest]>([])
        var hooks = PhoneControlProvider.Hooks()
        let report = makeReport()
        hooks.selftest = { request, reply in
            seen.withLock { $0.append(request) }
            reply(report)
        }
        provider.setHooks(hooks)
        let asked = SelftestRequest(speed: true, speedBytes: 3_000_000, speedSeconds: 6)
        provider.runSelftest(request: asked) { _ in }
        provider.runSelftest { _ in }
        #expect(seen.withLock { $0 } == [asked, SelftestRequest()])
    }

    /// The engine hands the provider to a router that calls it from its own queue; the real thing must be callable
    /// from anywhere at once.
    @Test func providerIsSafeUnderConcurrentUse() async {
        let (provider, _, _) = makeProvider()
        await withTaskGroup(of: Void.self) { group in
            for i in 0..<8 {
                group.addTask {
                    for n in 0..<200 {
                        if i % 2 == 0 {
                            var f = provider.phoneStatus()
                            f.hotspotActive = n % 2 == 0
                            provider.setFields(f)
                        } else {
                            _ = provider.phoneStatus()
                            _ = provider.logEntries(since: 0, limit: 5)
                            provider.recordMark("x")
                        }
                    }
                }
            }
        }
        #expect(provider.phoneStatus().appVersion == "9.9")
    }
}
