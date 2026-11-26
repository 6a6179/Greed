#if os(macOS)
import Darwin
import Foundation
import GreedMacShims

public enum ListenSocket {
    /// A unix listening socket at `path`, mode 0600, for dev mode. An existing socket file owned by this user is
    /// replaced; anything else at that path is an error.
    public static func bindUnix(path: String) throws -> Int32 {
        guard path.hasPrefix("/"), path.utf8.count < 104 else { throw BackendError("socket path must be absolute and under 104 bytes") }
        var info = stat()
        if lstat(path, &info) == 0 {
            guard info.st_mode & S_IFMT == S_IFSOCK, info.st_uid == geteuid() else {
                throw BackendError("\(path) exists and is not a socket owned by this user")
            }
            unlink(path)
        }

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw BackendError("socket: errno \(errno)") }
        var address = sockaddr_un()
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            for (i, b) in path.utf8.enumerated() { raw[i] = b }
        }
        let previous = umask(0o077)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        let bindError = errno
        umask(previous)
        guard bound == 0 else {
            close(fd)
            throw BackendError("bind \(path): errno \(bindError)")
        }
        chmod(path, 0o600)
        guard listen(fd, 8) == 0 else {
            close(fd)
            throw BackendError("listen: errno \(errno)")
        }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        return fd
    }

    /// The socket launchd advertises in the job's plist.
    public static func launchd(name: String) throws -> Int32 {
        var fd: Int32 = -1
        let rc = greed_launch_listener_fd(name, &fd)
        guard rc == 0 else { throw BackendError("launch_activate_socket(\(name)) failed: errno \(rc)") }
        return fd
    }
}
#endif
