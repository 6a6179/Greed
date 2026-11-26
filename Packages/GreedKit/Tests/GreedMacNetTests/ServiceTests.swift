import Foundation
import GreedHelperProtocol
import Testing

@testable import GreedMacNet

extension MacNetTests {
    @Suite struct ServiceTests {
        // MARK: hello and version rules

        @Test func helloReturnsTheHelperVersionAndState() throws {
            let rig = Rig()
            let id = try rig.connect()
            let result = try #require(rig.send(id, .hello(clientVersion: "1.4.2")).result)
            #expect(result.helperVersion == HelperProtocolInfo.version)
            #expect(result.protocolMajor == HelperProtocolInfo.major)
            #expect(result.compatible == true)
            #expect(result.state?.mode == .off)
        }

        @Test func aDifferentMajorIsReportedAndMutatingVerbsAreRefused() throws {
            let rig = Rig()
            let id = try rig.connect()
            let hello = try #require(rig.send(id, .hello(clientVersion: "2.0.0")).result)
            #expect(hello.compatible == false)
            #expect(try rig.enableProxy(id).error?.code == .versionMismatch)
            #expect(try rig.tunnelUp(id).error?.code == .versionMismatch)
            #expect(rig.log.mutations.isEmpty)
            // Undoing and looking stay available.
            #expect(rig.send(id, .status).ok)
            #expect(rig.send(id, .ping).ok)
            #expect(rig.send(id, .restore).ok)
            #expect(rig.send(id, .proxyDisable).ok)
            #expect(rig.send(id, .tunnelDown).ok)
        }

        @Test func mutatingVerbsNeedAHello() throws {
            let rig = Rig()
            let id = try rig.connect()
            #expect(try rig.enableProxy(id).error?.code == .helloRequired)
            #expect(try rig.tunnelUp(id).error?.code == .helloRequired)
        }

        @Test func aLaterMatchingHelloLiftsTheRefusal() throws {
            let rig = Rig()
            let id = try rig.connect()
            _ = rig.send(id, .hello(clientVersion: "9.0.0"))
            #expect(try rig.enableProxy(id).error?.code == .versionMismatch)
            _ = rig.send(id, .hello(clientVersion: "1.0.0"))
            #expect(try rig.enableProxy(id).ok)
        }

        // MARK: sessions and peers

        @Test func onlyTheAllowedUIDMayConnect() throws {
            let rig = Rig(allowedUID: 501)
            for uid in [0, 500, 502, UInt32.max] as [UInt32] {
                switch rig.service.connect(peer: PeerIdentity(uid: uid, pid: 1)) {
                case .accepted: Issue.record("uid \(uid) was accepted")
                case .rejected(let response): #expect(response.error?.code == .unauthorized)
                }
            }
            _ = try rig.connect(uid: 501)
        }

        @Test func aRejectedPeerDoesNotTakeTheSession() throws {
            let rig = Rig()
            _ = rig.service.connect(peer: PeerIdentity(uid: 0, pid: 1))
            _ = try rig.connect()
        }

        @Test func oneSessionAtATime() throws {
            let rig = Rig()
            let first = try rig.connect()
            switch rig.service.connect(peer: PeerIdentity(uid: Rig.uid, pid: 9)) {
            case .accepted: Issue.record("second client was accepted")
            case .rejected(let response): #expect(response.error?.code == .busy)
            }
            rig.service.disconnect(session: first)
            _ = try rig.connect()
        }

        @Test func aStaleSessionIDIsRefused() throws {
            let rig = Rig()
            let id = try rig.connect()
            rig.service.disconnect(session: id)
            let reply = rig.reply(id, .ping)
            #expect(reply.response.ok == false)
            #expect(reply.closeSession)
        }

        // MARK: state machine

        @Test func modesAreExclusive() throws {
            let rig = Rig()
            let s = try rig.session()
            _ = try rig.enableProxy(s)
            #expect(try rig.tunnelUp(s).error?.code == .wrongMode)
            #expect(try rig.enableProxy(s).error?.code == .wrongMode)
            #expect(rig.send(s, .tunnelDown).error?.code == .wrongMode)
            _ = rig.send(s, .proxyDisable)
            _ = try rig.tunnelUp(s)
            #expect(try rig.enableProxy(s).error?.code == .wrongMode)
            #expect(try rig.tunnelUp(s).error?.code == .wrongMode)
            #expect(rig.send(s, .proxyDisable).error?.code == .wrongMode)
            #expect(rig.send(s, .tunnelDown).ok)
        }

