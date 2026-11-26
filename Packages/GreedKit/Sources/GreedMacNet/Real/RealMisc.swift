#if os(macOS)
import Darwin
import Dispatch
import Foundation
import GreedHelperProtocol
import GreedMacShims

public struct RealPortOwnership: PortOwnership {
    public init() {}
    public func ownsLoopbackListener(pid: Int32, port: UInt16) -> Bool {
        greed_pid_listens_on_loopback(pid, port) == 1
    }
}

public struct RealProcessLiveness: ProcessLiveness {
    public init() {}
    public func isAlive(pid: Int32) -> Bool {
        kill(pid, 0) == 0 || errno == EPERM
    }
}

public struct RealInterfaceChecker: InterfaceChecking {
    public init() {}
    public func exists(_ name: String) -> Bool { if_nametoindex(name) != 0 }
}

public struct RealPeerCredentialReader: PeerCredentialReading {
    public init() {}
    public func read(fd: Int32) throws -> PeerIdentity {
        var uid: uid_t = 0
        var gid: gid_t = 0
        var pid: pid_t = 0
        let rc = greed_peer_credentials(fd, &uid, &gid, &pid)
        guard rc == 0 else { throw BackendError("could not read the peer's credentials: errno \(rc)") }
        return PeerIdentity(uid: uid, pid: pid)
    }
}

/// Removes the fixed list of installed files. Nothing here comes from a client.
public struct RealHelperUninstaller: HelperUninstalling {
    let files: [String]
    private let directory: String?

    public init(
        files: [String] = HelperPaths.installedFiles,
        directory: String? = HelperPaths.supportDirectory
    ) {
        self.files = files
        self.directory = directory
    }

    public func removeInstalledFiles() throws -> [String] {
        var removed: [String] = []
        var failed: [String] = []
        // One stubborn file must not leave the others behind.
        for file in files {
            if unlink(file) == 0 {
                removed.append(file)
            } else if errno != ENOENT {
                failed.append("\(file): errno \(errno)")
            }
        }
        // Only succeeds when empty, which is what we want.
        if let directory { rmdir(directory) }
        if !failed.isEmpty { throw BackendError("could not remove \(failed.joined(separator: ", "))") }
        return removed
    }
}

/// Monotonic time that does not advance while the Mac sleeps, so a sleep never looks like a missed ping.
public final class RealClock: HelperClock, @unchecked Sendable {
    private final class Timer: ClockTimer, @unchecked Sendable {
        private let source: any DispatchSourceTimer
        init(source: any DispatchSourceTimer) { self.source = source }
        func cancel() { source.cancel() }
    }

    private let queue: DispatchQueue

    public init(queue: DispatchQueue) { self.queue = queue }

    public func now() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000_000 }
    public func wallClock() -> Date { Date() }

    public func schedule(after seconds: Double, _ work: @escaping @Sendable () -> Void) -> any ClockTimer {
        let source = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
        source.schedule(deadline: .now() + seconds, leeway: .nanoseconds(0))
        source.setEventHandler {
            source.cancel()
            work()
        }
        source.resume()
        return Timer(source: source)
    }

    public func sleep(_ seconds: Double) { Thread.sleep(forTimeInterval: seconds) }
}

/// `helper.plist`: written root-owned by the installer. The uid in it is who may use the helper.
public struct HelperConfigFile: Equatable, Sendable {
    public var allowedUID: UInt32
    public var installedVersion: String?

    /// `requiredOwner` (root, in production) must own the file and its directory, and neither may be writable by group
    /// or others: a file a normal user can edit would let that user name any uid.
    public static func load(path: String, requiredOwner: uid_t?) throws -> HelperConfigFile {
        if let owner = requiredOwner {
            var info = stat()
            guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == owner, info.st_mode & (S_IWGRP | S_IWOTH) == 0 else {
                throw BackendError("\(path) is missing or not protected (must be a regular file owned by uid \(owner), not writable by others)")
            }
            var parent = stat()
            let directory = (path as NSString).deletingLastPathComponent
            guard stat(directory, &parent) == 0, parent.st_uid == owner, parent.st_mode & (S_IWGRP | S_IWOTH) == 0 else {
                throw BackendError("the directory of \(path) is not protected")
            }
        }
        let value = try PlistCoding.deserialize(try Data(contentsOf: URL(fileURLWithPath: path)))
        guard case .int(let uid)? = value.dictValue?["AllowedUID"], uid >= 0, uid <= Int(UInt32.max) else {
            throw BackendError("\(path) has no valid AllowedUID")
        }
        return HelperConfigFile(allowedUID: UInt32(uid), installedVersion: value.dictValue?["InstalledVersion"]?.stringValue)
    }
}
#endif

#if os(macOS)
/// The last automatic restore, as a small root-owned JSON file beside the journal, so the reason outlives the helper's
/// idle exit. Written with a temp file and a rename so a reader never sees half a record.
public final class FileRestoreRecordStore: RestoreRecordStoring, @unchecked Sendable {
    private let path: String

    public init(path: String = HelperPaths.restoreRecord) { self.path = path }

    public func load() -> RestoreRecord? {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else { return nil }
        return try? JSONDecoder().decode(RestoreRecord.self, from: data)
    }

    public func save(_ record: RestoreRecord) throws {
        let data = try JSONEncoder().encode(record)
        let temporary = path + ".tmp"
        unlink(temporary)
        let fd = open(temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o644)
        guard fd >= 0 else { throw BackendError("could not create the restore record: errno \(errno)") }
        var done = false
        defer {
            close(fd)
            if !done { unlink(temporary) }
        }
        var offset = 0
        try data.withUnsafeBytes { raw in
            while offset < raw.count {
                let n = write(fd, raw.baseAddress!.advanced(by: offset), raw.count - offset)
                if n < 0 {
                    if errno == EINTR { continue }
                    throw BackendError("could not write the restore record: errno \(errno)")
                }
                offset += n
            }
        }
        guard rename(temporary, path) == 0 else { throw BackendError("could not move the restore record into place: errno \(errno)") }
        done = true
    }

    public func clear() {
        unlink(path)
    }
}
#endif
