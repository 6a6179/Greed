import Foundation
import GreedHelperProtocol
import GreedLink
import Testing

@Suite struct ProblemListTests {
    @Test func keepsTheNewestTwentyNewestFirst() {
        var list = ProblemList()
        for i in 0..<25 { list.add("problem \(i)", at: Date(timeIntervalSince1970: Double(i))) }
        #expect(list.newestFirst.count == 20)
        #expect(list.newestFirst.first?.text == "problem 24")
        #expect(list.newestFirst.last?.text == "problem 5")
        #expect(list.newestFirst.first?.at == Date(timeIntervalSince1970: 24))
        #expect(Set(list.newestFirst.map(\.id)).count == 20, "entries stay distinguishable")
        #expect(list.texts.first == "problem 5", "the dump lists oldest first")
    }

    @Test func aProblemIsOneLine() {
        var list = ProblemList()
        list.add("first\nsecond", at: Date())
        #expect(list.texts == ["first second"])
        #expect(ProblemList().isEmpty)
    }

    @Test func theLogDetailHoldsTheTextThatTheLogKeepsPrivate() {
        let notice = Notice(id: "conflict", severity: .error, title: "In the way", body: "Tailscale (utun4)\nis on", actions: [])
        #expect(NoticeFactory.logDetail(for: notice) == "In the way: Tailscale (utun4) is on")
        #expect(NoticeFactory.logLine(for: notice) == "notice conflict: In the way: Tailscale (utun4) is on")
    }

    @Test func aFailureCodeNeverCarriesTheMessage() {
        let body = HelperErrorBody(code: .backendFailure, message: "configure utun9: Wi-Fi of Alice")
        #expect(NoticeFactory.failureCode(.helper(body)) == "backend-failure")
        #expect(NoticeFactory.failureCode(.unreachable("connect to /var/run/x: refused")) == "unreachable")
        #expect(NoticeFactory.failureCode(.disconnected("Alice")) == "disconnected")
        #expect(NoticeFactory.failureCode(.timeout) == "timeout")
    }
}
