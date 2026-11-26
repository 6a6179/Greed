import AppKit
import Foundation

enum ChromeLauncher {
    static let bundleIdentifier = "com.google.Chrome"

    static func installedURL() -> URL? {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleIdentifier)
    }

    /// Chrome only honours a proxy flag in a fresh instance, so it gets a profile of its own. That also keeps the
    /// user's everyday profile out of the tunnel.
    static func profileDirectory() -> URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return support.appendingPathComponent("Greed", isDirectory: true).appendingPathComponent("Chrome", isDirectory: true)
    }

    static func arguments(port: UInt16, profile: URL = profileDirectory()) -> [String] {
        [
            "--proxy-server=socks5://127.0.0.1:\(port)",
            "--user-data-dir=\(profile.path)",
            "--no-first-run",
            "--no-default-browser-check",
        ]
    }

    static func launch(port: UInt16) async throws {
        guard let url = installedURL() else { throw CocoaError(.fileNoSuchFile) }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.arguments = arguments(port: port)
        configuration.createsNewApplicationInstance = true
        try await NSWorkspace.shared.openApplication(at: url, configuration: configuration)
    }
}

enum ProxyEnvironment {
    /// `socks5h` makes the client send host names to the proxy, so they resolve on the iPhone.
    static func text(port: UInt16) -> String {
        let url = "socks5h://127.0.0.1:\(port)"
        return """
        export ALL_PROXY=\(url)
        export all_proxy=\(url)
        export HTTPS_PROXY=\(url)
        export https_proxy=\(url)
        export HTTP_PROXY=\(url)
        export http_proxy=\(url)
        export NO_PROXY=localhost,127.0.0.1,::1
        export no_proxy=localhost,127.0.0.1,::1
        """
    }
}
