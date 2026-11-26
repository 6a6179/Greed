#if os(macOS)
import Foundation

public struct JournalEntry: Equatable, Sendable {
    public var serviceID: String
    public var serviceName: String
    /// The Proxies dictionary before Greed touched it; nil when the service had none.
    public var original: [String: PlistValue]?
    /// What Greed wrote. Restore compares the live value to this.
    public var applied: [String: PlistValue]

    public init(serviceID: String, serviceName: String, original: [String: PlistValue]?, applied: [String: PlistValue]) {
        self.serviceID = serviceID
        self.serviceName = serviceName
        self.original = original
        self.applied = applied
    }
}

/// The journal file exists but is not a journal this build can read. Retrying will never help.
public struct JournalUnreadable: Error, CustomStringConvertible, Sendable {
    public var reason: String
    public init(_ reason: String) { self.reason = reason }
    public var description: String { reason }
}

/// The journal was written by another format version of Greed (a downgrade). It is not corrupt, so it stays where it is
/// for that build, and retrying here will never help.
public struct JournalForeignVersion: Error, CustomStringConvertible, Sendable {
    public var version: Int
    public init(version: Int) { self.version = version }
    public var description: String {
        "the saved proxy settings were written by a different version of Greed (format \(version)) and were left in place. Run the Greed version that wrote them, or remove them with uninstall-helper.sh --force"
    }
}

public struct Journal: Equatable, Sendable {
    public static let currentVersion = 1

    public var bootID: String
    public var socksPort: Int
    public var createdAt: String
    public var entries: [JournalEntry]

    public init(bootID: String, socksPort: Int, createdAt: String, entries: [JournalEntry]) {
        self.bootID = bootID
        self.socksPort = socksPort
        self.createdAt = createdAt
        self.entries = entries
    }

    public var plist: PlistValue {
        .dict([
            "Version": .int(Self.currentVersion),
            "BootID": .string(bootID),
            "SocksPort": .int(socksPort),
            "CreatedAt": .string(createdAt),
            "Entries": .array(entries.map { entry in
                var d: [String: PlistValue] = [
                    "ServiceID": .string(entry.serviceID),
                    "ServiceName": .string(entry.serviceName),
                    "Applied": .dict(entry.applied),
                ]
                if let original = entry.original { d["Original"] = .dict(original) }
                return .dict(d)
            }),
        ])
    }

    public init(plist: PlistValue) throws {
        guard case .dict(let root) = plist, case .int(let version)? = root["Version"], version == Self.currentVersion,
            case .string(let boot)? = root["BootID"], case .int(let port)? = root["SocksPort"],
            case .string(let created)? = root["CreatedAt"], case .array(let rawEntries)? = root["Entries"]
        else { throw BackendError("journal is not in the expected format") }
        var entries: [JournalEntry] = []
        for raw in rawEntries {
            guard case .dict(let d) = raw, case .string(let id)? = d["ServiceID"], case .string(let name)? = d["ServiceName"],
                case .dict(let applied)? = d["Applied"]
            else { throw BackendError("journal entry is malformed") }
            var original: [String: PlistValue]?
            if let o = d["Original"] {
                guard case .dict(let dict) = o else { throw BackendError("journal entry is malformed") }
                original = dict
            }
            entries.append(JournalEntry(serviceID: id, serviceName: name, original: original, applied: applied))
        }
        self.init(bootID: boot, socksPort: port, createdAt: created, entries: entries)
    }
}
#endif
