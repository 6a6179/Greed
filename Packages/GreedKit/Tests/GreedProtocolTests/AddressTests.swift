import Foundation
import GreedProtocol
import Testing

@Suite("IP address parsing")
struct IPAddressParsingTests {
    @Test(arguments: [
        ("0.0.0.0", true), ("255.255.255.255", true), ("1.2.3.4", true), ("1.2.3", false), ("1.2.3.4.5", false),
        ("256.1.1.1", false), ("01.2.3.4", false), ("1.2.3.04", false), ("1..3.4", false), (" 1.2.3.4", false),
        ("1.2.3.4 ", false), ("0x7f.0.0.1", false), ("2130706433", false), ("-1.2.3.4", false), ("1.2.3.+4", false),
        ("1.2.3.", false), ("", false), ("1.2.3.4444", false),
    ])
    func ipv4Strictness(text: String, valid: Bool) {
        #expect((IPv4Address(string: text) != nil) == valid, "\(text)")
    }

    @Test(arguments: [
        ("::", "::"), ("::1", "::1"), ("1::", "1::"), ("2001:db8::1", "2001:db8::1"), ("2001:DB8:0:0:0:0:0:1", "2001:db8::1"),
        ("::ffff:1.2.3.4", "::ffff:102:304"), ("64:ff9b::192.0.2.33", "64:ff9b::c000:221"),
        ("1:2:3:4:5:6:7:8", "1:2:3:4:5:6:7:8"), ("1:0:0:2:0:0:0:3", "1:0:0:2::3"), ("fe80::1%en0", "fe80::1"),
        ("1:2:3:4:5:6:1.2.3.4", "1:2:3:4:5:6:102:304"), ("0:0:0:0:0:0:0:0", "::"),
    ])
    func ipv6Valid(text: String, canonical: String) {
        let parsed = IPv6Address(string: text, allowZone: true)
        #expect(parsed?.description == canonical, "\(text)")
    }

    @Test(arguments: [
        "", ":", ":::", "1::2::3", "1:2:3:4:5:6:7", "1:2:3:4:5:6:7:8:9", "12345::", "g::1", "::1.2.3", "1.2.3.4::",
        "::1.2.3.4:5", "[::1]", "::1%", "1:2:3:4:5:6:7::8", ":1:2:3:4:5:6:7", "1:2:3:4:5:6:7:", "::ffff:01.2.3.4", " ::1",
    ])
    func ipv6Invalid(text: String) {
        #expect(IPv6Address(string: text) == nil, "\(text.debugDescription)")
    }

    @Test func zoneRequiresOptIn() {
        #expect(IPv6Address(string: "fe80::1%en0") == nil)
        #expect(IPv6Address(string: "fe80::1%en0", allowZone: true) != nil)
    }

    @Test func v4MappedCompressionBoundary() {
        // "::" standing for exactly one zero group is legal to parse.
        #expect(IPv6Address(string: "1:2:3:4:5:6:7::")?.bytes == hex("0001 0002 0003 0004 0005 0006 0007 0000"))
        #expect(IPv6Address(string: "::2:3:4:5:6:7:8")?.bytes == hex("0000 0002 0003 0004 0005 0006 0007 0008"))
    }
}

@Suite("Target parsing")
struct TargetParsingTests {
    @Test func literalsDomainsAndRejects() {
        #expect(Target.parseHost("1.2.3.4") == .success(.ip(.v4(IPv4Address(1, 2, 3, 4)))))
        #expect(Target.parseHost("::1") == .success(.ip(.v6(.loopback))))
        #expect(Target.parseHost("example.com") == .success(.domain("example.com")))
        #expect(Target.parseHost("example.com.") == .success(.domain("example.com.")))
        #expect(Target.parseHost("xn--bcher-kva.example") == .success(.domain("xn--bcher-kva.example")))
        #expect(Target.parseHost("_dmarc.example.com") == .success(.domain("_dmarc.example.com")))
        #expect(Target.parseHost("") == .failure(.emptyHost))
        for bad in ["a..b", ".a", "a b", "a/b", "a@b", "a%41", "a?b", "a#b", "*.example.com", "exa\u{7}mple.com", "[::1]", "::g", "a:b",
                    String(repeating: "a", count: 64) + ".com", String(repeating: "a.", count: 130) + "com", "."] {
            #expect(Target.parseHost(bad) == .failure(.invalidHost), "\(bad.debugDescription)")
        }
        for numeric in ["2130706433", "0x7f.1", "0X7F.0.0.1", "1.2.3", "10.1", "010.0.0.1", "300.1.1.1", "example.123"] {
            #expect(Target.parseHost(numeric) == .failure(.ambiguousNumericHost), "\(numeric)")
        }
        #expect(Target.parseHost("1e3.example") == .success(.domain("1e3.example")))
    }

