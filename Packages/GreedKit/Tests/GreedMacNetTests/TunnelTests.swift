import Foundation
import GreedHelperProtocol
import Testing

@testable import GreedMacNet

extension MacNetTests {
    @Suite struct TunnelTests {
        static let engine = "/Library/PrivilegedHelperTools/app.greed.greed-tun"

        @Test func upRunsTheContractSequenceInOrder() throws {
            let rig = Rig()
            let s = try rig.session()
            rig.log.clear()
            let response = try rig.tunnelUp(s)
            #expect(response.ok, "\(String(describing: response.error))")
            #expect(rig.log.entries == [
                "port.check pid=4242 port=47080",
                // 1. stale sweep, then the pre-start conflict check
                "store.keys",
                "cmd /usr/sbin/netstat -rn -f inet", "cmd /usr/sbin/netstat -rn -f inet6",
                // 2. utun, 3. addresses
                "utun.open utun9",
                "cmd /sbin/ifconfig utun9 inet 198.18.0.1 198.18.0.1 netmask 255.255.255.255 mtu 1500 up",
                "cmd /sbin/ifconfig utun9 inet6 fd67:7265:6564::1 prefixlen 128 alias",
                // 4. engine takes fd 3, config goes in, the helper's copy closes
                "engine.spawn \(Self.engine) fd3=utun9", "engine.writeConfig", "utun.close utun9",
                // 5. routes bound to the interface
                "cmd /sbin/route -q -n add -inet 0.0.0.0/1 -interface utun9",
                "cmd /sbin/route -q -n add -inet 128.0.0.0/1 -interface utun9",
                "cmd /sbin/route -q -n add -inet6 ::/1 -interface utun9",
                "cmd /sbin/route -q -n add -inet6 8000::/1 -interface utun9",
                "cmd /sbin/route -q -n add -inet -host 198.18.0.2 -interface utun9",
                // 6. readiness
                "dns.probe 198.18.0.2",
                // 7. the fabricated service
                "store.add State:/Network/Service/SVC-T1/IPv4", "store.add State:/Network/Service/SVC-T1/IPv6", "store.add State:/Network/Service/SVC-T1/DNS",
                // 8. flush
                "cmd /usr/bin/dscacheutil -flushcache", "cmd /usr/bin/killall -HUP mDNSResponder",
                // 9. verify (and the conflict report that goes with the answer)
                "store.get State:/Network/Global/IPv4", "cmd /usr/sbin/scutil --dns", "cmd /sbin/route -n get 1.1.1.1",
                "cmd /usr/sbin/netstat -rn -f inet", "cmd /usr/sbin/netstat -rn -f inet6", "cmd /usr/sbin/scutil --dns",
            ])
            let state = try #require(response.result?.state)
            #expect(state.mode == .tunnel)
            #expect(state.tunnelInterface == "utun9")
            #expect(state.verification?.ok == true)
        }

        /// Right after wake the store watch may not have fired, and the answer from tunnel.up is old. A status request
        /// looks again instead of repeating what it remembers.
        @Test func statusChecksTheLiveTunnelAgainInsteadOfRepeatingTheAnswerFromStart() throws {
            let rig = Rig()
            let s = try rig.session()
            #expect(try rig.tunnelUp(s).ok)
            #expect(rig.state(s)?.conflicts.isEmpty == true)
            #expect(rig.state(s)?.verification?.ok == true)
            // Somebody else's resolver takes over; nothing told the helper (no store event is fired here).
            rig.fakes.commands.setResponse(CommandPolicy.scutil, ["--dns"], CommandResult(stdout: """
                DNS configuration

                resolver #1
                  nameserver[0] : 100.100.100.100
                  if_index : 51 (utun29)
                  flags    : Request A records

                """))
            let state = try #require(rig.state(s))
            #expect(state.mode == .tunnel)
            #expect(state.verification?.ok == false)
            #expect(state.conflicts.contains { $0.kind == .foreignResolver })
        }

        @Test func downReversesIt() throws {
            let rig = Rig()
            let s = try rig.session()
            _ = try rig.tunnelUp(s)
            rig.log.clear()
            let response = rig.send(s, .tunnelDown)
            #expect(response.ok)
            #expect(rig.log.entries == [
                "store.remove State:/Network/Service/SVC-T1/DNS", "store.remove State:/Network/Service/SVC-T1/IPv6",
                "store.remove State:/Network/Service/SVC-T1/IPv4", "engine.terminate",
                "cmd /usr/bin/dscacheutil -flushcache", "cmd /usr/bin/killall -HUP mDNSResponder",
            ])
            #expect(rig.state(s)?.mode == .off)
            #expect(rig.fakes.store.allKeys == ["State:/Network/Global/IPv4"], "only the Mac's own primary service is left")
            #expect(rig.fakes.world.has("utun9") == false)
        }

        @Test func tunnelModeWritesNothingPersistent() throws {
            let rig = Rig()
            let s = try rig.session()
            _ = try rig.tunnelUp(s)
            _ = rig.send(s, .tunnelDown)
            let persistent = rig.log.entries.filter { $0.hasPrefix("prefs.") || $0.hasPrefix("journal.write") }
            #expect(persistent.isEmpty)
            #expect(rig.fakes.preferences.commitCount == 0)
            #expect(rig.log.entries.contains { $0.contains("networksetup") } == false)
        }

        @Test func theFabricatedServiceCarriesTheContractFieldsAndAMarker() throws {
            let rig = Rig()
            let s = try rig.session()
            _ = try rig.tunnelUp(s)
            let v4 = try #require(rig.fakes.store.rawValue("State:/Network/Service/SVC-T1/IPv4")?.dictValue)
            #expect(v4["Addresses"] == .array([.string("198.18.0.1")]))
            #expect(v4["InterfaceName"] == .string("utun9"))
            #expect(v4["Router"] == .string("198.18.0.1"))
            #expect(v4["OverridePrimary"] == .int(1))
            #expect(v4["GreedSession"] == .string("BOOT-A:777"))
            let v6 = try #require(rig.fakes.store.rawValue("State:/Network/Service/SVC-T1/IPv6")?.dictValue)
            #expect(v6["Addresses"] == .array([.string("fd67:7265:6564::1")]))
            #expect(v6["OverridePrimary"] == .int(1))
            #expect(v6["GreedSession"] == .string("BOOT-A:777"))
            let dns = try #require(rig.fakes.store.rawValue("State:/Network/Service/SVC-T1/DNS")?.dictValue)
            #expect(dns["ServerAddresses"] == .array([.string("198.18.0.2")]))
            #expect(dns["GreedSession"] == .string("BOOT-A:777"))
        }

        @Test func everyTunnelUpUsesAFreshServiceID() throws {
            let rig = Rig()
            let s = try rig.session()
            _ = try rig.tunnelUp(s)
            _ = rig.send(s, .tunnelDown)
            _ = try rig.tunnelUp(s)
            #expect(rig.fakes.store.allKeys.contains("State:/Network/Service/SVC-T2/IPv4"))
            #expect(rig.fakes.store.allKeys.contains { $0.contains("SVC-T1") } == false)
        }

        @Test func engineConfigIsTheTemplateWithTheOnePortSubstituted() throws {
            let rig = Rig()
            let s = try rig.session()
            _ = try rig.tunnelUp(s, port: 51234)
            let framed = try #require(rig.fakes.engine.last?.receivedConfig)
            let length = Int(framed[0]) << 24 | Int(framed[1]) << 16 | Int(framed[2]) << 8 | Int(framed[3])
            #expect(framed.count == 4 + length)
            let yaml = String(decoding: framed.dropFirst(4), as: UTF8.self)
            #expect(yaml == EngineConfig.render(socksPort: 51234))
            #expect(yaml.contains("port: 51234"))
            #expect(yaml.contains("network: 198.19.0.0"), "never hev's 100.64.0.0/10 default: Tailscale lives there")
            #expect(yaml.contains("udp: 'tcp'"))
            #expect(yaml.contains("address: 198.18.0.2"))
            #expect(!yaml.contains("100.64"))
        }

        @Test func engineConfigOnlyVariesInThePort() {
            let a = EngineConfig.render(socksPort: 47080)
            let b = EngineConfig.render(socksPort: 41234)
            #expect(a.replacingOccurrences(of: "47080", with: "X") == b.replacingOccurrences(of: "41234", with: "X"))
            #expect(a.contains("limit-nofile: 16384"))
            #expect(a.contains("log-file: stderr"))
            #expect(a.contains("mtu: 1500"))
        }

        // MARK: failure handling

        @Test func aRefusedAddTemporaryValueIsAnErrorAndUnwindsEverything() throws {
            let rig = Rig()
            let s = try rig.session()
            rig.fakes.store.failNextAdd()
            let response = try rig.tunnelUp(s)
            #expect(response.error?.code == .backendFailure)
            #expect(response.error?.message.contains("publish") == true)
            #expect(rig.state(s)?.mode == .off)
            #expect(rig.fakes.store.allKeys == ["State:/Network/Global/IPv4"])
            #expect(rig.log.entries.contains("engine.terminate"))
            #expect(rig.fakes.world.has("utun9") == false)
        }

        @Test func aKeyThatAlreadyExistsIsAnError() throws {
            let rig = Rig()
            let s = try rig.session()
            // A foreign key at the exact place we are about to add (no Greed marker, so the sweep must not take it).
            rig.fakes.store.seed("State:/Network/Service/SVC-T1/IPv4", .dict(["Addresses": .array([.string("10.0.0.2")])]))
            let response = try rig.tunnelUp(s)
            #expect(response.ok == false)
            #expect(rig.fakes.store.rawValue("State:/Network/Service/SVC-T1/IPv4") == .dict(["Addresses": .array([.string("10.0.0.2")])]))
            #expect(rig.state(s)?.mode == .off)
        }

        @Test func aLateAddFailureRemovesTheKeysAlreadyAdded() throws {
            let rig = Rig()
            let s = try rig.session()
            rig.fakes.store.seed("State:/Network/Service/SVC-T1/DNS", .dict([:]))
            _ = try rig.tunnelUp(s)
            #expect(rig.log.entries.contains("store.remove State:/Network/Service/SVC-T1/IPv6"))
            #expect(rig.log.entries.contains("store.remove State:/Network/Service/SVC-T1/IPv4"))
            #expect(rig.fakes.store.rawValue("State:/Network/Service/SVC-T1/IPv4") == nil)
        }

        @Test func aSpawnFailureClosesTheUtunAndStops() throws {
            let rig = Rig()
            let s = try rig.session()
            rig.fakes.engine.failNextSpawn()
            let response = try rig.tunnelUp(s)
            #expect(response.error?.code == .backendFailure)
            #expect(rig.log.entries.contains("utun.close utun9"))
            #expect(rig.log.entries.contains { $0.hasPrefix("cmd /sbin/route") } == false)
            #expect(rig.fakes.world.has("utun9") == false)
        }

        @Test func aUtunOpenFailureStopsBeforeAnyCommand() throws {
            let rig = Rig()
            let s = try rig.session()
            rig.fakes.utun.failNextOpen()
            #expect(try rig.tunnelUp(s).error?.code == .backendFailure)
            #expect(rig.log.entries.contains { $0.hasPrefix("cmd /sbin/ifconfig") } == false)
        }

        @Test func aFailedRouteTerminatesTheEngine() throws {
            let rig = Rig()
            let s = try rig.session()
            rig.fakes.commands.fail(CommandPolicy.route, ["-q", "-n", "add", "-inet6", "::/1", "-interface", "utun9"])
            let response = try rig.tunnelUp(s)
            #expect(response.error?.code == .backendFailure)
            #expect(rig.log.entries.contains("engine.terminate"))
            #expect(rig.fakes.store.allKeys == ["State:/Network/Global/IPv4"])
        }

        @Test func anEngineThatCannotTakeItsConfigFails() throws {
            let rig = Rig()
            let s = try rig.session()
            rig.fakes.engine.failConfigWrite()
            #expect(try rig.tunnelUp(s).error?.code == .backendFailure)
            #expect(rig.log.entries.contains("engine.terminate"))
        }

        @Test func aDeadEngineDNSIsAFailure() throws {
            let rig = Rig()
            let s = try rig.session()
            rig.fakes.dns.setAnswer(.failure(BackendError("no answer")))
            let response = try rig.tunnelUp(s)
            #expect(response.error?.message.contains("DNS readiness") == true)
            #expect(rig.log.entries.contains { $0.hasPrefix("store.add") } == false, "the system is never pointed at an engine that does not answer")
        }

        /// A freshly installed engine binary can miss the first try.
        @Test func theDNSReadinessStepTriesAgainWhenNothingAnswers() throws {
            let rig = Rig()
            let s = try rig.session()
            rig.fakes.dns.stayQuiet(for: 2)
            #expect(try rig.tunnelUp(s).ok)
            #expect(rig.log.entries.filter { $0.hasPrefix("dns.probe") }.count == 3)
            #expect(rig.log.entries.contains { $0.hasPrefix("store.add") })
        }

        @Test func theDNSReadinessStepGivesUpAfterThreeSilentTries() throws {
            let rig = Rig()
            let s = try rig.session()
            rig.fakes.dns.setAnswer(.failure(BackendError("no answer")))
            let response = try rig.tunnelUp(s)
            #expect(response.error?.code == .backendFailure)
            #expect(response.error?.message.contains("DNS readiness") == true)
            #expect(rig.log.entries.filter { $0.hasPrefix("dns.probe") }.count == 3)
            #expect(rig.log.entries.contains { $0.hasPrefix("store.add") } == false)
            #expect(rig.log.entries.contains("engine.terminate"))
        }

        @Test func aWrongDNSAnswerIsNotRetried() throws {
            let rig = Rig()
            let s = try rig.session()
            rig.fakes.dns.setAnswer(.success("93.184.216.34"))
            _ = try rig.tunnelUp(s)
            #expect(rig.log.entries.filter { $0.hasPrefix("dns.probe") }.count == 1)
        }

        @Test func anAnswerOutsideTheFakePoolIsAFailure() throws {
            let rig = Rig()
            let s = try rig.session()
            rig.fakes.dns.setAnswer(.success("93.184.216.34"))
            #expect(try rig.tunnelUp(s).error?.code == .backendFailure)
        }

        @Test func aTunnelThatDoesNotControlTheNetworkIsNotReportedAsWorking() throws {
            let rig = Rig()
            let s = try rig.session()
            // Resolver #1 stays somebody else's.
            rig.fakes.commands.setResponse(CommandPolicy.scutil, ["--dns"], CommandResult(stdout: """
                DNS configuration

                resolver #1
                  nameserver[0] : 100.100.100.100
                  if_index : 51 (utun29)
                  flags    : Request A records

                """))
            let response = try rig.tunnelUp(s)
            #expect(response.error?.code == .verifyFailed)
            #expect(response.error?.verification?.firstResolverIsGreed == false)
            #expect(response.error?.verification?.primaryServiceIsGreed == true)
            #expect(response.error?.conflicts?.first?.kind == .foreignResolver)
            #expect(rig.state(s)?.mode == .off, "everything was torn down")
            #expect(rig.log.entries.contains("engine.terminate"))
        }

        @Test func aRouteThatLeavesViaAnotherInterfaceFailsVerification() throws {
            let rig = Rig()
            let s = try rig.session()
            rig.fakes.commands.setResponse(CommandPolicy.route, ["-n", "get", "1.1.1.1"], CommandResult(stdout: "   route to: 1.1.1.1\n  interface: en0\n"))
            let response = try rig.tunnelUp(s)
            #expect(response.error?.code == .verifyFailed)
            #expect(response.error?.verification?.publicRouteUsesTunnel == false)
        }

        @Test func verificationRetriesBecauseConfigdIsAsynchronous() throws {
            let rig = Rig()
            // The primary-service key shows up late.
            rig.fakes.store.seed(DynamicStoreKeys.globalIPv4, .dict(["PrimaryService": .string("SVC-WIFI")]))
            let late = Guarded<Int>(0)
            let counting = CountingStore(base: rig.fakes.store, switchAfter: 3, counter: late)
            var backends = rig.fakes.backends
            backends.store = counting
            let controller = TunnelController(
                backends: backends, identity: HelperIdentity(bootID: "B", pid: 1, makeServiceID: { "SVC-T1" }), enginePath: Self.engine, log: { _ in })
            let info = try controller.up(socksPort: 47080) { _ in }
            #expect(info.verification.ok)
            #expect(late.with { $0 } >= 3)
            #expect(rig.fakes.clock.now() > 0, "it waited between attempts")
        }

        // MARK: conflicts

        static let tailscaleDefault = """
            Routing tables

            Internet:
            Destination        Gateway            Flags               Netif Expire
            default            link#51            UCSg               utun29
            default            10.0.0.1           UGScIg                en0

            """

        @Test func aForeignUnscopedDefaultRouteRefusesTunnelUpAndNamesTailscale() throws {
            let rig = Rig()
            let s = try rig.session()
            rig.fakes.commands.setResponse(CommandPolicy.netstat, ["-rn", "-f", "inet"], CommandResult(stdout: Self.tailscaleDefault))
            rig.fakes.commands.setResponse(CommandPolicy.ifconfig, ["utun29"], CommandResult(stdout: "utun29: flags=8051<UP>\n\tinet 100.64.0.7 --> 100.64.0.7 netmask 0xffffffff\n"))
            rig.log.clear()
            let response = try rig.tunnelUp(s)
            #expect(response.error?.code == .conflict)
            let conflict = try #require(response.error?.conflicts?.first)
            #expect(conflict.kind == .foreignDefaultRoute)
            #expect(conflict.interface == "utun29")
            #expect(conflict.culprit == "Tailscale")
            #expect(rig.log.mutations.contains { $0.hasPrefix("utun.open") } == false, "nothing was started")
        }

        @Test func scopedDefaultRoutesAreNotConflicts() {
            let rows = NetParsers.parseNetstat(Self.tailscaleDefault)
            #expect(rows.filter(\.isUnscopedDefault).map(\.interface) == ["utun29"])
        }

        @Test func aVPNWithoutTailscaleAddressesIsNamedFromItsService() throws {
            let rig = Rig()
            let s = try rig.session()
            rig.fakes.commands.setResponse(CommandPolicy.netstat, ["-rn", "-f", "inet"], CommandResult(stdout: """
                Internet:
                Destination Gateway Flags Netif Expire
                default link#9 UCSg utun4

                """))
            rig.fakes.store.seed("State:/Network/Service/CORP/IPv4", .dict(["InterfaceName": .string("utun4")]))
            rig.fakes.store.seed("Setup:/Network/Service/CORP", .dict(["UserDefinedName": .string("Corp VPN")]))
            let response = try rig.tunnelUp(s)
            #expect(response.error?.conflicts?.first?.culprit == "Corp VPN")
        }

        @Test func anUnnamedForeignUtunStillRefuses() throws {
            let rig = Rig()
            let s = try rig.session()
            rig.fakes.commands.setResponse(CommandPolicy.netstat, ["-rn", "-f", "inet6"], CommandResult(stdout: "Internet6:\nDestination Gateway Flags Netif Expire\ndefault fd00:: UGcg utun7\n"))
            let conflict = try #require(try rig.tunnelUp(s).error?.conflicts?.first)
            #expect(conflict.interface == "utun7")
            #expect(conflict.culprit == nil)
        }

        @Test func networkChangesReevaluateConflictsWhileUp() throws {
            let rig = Rig()
            let s = try rig.session()
            try rig.service.startWatching()
            _ = try rig.tunnelUp(s)
            #expect(rig.state(s)?.conflicts.isEmpty == true)

            rig.fakes.commands.setResponse(CommandPolicy.scutil, ["--dns"], CommandResult(stdout: """
                resolver #1
                  nameserver[0] : 100.100.100.100
                  if_index : 51 (utun29)
                  flags    : Request A records

                """))
            rig.fakes.store.fireChange()
            let conflict = try #require(rig.state(s)?.conflicts.first)
            #expect(conflict.kind == .foreignResolver)
            #expect(conflict.interface == "utun29")
        }

        @Test func networkChangesAreIgnoredWhenNoTunnelIsUp() throws {
            let rig = Rig()
            try rig.service.startWatching()
            rig.log.clear()
            rig.fakes.store.fireChange()
            #expect(rig.log.entries.isEmpty)
        }

        @Test func parsesTheDefaultResolverNotASupplementalOne() {
            let text = """
                DNS configuration

                resolver #1
                  search domain[0] : example.ts.net
                  nameserver[0] : 100.100.100.100
                  if_index : 51 (utun29)
                  flags    : Supplemental, Request A records

                resolver #2
                  nameserver[0] : 198.18.0.2
                  if_index : 52 (utun9)
                  flags    : Request A records

                resolver #3
                  domain   : local
                  options  : mdns

                DNS configuration (for scoped queries)

                resolver #1
                  nameserver[0] : 1.1.1.1
                """
            let resolvers = NetParsers.parseDNSResolvers(text)
            #expect(resolvers.count == 3, "stops at the scoped section")
            #expect(resolvers.first(where: \.isDefault)?.nameservers == ["198.18.0.2"])
            #expect(resolvers[0].interface == "utun29")
            #expect(resolvers[2].isDefault == false)
        }

        @Test func parsesRouteGet() {
            #expect(NetParsers.parseRouteGetInterface("   route to: 1.1.1.1\ndestination: default\n  interface: utun29\n") == "utun29")
            #expect(NetParsers.parseRouteGetInterface("nothing") == nil)
        }
    }
}

/// Wraps a store and hides the primary-service override until `switchAfter` reads of the global key.
final class CountingStore: DynamicStoring, @unchecked Sendable {
    let base: FakeDynamicStore
    let switchAfter: Int
    let counter: Guarded<Int>

    init(base: FakeDynamicStore, switchAfter: Int, counter: Guarded<Int>) {
        self.base = base
        self.switchAfter = switchAfter
        self.counter = counter
    }

    func keys(matching pattern: String) throws -> [String] { try base.keys(matching: pattern) }
    func addTemporary(key: String, value: PlistValue) throws { try base.addTemporary(key: key, value: value) }
    func remove(key: String) throws { try base.remove(key: key) }
    func watch(keys: [String], handler: @escaping @Sendable () -> Void) throws { try base.watch(keys: keys, handler: handler) }

    func value(forKey key: String) throws -> PlistValue? {
        if key == DynamicStoreKeys.globalIPv4 {
            let n = counter.with { $0 += 1; return $0 }
            if n < switchAfter { return .dict(["PrimaryService": .string("SVC-WIFI")]) }
        }
        return try base.value(forKey: key)
    }
}
