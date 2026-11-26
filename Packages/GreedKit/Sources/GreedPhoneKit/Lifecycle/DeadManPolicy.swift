/// When to push the dead-man notification further out. Rescheduling on every beat would churn the notification
/// center once a second for no benefit, so it is throttled; the trigger interval already leaves room for that.
public struct DeadManPolicy: Sendable, Equatable {
    /// How far ahead the notification is set.
    public var leadSeconds: Double
    /// The shortest time between reschedules.
    public var minimumRescheduleSeconds: Double

    public init(leadSeconds: Double = 90, minimumRescheduleSeconds: Double = 10) {
        self.leadSeconds = leadSeconds
        self.minimumRescheduleSeconds = minimumRescheduleSeconds
    }

    public func shouldReschedule(lastScheduledAt: Double?, now: Double) -> Bool {
        guard let lastScheduledAt else { return true }
        return now - lastScheduledAt >= minimumRescheduleSeconds
    }
}
