import Foundation

/// The Mac app's bundle ID changed, which left its settings behind in the old preferences domain. They are copied across once
/// at launch and the old domain is removed.
enum LegacyDefaults {
    static let oldDomain = "app.greed.mac"

    /// Only `greed.` keys move, and a key the new domain already has keeps its value. Never touches the domain the app is
    /// running under. Returns the keys copied.
    @discardableResult
    static func adopt(
        from old: UserDefaults = .standard, into new: UserDefaults = .standard,
        oldDomain: String = oldDomain, currentDomain: String? = Bundle.main.bundleIdentifier
    ) -> [String] {
        guard let currentDomain, currentDomain != oldDomain,
              let values = old.persistentDomain(forName: oldDomain), !values.isEmpty else { return [] }
        let saved = new.persistentDomain(forName: currentDomain) ?? [:]
        var copied: [String] = []
        for (key, value) in values where key.hasPrefix("greed.") && saved[key] == nil {
            new.set(value, forKey: key)
            copied.append(key)
        }
        old.removePersistentDomain(forName: oldDomain)
        return copied.sorted()
    }
}
