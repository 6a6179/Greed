import Foundation

/// One line the popover may show under the header.
struct PopoverAlert: Identifiable, Equatable, Sendable {
    var id: String
    /// Lower is more important: 0 consequence, 1 error notice, 2 warning notice, 3 warning text, 4 mode advice.
    var rank: Int
    var severity: Notice.Severity
    var text: String
    /// A notice's first button other than Dismiss.
    var action: NoticeAction?
    /// The fix a mode advice offers.
    var suggested: SuggestedAction?
    /// The notice this alert stands for. Dismissing runs that notice's `.dismiss` action.
    var noticeID: String?
    var dismissible: Bool
}

enum PopoverAlerts {
    /// Every alert, most important first and in the given order among equals. The popover shows only the first; the rest
    /// are counted. Info notices are never alerts: they are listed in Diagnostics.
    static func make(presentation: Presentation, notices: [Notice], advice: ModeAdvice?) -> [PopoverAlert] {
        var all: [PopoverAlert] = []
        if let consequence = presentation.consequence {
            all.append(PopoverAlert(
                id: "consequence", rank: 0, severity: .warning, text: consequence, action: nil, suggested: nil, noticeID: nil, dismissible: false))
        }
        for notice in notices where notice.severity != .info {
            all.append(PopoverAlert(
                id: "notice.\(notice.id)", rank: notice.severity == .error ? 1 : 2, severity: notice.severity, text: notice.title,
                action: notice.actions.first { $0 != .dismiss }, suggested: nil, noticeID: notice.id,
                dismissible: notice.actions.contains(.dismiss)))
        }
        for (index, text) in presentation.warnings.enumerated() {
            all.append(PopoverAlert(
                id: "warning.\(index)", rank: 3, severity: .warning, text: text, action: nil, suggested: nil, noticeID: nil, dismissible: false))
        }
        if let advice {
            all.append(PopoverAlert(
                id: "advice", rank: 4, severity: .warning, text: advice.text, action: nil, suggested: advice.action, noticeID: nil,
                dismissible: false))
        }
        // `sorted` is not stable, so the position breaks ties.
        return all.enumerated().sorted { ($0.element.rank, $0.offset) < ($1.element.rank, $1.offset) }.map(\.element)
    }
}
