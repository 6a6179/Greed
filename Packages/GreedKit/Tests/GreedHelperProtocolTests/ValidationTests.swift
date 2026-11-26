import Foundation
import Testing

@testable import GreedHelperProtocol

@Suite struct ValidationTests {
    @Test(arguments: [1024, 1025, 41080, 47080, 65535])
    func acceptsPortsInRange(port: Int) throws {
        #expect(try ProxyParams(socksPort: port).socksPort == UInt16(port))
        #expect(try TunnelParams(socksPort: port).socksPort == UInt16(port))
    }

    @Test(arguments: [Int.min, -1, 0, 1, 80, 443, 1023, 65536, 65537, 100_000, Int.max])
    func rejectsPortsOutOfRange(port: Int) {
        #expect(throws: HelperProtocolError.self) { try ProxyParams(socksPort: port) }
        #expect(throws: HelperProtocolError.self) { try TunnelParams(socksPort: port) }
    }

    @Test(arguments: [
        "localhost", "127.0.0.0/8", "::1", "*.local", "169.254.0.0/16", "fe80::/10", "corp.example.com", "*.corp.example.com",
        "10.1.2.3", "a", "A_b-c.d", "192.168.0.0/16", "fd00::/8", "2001:db8::/32", "fc00::/7", String(repeating: "a", count: 64),
        "10.0.0.0/8", "*.ts.net",
    ])
    func acceptsBypassEntries(entry: String) throws {
        try HelperValidation.validateBypassEntry(entry)
    }

    @Test(arguments: [
        "", " ", "a b", "a;b", "a|b", "a&b", "$(x)", "`x`", "a\nb", "a\n", "\na", "a\0b", "a,b", "é", "日本", "a\\b", "a'b", "a\"b",
        "<x>", "a@b", "a%b", "a#b", "a?b", "a=b", "a+b", String(repeating: "a", count: 65),
    ])
    func rejectsMalformedBypassEntries(entry: String) {
        #expect(throws: HelperProtocolError.self) { try HelperValidation.validateBypassEntry(entry) }
    }

    @Test(arguments: [
        "*", "**", "*.*", "*.*.*", ".", "..", "*.", ".*", "0.0.0.0/0", "::/0", "128.0.0.0/0", "10.0.0.0/0", "0.0.0.0/1", "0.0.0.0/7",
        "::/1", "::/6", "fe80::/0",
    ])
    func rejectsForbiddenWildcards(entry: String) {
        #expect(throws: HelperProtocolError.self) { try HelperValidation.validateBypassEntry(entry) }
    }

    @Test func prefixesAtTheBoundaryPass() throws {
        try HelperValidation.validateBypassEntry("10.0.0.0/8")
        try HelperValidation.validateBypassEntry("fc00::/7")
    }

    @Test func limitsTheNumberOfEntries() throws {
        let ok = (0..<32).map { "h\($0).example" }
        #expect(try HelperValidation.validateBypass(ok) == ok)
        #expect(throws: HelperProtocolError.self) { try HelperValidation.validateBypass(ok + ["h32.example"]) }
    }

    @Test func oneBadEntryRejectsTheList() {
        #expect(throws: HelperProtocolError.self) { try ProxyParams(socksPort: 47080, extraBypass: ["fine.example", "*"]) }
    }

    @Test func validationErrorsUseBadParams() {
        let error = #expect(throws: HelperProtocolError.self) { try ProxyParams(socksPort: 22) }
        #expect(error?.code == .badParams)
    }
}