        @Test func disableAndDownAreIdempotent() throws {
            let rig = Rig()
            let s = try rig.session()
            for _ in 0..<2 {
                #expect(rig.send(s, .proxyDisable).ok)
                #expect(rig.send(s, .tunnelDown).ok)
                #expect(rig.send(s, .restore).ok)
            }
            #expect(rig.log.mutations.isEmpty)
        }

        @Test func statusReportsModeInterfaceJournalAndConflicts() throws {
            let rig = Rig()
            let s = try rig.session()
            _ = try rig.enableProxy(s)
            var state = try #require(rig.state(s))
            #expect(state.mode == .proxy)
            #expect(state.journal == JournalStatus(present: true, serviceCount: 2))
            #expect(state.socksPort == 47080)
            #expect(state.tunnelInterface == nil)
            _ = rig.send(s, .proxyDisable)
            _ = try rig.tunnelUp(s)
            state = try #require(rig.state(s))
            #expect(state.mode == .tunnel)
            #expect(state.tunnelInterface == "utun9")
            #expect(state.journal.present == false)
            #expect(state.conflicts.isEmpty)
        }

        @Test func restoreUndoesWhateverIsActive() throws {
            let rig = Rig()
            let s = try rig.session()
            _ = try rig.tunnelUp(s)
            let report = try #require(rig.send(s, .restore).result?.restore)
            #expect(report.tunnelTornDown)
            #expect(rig.state(s)?.mode == .off)
        }

        // MARK: port-ownership guard

        @Test func aClientThatDoesNotOwnThePortIsRefused() throws {
            let rig = Rig()
            rig.fakes.ports.denyAll()
            rig.fakes.ports.setOwned(pid: Rig.clientPID, port: 47080, true)
            let s = try rig.session()
            #expect(try rig.enableProxy(s, port: 41111).error?.code == .portNotOwned)
            #expect(try rig.tunnelUp(s, port: 41111).error?.code == .portNotOwned)
            #expect(rig.log.mutations.isEmpty, "nothing was touched")
            #expect(try rig.enableProxy(s, port: 47080).ok)
        }

        @Test func theCheckUsesTheConnectedClientsPid() throws {
            let rig = Rig()
            rig.fakes.ports.denyAll()
            rig.fakes.ports.setOwned(pid: 999, port: 47080, true)
            let id = try rig.connect(pid: 1234)
            _ = rig.send(id, .hello(clientVersion: "1.0.0"))
            #expect(try rig.enableProxy(id).error?.code == .portNotOwned)
            rig.service.disconnect(session: id)
            let other = try rig.connect(pid: 999)
            _ = rig.send(other, .hello(clientVersion: "1.0.0"))
            #expect(try rig.enableProxy(other).ok)
        }

        @Test func everyPingRerunsTheCheckAndRestoresWhenItFails() throws {
            let rig = Rig()
            let s = try rig.session()
            _ = try rig.tunnelUp(s)
            rig.log.clear()
            #expect(rig.send(s, .ping).ok)
            #expect(rig.log.entries == ["port.check pid=4242 port=47080"])

            rig.fakes.ports.denyAll()
            let reply = rig.reply(s, .ping)
            #expect(reply.response.error?.code == .portNotOwned)
            #expect(reply.closeSession)
            #expect(rig.log.entries.contains("engine.terminate"))
            #expect(rig.fakes.store.allKeys == ["State:/Network/Global/IPv4"])
        }

        @Test func aPingWithNoModeActiveDoesNotCheckAnything() throws {
            let rig = Rig()
            let s = try rig.session()
            rig.log.clear()
            #expect(rig.send(s, .ping).ok)
            #expect(rig.log.entries.isEmpty)
        }

        @Test func aSquattedPortRestoresTheProxyToo() throws {
            let rig = Rig()
            let s = try rig.session()
            _ = try rig.enableProxy(s)
            rig.fakes.ports.denyAll()
            #expect(rig.reply(s, .ping).closeSession)
            #expect(rig.fakes.journal.stored == nil)
            let again = try rig.connect()
            #expect(rig.state(again)?.lastRestore?.reason == .portOwnershipLost)
        }

        // MARK: dead-man switch

