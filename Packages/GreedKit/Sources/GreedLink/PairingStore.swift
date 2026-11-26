#if os(macOS)
import Darwin
import Foundation
import GreedProtocol

/// What the Mac keeps about one paired phone. The token is the whole secret of the LAN leg, so it is only ever held in a
/// `0600` file and never printed.
public struct PairRecord: Codable, Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible {
    public var instanceID: String
    /// base64url, as the phone's `GET /greed/v1/pair` returns it.
    public var token: String
    public var port: UInt16
    /// Addresses the phone listed for itself the last time they were fetched over USB.
    public var addresses: [PairAddress]
    public var savedAt: Date

    public init(instanceID: String, token: String, port: UInt16, addresses: [PairAddress], savedAt: Date = Date()) {
        self.instanceID = instanceID
        self.token = token
        self.port = port
        self.addresses = addresses
        self.savedAt = savedAt
    }

    public init(_ response: PairResponse, savedAt: Date = Date()) {
        self.init(instanceID: response.instanceID, token: response.token, port: response.port, addresses: response.addresses, savedAt: savedAt)
    }

    public var authToken: AuthToken? { AuthToken(base64URL: token) }

    // A record in a log line or a crash report must not leak the secret.
    public var description: String { "PairRecord(instance \(instanceID), token redacted, \(addresses.count) address(es))" }
    public var debugDescription: String { description }
}

public enum PairingStoreError: Error, Equatable, CustomStringConvertible {
    /// The file or its folder could be read or replaced by someone else, so what it holds cannot be trusted.
    case insecure(String)
    case malformed
    case io(String)

    public var description: String {
        switch self {
        case .insecure(let why): "pairing file is not private enough: \(why)"
        case .malformed: "pairing file is not valid"
        case .io(let why): "pairing file: \(why)"
        }
    }
}

/// The `0600` token file under `~/Library/Application Support/Greed/`. Not the keychain: an ad-hoc signed app has a new
/// identity every build, so a keychain item would be unreadable after each update.
public struct PairingStore: Sendable {
    public let directory: URL

    public static var defaultDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Greed", isDirectory: true)
    }

    public init(directory: URL = PairingStore.defaultDirectory) { self.directory = directory }

    public var fileURL: URL { directory.appendingPathComponent("pairing.json") }

    public func save(_ record: PairRecord) throws {
        let data: Data
        do {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.sortedKeys]
            data = try encoder.encode(record)
        } catch {
            throw PairingStoreError.io("encode: \(error)")
        }
        // A folder we create is private. One that already exists is tightened, because it is ours by name.
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        } catch {
            throw PairingStoreError.io("folder: \(error)")
        }
        let temporary = directory.appendingPathComponent("pairing.json.tmp-\(UInt32.random(in: 0...UInt32.max))")
        // O_EXCL and O_NOFOLLOW: never write through a name someone else planted.
        let fd = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw PairingStoreError.io("open: errno \(errno)") }
        var failure: PairingStoreError?
        var offset = 0
        data.withUnsafeBytes { raw in
            while offset < raw.count {
                let n = write(fd, raw.baseAddress!.advanced(by: offset), raw.count - offset)
                if n < 0 {
                    if errno == EINTR { continue }
                    failure = .io("write: errno \(errno)")
                    return
                }
                offset += n
            }
        }
        if failure == nil, fchmod(fd, 0o600) != 0 { failure = .io("fchmod: errno \(errno)") }
        if failure == nil, fsync(fd) != 0 { failure = .io("fsync: errno \(errno)") }
        close(fd)
        if failure == nil, rename(temporary.path, fileURL.path) != 0 { failure = .io("rename: errno \(errno)") }
        if let failure {
            unlink(temporary.path)
            throw failure
        }
    }

    /// `nil` when nothing is stored. Throws when the file exists but is not private to this user.
    public func load() throws -> PairRecord? {
        var info = stat()
        guard lstat(fileURL.path, &info) == 0 else {
            if errno == ENOENT { return nil }
            throw PairingStoreError.io("stat: errno \(errno)")
        }
        guard (info.st_mode & S_IFMT) == S_IFREG else { throw PairingStoreError.insecure("not a regular file") }
        guard info.st_uid == geteuid() else { throw PairingStoreError.insecure("owned by another user") }
        guard info.st_mode & 0o077 == 0 else {
            throw PairingStoreError.insecure("mode is \(String(info.st_mode & 0o7777, radix: 8)), expected 600")
        }
        var folder = stat()
        if stat(directory.path, &folder) == 0, folder.st_mode & 0o022 != 0 {
            throw PairingStoreError.insecure("its folder is writable by others")
        }
        guard let data = try? Data(contentsOf: fileURL) else { throw PairingStoreError.io("unreadable") }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let record = try? decoder.decode(PairRecord.self, from: data), record.authToken != nil, !record.instanceID.isEmpty else {
            throw PairingStoreError.malformed
        }
        return record
    }

    public func remove() throws {
        if unlink(fileURL.path) != 0, errno != ENOENT { throw PairingStoreError.io("unlink: errno \(errno)") }
    }
}

/// Fetches the pairing over an already-trusted stream (USB) and stores it.
public enum Pairing {
    @discardableResult
    public static func fetchAndStore(over dialer: PhoneDialer, into store: PairingStore, deadline: Double = 5) async throws -> PairRecord {
        let response = try await PhoneClient(dialer: dialer, deadline: deadline).pair()
        guard response.apiVersion == Wire.apiVersion else {
            throw PhoneClientError.http(status: 0, error: ErrorResponse(error: "api version \(response.apiVersion)", detail: nil))
        }
        let record = PairRecord(response)
        try store.save(record)
        return record
    }
}
#endif
