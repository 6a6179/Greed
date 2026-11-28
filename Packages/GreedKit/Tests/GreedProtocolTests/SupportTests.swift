import Foundation
import GreedProtocol
import GreedSupport
import Synchronization
import Testing

private func temporaryDirectory() -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("greed-tests-\(UUID().uuidString)", isDirectory: true)
    return url
}

private func lines(of data: Data) -> [String] {
    String(decoding: data, as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
}

@Suite("LogStore")
struct LogStoreTests {
    @Test func writesOneJSONObjectPerLine() throws {
        let dir = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let fixed = Date(timeIntervalSince1970: 1_800_000_000.125)
        let store = LogStore(directory: dir, now: { fixed })
        store.info("proxy", "session closed", fields: ["bytes": "42", "class": "global"])
        store.warning("keepalive", "audio interrupted")
        let out = lines(of: store.exportJSONL())
        #expect(out.count == 2)
        let first = try JSONDecoder().decode(LogEntry.self, from: Data(out[0].utf8))
        #expect(first.seq == 1 && first.level == .info && first.category == "proxy")
        #expect(first.message == "session closed" && first.fields == ["bytes": "42", "class": "global"])
        #expect(first.time == "2027-01-15T08:00:00.125Z")
        let object = try JSONSerialization.jsonObject(with: Data(out[1].utf8)) as! [String: Any]
        #expect(Set(object.keys) == ["seq", "t", "lvl", "cat", "msg", "f"])
    }

    @Test func minimumLevelFiltersDebug() {
        let dir = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = LogStore(directory: dir)
        store.debug("x", "dropped")
        store.error("x", "kept")
        #expect(store.recent().map(\.message) == ["kept"])
        let verbose = LogStore(directory: temporaryDirectory(), configuration: .init(minimumLevel: .debug))
        defer { try? FileManager.default.removeItem(at: verbose.directory) }
        verbose.debug("x", "shown")
        #expect(verbose.recent().count == 1)
    }

    @Test func recentPagesBySequence() {
        let dir = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = LogStore(directory: dir, configuration: .init(ringCapacity: 5))
        for i in 1...8 { store.info("c", "m\(i)") }
        #expect(store.recent().map(\.message) == ["m4", "m5", "m6", "m7", "m8"], "ring keeps the newest")
        #expect(store.recent(afterSequence: 6).map(\.message) == ["m7", "m8"])
        #expect(store.recent(afterSequence: 8).isEmpty)
        #expect(store.recent(limit: 2).map(\.message) == ["m7", "m8"])
        #expect(lines(of: store.exportJSONL()).count == 8, "the file keeps what the ring dropped")
    }

    @Test func rotationKeepsDiskUseUnderTheCap() throws {
        let dir = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let config = LogStore.Configuration(maxFileBytes: 600, maxFiles: 3)
        let store = LogStore(directory: dir, configuration: config)
        for i in 0..<200 { store.info("rotation", "entry number \(i) with some padding to take space") }

        let names = try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted()
        #expect(names == ["greed.1.log", "greed.2.log", "greed.log"])
        var total = 0
        for url in store.fileURLs {
            let size = try FileManager.default.attributesOfItem(atPath: url.path)[.size] as! Int
            #expect(size <= config.maxFileBytes, "\(url.lastPathComponent) is \(size) bytes")
            total += size
        }
        #expect(total <= config.maxFileBytes * config.maxFiles)

        let exported = lines(of: store.exportJSONL())
        #expect(!exported.isEmpty && exported.count < 200)
        let seqs = try exported.map { try JSONDecoder().decode(LogEntry.self, from: Data($0.utf8)).seq }
        #expect(seqs == seqs.sorted(), "oldest first")
        #expect(seqs.last == 200, "the newest entry survives rotation")
        #expect(seqs == Array(seqs.first!...200), "no gaps inside the retained window")
    }

    @Test func singleFileConfigurationTruncatesInPlace() throws {
        let dir = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = LogStore(directory: dir, configuration: .init(maxFileBytes: 400, maxFiles: 1))
        for i in 0..<50 { store.info("c", "entry \(i) padding padding padding") }
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path) == ["greed.log"])
        #expect(store.exportJSONL().count <= 400)
    }

    @Test func concurrentWritersDoNotLoseOrCorruptLines() throws {
        let dir = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = LogStore(directory: dir, configuration: .init(maxFileBytes: 4 << 20, ringCapacity: 10_000))
        DispatchQueue.concurrentPerform(iterations: 8) { worker in
            for i in 0..<250 { store.info("w\(worker)", "message \(i)", fields: ["worker": "\(worker)"]) }
        }
        let out = lines(of: store.exportJSONL())
        #expect(out.count == 2000)
        let seqs = try out.map { try JSONDecoder().decode(LogEntry.self, from: Data($0.utf8)).seq }
        #expect(Set(seqs).count == 2000)
        #expect(seqs == seqs.sorted(), "file order follows sequence order")
        #expect(store.writeFailureCount == 0)
    }

    @Test func secretsAreScrubbedFromMessagesAndFields() {
        let dir = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let secret = "k3y-" + UUID().uuidString
        let store = LogStore(directory: dir, redaction: RedactionPolicy(secrets: [secret]))
        store.info("test", "value is \(secret)", fields: ["t": secret, "ok": "yes"])
        let text = String(decoding: store.exportJSONL(), as: UTF8.self)
        #expect(!text.contains(secret))
        #expect(text.contains("[redacted]"))
        #expect(store.recent()[0].fields == ["t": "[redacted]", "ok": "yes"])
    }

    @Test func redactionPolicyNeverRevealsHostsOrAddressesByDefault() {
        let policy = RedactionPolicy.default
        #expect(policy.hostLabel("secret.example.com") == "host")
        #expect(policy.addressLabel(IPAddress(string: "93.184.216.34")!) == "addr:global")
        #expect(policy.addressLabel(IPAddress(string: "10.0.0.7")!) == "addr:privateUse")
        #expect(policy.targetLabel(Target(host: .domain("secret.example.com"), port: 443)) == "host")
        #expect(policy.targetLabel(Target(host: .ip(IPAddress(string: "::1")!), port: 443)) == "addr:loopback")

        let salted = RedactionPolicy(hostnames: .saltedHash(salt: [1, 2, 3, 4]))
        let label = salted.hostLabel("secret.example.com")
        #expect(label.hasPrefix("h:") && label.count == 14)
        #expect(!label.contains("secret"))
        #expect(label == salted.hostLabel("SECRET.example.com"), "case-insensitive and stable")
        #expect(label != RedactionPolicy(hostnames: .saltedHash(salt: [9])).hostLabel("secret.example.com"), "salt matters")
        #expect(label != salted.hostLabel("other.example.com"))
    }

    @Test func redactionCanBeChangedAtRuntime() {
        let dir = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = LogStore(directory: dir)
        store.redaction = RedactionPolicy(secrets: ["hunter2"])
        store.info("c", "password hunter2")
        #expect(store.recent()[0].message == "password [redacted]")
        #expect(store.redaction.secrets == ["hunter2"])
    }

    @Test func removeAllWipesFilesAndTailThenKeepsLogging() {
        let dir = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = LogStore(directory: dir, configuration: .init(maxFileBytes: 300, maxFiles: 3))
        for i in 0..<30 { store.info("c", "line \(i) padding padding") }
        store.removeAll()
        #expect(store.recent().isEmpty)
        #expect(store.exportJSONL().isEmpty)
        #expect(store.fileURLs.count == 1)
        store.info("c", "after wipe")
        #expect(lines(of: store.exportJSONL()).count == 1)
    }

    @Test func reopeningAppendsToTheExistingFile() {
        let dir = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let a = LogStore(directory: dir)
        a.info("c", "first run")
        let b = LogStore(directory: dir)
        b.info("c", "second run")
        #expect(lines(of: b.exportJSONL()).count == 2)
    }

    @Test func levelsOrder() {
        #expect(LogLevel.debug < .info && LogLevel.info < .warning && LogLevel.warning < .error)
    }
}