        @Test func socketEOFRestoresEverything() throws {
            let rig = Rig()
            let s = try rig.session()
            _ = try rig.tunnelUp(s)
            rig.service.disconnect(session: s)
            #expect(rig.log.entries.contains("engine.terminate"))
            #expect(rig.fakes.store.allKeys == ["State:/Network/Global/IPv4"])
            let next = try rig.connect()
            let state = try #require(rig.state(next))
            #expect(state.mode == .off)
            #expect(state.lastRestore?.reason == .clientDisconnected)
            #expect(state.lastRestore?.report.tunnelTornDown == true)
            #expect(state.lastRestore?.reason.isAutomatic == true)
        }

        @Test func socketEOFRestoresProxySettings() throws {
            let rig = Rig()
            let s = try rig.session()
            _ = try rig.enableProxy(s)
            rig.service.disconnect(session: s)
            #expect(rig.fakes.preferences.committed("SVC-WIFI") == nil)
            #expect(rig.fakes.journal.stored == nil)
        }

        @Test func aDisconnectWithNothingActiveRecordsNothing() throws {
            let rig = Rig()
            let s = try rig.session()
            rig.service.disconnect(session: s)
            let next = try rig.connect()
            #expect(rig.state(next)?.lastRestore == nil)
        }

        @Test func noPingForSixtySecondsRestoresAndClosesTheSession() throws {
            let rig = Rig()
            let closed = Guarded<[SessionID]>([])
            rig.service.onSessionClosedByHelper = { id in closed.with { $0.append(id) } }
            let s = try rig.session()
            _ = try rig.tunnelUp(s)

            rig.fakes.clock.advance(by: 59.9)
            #expect(closed.with { $0 }.isEmpty)
            #expect(rig.fakes.world.has("utun9"))

            rig.fakes.clock.advance(by: 0.2)
            #expect(closed.with { $0 } == [s])
            #expect(rig.fakes.world.has("utun9") == false)
            let next = try rig.connect()
            #expect(rig.state(next)?.lastRestore?.reason == .pingTimeout)
        }

        @Test func theTimeoutIsSixtySecondsNotFifteen() {
            #expect(HelperProtocolInfo.pingTimeoutSeconds == 60)
            #expect(HelperConfig(allowedUID: 1).pingTimeout == 60)
        }

        @Test func pingsKeepTheSessionAlive() throws {
            let rig = Rig()
            let closed = Guarded<[SessionID]>([])
            rig.service.onSessionClosedByHelper = { id in closed.with { $0.append(id) } }
            let s = try rig.session()
            _ = try rig.tunnelUp(s)
            for _ in 0..<10 {
                rig.fakes.clock.advance(by: 55)
                #expect(rig.send(s, .ping).ok)
            }
            #expect(closed.with { $0 }.isEmpty)
            #expect(rig.state(s)?.mode == .tunnel)
            rig.fakes.clock.advance(by: 61)
            #expect(closed.with { $0 } == [s])
        }

        @Test func anIdleSessionWithNothingActiveStillTimesOutButRestoresNothing() throws {
            let rig = Rig()
            let closed = Guarded<[SessionID]>([])
            rig.service.onSessionClosedByHelper = { id in closed.with { $0.append(id) } }
            let s = try rig.connect()
            rig.fakes.clock.advance(by: 61)
            #expect(closed.with { $0 } == [s])
            #expect(rig.log.mutations.isEmpty)
        }

        @Test func engineExitRestoresTheTunnelButKeepsTheSession() throws {
            let rig = Rig()
            let s = try rig.session()
            _ = try rig.tunnelUp(s)
            rig.fakes.engine.last?.simulateExit(status: 70)
            let state = try #require(rig.state(s))
            #expect(state.mode == .off)
            #expect(state.lastRestore?.reason == .engineExited)
            #expect(rig.fakes.store.allKeys == ["State:/Network/Global/IPv4"])
            #expect(rig.fakes.world.has("utun9") == false)
            // The app can bring the tunnel up again on the same session.
            #expect(try rig.tunnelUp(s).ok)
        }

        @Test func anEngineExitFromAnOldTunnelIsIgnored() throws {
            let rig = Rig()
            let s = try rig.session()
            _ = try rig.tunnelUp(s)
            let first = try #require(rig.fakes.engine.last)
            _ = rig.send(s, .tunnelDown)
            _ = try rig.tunnelUp(s)
            first.simulateExit(status: 1)
            #expect(rig.state(s)?.mode == .tunnel)
        }

