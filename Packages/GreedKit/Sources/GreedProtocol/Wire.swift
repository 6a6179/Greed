/// Shared constants for the phone proxy, the Mac forwarder and the control API.
/// Nothing else in the repo hard-codes these values.
public enum Wire {
    public static let apiVersion = 1

    public static let phoneProxyPort: UInt16 = 41080
    public static let macForwarderPort: UInt16 = 47080

    /// The iPhone's interface for the Wi-Fi network it has joined (its hotspot is a bridge). The phone refuses peers that
    /// arrive on it, and the Mac does not dial addresses the phone lists on it.
    public static let joinedWifiInterface = "en0"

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
        /// How long a connection held over a cap may take to say what it wants before it is cut.
        public static let refusingDeadline: Double = 2

        public static let sessionCap = 512
        public static let handshakingCap = 128

        public static let relayChunk = 128 * 1024

        public static let socks4FieldCap = 255
        public static let domainCap = 253
    }

    public enum SOCKS {
        public static let version5: UInt8 = 0x05
        public static let version4: UInt8 = 0x04
    }
}
