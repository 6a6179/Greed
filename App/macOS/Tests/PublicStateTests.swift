import Foundation
import Testing

@Suite struct PublicStateTests {
    @Test func freeTextNeverReachesThePublicLine() {
        let state: [String: Any] = [
            "on": true, "mode": "full", "headline": "Using Jane's Phone", "modeLine": "via Jane's Phone",
            "consequence": "Jane's Phone is in the way", "staleProxies": ["Jane's Phone", "Office Wi-Fi"],
            "modes": ["full": "available", "lan": "unavailable: Acme VPN is on"],
            "notices": [["id": "x", "body": "Jane's Phone"]], "noticeIDs": ["x"],
            "helper": ["setup": "Left behind: Jane's Phone", "connected": true, "tunnelInterface": "utun4"],
            "selected": "abcd1234", "somethingNew": "Jane's Phone",
        ]
        let line = PublicState.line(from: state)
        #expect(!line.contains("Jane") && !line.contains("Office") && !line.contains("Acme") && !line.contains("abcd1234"))
        #expect(line.contains("\"staleProxies\":2"))
        #expect(line.contains("\"lan\":\"unavailable\"") && line.contains("\"full\":\"available\""))
        #expect(line.contains("\"noticeIDs\":[\"x\"]") && line.contains("utun4") && line.contains("\"mode\":\"full\""))
    }
}
