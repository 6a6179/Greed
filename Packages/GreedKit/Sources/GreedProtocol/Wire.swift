/// Shared constants for the phone proxy, the Mac forwarder and the control API.
/// Nothing else in the repo hard-codes these values.
public enum Wire {
    public static let apiVersion = 1

    public static let phoneProxyPort: UInt16 = 41080
    public static let macForwarderPort: UInt16 = 47080

    /// Every control route lives under this prefix.
    public static let controlPathPrefix = "/greed/v1/"

    public static let controlHeaderName = "X-Greed"
    public static let controlHeaderValue = "1"

    /// Host part (port ignored, compared case-insensitively) a control request may carry.
    public static let controlAllowedHosts: [String] = ["127.0.0.1", "localhost", "[::1]"]

    /// Names of response headers the control API sets. CORS headers are never emitted.
    public static let controlContentType = "application/json"

    public enum Limits {
        /// Bytes the handshake machine will accumulate while it looks for a complete header.
        public static let handshakeBufferCap = 16 * 1024
        /// Largest control request body the machine will wait for after the header.
        public static let controlBodyCap = 64 * 1024
        public static let maxHeaderCount = 100
        public static let maxRequestLineLength = 8 * 1024

        public static let handshakeDeadline: Double = 10
        public static let connectTimeout: Double = 15
        public static let lanAuthDeadline: Double = 2

        public static let sessionCap = 512
        public static let nonLoopbackSessionCap = 64
        public static let handshakingCap = 128

        public static let relayChunk = 128 * 1024

        /// `LanAccess.open` is never persisted and lapses after this long.
        public static let openLanLifetime: Double = 3600

        public static let socks4FieldCap = 255
        public static let domainCap = 253
    }

    /// LAN challenge-response framing. The phone speaks first.
    public enum Auth {
        /// `A7 'G' 'R' 'D' 01`: first byte is outside ASCII so no proxy protocol or HTTP method can be mistaken for it.
        public static let magic: [UInt8] = [0xA7, 0x47, 0x52, 0x44, 0x01]
        public static let nonceLength = 16
        public static let tokenLength = 32
        public static let responseLength = 32
        /// Domain separator mixed into the MAC.
        public static let context = "greed-v1"
    }

    public enum SOCKS {
        public static let version5: UInt8 = 0x05
        public static let version4: UInt8 = 0x04
    }
}
