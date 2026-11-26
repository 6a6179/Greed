/// Tells a mode activation that is waiting (for the phone, for the helper) whether it has been overtaken. Every mode
/// request takes a ticket; Off and Direct take one too without starting anything, which is what abandons a pending
/// Full tunnel or System proxy the moment the user asks for them to stop.
nonisolated struct ActivationGate: Equatable, Sendable {
    private(set) var generation = 0

    mutating func begin() -> Int {
        generation += 1
        return generation
    }

    mutating func abandon() { generation += 1 }

    func isCurrent(_ ticket: Int) -> Bool { ticket == generation }
}
