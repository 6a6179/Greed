#if os(macOS)
import Darwin
import Foundation

/// A DNS A query and the parts of a reply the readiness check needs.
public enum DNSMessage {
    public static let probeName = "probe.greed.invalid"

    public static func buildQuery(id: UInt16, name: String = probeName) -> [UInt8] {
        var out: [UInt8] = [UInt8(id >> 8), UInt8(id & 0xff), 0x01, 0x00, 0, 1, 0, 0, 0, 0, 0, 0]
        for label in name.split(separator: ".") {
            let bytes = Array(label.utf8)
            out.append(UInt8(bytes.count))
            out.append(contentsOf: bytes)
        }
        out.append(0)
        out.append(contentsOf: [0, 1, 0, 1])
        return out
    }

    /// The first A record of a successful reply to the query with `id`, as dotted text. Nil for anything else.
    public static func firstARecord(in packet: [UInt8], id: UInt16) -> String? {
        guard packet.count >= 12, packet[0] == UInt8(id >> 8), packet[1] == UInt8(id & 0xff) else { return nil }
        guard packet[2] & 0x80 != 0, packet[3] & 0x0f == 0 else { return nil }
        let questions = Int(packet[4]) << 8 | Int(packet[5])
        let answers = Int(packet[6]) << 8 | Int(packet[7])
        var offset = 12

        func skipName() -> Bool {
            while offset < packet.count {
                let length = Int(packet[offset])
                if length == 0 { offset += 1; return true }
                if length & 0xC0 == 0xC0 { offset += 2; return offset <= packet.count }
                if length & 0xC0 != 0 { return false }
                offset += 1 + length
            }
            return false
        }

        for _ in 0..<questions {
            guard skipName(), offset + 4 <= packet.count else { return nil }
            offset += 4
        }
        for _ in 0..<answers {
            guard skipName(), offset + 10 <= packet.count else { return nil }
            let type = Int(packet[offset]) << 8 | Int(packet[offset + 1])
            let length = Int(packet[offset + 8]) << 8 | Int(packet[offset + 9])
            offset += 10
            guard offset + length <= packet.count else { return nil }
            if type == 1, length == 4 {
                return packet[offset..<offset + 4].map(String.init).joined(separator: ".")
            }
            offset += length
        }
        return nil
    }
}

public struct UDPDNSProbe: DNSProbing {
    public var port: UInt16

    public init(port: UInt16 = 53) { self.port = port }

    public func queryFakeIP(server: String, timeout: Double) throws -> String {
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { throw BackendError("DNS probe socket: errno \(errno)") }
        defer { close(fd) }

        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        guard inet_pton(AF_INET, server, &address.sin_addr) == 1 else { throw BackendError("DNS probe: bad server address") }
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard connected == 0 else { throw BackendError("DNS probe connect: errno \(errno)") }

        let id = UInt16.random(in: 1...UInt16.max)
        let query = DNSMessage.buildQuery(id: id)
        let deadline = Date().addingTimeInterval(timeout)
        // UDP can be dropped while the engine is still starting, so ask again every 400 ms.
        while Date() < deadline {
            _ = query.withUnsafeBytes { send(fd, $0.baseAddress, $0.count, 0) }
            let waitUntil = min(deadline, Date().addingTimeInterval(0.4))
            while Date() < waitUntil {
                var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                let millis = Int32(max(1, waitUntil.timeIntervalSinceNow * 1000))
                guard poll(&descriptor, 1, millis) > 0 else { continue }
                var buffer = [UInt8](repeating: 0, count: 1500)
                let n = recv(fd, &buffer, buffer.count, 0)
                if n > 0, let answer = DNSMessage.firstARecord(in: Array(buffer[0..<n]), id: id) { return answer }
            }
        }
        throw BackendError("no DNS answer from \(server) within \(timeout) s")
    }
}
#endif
