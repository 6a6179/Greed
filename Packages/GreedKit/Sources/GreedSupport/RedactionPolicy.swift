import CryptoKit
import Foundation
import GreedProtocol

/// What may appear in logs. By default no hostnames, no addresses and no secrets: callers log counts and classes.
public struct RedactionPolicy: Sendable, Equatable {
    public enum Hostnames: Sendable, Equatable {
        case omit
        /// First 6 bytes of HMAC-SHA256(salt, lowercased host), hex. Stable within an install, not reversible by dictionary
        /// without the salt.
        case saltedHash(salt: [UInt8])
    }

    public var hostnames: Hostnames
    public var secrets: [String]

    public init(hostnames: Hostnames = .omit, secrets: [String] = []) {
        self.hostnames = hostnames
        self.secrets = secrets
    }

    public static let `default` = RedactionPolicy()

    public func hostLabel(_ host: String) -> String {
        switch hostnames {
        case .omit:
            return "host"
        case .saltedHash(let salt):
            let mac = HMAC<SHA256>.authenticationCode(for: Data(host.lowercased().utf8), using: SymmetricKey(data: salt))
            return "h:" + mac.prefix(6).map { String(format: "%02x", $0) }.joined()
        }
    }

    /// Addresses are never logged; the class is enough to see what kind of peer or target it was.
    public func addressLabel(_ address: IPAddress) -> String {
        "addr:" + AddressClass.classify(address).rawValue
    }

    public func targetLabel(_ target: Target) -> String {
        switch target.host {
        case .ip(let ip): addressLabel(ip)
        case .domain(let name): hostLabel(name)
        }
    }

    /// Replaces every registered secret in `text`.
    public func scrub(_ text: String) -> String {
        var out = text
        for secret in secrets where !secret.isEmpty {
            out = out.replacingOccurrences(of: secret, with: "[redacted]")
        }
        return out
    }
}