    @Test func authorityForms() {
        #expect(Target.parseAuthority("example.com:443", defaultPort: nil) == .success(target("example.com", 443)))
        #expect(Target.parseAuthority("example.com", defaultPort: 80) == .success(target("example.com", 80)))
        #expect(Target.parseAuthority("example.com", defaultPort: nil) == .failure(.invalidPort))
        #expect(Target.parseAuthority("[::1]:8080", defaultPort: nil) == .success(target("::1", 8080)))
        #expect(Target.parseAuthority("[::1]", defaultPort: 80) == .success(target("::1", 80)))
        #expect(Target.parseAuthority("[::1]x", defaultPort: 80) == .failure(.invalidHost))
        #expect(Target.parseAuthority("::1:80", defaultPort: 80) == .failure(.invalidHost))
        #expect(Target.parseAuthority("example.com:65535", defaultPort: nil) == .success(target("example.com", 65535)))
        #expect(Target.parseAuthority("example.com:65536", defaultPort: nil) == .failure(.invalidPort))
        #expect(Target.parseAuthority("example.com:00080", defaultPort: nil) == .success(target("example.com", 80)))
    }

    @Test func description() {
        #expect(target("2001:db8::1", 443).description == "[2001:db8::1]:443")
        #expect(target("example.com", 80).description == "example.com:80")
    }
}

@Suite("Address classification")
struct AddressClassTests {
    static let table: [(String, AddressClass)] = [
        // IPv4
        ("0.0.0.0", .thisNetwork), ("0.1.2.3", .thisNetwork), ("0.255.255.255", .thisNetwork),
        ("127.0.0.1", .loopback), ("127.255.255.254", .loopback),
        ("10.0.0.1", .privateUse), ("10.255.255.255", .privateUse),
        ("172.15.255.255", .global), ("172.16.0.0", .privateUse), ("172.31.255.255", .privateUse), ("172.32.0.0", .global),
        ("192.168.0.1", .privateUse), ("192.167.255.255", .global), ("192.169.0.0", .global),
        ("169.254.1.1", .linkLocal), ("169.253.255.255", .global), ("169.255.0.0", .global),
        ("100.63.255.255", .global), ("100.64.0.0", .sharedAddressSpace), ("100.127.255.255", .sharedAddressSpace), ("100.128.0.0", .global),
        ("198.17.255.255", .global), ("198.18.0.0", .benchmarking), ("198.19.255.255", .benchmarking), ("198.20.0.0", .global),
        ("192.0.0.1", .protocolAssignment), ("192.0.0.170", .protocolAssignment), ("192.0.1.1", .global),
        ("192.0.2.1", .documentation), ("198.51.100.7", .documentation), ("203.0.113.9", .documentation),
        ("224.0.0.1", .multicast), ("239.255.255.255", .multicast),
        ("240.0.0.1", .reserved), ("255.255.255.254", .reserved), ("255.255.255.255", .broadcast),
        ("8.8.8.8", .global), ("1.1.1.1", .global), ("93.184.216.34", .global), ("223.255.255.255", .global),
        // IPv6
        ("::", .thisNetwork), ("::1", .loopback), ("::2", .reserved),
        ("fe80::1", .linkLocal), ("febf::1", .linkLocal), ("fec0::1", .reserved),
        ("fc00::1", .uniqueLocal), ("fd12:3456::1", .uniqueLocal), ("fe00::1", .reserved),
        ("ff02::1", .multicast), ("ff00::", .multicast),
        ("2001:db8::1", .documentation), ("2606:4700::1111", .global), ("2a00:1450::1", .global), ("3fff::1", .global),
        ("4000::1", .reserved), ("1000::1", .reserved), ("100::1", .reserved),
        // IPv4-mapped and well-known NAT64 take the embedded class
        ("::ffff:127.0.0.1", .loopback), ("::ffff:10.0.0.1", .privateUse), ("::ffff:192.168.1.1", .privateUse),
        ("::ffff:169.254.1.1", .linkLocal), ("::ffff:100.64.0.1", .sharedAddressSpace), ("::ffff:198.18.0.1", .benchmarking),
        ("::ffff:0.0.0.0", .thisNetwork), ("::ffff:224.0.0.1", .multicast), ("::ffff:8.8.8.8", .global),
        ("64:ff9b::7f00:1", .loopback), ("64:ff9b::a00:1", .privateUse), ("64:ff9b::808:808", .global),
        // 6to4 points at an embedded IPv4 address
        ("2002:7f00:1::1", .loopback), ("2002:a00:1::1", .privateUse), ("2002:808:808::1", .global),
    ]