@Suite("Interface inventory")
struct InterfaceInventoryTests {
    @Test func loopbackIsFoundWithItsAddressesAndType() throws {
        let all = InterfaceInventory.snapshot()
        let lo = try #require(all.first { $0.flags.contains(.loopback) })
        #expect(lo.functionalType == .loopback)
        #expect(lo.isUp)
        #expect(lo.index > 0)
        #expect(lo.addresses.contains { $0.address == .v4(IPv4Address(127, 0, 0, 1)) && $0.prefixLength == 8 })
        #expect(all.map(\.name) == all.map(\.name).sorted())
        #expect(Set(all.map(\.name)).count == all.count, "one entry per interface")
    }

    @Test func linkLocalScopeIdsAreStripped() {
        for iface in InterfaceInventory.snapshot() {
            for a in iface.addresses {
                if case .v6(let v6) = a.address, v6.bytes[0] == 0xfe, (v6.bytes[1] & 0xc0) == 0x80 {
                    #expect(v6.bytes[2] == 0 && v6.bytes[3] == 0, "\(iface.name) \(v6)")
                }
            }
        }
    }

    @Test func functionalTypeOfUnknownNames() {
        #expect(InterfaceFunctionalType.query(interfaceNamed: "no-such-if0") == .unknown)
        #expect(InterfaceFunctionalType.query(interfaceNamed: "") == .unknown)
        #expect(InterfaceFunctionalType.query(interfaceNamed: String(repeating: "x", count: 64)) == .unknown)
    }

