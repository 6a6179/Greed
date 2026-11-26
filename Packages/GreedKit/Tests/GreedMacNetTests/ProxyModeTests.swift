import Foundation
import GreedHelperProtocol
import Testing

@testable import GreedMacNet

extension MacNetTests {
    @Suite struct ProxyModeTests {
        static let wifiOriginal: [String: PlistValue] = [
            "HTTPEnable": .int(0), "HTTPProxy": .string("127.0.0.1"), "HTTPPort": .int(10808),
            "ExceptionsList": .array([.string("10.0.0.0/8")]), "FTPPassive": .int(1),
        ]

        func rigWithOriginals() throws -> (Rig, SessionID) {
            let rig = Rig()
            rig.fakes.preferences.setCommitted("SVC-WIFI", Self.wifiOriginal)
            return (rig, try rig.session())
        }

        @Test func enableRunsTheExactOrderedOperations() throws {
            let (rig, s) = try rigWithOriginals()
            rig.log.clear()
            let response = try rig.enableProxy(s, bypass: ["corp.example"])
            #expect(response.ok)
            #expect(rig.log.entries == [
                "port.check pid=4242 port=47080",
                "journal.load",
                "store.get State:/Network/Global/IPv4",
                "prefs.open", "prefs.lock", "prefs.services",
                "prefs.proxies SVC-WIFI", "prefs.proxies SVC-USB",
                "journal.write fsync services=2",
                "prefs.set SVC-WIFI", "prefs.set SVC-USB",
                "prefs.commit", "prefs.apply", "prefs.unlock",
            ])
        }

        @Test func theJournalIsWrittenAndSyncedBeforeTheFirstChange() throws {
            let (rig, s) = try rigWithOriginals()
            rig.log.clear()
            _ = try rig.enableProxy(s)
            let ops = rig.log.entries
            let journal = try #require(ops.firstIndex { $0.hasPrefix("journal.write") })
            let firstSet = try #require(ops.firstIndex { $0.hasPrefix("prefs.set") })
            #expect(journal < firstSet)
            #expect(ops[journal].contains("fsync"))
            #expect(ops.firstIndex(of: "prefs.commit")! > firstSet)
        }

        @Test func aFailedJournalWriteChangesNothing() throws {
            let (rig, s) = try rigWithOriginals()
            rig.fakes.journal.failNextWrite()
            let response = try rig.enableProxy(s)
            #expect(response.error?.code == .backendFailure)
            #expect(rig.log.entries.contains { $0.hasPrefix("prefs.set") } == false)
            #expect(rig.fakes.preferences.commitCount == 0)
            #expect(rig.state(s)?.mode == .off)
        }

        @Test func journalHoldsOriginalAndAppliedPerService() throws {
            let (rig, s) = try rigWithOriginals()
            _ = try rig.enableProxy(s, bypass: ["corp.example"])
            let journal = try #require(rig.fakes.journal.stored)
            #expect(journal.entries.map(\.serviceID) == ["SVC-WIFI", "SVC-USB"])
            #expect(journal.socksPort == 47080)
            #expect(journal.bootID == "BOOT-A")
            let wifi = journal.entries[0]
            #expect(wifi.original == Self.wifiOriginal)
            #expect(wifi.applied == rig.fakes.preferences.committed("SVC-WIFI"))
            #expect(journal.entries[1].original == nil)
        }

        @Test func mergedValuesFollowTheContract() throws {
            let (rig, s) = try rigWithOriginals()
            _ = try rig.enableProxy(s, port: 41999, bypass: ["corp.example", "localhost"])
            let applied = try #require(rig.fakes.preferences.committed("SVC-WIFI"))
            for scheme in ["HTTP", "HTTPS", "SOCKS"] {
                #expect(applied["\(scheme)Enable"] == .int(1))
                #expect(applied["\(scheme)Proxy"] == .string("127.0.0.1"))
                #expect(applied["\(scheme)Port"] == .int(41999))
            }
            #expect(applied["ProxyAutoConfigEnable"] == .int(0))
            #expect(applied["ProxyAutoDiscoveryEnable"] == .int(0))
            #expect(applied["ExcludeSimpleHostnames"] == .int(1))
            #expect(applied["FTPPassive"] == .int(1), "keys Greed does not own survive")
            let exceptions = try #require(applied["ExceptionsList"]?.stringArray)
            #expect(exceptions == ProxyTemplate.defaultExceptions + ["corp.example"], "extras are appended and duplicates dropped")
            #expect(ProxyTemplate.defaultExceptions == [
                "localhost", "127.0.0.0/8", "::1", "*.local", "169.254.0.0/16", "fe80::/10", "10.0.0.0/8", "172.16.0.0/12",
                "192.168.0.0/16", "100.64.0.0/10", "*.ts.net",
            ])
        }

        @Test func onlyEnabledNonVPNServicesWithADeviceAreTouched() throws {
            let (rig, s) = try rigWithOriginals()
            rig.fakes.preferences.setCommitted("SVC-VPN", ["Keep": .int(1)])
            rig.fakes.preferences.setCommitted("SVC-OFF", ["Keep": .int(1)])
            _ = try rig.enableProxy(s)
            #expect(rig.fakes.journal.stored?.entries.map(\.serviceID) == ["SVC-WIFI", "SVC-USB"])
            #expect(rig.fakes.preferences.committed("SVC-VPN") == ["Keep": .int(1)])
            #expect(rig.fakes.preferences.committed("SVC-OFF") == ["Keep": .int(1)])
        }

        @Test func vpnTypeClassification() {
            for t in ["PPP", "L2TP", "IPSec", "VPN", "PPTP"] { #expect(ProxyTemplate.isVPNInterfaceType(t)) }
            for t in ["Ethernet", "IEEE80211", "Bridge", "Modem", nil] { #expect(!ProxyTemplate.isVPNInterfaceType(t)) }
        }

        @Test func noPrimaryServiceIsRefusedWithAPlainMessage() throws {
            let rig = Rig(primaryService: false)
            let s = try rig.session()
            let response = try rig.enableProxy(s)
            #expect(response.error?.code == .noPrimaryService)
            #expect(response.error?.message.contains("Full tunnel") == true)
            #expect(rig.log.entries.contains { $0.hasPrefix("prefs.") } == false)
        }

        @Test func noEligibleServiceIsRefused() throws {
            let (rig, s) = try rigWithOriginals()
            rig.fakes.preferences.services = [ServiceInfo(id: "V", name: "VPN", enabled: true, bsdDevice: nil, interfaceType: "VPN")]
            let response = try rig.enableProxy(s)
            #expect(response.error?.code == .noServices)
            #expect(rig.fakes.journal.stored == nil)
        }

        @Test func aCommitFailureRollsBackAndRemovesTheJournal() throws {
            let (rig, s) = try rigWithOriginals()
            rig.fakes.preferences.failNextCommit()
            let response = try rig.enableProxy(s)
            #expect(response.error?.code == .backendFailure)
            #expect(rig.fakes.journal.stored == nil)
            #expect(rig.fakes.preferences.committed("SVC-WIFI") == Self.wifiOriginal)
            #expect(rig.state(s)?.mode == .off)
        }

        @Test func aLockFailureBeforeAnyChangeLeavesNoJournal() throws {
            let (rig, s) = try rigWithOriginals()
            rig.fakes.preferences.failNextLock()
            #expect(try rig.enableProxy(s).error?.code == .backendFailure)
            #expect(rig.fakes.journal.stored == nil)
        }

        // MARK: restore

        @Test func disableRunsTheExactOrderedOperations() throws {
            let (rig, s) = try rigWithOriginals()
            _ = try rig.enableProxy(s)
            rig.log.clear()
            let response = rig.send(s, .proxyDisable)
            #expect(response.ok)
            #expect(rig.log.entries == [
                "journal.load", "prefs.open", "prefs.lock", "prefs.services",
                "prefs.proxies SVC-WIFI", "prefs.set SVC-WIFI",
                "prefs.proxies SVC-USB", "prefs.set SVC-USB",
                "prefs.commit", "prefs.apply", "journal.remove", "prefs.unlock",
            ])
        }

        @Test func untouchedServicesAreRestoredExactly() throws {
            let (rig, s) = try rigWithOriginals()
            _ = try rig.enableProxy(s)
            let response = rig.send(s, .proxyDisable)
            let report = try #require(response.result?.restore)
            #expect(report.proxyRestored.map(\.id) == ["SVC-WIFI", "SVC-USB"])
            #expect(report.proxyLeftAlone.isEmpty)
            #expect(rig.fakes.preferences.committed("SVC-WIFI") == Self.wifiOriginal)
            #expect(rig.fakes.preferences.committed("SVC-USB") == nil, "a service that had no Proxies goes back to none")
            #expect(rig.fakes.journal.stored == nil)
            #expect(rig.state(s)?.mode == .off)
        }

        @Test func aUserEditedServiceIsLeftAloneAndReported() throws {
            let (rig, s) = try rigWithOriginals()
            _ = try rig.enableProxy(s)
            var edited = try #require(rig.fakes.preferences.committed("SVC-WIFI"))
            edited["HTTPPort"] = .int(9999)
            rig.fakes.preferences.setCommitted("SVC-WIFI", edited)

            let report = try #require(rig.send(s, .proxyDisable).result?.restore)
            #expect(report.proxyLeftAlone == [ServiceRef(id: "SVC-WIFI", name: "Wi-Fi")])
            #expect(report.proxyRestored.map(\.id) == ["SVC-USB"])
            #expect(rig.fakes.preferences.committed("SVC-WIFI") == edited, "the user's edit is untouched")
            #expect(rig.fakes.preferences.committed("SVC-USB") == nil)
            #expect(rig.fakes.journal.stored == nil, "the journal is consumed either way")
        }

        @Test func aServiceTheUserSwitchedBackByHandNeedsNoWrite() throws {
            let (rig, s) = try rigWithOriginals()
            _ = try rig.enableProxy(s)
            rig.fakes.preferences.setCommitted("SVC-WIFI", Self.wifiOriginal)
            rig.log.clear()
            let report = try #require(rig.send(s, .proxyDisable).result?.restore)
            #expect(report.proxyRestored.map(\.id).contains("SVC-WIFI"))
            #expect(rig.log.entries.contains("prefs.set SVC-WIFI") == false)
        }

        @Test func unrelatedKeyChangesKeepTheUsersEditAndStillRemoveGreedsKeys() throws {
            let (rig, s) = try rigWithOriginals()
            _ = try rig.enableProxy(s)
            var current = try #require(rig.fakes.preferences.committed("SVC-WIFI"))
            current["FTPPassive"] = .int(0)
            current["GopherEnable"] = .int(1)
            rig.fakes.preferences.setCommitted("SVC-WIFI", current)

            let report = try #require(rig.send(s, .proxyDisable).result?.restore)
            #expect(report.proxyRestored.map(\.id).contains("SVC-WIFI"))
            let after = try #require(rig.fakes.preferences.committed("SVC-WIFI"))
            #expect(after["HTTPPort"] == .int(10808), "Greed's keys go back to the original values")
            #expect(after["HTTPEnable"] == .int(0))
            #expect(after["SOCKSEnable"] == nil, "keys the original did not have are removed")
            #expect(after["FTPPassive"] == .int(0), "the user's own change survives")
            #expect(after["GopherEnable"] == .int(1))
        }

        @Test func aServiceThatVanishedIsReportedMissing() throws {
            let (rig, s) = try rigWithOriginals()
            _ = try rig.enableProxy(s)
            rig.fakes.preferences.services = rig.fakes.preferences.services.filter { $0.id != "SVC-USB" }
            let report = try #require(rig.send(s, .proxyDisable).result?.restore)
            #expect(report.proxyMissing == [ServiceRef(id: "SVC-USB", name: "USB 10/100/1000 LAN")])
            #expect(report.proxyRestored.map(\.id) == ["SVC-WIFI"])
        }

        @Test func aFailedRestoreKeepsTheJournalForARetry() throws {
            let (rig, s) = try rigWithOriginals()
            _ = try rig.enableProxy(s)
            rig.fakes.preferences.failNextCommit()
            let report = try #require(rig.send(s, .proxyDisable).result?.restore)
            #expect(report.errors.count == 1)
            #expect(rig.fakes.journal.stored != nil)
            #expect(rig.state(s)?.journal.present == true)
            // The next attempt succeeds and clears it.
            let retry = try #require(rig.send(s, .restore).result?.restore)
            #expect(retry.errors.isEmpty)
            #expect(rig.fakes.journal.stored == nil)
            #expect(rig.fakes.preferences.committed("SVC-WIFI") == Self.wifiOriginal)
        }

        // MARK: boot-time replay

        @Test func bootRecoveryReplaysALeftoverJournal() throws {
            let (rig, s) = try rigWithOriginals()
            _ = try rig.enableProxy(s)
            // The helper "dies": a fresh service over the same fake Mac starts up.
            let second = HelperService(
                config: HelperConfig(allowedUID: Rig.uid, idleExit: nil), backends: rig.fakes.backends,
                identity: HelperIdentity(bootID: "BOOT-B", pid: 778, makeServiceID: { "X" }), log: { _ in })
            rig.log.clear()
            let recovery = second.bootRecovery()
            #expect(recovery.didWork)
            #expect(rig.fakes.preferences.committed("SVC-WIFI") == Self.wifiOriginal)
            #expect(rig.fakes.preferences.committed("SVC-USB") == nil)
            #expect(rig.fakes.journal.stored == nil)
        }

        @Test func bootRecoveryWithAnEmptyJournalDoesNothing() {
            let rig = Rig()
            rig.log.clear()
            #expect(rig.service.bootRecovery().didWork == false)
            #expect(rig.log.mutations.isEmpty)
            #expect(rig.fakes.preferences.commitCount == 0)
        }

        @Test func bootRecoveryLeavesUserEditedServicesAlone() throws {
            let (rig, s) = try rigWithOriginals()
            _ = try rig.enableProxy(s)
            rig.fakes.preferences.setCommitted("SVC-USB", ["HTTPEnable": .int(0)])
            let second = HelperService(
                config: HelperConfig(allowedUID: Rig.uid, idleExit: nil), backends: rig.fakes.backends,
                identity: HelperIdentity(bootID: "BOOT-B", pid: 778, makeServiceID: { "X" }), log: { _ in })
            _ = second.bootRecovery()
            #expect(rig.fakes.preferences.committed("SVC-USB") == ["HTTPEnable": .int(0)])
            #expect(rig.fakes.preferences.committed("SVC-WIFI") == Self.wifiOriginal)
        }

        @Test func enablingOverAStaleJournalRestoresFirstSoOriginalsStayTrue() throws {
            let (rig, s) = try rigWithOriginals()
            _ = try rig.enableProxy(s)
            // Simulate a crash that left the journal but dropped the session state.
            _ = rig.send(s, .proxyDisable)
            let stale = Journal(
                bootID: "OLD", socksPort: 47080, createdAt: "t",
                entries: [JournalEntry(serviceID: "SVC-WIFI", serviceName: "Wi-Fi", original: Self.wifiOriginal, applied: ProxyTemplate.applied(over: Self.wifiOriginal, socksPort: 47080, extraBypass: []))])
            rig.fakes.journal.setStored(stale)
            rig.fakes.preferences.setCommitted("SVC-WIFI", stale.entries[0].applied)

            #expect(try rig.enableProxy(s).ok)
            let journal = try #require(rig.fakes.journal.stored)
            #expect(journal.entries.first { $0.serviceID == "SVC-WIFI" }?.original == Self.wifiOriginal, "not Greed's own earlier values")
        }

        @Test func journalPlistRoundTrips() throws {
            let journal = Journal(
                bootID: "B", socksPort: 47080, createdAt: "2026-11-26T00:00:00Z",
                entries: [
                    JournalEntry(serviceID: "A", serviceName: "Wi-Fi", original: Self.wifiOriginal, applied: ["HTTPEnable": .int(1)]),
                    JournalEntry(serviceID: "B", serviceName: "USB", original: nil, applied: ["HTTPEnable": .int(1), "ExceptionsList": .array([.string("x")])]),
                ])
            let data = try PlistCoding.serialize(journal.plist)
            #expect(try Journal(plist: PlistCoding.deserialize(data)) == journal)
        }

        @Test func malformedJournalsAreRejected() {
            #expect(throws: BackendError.self) { try Journal(plist: .dict([:])) }
            #expect(throws: BackendError.self) { try Journal(plist: .dict(["Version": .int(2)])) }
        }
    }
}