    @Test(arguments: table)
    func classification(text: String, expected: AddressClass) {
        let ip = IPAddress(string: text)!
        #expect(AddressClass.classify(ip) == expected, "\(text)")
    }

    @Test func learnedNAT64PrefixIsSeenThrough() {
        let prefix = NAT64Prefix(IPv6Address(string: "2600:1234:5678:9abc::")!, length: 96)!
        let private10 = IPAddress.v6(prefix.synthesize(IPv4Address(10, 0, 0, 1)))
        #expect(AddressClass.classify(private10) == .global)
        #expect(AddressClass.classify(private10, nat64Prefixes: [prefix]) == .privateUse)
        let public8 = IPAddress.v6(prefix.synthesize(IPv4Address(8, 8, 8, 8)))
        #expect(AddressClass.classify(public8, nat64Prefixes: [prefix]) == .global)
    }

    @Test func refusedClassesMatchTheContract() {
        let refused: Set<AddressClass> = [
            .thisNetwork, .loopback, .privateUse, .linkLocal, .sharedAddressSpace, .benchmarking,
            .protocolAssignment, .multicast, .reserved, .broadcast, .uniqueLocal,
        ]
        for cls in AddressClass.allCases {
            #expect(cls.isRefusedAsTarget == refused.contains(cls), "\(cls)")
        }
    }
}

@Suite("Target guard")
struct TargetGuardTests {
    let guardOn = TargetGuard()

    @Test(arguments: [
        "127.0.0.1", "10.1.1.1", "172.16.5.5", "192.168.1.1", "169.254.169.254", "100.64.0.1", "198.18.0.5", "198.19.1.1",
        "0.0.0.0", "224.0.0.251", "240.0.0.1", "255.255.255.255", "::1", "fe80::1", "fd00::1", "ff02::fb", "::ffff:10.0.0.1",
        "64:ff9b::a00:1", "::", "192.0.0.8", "100::1",
    ])
    func refusesLiterals(text: String) {
        let t = Target(host: .ip(IPAddress(string: text)!), port: 80)
        #expect(!guardOn.evaluate(t).isAllowed, "\(text)")
    }

    @Test(arguments: ["8.8.8.8", "93.184.216.34", "2606:4700::1111", "::ffff:8.8.8.8", "64:ff9b::808:808", "192.0.2.1", "2001:db8::1"])
    func allowsGlobalLiterals(text: String) {
        #expect(guardOn.evaluate(Target(host: .ip(IPAddress(string: text)!), port: 443)).isAllowed, "\(text)")
    }

    @Test func refusesLocalNames() {
        for name in ["localhost", "LOCALHOST", "foo.localhost", "printer.local", "Printer.LOCAL.", "localhost."] {
            #expect(guardOn.evaluate(Target(host: .domain(name), port: 80)) == .deny(.localName), "\(name)")
        }
        for name in ["example.com", "localhost.example.com", "mylocal", "notlocalhost"] {
            #expect(guardOn.evaluate(Target(host: .domain(name), port: 80)).isAllowed, "\(name)")
        }
    }

    @Test func denialCarriesTheClass() {
        #expect(guardOn.evaluate(address: IPAddress(string: "::ffff:10.0.0.1")!) == .deny(.addressClass(.privateUse)))
        #expect(guardOn.evaluate(address: IPAddress(string: "198.19.4.4")!) == .deny(.addressClass(.benchmarking)))
    }

    @Test func disabledGuardAllowsEverything() {
        let off = TargetGuard(enabled: false)
        #expect(off.evaluate(Target(host: .ip(IPAddress(string: "127.0.0.1")!), port: 80)).isAllowed)
        #expect(off.evaluate(Target(host: .domain("localhost"), port: 80)).isAllowed)
    }

