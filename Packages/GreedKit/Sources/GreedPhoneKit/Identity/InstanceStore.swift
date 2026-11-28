import Foundation

/// The install's identity: a random ID the status reports, which is how the Mac recognises this phone.
///
/// One JSON file in Application Support (never Documents, which the Files app can see). It stays readable after the
/// first unlock so a locked, charging phone can keep serving.
public struct InstanceStore: Sendable {
    public let directory: URL

    private struct Stored: Codable {
        var version: Int
        var instanceID: String
    }

    /// What an older build wrote: the same ID next to a secret this build no longer has.
    private struct Legacy: Codable {
        var version: Int
        var instanceID: String
    }

    public static let fileName = "instance.json"
    static let legacyFileName = "pairing.json"

    public init(directory: URL) {
        self.directory = directory
    }

    public static func defaultDirectory() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("Greed", isDirectory: true)
    }

    public var fileURL: URL { directory.appendingPathComponent(Self.fileName) }
    private var legacyURL: URL { directory.appendingPathComponent(Self.legacyFileName) }

    /// Reads the ID, creating it first when there is none. An old file is read once for its ID and always deleted, so
    /// the secret it holds does not outlive the first launch of this build.
    public func load() throws -> String {
        let inherited = legacyID()
        if let data = try? Data(contentsOf: fileURL),
           let stored = try? JSONDecoder().decode(Stored.self, from: data),
           stored.version == 1, !stored.instanceID.isEmpty {
            try? FileManager.default.removeItem(at: legacyURL)
            return stored.instanceID
        }
        let id = inherited ?? UUID().uuidString.lowercased()
        do {
            try save(id)
        } catch {
            // The old file goes either way so the secret does not stay. When the ID could not be saved it is kept in
            // the old file, with nothing else, so the next launch still has it.
            try? FileManager.default.removeItem(at: legacyURL)
            if inherited != nil { try? JSONEncoder().encode(Legacy(version: 1, instanceID: id)).write(to: legacyURL, options: .atomic) }
            throw error
        }
        try? FileManager.default.removeItem(at: legacyURL)
        return id
    }

    /// Deletes the ID. The next `load()` makes a new one.
    public func wipe() throws {
        try? FileManager.default.removeItem(at: legacyURL)
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return }
        try FileManager.default.removeItem(at: fileURL)
    }

    private func legacyID() -> String? {
        guard let data = try? Data(contentsOf: legacyURL),
              let old = try? JSONDecoder().decode(Legacy.self, from: data),
              old.version == 1, !old.instanceID.isEmpty else { return nil }
        return old.instanceID
    }

    private func save(_ instanceID: String) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        var dir = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? dir.setResourceValues(values)

        let body = try JSONEncoder().encode(Stored(version: 1, instanceID: instanceID))
        #if os(iOS)
        let options: Data.WritingOptions = [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
        #else
        let options: Data.WritingOptions = [.atomic]
        #endif
        try body.write(to: fileURL, options: options)
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
        var file = fileURL
        try? file.setResourceValues(values)
    }
}
