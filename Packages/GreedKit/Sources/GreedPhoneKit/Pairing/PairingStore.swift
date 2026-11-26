import Foundation
import GreedProtocol

/// The install's identity and the LAN token.
public struct Pairing: Sendable, Equatable {
    public var instanceID: String
    public var token: AuthToken

    public init(instanceID: String, token: AuthToken) {
        self.instanceID = instanceID
        self.token = token
    }
}

/// One JSON file in Application Support (never Documents, which the Files app can see). It stays readable after the
/// first unlock so a locked, charging phone can keep serving, and it is kept out of backups so the token does not
/// move to another device.
public struct PairingStore: Sendable {
    public let directory: URL

    private struct Stored: Codable {
        var version: Int
        var instanceID: String
        var token: String
    }

    public static let fileName = "pairing.json"

    public init(directory: URL) {
        self.directory = directory
    }

    public static func defaultDirectory() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("Greed", isDirectory: true)
    }

    public var fileURL: URL { directory.appendingPathComponent(Self.fileName) }

    /// Reads the pairing, creating it first when the file is missing or unreadable.
    public func load() throws -> Pairing {
        if let data = try? Data(contentsOf: fileURL),
           let stored = try? JSONDecoder().decode(Stored.self, from: data),
           stored.version == 1, !stored.instanceID.isEmpty,
           let token = AuthToken(base64URL: stored.token) {
            return Pairing(instanceID: stored.instanceID, token: token)
        }
        let fresh = Pairing(instanceID: UUID().uuidString.lowercased(), token: .generate())
        try save(fresh)
        return fresh
    }

    /// A new token with the same instance ID, so the Mac sees the same phone with different credentials.
    public func rotateToken() throws -> Pairing {
        let current = try load()
        let rotated = Pairing(instanceID: current.instanceID, token: .generate())
        try save(rotated)
        return rotated
    }

    /// Deletes the pairing. The next `load()` makes a new instance ID and token.
    public func wipe() throws {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return }
        try FileManager.default.removeItem(at: fileURL)
    }

    private func save(_ pairing: Pairing) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        var dir = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? dir.setResourceValues(values)

        let body = try JSONEncoder().encode(Stored(version: 1, instanceID: pairing.instanceID, token: pairing.token.base64URL))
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
