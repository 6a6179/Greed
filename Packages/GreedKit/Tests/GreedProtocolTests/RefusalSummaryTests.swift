import GreedProtocol
import Testing

@Suite("Refusal summary")
struct RefusalSummaryTests {
    @Test func linesAreOrderedByCountThenNameAndWorded() {
        let counts = SessionCounts(
            active: 0, total: 50, refused: 14,
            refusedByReason: ["handshakeTimeout": 5, "targetGuard": 5, "lanAuthFailed": 1, "overCapacity": 3, "newerReason": 0],
            guardRefusedByClass: ["privateUse": 1, "benchmarking": 4]
        )
        let lines = RefusalSummary.lines(counts)
        #expect(lines.map(\.count) == [5, 5, 3, 1], "a zero count is left out")
        #expect(lines[0].text == "went quiet before asking for anything", "ties go by key: handshakeTimeout before targetGuard")
        #expect(lines[1].text == "blocked destination")
        #expect(lines[1].detail == ["198.18.0.0/15 (the Mac tunnel's fake addresses) 4", "private network 1"])
        #expect(lines[2].rendered == "too many at once 3")
        #expect(lines[3].text == "wrong LAN token")
    }

    @Test func everyReasonAndClassHasPlainWording() {
        for key in ["nonLocalPeer", "lanAccessOff", "spoofedLoopback", "overCapacity", "lanAuthFailed", "lanAuthTimeout", "handshakeTimeout", "handshakeRejected", "targetGuard"] {
            #expect(RefusalSummary.reasonWording(key) != key, "\(key)")
        }
        for cls in AddressClass.allCases where cls.isRefusedAsTarget {
            #expect(RefusalSummary.guardWording(cls.rawValue) != cls.rawValue, "\(cls.rawValue)")
        }
        for reason in [TargetGuard.Reason.localName, .noRemoteAddress] {
            #expect(RefusalSummary.guardWording(reason.key) != reason.key)
        }
    }

    @Test func anUnknownKeyIsShownAsItCame() {
        let counts = SessionCounts(active: 0, total: 1, refused: 2, refusedByReason: ["somethingNew": 2])
        #expect(RefusalSummary.lines(counts).map(\.rendered) == ["somethingNew 2"])
    }

    @Test func noLinesWhenNothingWasRefusedOrThePhoneDoesNotReport() {
        let none = SessionCounts(active: 0, total: 5, refused: 0)
        #expect(RefusalSummary.lines(none).isEmpty)
        let old = SessionCounts(active: 0, total: 5, refused: 3)
        #expect(RefusalSummary.lines(old).isEmpty)
        #expect(!RefusalSummary.isReported(old))
        #expect(RefusalSummary.isReported(SessionCounts(active: 0, total: 5, refused: 3, refusedByReason: ["targetGuard": 3])))
    }

    @Test func guardKeysAreAClosedSetOfWords() {
        var keys = Set(AddressClass.allCases.map { TargetGuard.Reason.addressClass($0).key })
        keys.formUnion([TargetGuard.Reason.localName.key, TargetGuard.Reason.noRemoteAddress.key])
        #expect(keys.count == AddressClass.allCases.count + 2)
        #expect(keys.allSatisfy { $0.allSatisfy(\.isLetter) })
    }
}
