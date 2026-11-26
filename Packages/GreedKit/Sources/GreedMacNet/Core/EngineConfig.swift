#if os(macOS)
import Foundation
import GreedHelperProtocol

/// The engine's YAML. It is a compiled-in template with the SOCKS port as the only variable; nothing from a client
/// reaches it. Every key was checked against `Vendor/hev-socks5-tunnel/src/hev-config.c` at the pinned commit.
public enum EngineConfig {
    public static func render(socksPort: UInt16) -> String {
        """
        tunnel:
          mtu: \(TunnelAddressing.mtu)
        socks5:
          address: 127.0.0.1
          port: \(socksPort)
          udp: 'tcp'
        mapdns:
          address: \(TunnelAddressing.dnsV4)
          port: 53
          network: 198.19.0.0
          netmask: 255.255.0.0
          cache-size: 16384
        misc:
          connect-timeout: 10000
          tcp-read-write-timeout: 300000
          udp-read-write-timeout: 60000
          max-session-count: 4096
          limit-nofile: 16384
          log-file: stderr
          log-level: warn

        """
    }

    /// What greed-tun reads from stdin: a 4-byte big-endian length, then the YAML.
    public static func frame(_ yaml: String) -> Data {
        let body = Data(yaml.utf8)
        var out = Data()
        let n = UInt32(body.count)
        out.append(UInt8(truncatingIfNeeded: n >> 24))
        out.append(UInt8(truncatingIfNeeded: n >> 16))
        out.append(UInt8(truncatingIfNeeded: n >> 8))
        out.append(UInt8(truncatingIfNeeded: n))
        out.append(body)
        return out
    }
}
#endif
