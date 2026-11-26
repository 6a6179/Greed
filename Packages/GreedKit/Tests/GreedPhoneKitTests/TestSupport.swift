import Foundation
import Testing

/// A throwaway directory removed when the value goes away.
final class TempDirectory: Sendable {
    let url: URL

    init() {
        url = FileManager.default.temporaryDirectory.appendingPathComponent("greed-phonekit-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    deinit { try? FileManager.default.removeItem(at: url) }
}

/// A private `UserDefaults` domain.
func makeDefaults() -> (UserDefaults, String) {
    let name = "greed.test.\(UUID().uuidString)"
    return (UserDefaults(suiteName: name)!, name)
}

/// Everything that opens sockets runs one test at a time. The phone listener sets address reuse and the tests use
/// ephemeral ports, so a parallel loopback origin on the same port number could answer in the engine's place.
@Suite("Socket tests", .serialized)
enum SocketTests {}
