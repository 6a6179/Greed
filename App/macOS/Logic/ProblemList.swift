import Foundation

/// The last problems the app ran into, for a person to read after the banner is gone. Kept in memory only: the text can
/// name network services, so it is never written to disk and reaches the unified log as private.
struct ProblemList: Equatable, Sendable {
    struct Entry: Equatable, Sendable, Identifiable {
        var id: Int
        var at: Date
        var text: String
    }

    static let limit = 20

    private var entries: [Entry] = []
    private var nextID = 0

    /// Newest first, at most `limit`.
    var newestFirst: [Entry] { entries.reversed() }
    var texts: [String] { entries.map(\.text) }
    var isEmpty: Bool { entries.isEmpty }

    mutating func add(_ text: String, at date: Date) {
        entries.append(Entry(id: nextID, at: date, text: Self.oneLine(text)))
        nextID += 1
        if entries.count > Self.limit { entries.removeFirst(entries.count - Self.limit) }
    }

    static func oneLine(_ text: String) -> String {
        text.split(whereSeparator: \.isNewline).joined(separator: " ")
    }
}