    @Test func resolvedEndpointCheckSeesLearnedPrefix() {
        let prefix = NAT64Prefix(IPv6Address(string: "2600:1234:5678::")!, length: 48)!
        let synthesized = IPAddress.v6(prefix.synthesize(IPv4Address(192, 168, 1, 1)))
        #expect(TargetGuard().evaluate(address: synthesized).isAllowed)
        #expect(TargetGuard(nat64Prefixes: [prefix]).evaluate(address: synthesized) == .deny(.addressClass(.privateUse)))
    }
}

@Suite("Peer admission")
struct PeerAdmissionTests {
    static let table: [(String, PeerClass)] = [
        ("127.0.0.1", .loopback), ("127.9.9.9", .loopback), ("::1", .loopback), ("::ffff:127.0.0.1", .loopback),
        ("10.0.0.2", .lan), ("172.20.10.2", .lan), ("192.168.1.5", .lan), ("169.254.7.7", .lan), ("fe80::abcd", .lan),
        ("fd00::5", .lan), ("::ffff:192.168.1.5", .lan), ("192.0.0.2", .lan), ("192.0.0.7", .lan),
        ("192.0.0.8", .other), ("192.0.0.170", .other),
        ("8.8.8.8", .other), ("2606:4700::1", .other), ("100.64.0.9", .other), ("0.0.0.0", .other), ("::", .other),
        ("224.0.0.1", .other), ("198.18.0.1", .other), ("::ffff:8.8.8.8", .other),
        ("64:ff9b::7f00:1", .other), ("64:ff9b::a00:1", .other),
    ]

    @Test(arguments: table)
    func peerClass(text: String, expected: PeerClass) {
        #expect(PeerAdmission.classify(IPAddress(string: text)!) == expected, "\(text)")
    }

    @Test func decisionMatrix() {
        func decide(_ peer: String, _ lan: LanAccess, loopbackIface: Bool? = nil, joinedWifi: Bool? = nil) -> AdmissionDecision {
            PeerAdmission.decide(peer: IPAddress(string: peer)!, lanAccess: lan, arrivedOnLoopbackInterface: loopbackIface, arrivedOnJoinedWifi: joinedWifi)
        }
        for lan in LanAccess.allCases {
            #expect(decide("127.0.0.1", lan) == .admit)
            #expect(decide("::ffff:127.0.0.1", lan, loopbackIface: true) == .admit)
            #expect(decide("8.8.8.8", lan) == .refuse(.nonLocalPeer), "global peers are refused in every mode")
            #expect(decide("2606:4700::1", lan) == .refuse(.nonLocalPeer))
            #expect(decide("127.0.0.1", lan, loopbackIface: false) == .refuse(.spoofedLoopback))
            #expect(decide("8.8.8.8", lan, joinedWifi: false) == .refuse(.nonLocalPeer), "no evidence about Wi-Fi never admits a global peer")
        }
        #expect(decide("172.20.10.2", .off) == .refuse(.lanAccessOff))
        #expect(decide("172.20.10.2", .on) == .admit)
        #expect(decide("fe80::1", .on) == .admit)
        #expect(decide("fd00::1", .off) == .refuse(.lanAccessOff))
        #expect(decide("169.254.1.1", .on) == .admit)
    }

    @Test func aPeerOnTheJoinedWifiIsRefusedOnPositiveEvidenceOnly() {
        func decide(_ peer: String, _ lan: LanAccess, _ joined: Bool?) -> AdmissionDecision {
            PeerAdmission.decide(peer: IPAddress(string: peer)!, lanAccess: lan, arrivedOnJoinedWifi: joined)
        }
        #expect(decide("192.168.1.5", .on, true) == .refuse(.joinedWifi))
        #expect(decide("fd00::5", .on, true) == .refuse(.joinedWifi))
        #expect(decide("192.168.1.5", .on, false) == .admit)
        #expect(decide("192.168.1.5", .on, nil) == .admit, "unsure admits")
        #expect(decide("192.168.1.5", .off, true) == .refuse(.lanAccessOff), "the switch is judged first")
        #expect(PeerAdmission.decide(peer: IPAddress(string: "127.0.0.1")!, lanAccess: .on, arrivedOnJoinedWifi: true) == .admit, "the cable is never the joined Wi-Fi")
    }
}
