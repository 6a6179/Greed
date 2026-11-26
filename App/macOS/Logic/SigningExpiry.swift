import Foundation
import GreedLink

/// When the iPhone app stops launching, and what the menu says about it. The phone reports the earlier of its profile's
/// date and its signing certificates' as `signingExpiry`; a dead app cannot warn anyone, so the Mac keeps the last date it
/// saw and uses it once the app stops answering.
enum SigningExpiry {
    /// An info line this many whole days out, a warning from `warningDays`.
    static let infoDays = 14
    static let warningDays = 3

    enum Level: Equatable { case info, warning, expired }

    struct Assessment: Equatable {
        var level: Level
        var text: String
    }

    static func date(fromISO iso: String) -> Date? {
        let plain = ISO8601DateFormatter()
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return plain.date(from: iso) ?? fractional.date(from: iso)
    }

    static func day(_ date: Date) -> String {
        date.formatted(Date.ISO8601FormatStyle().year().month().day()) + " UTC"
    }

    static func assess(_ expiry: Date, now: Date) -> Assessment? {
        let left = expiry.timeIntervalSince(now)
        if left <= 0 {
            return Assessment(level: .expired, text: "The iPhone app's signature expired on \(day(expiry)). Re-sign and reinstall it.")
        }
        let days = Int((left / 86_400).rounded(.down))
        guard days <= infoDays else { return nil }
        let when = days >= 1 ? (days == 1 ? "1 day" : "\(days) days") : Format.duration(left)
        if days <= warningDays {
            return Assessment(level: .warning, text: "Signature expires in \(when). Re-sign and reinstall the iPhone app before then.")
        }
        return Assessment(level: .info, text: "Signature expires in \(when)")
    }

    /// The fix line for "an iPhone is attached but Greed does not answer", when the remembered date says why.
    static func deadAppFix(remembered: Date?, now: Date) -> String? {
        guard let remembered, remembered <= now else { return nil }
        // The date is the last one the app reported, possibly days old, and the user may have re-signed since.
        return "The last signature date seen for the iPhone app, \(day(remembered)), has passed, so it may not start. If you just reinstalled it, open Greed on the iPhone and tap Start. Otherwise re-sign the IPA and reinstall it."
    }
}

/// The last effective expiry seen per phone, and which phone is which attached device. The app that went silent cannot
/// say who it is, so the device (its serial number) is tied to the instance ID it answered with while it was alive.
struct SigningMemory: Codable, Equatable {
    private(set) var expiryByInstance: [String: Double] = [:]
    private(set) var instanceByDevice: [String: String] = [:]

    /// Returns whether anything changed, so the caller saves only then.
    @discardableResult
    mutating func record(instanceID: String, udid: String?, expiry: Date) -> Bool {
        var changed = false
        if expiryByInstance[instanceID] != expiry.timeIntervalSince1970 {
            expiryByInstance[instanceID] = expiry.timeIntervalSince1970
            changed = true
        }
        if let udid, instanceByDevice[udid] != instanceID {
            instanceByDevice[udid] = instanceID
            changed = true
        }
        return changed
    }

    /// Remembers the phone a snapshot carries, and ties it to a device only when the status provably came from that device.
    @discardableResult
    mutating func record(from snapshot: LinkSnapshot) -> Bool {
        guard let phone = snapshot.phone, let iso = phone.signingExpiry, let expiry = SigningExpiry.date(fromISO: iso) else { return false }
        return record(instanceID: phone.instanceID, udid: snapshot.phoneUDID, expiry: expiry)
    }

    func expiry(forDevice udid: String?) -> Date? {
        guard let udid, let instance = instanceByDevice[udid], let seconds = expiryByInstance[instance] else { return nil }
        return Date(timeIntervalSince1970: seconds)
    }

    private static let key = "greed.signingMemory"

    static func load(from defaults: UserDefaults = .standard) -> SigningMemory {
        guard let data = defaults.data(forKey: key), let memory = try? JSONDecoder().decode(SigningMemory.self, from: data) else { return SigningMemory() }
        return memory
    }

    func save(to defaults: UserDefaults = .standard) {
        if let data = try? JSONEncoder().encode(self) { defaults.set(data, forKey: Self.key) }
    }
}
