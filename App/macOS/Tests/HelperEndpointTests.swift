import Foundation
import GreedHelperProtocol
import Testing

@Suite struct HelperEndpointTests {
    static let me: UInt32 = 501
    static let goodSocket = HelperEndpoint.FileInfo(isSocket: true, owner: 501, mode: 0o600)

    static func resolve(_ path: String?, info: HelperEndpoint.FileInfo? = goodSocket) -> HelperEndpoint {
        let env = path.map { [HelperEndpoint.variable: $0] } ?? [:]
        return HelperEndpoint.resolve(environment: env, currentUID: me, stat: { _ in info }, canonical: { $0 })
    }

    @Test func unsetMeansTheInstalledHelper() {
        #expect(Self.resolve(nil) == .installed)
        #expect(Self.resolve("") == .installed)
        #expect(Self.resolve(nil).socketPath == HelperPaths.socket)
    }

    @Test func aPrivateSocketOfMineIsAccepted() {
        #expect(Self.resolve("/private/tmp/greed/h.sock") == .development(path: "/private/tmp/greed/h.sock"))
        #expect(Self.resolve("/private/tmp/greed/h.sock").socketPath == "/private/tmp/greed/h.sock")
    }

    @Test func refusals() {
        func why(_ endpoint: HelperEndpoint) -> String? { if case .rejected(_, let w) = endpoint { w } else { nil } }
        #expect(why(Self.resolve("relative.sock")) == "it is not an absolute path")
        #expect(why(Self.resolve(HelperPaths.socket)) != nil)
        #expect(why(Self.resolve("/var/run/other.sock"))?.contains("system location") == true)
        #expect(why(Self.resolve("/Library/x.sock"))?.contains("system location") == true)
        #expect(why(Self.resolve("/tmp/x.sock", info: nil)) == "nothing is there")
        #expect(why(Self.resolve("/tmp/x.sock", info: .init(isSocket: false, owner: 501, mode: 0o600))) == "it is not a socket")
        #expect(why(Self.resolve("/tmp/x.sock", info: .init(isSocket: true, owner: 0, mode: 0o600))) == "it is not owned by you")
        #expect(why(Self.resolve("/tmp/x.sock", info: .init(isSocket: true, owner: 501, mode: 0o666))) == "other users can open it")
        #expect(Self.resolve("/tmp/x.sock", info: nil).socketPath == HelperPaths.socket)
    }

    // MARK: canonical paths

    private func why(_ endpoint: HelperEndpoint) -> String? { if case .rejected(_, let w) = endpoint { w } else { nil } }

    @Test func dotDotAndDoubleSlashAreResolvedBeforeTheSystemLocationCheck() {
        for spelled in ["/tmp/../var/run/app.greed.helper.sock", "//var/run/app.greed.helper.sock", "/private/tmp/../../var/run/x.sock"] {
            let endpoint = HelperEndpoint.resolve(environment: [HelperEndpoint.variable: spelled], currentUID: Self.me, stat: { _ in Self.goodSocket }) { path in
                // What realpath() would give on a Mac, where /var is a symlink to /private/var.
                ["/tmp/../var/run/app.greed.helper.sock": "/private/var/run/app.greed.helper.sock", "//var/run/app.greed.helper.sock": "/private/var/run/app.greed.helper.sock", "/private/tmp/../../var/run/x.sock": "/private/var/run/x.sock"][path]
            }
            #expect(why(endpoint)?.contains("system location") == true, "\(spelled) was accepted")
        }
    }

    @Test func theInstalledSocketIsRecognisedByInodeEvenOnAnUnexpectedPath() {
        let installed = HelperEndpoint.FileInfo(isSocket: true, owner: 501, mode: 0o600, device: 7, inode: 4242)
        let endpoint = HelperEndpoint.resolve(
            environment: [HelperEndpoint.variable: "/Users/me/alias.sock"], currentUID: Self.me,
            stat: { $0 == HelperPaths.socket || $0 == "/Users/me/alias.sock" ? installed : nil }, canonical: { $0 })
        #expect(why(endpoint) == "it is the installed helper's socket")
    }

    @Test func aRealSymlinkedDirectoryPointingAtVarRunIsRefused() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("greed-ep-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let link = dir.appendingPathComponent("run").path
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: "/var/run")
        let spelled = link + "/app.greed.helper.sock"
        #expect(HelperEndpoint.canonicalPath(spelled) == "/private/var/run/app.greed.helper.sock")
        let endpoint = HelperEndpoint.resolve(environment: [HelperEndpoint.variable: spelled], currentUID: Self.me, stat: { _ in Self.goodSocket })
        #expect(why(endpoint)?.contains("system location") == true)
    }

    @Test func canonicalPathRejectsNamesThatAreNotAFile() {
        #expect(HelperEndpoint.canonicalPath("/private/tmp/..") == nil)
        #expect(HelperEndpoint.canonicalPath("/no/such/dir/x.sock") == nil)
    }
}
