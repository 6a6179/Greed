import CryptoKit
import Foundation

/// Shared secret for the LAN leg: 32 random bytes. It never appears in descriptions or logs.
public struct AuthToken: Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible {
    public let bytes: [UInt8]

    public init?(bytes: some Collection<UInt8>) {
        guard bytes.count == Wire.Auth.tokenLength else { return nil }
        self.bytes = Array(bytes)
    }

    public static func generate() -> AuthToken {
        let key = SymmetricKey(size: .bits256)
        return AuthToken(bytes: key.withUnsafeBytes { Array($0) })!
    }

    public init?(base64URL text: String) {
        var s = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while s.count % 4 != 0 { s += "=" }
        guard let data = Data(base64Encoded: s) else { return nil }
        self.init(bytes: data)
    }

    public var base64URL: String {
        Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    public static func == (lhs: AuthToken, rhs: AuthToken) -> Bool {
        // Not on a secret-dependent timing path in practice, but there is no reason to leak either.
        lhs.bytes.count == rhs.bytes.count && zip(lhs.bytes, rhs.bytes).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }

    public var description: String { "AuthToken(redacted)" }
    public var debugDescription: String { "AuthToken(redacted)" }
}

/// HMAC challenge-response for peers that are not on loopback.
///
/// The phone sends `Wire.Auth.magic` followed by a fresh 16-byte nonce. The client answers with
/// `HMAC-SHA256(key: token, message: nonce || instanceID || "greed-v1")`. A fresh nonce per connection means a captured
/// response is useless on any other connection.
public enum LANAuth {
    public static func makeNonce() -> [UInt8] {
        SymmetricKey(size: SymmetricKeySize(bitCount: Wire.Auth.nonceLength * 8)).withUnsafeBytes { Array($0) }
    }

    public static func challenge(nonce: [UInt8]) -> [UInt8] {
        Wire.Auth.magic + nonce
    }

    public static func response(token: AuthToken, nonce: [UInt8], instanceID: String) -> [UInt8] {
        Array(HMAC<SHA256>.authenticationCode(for: message(nonce: nonce, instanceID: instanceID), using: SymmetricKey(data: token.bytes)))
    }

    /// Constant-time comparison.
    public static func verify(response: [UInt8], token: AuthToken, nonce: [UInt8], instanceID: String) -> Bool {
        guard response.count == Wire.Auth.responseLength else { return false }
        return HMAC<SHA256>.isValidAuthenticationCode(
            response, authenticating: message(nonce: nonce, instanceID: instanceID), using: SymmetricKey(data: token.bytes)
        )
    }

    private static func message(nonce: [UInt8], instanceID: String) -> Data {
        Data(nonce) + Data(instanceID.utf8) + Data(Wire.Auth.context.utf8)
    }
}

/// Phone side of one connection's challenge. Send `challengeBytes`, then feed it what the client writes back.
/// Bytes after the 32-byte response are the start of the proxy handshake and are returned, not dropped.
public struct LANAuthServer: Sendable {
    public enum Outcome: Sendable, Equatable {
        case needMore
        case authenticated(residual: [UInt8])
        case failed
    }

    private let token: AuthToken
    private let instanceID: String
    public let nonce: [UInt8]
    private var buffer: [UInt8] = []
    private var done = false

    public init(token: AuthToken, instanceID: String, nonce: [UInt8] = LANAuth.makeNonce()) {
        self.token = token
        self.instanceID = instanceID
        self.nonce = nonce
    }

    public var challengeBytes: [UInt8] { LANAuth.challenge(nonce: nonce) }

    public mutating func receive<C: Collection>(_ bytes: C) -> Outcome where C.Element == UInt8 {
        if done { return .failed }
        buffer.append(contentsOf: bytes)
        guard buffer.count >= Wire.Auth.responseLength else { return .needMore }
        done = true
        let response = Array(buffer[0..<Wire.Auth.responseLength])
        let residual = Array(buffer[Wire.Auth.responseLength...])
        buffer = []
        guard LANAuth.verify(response: response, token: token, nonce: nonce, instanceID: instanceID) else { return .failed }
        return .authenticated(residual: residual)
    }
}
