import Foundation
import GreedHelperProtocol
import Testing

@testable import GreedMacNet

extension MacNetTests {
    @Suite struct SweeperTests {
        struct Setup {
            let fakes = FakeBackendSet()
            let sweeper: StaleStateSweeper

            init() {
                sweeper = StaleStateSweeper(
                    store: fakes.store, interfaces: fakes.backends.interfaces, processes: fakes.processes,
                    identity: HelperIdentity(bootID: "BOOT-A", pid: 777, makeServiceID: { "X" }), log: { _ in })
                fakes.world.add("utun3")
            }

            func addService(_ id: String, marker: String?, interface: String = "utun3", protocols: [String] = ["IPv4", "IPv6", "DNS"]) {
                for proto in protocols {
                    var dict: [String: PlistValue] = proto == "DNS" ? ["ServerAddresses": .array([.string("198.18.0.2")])] : ["InterfaceName": .string(interface)]
                    if let marker { dict[DynamicStoreKeys.markerField] = .string(marker) }
                    fakes.store.seed(DynamicStoreKeys.serviceKey(id, proto), .dict(dict))
                }
            }

            func keys(of id: String) -> [String] { fakes.store.allKeys.filter { $0.contains("/\(id)/") } }
        }

        @Test func aDeadSessionsServiceIsRemoved() throws {
            let t = Setup()
            t.addService("OLD", marker: "BOOT-Z:900")
            let removed = try t.sweeper.sweep(activeServiceID: nil)
            #expect(removed.sorted() == ["State:/Network/Service/OLD/DNS", "State:/Network/Service/OLD/IPv4", "State:/Network/Service/OLD/IPv6"])
            #expect(t.keys(of: "OLD").isEmpty)
        }

        @Test func aServiceWhoseInterfaceIsGoneIsRemovedEvenIfTheSessionLives() throws {
            let t = Setup()
            t.fakes.processes.setAlive(901, true)
            t.addService("GONE", marker: "BOOT-Z:901", interface: "utun77")
            _ = try t.sweeper.sweep(activeServiceID: nil)
            #expect(t.keys(of: "GONE").isEmpty)
        }

        @Test func aLiveSessionWithItsInterfaceIsKept() throws {
            let t = Setup()
            t.fakes.processes.setAlive(901, true)
            t.addService("LIVE", marker: "BOOT-Z:901")
            let removed = try t.sweeper.sweep(activeServiceID: nil)
            #expect(removed.isEmpty)
            #expect(t.keys(of: "LIVE").count == 3)
        }

        @Test func thisHelpersActiveTunnelIsKept() throws {
            let t = Setup()
            t.addService("ACTIVE", marker: "BOOT-A:777")
            #expect(try t.sweeper.sweep(activeServiceID: "ACTIVE").isEmpty)
            #expect(t.keys(of: "ACTIVE").count == 3)
        }

        @Test func thisHelpersOwnLeftoverIsRemovedWhenNoTunnelRunsIt() throws {
            let t = Setup()
            t.addService("LEFT", marker: "BOOT-A:777")
            _ = try t.sweeper.sweep(activeServiceID: "SOMETHING-ELSE")
            #expect(t.keys(of: "LEFT").isEmpty)
        }

        @Test func aPidReusedByThisHelperFromAnEarlierBootIsStale() throws {
            let t = Setup()
            t.addService("REUSED", marker: "BOOT-OLD:777")
            _ = try t.sweeper.sweep(activeServiceID: nil)
            #expect(t.keys(of: "REUSED").isEmpty)
        }

        @Test func anUnreadableMarkerIsStale() throws {
            let t = Setup()
            for bad in ["", "nocolon", "x:notanumber", ":0", "x:-4"] {
                t.addService("BAD", marker: bad)
                _ = try t.sweeper.sweep(activeServiceID: nil)
                #expect(t.keys(of: "BAD").isEmpty, "\(bad)")
            }
        }

        @Test func keysWithoutTheGreedMarkerAreNeverTouched() throws {
            let t = Setup()
            // A real service whose interface this fake world does not know, and a pile of other state.
            t.addService("REAL-WIFI", marker: nil, interface: "en99")
            t.fakes.store.seedPrimaryService()
            t.fakes.store.seed("State:/Network/Service/REAL-WIFI/Proxies", .dict(["HTTPEnable": .int(0)]))
            t.fakes.store.seed("Setup:/Network/Service/REAL-WIFI", .dict(["UserDefinedName": .string("Wi-Fi")]))
            let before = t.fakes.store.allKeys
            #expect(try t.sweeper.sweep(activeServiceID: nil).isEmpty)
            #expect(t.fakes.store.allKeys == before)
        }

        @Test func aMixedGroupLosesOnlyItsMarkedKeys() throws {
            let t = Setup()
            t.addService("MIX", marker: "BOOT-Z:900", protocols: ["IPv4", "DNS"])
            t.fakes.store.seed("State:/Network/Service/MIX/IPv6", .dict(["InterfaceName": .string("utun3")]))
            _ = try t.sweeper.sweep(activeServiceID: nil)
            #expect(t.keys(of: "MIX") == ["State:/Network/Service/MIX/IPv6"])
        }

        @Test func staleStateIsSweptBeforeATunnelComesUpAndAtBootAndOnRestore() throws {
            let rig = Rig()
            rig.fakes.world.add("utun3")
            let seed = {
                rig.fakes.store.seed("State:/Network/Service/OLD/IPv4", .dict(["InterfaceName": .string("utun3"), "GreedSession": .string("BOOT-Z:900")]))
            }

            seed()
            #expect(rig.service.bootRecovery().didWork)
            #expect(rig.fakes.store.rawValue("State:/Network/Service/OLD/IPv4") == nil)

            seed()
            let s = try rig.session()
            let report = try #require(rig.send(s, .restore).result?.restore)
            #expect(report.staleStateRemoved == ["State:/Network/Service/OLD/IPv4"])

            seed()
            rig.log.clear()
            _ = try rig.tunnelUp(s)
            let ops = rig.log.entries
            let removal = try #require(ops.firstIndex(of: "store.remove State:/Network/Service/OLD/IPv4"))
            let utun = try #require(ops.firstIndex { $0.hasPrefix("utun.open") })
            #expect(removal < utun, "the sweep comes first")
        }

        @Test func markerParsing() {
            #expect(StaleStateSweeper.Marker("BOOT-A:777") == .init("BOOT-A:777"))
            #expect(StaleStateSweeper.Marker("a:b:12")?.bootID == "a:b")
            #expect(StaleStateSweeper.Marker("a:b:12")?.pid == 12)
            #expect(StaleStateSweeper.Marker("a") == nil)
        }
    }
}
