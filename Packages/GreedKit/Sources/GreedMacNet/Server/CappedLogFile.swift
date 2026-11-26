#if os(macOS)
import Darwin
import Foundation

/// The helper's log: lines go to a descriptor launchd opened (StandardErrorPath), and once the file passes `limit`
/// the newest `keep` bytes stay in the same file.
///
/// The helper never opens the log for writing and never picks a path to write: it only shortens the file behind the
/// descriptor it was given. `path` is a constant of this build, opened read-only without following a symbolic link,
/// and used only to read the tail back; if it is not the same file as the descriptor (a swapped link, a rotated file),
/// nothing is trimmed. Nothing a client sends reaches either value.
final class CappedLogFile: @unchecked Sendable {
    static let defaultLimit = 1 << 20
    static let defaultKeep = 256 << 10

    private let descriptor: Int32
    private let path: String
    private let limit: Int
    private let keep: Int
    private let lock = NSLock()

    /// The descriptor stays owned by the caller.
    init(descriptor: Int32, path: String, limit: Int = defaultLimit, keep: Int = defaultKeep) {
        self.descriptor = descriptor
        self.path = path
        self.limit = limit
        self.keep = keep
    }

    func append(_ text: String) {
        lock.lock()
        defer { lock.unlock() }
        trimIfNeeded()
        writeAll(Array(text.utf8))
    }

    private func writeAll(_ bytes: [UInt8]) {
        var offset = 0
        while offset < bytes.count {
            let n = bytes[offset...].withUnsafeBytes { write(descriptor, $0.baseAddress, $0.count) }
            if n < 0 {
                if errno == EINTR { continue }
                return
            }
            offset += n
        }
    }

    private func trimIfNeeded() {
        var info = stat()
        guard fstat(descriptor, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, Int(info.st_size) > limit else { return }
        let reader = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard reader >= 0 else { return }
        defer { close(reader) }
        var other = stat()
        guard fstat(reader, &other) == 0, other.st_dev == info.st_dev, other.st_ino == info.st_ino else { return }

        let size = Int(info.st_size)
        let wanted = min(keep, size)
        var tail = [UInt8](repeating: 0, count: wanted)
        var filled = 0
        while filled < wanted {
            let n = tail[filled...].withUnsafeMutableBytes { pread(reader, $0.baseAddress, $0.count, off_t(size - wanted + filled)) }
            if n < 0 && errno == EINTR { continue }
            guard n > 0 else { return }
            filled += n
        }
        // Start on a line boundary, so the file never begins in the middle of a line.
        if let newline = tail.firstIndex(of: 0x0A), newline + 1 < tail.count { tail.removeFirst(newline + 1) }

        guard ftruncate(descriptor, 0) == 0 else { return }
        // The descriptor may or may not have O_APPEND; either way the next write goes after the kept text.
        lseek(descriptor, 0, SEEK_SET)
        writeAll(tail)
    }
}
#endif
