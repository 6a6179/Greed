import Foundation

/// Two throwaway self-signed certificates, subject CN "Greed Test Certificate", made with /usr/bin/openssl (ECDSA P-256,
/// private keys discarded). Each one's notAfter is what `openssl x509 -inform DER -noout -enddate` printed for it.
public enum TestCertificates {
    public struct Sample: Sendable {
        public var der: Data
        /// What `openssl x509 -enddate` printed, for the record.
        public var opensslEndDate: String
        /// The same instant as Unix time.
        public var notAfter: TimeInterval
        public var notBefore: TimeInterval
    }

    /// notAfter before 2050, so it is encoded as UTCTime.
    public static let utcTime = Sample(
        der: Data(base64Encoded: "MIIBMTCB2AIJAOogWcnvf44BMAoGCCqGSM49BAMCMCExHzAdBgNVBAMMFkdyZWVkIFRlc3QgQ2VydGlmaWNhdGUwHhcNMjYxMTI2MDgyNDI3WhcNMzEwMTA0MDgyNDI3WjAhMR8wHQYDVQQDDBZHcmVlZCBUZXN0IENlcnRpZmljYXRlMFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEO5T7TtfAa0z1o29s8COMaYUwbbVCZDI0ghX9GAV3Exv/4Z7QHgmZrR5zt4tpSlX+vpR615mN+yxIjEZV8SUf9DAKBggqhkjOPQQDAgNIADBFAiEAgbkJm4WQNq6M0ioAydqnMBtpyL4j+JToLOPSkAdmiy4CIGHMPp0GqWYvNJwEJN5GxhMogWuLmPt34tU1E7QtGpkx")!,
        opensslEndDate: "Jan  4 08:24:27 2031 GMT", notAfter: 1_925_281_467, notBefore: 1_795_681_467)

    /// notAfter after 2050, so it is encoded as GeneralizedTime (notBefore is still UTCTime).
    public static let generalizedTime = Sample(
        der: Data(base64Encoded: "MIIBMzCB2gIJALfVSRt5WcKBMAoGCCqGSM49BAMCMCExHzAdBgNVBAMMFkdyZWVkIFRlc3QgQ2VydGlmaWNhdGUwIBcNMjYxMTI2MDgyNDI3WhgPMjA1MjExMjkwODI0MjdaMCExHzAdBgNVBAMMFkdyZWVkIFRlc3QgQ2VydGlmaWNhdGUwWTATBgcqhkjOPQIBBggqhkjOPQMBBwNCAARUYyKl8PN8zEYAA2BEy/uyVM6vmlNVcxikErX2OcJXRyhbmqKVfWfFPS2Y3yMJQ8cETjJA4J049eSE2NrLvzTUMAoGCCqGSM49BAMCA0gAMEUCIDhE33YH0i3qQbK0dM66qT1XteGVdYH4JmquaeVPCeNYAiEA9ROw1BnZtqIR7rVUqSfASQ5a70OGjU/seu/WLdki4ZA=")!,
        opensslEndDate: "Nov 29 08:24:27 2052 GMT", notAfter: 2_616_481_467, notBefore: 1_795_681_467)
}
