#if os(iOS)
import Foundation
import GreedSupport
import UserNotifications

/// A local notification set ahead of the clock and pushed back on every heartbeat. If iOS suspends or kills Greed
/// the beats stop, the notification fires, and the user learns the proxy is down without opening anything.
@MainActor
public final class DeadManNotifier {
    public static let identifier = "app.greed.deadman"

    public private(set) var permissionGranted: Bool?
    private let policy: DeadManPolicy
    private let enabled: Bool
    private let log: LogStore?
    private var lastScheduledAt: Double?
    private var permissionRequested = false

    /// `enabled` is false in smoke mode: no prompts and no notifications at all.
    public init(policy: DeadManPolicy = DeadManPolicy(), enabled: Bool, log: LogStore?) {
        self.policy = policy
        self.enabled = enabled
        self.log = log
    }

    /// Asks once, from the foreground. A refusal just leaves the dead-man switch off.
    public func requestPermissionIfNeeded() async {
        guard enabled, !permissionRequested else { return }
        permissionRequested = true
        let center = UNUserNotificationCenter.current()
        do {
            permissionGranted = try await center.requestAuthorization(options: [.alert, .sound])
        } catch {
            permissionGranted = false
        }
        log?.info("deadman", "notification permission", fields: ["granted": String(permissionGranted ?? false)])
    }

    /// One heartbeat. `now` is any monotonically increasing seconds value.
    public func beat(now: Double) {
        guard enabled, permissionGranted == true, policy.shouldReschedule(lastScheduledAt: lastScheduledAt, now: now) else { return }
        lastScheduledAt = now
        let content = UNMutableNotificationContent()
        content.title = "Greed stopped serving"
        content.body = "Tap to reopen."
        content.sound = .default
        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: policy.leadSeconds, repeats: false)
        let request = UNNotificationRequest(identifier: Self.identifier, content: content, trigger: trigger)
        UNUserNotificationCenter.current().add(request) { _ in }
    }

    public func cancel() {
        lastScheduledAt = nil
        guard enabled else { return }
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: [Self.identifier])
        center.removeDeliveredNotifications(withIdentifiers: [Self.identifier])
    }
}
#endif
