#if canImport(Darwin)
import Darwin
import Foundation

/// A small blocking client for the helper socket, for greedctl and for tests. The app can wrap it or write its own.
public final class HelperSocketClient: @unchecked Sendable {
    private var fd: Int32
    private var decoder = FrameDecoder()
    private var nextID = 1

    public init(socketPath: String, timeout: TimeInterval = 10) throws {
        var address = sockaddr_un()
        let bytes = Array(socketPath.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else {
            throw HelperProtocolError(.badRequest, "socket path too long")
        }
        fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw HelperProtocolError(.backendFailure, "socket: errno \(errno)") }
        var noSigPipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        var tv = timeval(tv_sec: Int(timeout), tv_usec: Int32((timeout - Double(Int(timeout))) * 1_000_000))
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            for (i, b) in bytes.enumerated() { raw[i] = b }
        }
        let rc = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard rc == 0 else {
            let e = errno
            Darwin.close(fd)
            fd = -1
            throw HelperProtocolError(.backendFailure, "connect: errno \(e)")
        }
    }

    deinit { close() }

    public func close() {
        if fd >= 0 {
            Darwin.close(fd)
            fd = -1
        }
    }

    /// Sends a request and waits for its reply.
    @discardableResult
    public func send(_ request: HelperRequest) throws -> HelperResponse {
        let id = nextID
        nextID += 1
        try sendRaw(try HelperEnvelope(id: id, request: request).encodedFrame())
        guard let response = try readResponse() else {
            throw HelperProtocolError(.backendFailure, "connection closed")
        }
        return response
    }

    public func sendRaw(_ bytes: Data) throws {
        var offset = 0
        try bytes.withUnsafeBytes { raw in
            while offset < raw.count {
                let n = Darwin.write(fd, raw.baseAddress!.advanced(by: offset), raw.count - offset)
                if n < 0 {
                    if errno == EINTR { continue }
                    throw HelperProtocolError(.backendFailure, "write: errno \(errno)")
                }
                offset += n
            }
        }
    }

    /// The next reply, or nil when the helper closed the connection.
    public func readResponse() throws -> HelperResponse? {
        var chunk = [UInt8](repeating: 0, count: 8192)
        while true {
            if let frame = try decoder.next() { return try HelperResponse.decode(frame) }
            let n = Darwin.read(fd, &chunk, chunk.count)
            if n == 0 { return nil }
            if n < 0 {
                if errno == EINTR { continue }
                if errno == EAGAIN || errno == EWOULDBLOCK { throw HelperProtocolError(.backendFailure, "timed out waiting for the helper") }
                if errno == ECONNRESET { return nil }
                throw HelperProtocolError(.backendFailure, "read: errno \(errno)")
            }
            decoder.append(Data(chunk[0..<n]))
        }
    }
}
#endif
