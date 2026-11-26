import Foundation
import Testing

@Suite struct PopoverAlertsTests {
    static func presentation(consequence: String? = nil, warnings: [String] = []) -> Presentation {
        Presentation(glyph: .problem, headline: "x", fix: nil, warnings: warnings, modeLine: nil, consequence: consequence)
    }

    static func notice(_ id: String, _ severity: Notice.Severity, actions: [NoticeAction] = [.dismiss]) -> Notice {
        Notice(id: id, severity: severity, title: "title \(id)", body: "body \(id)", actions: actions)
    }

    static let advice = ModeAdvice(text: "Needs helper", action: .installHelper)

    @Test func theOrderIsConsequenceErrorWarningTextAdvice() {
        let alerts = PopoverAlerts.make(
            presentation: Self.presentation(consequence: "Traffic paused until iPhone returns.", warnings: ["w"]),
            notices: [Self.notice("warn", .warning), Self.notice("err", .error)], advice: Self.advice)
        #expect(alerts.map(\.rank) == [0, 1, 2, 3, 4])
        #expect(alerts.map(\.text) == ["Traffic paused until iPhone returns.", "title err", "title warn", "w", "Needs helper"])
        #expect(alerts.first?.dismissible == false)
        #expect(alerts.first?.noticeID == nil)
    }

    @Test func infoNoticesAreNeverAlerts() {
        let alerts = PopoverAlerts.make(presentation: Self.presentation(), notices: [Self.notice("dev", .info), Self.notice("pair", .info)], advice: nil)
        #expect(alerts.isEmpty)
    }

    @Test func equalRanksKeepTheirOrder() {
        let alerts = PopoverAlerts.make(
            presentation: Self.presentation(warnings: ["w1", "w2"]),
            notices: [Self.notice("a", .warning), Self.notice("b", .warning), Self.notice("c", .warning)], advice: nil)
        #expect(alerts.map(\.text) == ["title a", "title b", "title c", "w1", "w2"])
    }

    @Test func theNoticeActionIsTheFirstThatIsNotDismiss() {
        let notice = Self.notice("n", .error, actions: [.dismiss, .retry(.fullTunnel), .installHelper])
        let alert = PopoverAlerts.make(presentation: Self.presentation(), notices: [notice], advice: nil).first
        #expect(alert?.action == .retry(.fullTunnel))
        #expect(alert?.noticeID == "n")
        #expect(alert?.dismissible == true)
        #expect(alert?.severity == .error)
        // A notice with no way to dismiss it cannot be dismissed from the popover.
        let stuck = PopoverAlerts.make(presentation: Self.presentation(), notices: [Self.notice("s", .warning, actions: [.installHelper])], advice: nil).first
        #expect(stuck?.dismissible == false && stuck?.action == .installHelper)
        // A notice with only Dismiss has no action button.
        #expect(PopoverAlerts.make(presentation: Self.presentation(), notices: [Self.notice("d", .warning)], advice: nil).first?.action == nil)
    }

    @Test func adviceCarriesItsSuggestedAction() {
        let alert = PopoverAlerts.make(presentation: Self.presentation(), notices: [], advice: Self.advice).first
        #expect(alert?.suggested == .installHelper)
        #expect(alert?.rank == 4)
    }

    @Test func theCountOfTheRestIsOneLessThanTheAlerts() {
        let alerts = PopoverAlerts.make(presentation: Self.presentation(warnings: ["a", "b"]), notices: [Self.notice("e", .error)], advice: Self.advice)
        #expect(alerts.count - 1 == 3)
        #expect(alerts.first?.text == "title e")
    }
}
