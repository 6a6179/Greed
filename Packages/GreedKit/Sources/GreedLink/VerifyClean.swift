#if os(macOS)
import Darwin
import Foundation
import GreedMacNet

/// Verify-clean: capture the Mac's proxy, DNS, routing and Greed-marked dynamic-store state, and compare it with an
/// earlier capture. Everything here is read-only; nothing in it can change the network.
public struct NetStateSnapshot: Codable, Sendable, Equatable {
    public var proxy: String
    public var dns: String
    public var routes: [String]
    public var greedKeys: [String]
    public var capturedAt: Date

    public init(proxy: String, dns: String, routes: [String], greedKeys: [String], capturedAt: Date = Date()) {
        self.proxy = proxy
        self.dns = dns
        self.routes = routes
        self.greedKeys = greedKeys
        self.capturedAt = capturedAt
    }

    init(_ snapshot: NetSnapshot, capturedAt: Date = Date()) {
        self.init(proxy: snapshot.proxy, dns: snapshot.dns, routes: snapshot.routes, greedKeys: snapshot.greedKeys, capturedAt: capturedAt)
    }

    var core: NetSnapshot { NetSnapshot(proxy: proxy, dns: dns, routes: routes, greedKeys: greedKeys) }
}

public struct VerifyCleanReport: Sendable, Equatable {
    public var differences: [String]
    public var isClean: Bool { differences.isEmpty }
}

public enum VerifyClean {
    /// Reads the real machine: `scutil --proxy`, `scutil --dns`, `netstat -rn`, and the dynamic store, as an ordinary user.
    public static func capture(commands: (any CommandRunning)? = nil, store: (any DynamicStoring)? = nil) throws -> NetStateSnapshot {
        let runner: any CommandRunning = commands ?? ProcessCommandRunner(scope: .readOnly)
        let backend: any DynamicStoring = try store ?? SCDynamicStoreBackend(name: "greedctl")
        return NetStateSnapshot(try NetSnapshot.capture(commands: runner, store: backend))
    }

    public static func compare(before: NetStateSnapshot, after: NetStateSnapshot) -> VerifyCleanReport {
        VerifyCleanReport(differences: NetSnapshot.diff(before: before.core, after: after.core))
    }

    public static func write(_ snapshot: NetStateSnapshot, to path: String) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        let data = try encoder.encode(snapshot)
        // The capture can hold DNS server addresses and search domains; keep it private.
        let fd = open(path, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteNoPermission) }
        defer { close(fd) }
        fchmod(fd, 0o600)
        let written = data.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
        guard written == data.count else { throw CocoaError(.fileWriteUnknown) }
    }

    public static func read(from path: String) throws -> NetStateSnapshot {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(NetStateSnapshot.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
    }
}
#endif