    @Test func surveyEntries() {
        let iface = NetworkInterface(
            name: "pdp_ip0", index: 6, flags: [.up, .running], functionalType: .cellular,
            addresses: [InterfaceAddress(address: .v6(IPv6Address(string: "2600:1::5")!), prefixLength: 64), InterfaceAddress(address: .v4(IPv4Address(10, 1, 2, 3)))]
        )
        #expect(iface.surveyEntry == InterfaceSurveyEntry(name: "pdp_ip0", index: 6, functionalType: "cellular", flags: ["up", "running"], addresses: ["2600:1::5/64", "10.1.2.3"]))
        let survey = InterfaceInventory.survey([iface])
        #expect(survey.interfaces.count == 1 && !survey.hotspotActive)
    }

    @Test func hotspotHeuristic() {
        func bridge(_ name: String, up: Bool, _ ip: IPv4Address?) -> NetworkInterface {
            NetworkInterface(name: name, index: 20, flags: up ? [.up] : [], functionalType: .other, addresses: ip.map { [InterfaceAddress(address: .v4($0))] } ?? [])
        }
        #expect(InterfaceInventory.isHotspotActive([bridge("bridge100", up: true, IPv4Address(172, 20, 10, 1))]))
        #expect(!InterfaceInventory.isHotspotActive([bridge("bridge100", up: false, IPv4Address(172, 20, 10, 1))]))
        #expect(!InterfaceInventory.isHotspotActive([bridge("bridge100", up: true, nil)]))
        #expect(!InterfaceInventory.isHotspotActive([bridge("bridge100", up: true, IPv4Address(169, 254, 1, 1))]))
        #expect(!InterfaceInventory.isHotspotActive([bridge("en0", up: true, IPv4Address(172, 20, 10, 1))]))
        #expect(!InterfaceInventory.isHotspotActive([]))
    }

    @Test func flagNames() {
        #expect(InterfaceFlags([.up, .multicast, .loopback]).names == ["up", "loopback", "multicast"])
    }
}

@Suite("ByteRateMeter")
struct ByteRateMeterTests {
    @Test func steadyRate() {
        var m = ByteRateMeter(window: 5)
        for t in 0..<20 { m.record(1000, at: Double(t)) }
        #expect(m.bytesPerSecond(at: 19) == 1000)
        #expect(m.totalBytes == 20_000)
    }

    @Test func youngMeterDoesNotUnderReport() {
        var m = ByteRateMeter(window: 10)
        m.record(5000, at: 100)
        #expect(m.bytesPerSecond(at: 100) == 5000)
        m.record(5000, at: 102)
        #expect(m.bytesPerSecond(at: 102) == 5000)
    }

    @Test func rateDecaysToZeroWhenIdle() {
        var m = ByteRateMeter(window: 5)
        m.record(10_000, at: 0)
        m.record(10_000, at: 1)
        #expect(m.bytesPerSecond(at: 2) > 0)
        #expect(m.bytesPerSecond(at: 30) == 0)
        #expect(m.totalBytes == 20_000, "the total never decays")
    }

    @Test func emptyMeter() {
        var m = ByteRateMeter()
        #expect(m.bytesPerSecond(at: 5) == 0)
    }

    @Test func burstThenSlide() {
        var m = ByteRateMeter(window: 4)
        m.record(4000, at: 10)
        #expect(m.bytesPerSecond(at: 13) > 0)
        #expect(m.bytesPerSecond(at: 14.5) == 0)
    }
}
