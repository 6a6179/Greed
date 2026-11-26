#if os(macOS)
import Darwin
import Foundation
import GreedHelperProtocol

/// The journal on disk. A write returns only after the file and its directory entry are on stable storage, so a power
/// cut right after the first proxy change still leaves something to replay.
public final class FileJournalStore: JournalStoring, @unchecked Sendable {
    private let path: String

    public init(path: String = HelperPaths.journal) { self.path = path }

    public func load() throws -> Journal? {
        let data: Data
        do {
            data = try Data(contentsOf: URL(fileURLWithPath: path))
        } catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError {
            return nil
        }
        let value: PlistValue
        do { value = try PlistCoding.deserialize(data) } catch { throw JournalUnreadable("\(error)") }
        // Another build's journal is not corrupt: leave it where it is so that build can still use it.
        if case .dict(let root) = value, case .int(let version)? = root["Version"], version != Journal.currentVersion {
            throw JournalForeignVersion(version: version)
        }
        do {
            return try Journal(plist: value)
        } catch {
            throw JournalUnreadable("\(error)")
        }
    }

    public func hasForeignVersion() -> Bool {
        do { _ = try load() } catch is JournalForeignVersion { return true } catch {}
        return false
    }

    public func status() -> JournalStatus {
        guard FileManager.default.fileExists(atPath: path) else { return JournalStatus(present: false, serviceCount: 0) }
        let count = (try? load())?.entries.count ?? 0
        return JournalStatus(present: true, serviceCount: count)
    }

    public func writeDurably(_ journal: Journal) throws {
        let data = try PlistCoding.serialize(journal.plist)
        let directory = (path as NSString).deletingLastPathComponent
        if !FileManager.default.fileExists(atPath: directory) {
            try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        }
        let temporary = path + ".tmp"
        unlink(temporary)
        let fd = open(temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw BackendError("could not create the journal: errno \(errno)") }
        var succeeded = false
        defer {
            close(fd)
            if !succeeded { unlink(temporary) }
        }
        var offset = 0
        try data.withUnsafeBytes { raw in
            while offset < raw.count {
                let n = write(fd, raw.baseAddress!.advanced(by: offset), raw.count - offset)
                if n < 0 {
                    if errno == EINTR { continue }
                    throw BackendError("could not write the journal: errno \(errno)")
                }
                offset += n
            }
        }
        try flush(fd)
        guard rename(temporary, path) == 0 else { throw BackendError("could not move the journal into place: errno \(errno)") }
        succeeded = true
        try syncDirectory(directory)
    }

    public func remove() throws {
        if unlink(path) != 0 && errno != ENOENT { throw BackendError("could not remove the journal: errno \(errno)") }
        try syncDirectory((path as NSString).deletingLastPathComponent)
    }

    public func quarantine() throws {
        guard FileManager.default.fileExists(atPath: path) else { return }
        guard rename(path, uniqueName(path + Self.unreadableSuffix)) == 0 else { throw BackendError("could not move the journal aside: errno \(errno)") }
        try syncDirectory((path as NSString).deletingLastPathComponent)
    }

    private static let unreadableSuffix = ".unreadable"
    private static let reviewedSuffix = ".reviewed"

    /// A name nothing uses yet, so an earlier set-aside copy is never overwritten.
    private func uniqueName(_ base: String) -> String {
        var candidate = base
        var n = 1
        while access(candidate, F_OK) == 0 {
            candidate = base + ".\(n)"
            n += 1
        }
        return candidate
    }

    private func setAsideFiles() -> [String] {
        let directory = (path as NSString).deletingLastPathComponent
        let prefix = (path as NSString).lastPathComponent + Self.unreadableSuffix
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory)) ?? []
        return names.filter { $0.hasPrefix(prefix) }.sorted().map { directory + "/" + $0 }
    }

    public func hasUnacknowledgedQuarantine() -> Bool { !setAsideFiles().isEmpty }

    public func acknowledgeQuarantine() throws {
        for file in setAsideFiles() {
            let rest = String(file.dropFirst((path + Self.unreadableSuffix).count))
            guard rename(file, uniqueName(path + Self.reviewedSuffix + rest)) == 0 else {
                throw BackendError("could not mark the set-aside journal as checked: errno \(errno)")
            }
        }
        try syncDirectory((path as NSString).deletingLastPathComponent)
    }

    /// F_FULLFSYNC asks the drive to flush its own cache; plain fsync on macOS does not.
    private func flush(_ fd: Int32) throws {
        if fcntl(fd, F_FULLFSYNC) == 0 { return }
        guard fsync(fd) == 0 else { throw BackendError("could not flush the journal: errno \(errno)") }
    }

    private func syncDirectory(_ directory: String) throws {
        let fd = open(directory, O_RDONLY)
        guard fd >= 0 else { throw BackendError("could not open \(directory): errno \(errno)") }
        defer { close(fd) }
        try flush(fd)
    }
}
#endif
