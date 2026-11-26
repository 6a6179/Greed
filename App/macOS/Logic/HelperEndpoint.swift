import Darwin
import Foundation
import GreedHelperProtocol

/// Which helper socket the app talks to.
///
/// `GREED_HELPER_SOCKET` (an environment variable, so a scripted run can set it and a double-clicked app never has it)
/// points the app at a `greedd --dev-socket PATH --dry-run` helper, which records what it would do and changes nothing.
/// It is honoured only for a socket the current user owns and nobody else can open, outside the places the real helper
/// lives, so it cannot be used to aim the app at a different helper than the installed one by accident, and while it is
/// in use the real installation is not consulted at all.
nonisolated enum HelperEndpoint: Equatable, Sendable {
    case installed
    case development(path: String)
    /// The variable was set but refused; the real helper is used.
    case rejected(path: String, why: String)

    static let variable = "GREED_HELPER_SOCKET"

    struct FileInfo: Equatable, Sendable {
        var isSocket: Bool
        var owner: UInt32
        var mode: UInt16
        /// st_dev and st_ino, so the installed socket is recognised whatever path leads to it. 0 when unknown.
        var device: Int64 = 0
        var inode: UInt64 = 0
    }

    /// The parent directory resolved through `..`, `//` and symlinks, with the final component appended as written (it is
    /// examined with lstat, never followed). nil when the parent does not exist or the last component is not a name.
    static func canonicalPath(_ path: String) -> String? {
        let leaf = (path as NSString).lastPathComponent
        guard !leaf.isEmpty, leaf != ".", leaf != ".." else { return nil }
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        guard realpath((path as NSString).deletingLastPathComponent, &buffer) != nil else { return nil }
        let parent = String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        return parent == "/" ? "/" + leaf : parent + "/" + leaf
    }

    static func resolve(
        environment: [String: String], currentUID: UInt32 = getuid(),
        stat lookup: (String) -> FileInfo? = HelperEndpoint.statFile,
        canonical: (String) -> String? = HelperEndpoint.canonicalPath
    ) -> HelperEndpoint {
        guard let given = environment[variable], !given.isEmpty else { return .installed }
        guard given.hasPrefix("/") else { return .rejected(path: given, why: "it is not an absolute path") }
        // Every check below is on the resolved path: `/tmp/../var/run/...`, `//var/run/...` and a symlinked directory all
        // reach the real helper's socket, which is owned by this user and mode 0600 like a dry-run one.
        guard let path = canonical(given) else { return .rejected(path: given, why: "nothing is there") }
        let protected = ["/var/run", "/private/var/run", "/Library", "/private/Library", "/System", "/usr", "/etc", "/private/etc"]
        if protected.contains(where: { path == $0 || path.hasPrefix($0 + "/") }) {
            return .rejected(path: given, why: "it is in a system location; only a dry-run helper in a private directory is accepted")
        }
        if path == HelperPaths.socket || path == canonical(HelperPaths.socket) {
            return .rejected(path: given, why: "it is the installed helper's socket")
        }
        guard let info = lookup(path) else { return .rejected(path: given, why: "nothing is there") }
        if info.inode != 0, let installed = lookup(HelperPaths.socket), installed.inode == info.inode, installed.device == info.device {
            return .rejected(path: given, why: "it is the installed helper's socket")
        }
        guard info.isSocket else { return .rejected(path: given, why: "it is not a socket") }
        guard info.owner == currentUID else { return .rejected(path: given, why: "it is not owned by you") }
        guard info.mode & 0o077 == 0 else { return .rejected(path: given, why: "other users can open it") }
        return .development(path: path)
    }

    static func statFile(_ path: String) -> FileInfo? {
        var st = Darwin.stat()
        guard lstat(path, &st) == 0 else { return nil }
        return FileInfo(isSocket: (st.st_mode & S_IFMT) == S_IFSOCK, owner: st.st_uid, mode: st.st_mode & 0o7777, device: Int64(st.st_dev), inode: UInt64(st.st_ino))
    }

    var socketPath: String {
        switch self {
        case .installed, .rejected: HelperPaths.socket
        case .development(let path): path
        }
    }
}
