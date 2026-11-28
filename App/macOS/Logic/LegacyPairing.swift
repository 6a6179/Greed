import Darwin
import Foundation

/// Earlier builds kept the phone's LAN token in `pairing.json`. Nothing reads it now, so the file is deleted at launch and
/// the old secret does not linger.
enum LegacyPairing {
    static let fileName = "pairing.json"

    static var defaultDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Greed", isDirectory: true)
    }

    /// Best effort. Only a regular file is removed: a link, a folder or anything else at that name is left alone, and so is
    /// everything when the folder itself is a link. Returns whether a file was removed.
    @discardableResult
    static func removeLeftover(in directory: URL = defaultDirectory) -> Bool {
        let folder = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard folder >= 0 else { return false }
        defer { close(folder) }
        var info = stat()
        guard fstatat(folder, fileName, &info, AT_SYMLINK_NOFOLLOW) == 0, (info.st_mode & S_IFMT) == S_IFREG else { return false }
        return unlinkat(folder, fileName, 0) == 0
    }
}