        @Test func engineExitHopsThroughTheExecutor() throws {
            let rig = Rig()
            let hops = Guarded<Int>(0)
            rig.service.executor = { work in hops.with { $0 += 1 }; work() }
            let s = try rig.session()
            _ = try rig.tunnelUp(s)
            rig.fakes.engine.last?.simulateExit()
            #expect(hops.with { $0 } == 1)
        }

        @Test func sigtermRestoresEverythingAndClosesTheSession() throws {
            let rig = Rig()
            let closed = Guarded<[SessionID]>([])
            rig.service.onSessionClosedByHelper = { id in closed.with { $0.append(id) } }
            let s = try rig.session()
            _ = try rig.enableProxy(s)
            rig.service.terminate()
            #expect(rig.fakes.preferences.committed("SVC-WIFI") == nil)
            #expect(rig.fakes.journal.stored == nil)
            #expect(closed.with { $0 } == [s])
        }

        @Test func sigtermWithATunnelTearsItDown() throws {
            let rig = Rig()
            let s = try rig.session()
            _ = try rig.tunnelUp(s)
            rig.service.terminate()
            #expect(rig.log.entries.contains("engine.terminate"))
            #expect(rig.fakes.store.allKeys == ["State:/Network/Global/IPv4"])
        }

        // MARK: idle exit

        @Test func theHelperExitsAfterThirtySecondsWithoutAClient() throws {
            let rig = Rig(idleExit: 30)
            let exited = Guarded<Int>(0)
            rig.service.onIdleExit = { exited.with { $0 += 1 } }
            rig.service.scheduleInitialIdleExit()
            rig.fakes.clock.advance(by: 29)
            #expect(exited.with { $0 } == 0)
            rig.fakes.clock.advance(by: 2)
            #expect(exited.with { $0 } == 1)
        }

        @Test func aConnectionCancelsTheIdleExit() throws {
            let rig = Rig(idleExit: 30)
            let exited = Guarded<Int>(0)
            rig.service.onIdleExit = { exited.with { $0 += 1 } }
            rig.service.scheduleInitialIdleExit()
            let s = try rig.connect()
            _ = rig.send(s, .ping)
            rig.fakes.clock.advance(by: 25)
            _ = rig.send(s, .ping)
            rig.fakes.clock.advance(by: 25)
            #expect(exited.with { $0 } == 0)
            rig.service.disconnect(session: s)
            rig.fakes.clock.advance(by: 31)
            #expect(exited.with { $0 } == 1)
        }

        @Test func startupDispositionTable() {
            #expect(StartupDisposition.decide(didRecoveryWork: false, connectionPending: false) == .exitNow)
            #expect(StartupDisposition.decide(didRecoveryWork: true, connectionPending: false) == .serve)
            #expect(StartupDisposition.decide(didRecoveryWork: false, connectionPending: true) == .serve)
            #expect(StartupDisposition.decide(didRecoveryWork: true, connectionPending: true) == .serve)
        }

        // MARK: uninstall

        @Test func uninstallRestoresFirstThenRemovesFilesAndBootsOut() throws {
            let rig = Rig()
            let s = try rig.session()
            _ = try rig.enableProxy(s)
            rig.log.clear()
            let reply = rig.reply(s, .uninstall)
            #expect(reply.response.ok)
            #expect(reply.closeSession)
            #expect(reply.response.result?.restore?.proxyRestored.count == 2)
            let afterRestore = rig.log.entries
            #expect(afterRestore.contains("journal.remove"))
            #expect(afterRestore.contains("uninstall.removeFiles") == false, "files go only after the reply is sent")

            let after = try #require(reply.afterReply)
            after()
            // The bootout runs off the service queue (it can wait for this very process), so it arrives a moment later.
            let bootout = "cmd /bin/launchctl bootout system/app.greed.helper"
            #expect(waitUntil { rig.log.entries.contains(bootout) })
            let entries = rig.log.entries
            let files = try #require(entries.firstIndex(of: "uninstall.removeFiles"))
            #expect(files < (entries.firstIndex(of: bootout) ?? -1), "files go first, then the bootout")
        }

        // MARK: restore record

        @Test func restoreRecordCarriesAReasonAndAnISOTimestamp() throws {
            let rig = Rig()
            let s = try rig.session()
            _ = try rig.tunnelUp(s)
            rig.fakes.clock.advance(by: 5)
            _ = rig.send(s, .restore)
            let record = try #require(rig.state(s)?.lastRestore)
            #expect(record.reason == .requested)
            #expect(record.reason.isAutomatic == false)
            #expect(ISO8601DateFormatter().date(from: record.at) != nil)
        }
    }
}
