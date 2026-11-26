import Darwin
import Foundation
import Synchronization

/// Origins that need socket options Network.framework does not expose (an abortive close, a tiny receive buffer).
/// Blocking BSD sockets with one thread per connection, which is fine for the handful of connections these tests use.
enum RawOrigin {
    static func start(_ behavior: LocalOrigin.Behavior) throws -> LocalOrigin {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = UInt32(0x7F00_0001).bigEndian
        addr.sin_port = 0
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bound == 0, listen(fd, 64) == 0 else {
            close(fd)
            throw POSIXError(.EADDRINUSE)
        }
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { _ = getsockname(fd, $0, &len) }
        }
        let port = UInt16(bigEndian: addr.sin_port)
        let stopped = Mutex(false)
        // The accept thread owns the listener and is the only one that closes it. Closing it from another thread would
        // leave this thread calling accept() on a number that may already belong to some other socket in the test run.
        let origin = LocalOrigin(port: port, behavior: behavior, stopper: { stopped.withLock { $0 = true } })

        // Non-blocking, so a connection that goes away between poll() and accept() cannot park the thread in accept().
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        let thread = Thread {
            defer { close(fd) }
            while true {
                var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                let ready = poll(&descriptor, 1, 50)
                if stopped.withLock({ $0 }) { return }
                guard ready > 0 else { continue }
                let client = accept(fd, nil, nil)
                if client < 0 { continue }
                // The accepted socket inherits the listener's non-blocking flag; the workers use blocking reads and writes.
                _ = fcntl(client, F_SETFL, fcntl(client, F_GETFL) & ~O_NONBLOCK)
                // The proxy may hang up while this side is still writing; that must be EPIPE here, not a SIGPIPE that ends
                // the whole test process.
                var on: Int32 = 1
                setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
                origin.update { $0.accepted += 1; $0.open += 1 }
                let worker = Thread {
                    serve(client, origin, behavior)
                    origin.update { $0.open -= 1 }
                }
                worker.stackSize = 256 * 1024
                worker.start()
            }
        }
        thread.start()
        return origin
    }

    private static func serve(_ fd: Int32, _ origin: LocalOrigin, _ behavior: LocalOrigin.Behavior) {
        switch behavior {
        case .resetter(let readBytes, let sendBytes, let seed):
            var buffer = [UInt8](repeating: 0, count: 4096)
            var got = 0
            while got < readBytes {
                let n = read(fd, &buffer, min(buffer.count, readBytes - got))
                if n <= 0 { break }
                got += n
            }
            origin.update { $0.bytesReceived += got }
            var gen = ByteGenerator(seed: seed)
            var remaining = sendBytes
            while remaining > 0 {
                let chunk = gen.next(min(8192, remaining))
                let n = chunk.withUnsafeBytes { write(fd, $0.baseAddress, chunk.count) }
                if n <= 0 { break }
                origin.update { $0.bytesSent += n }
                remaining -= n
            }
            // Linger of zero makes close() send RST instead of FIN.
            var linger = linger(l_onoff: 1, l_linger: 0)
            setsockopt(fd, SOL_SOCKET, SO_LINGER, &linger, socklen_t(MemoryLayout<linger>.size))
            close(fd)

        case .slowReader(let hold, let rate):
            var size: Int32 = 16 * 1024
            setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &size, socklen_t(MemoryLayout<Int32>.size))
            Thread.sleep(forTimeInterval: hold)
            var buffer = [UInt8](repeating: 0, count: 4096)
            let delay = Double(buffer.count) / Double(max(1, rate))
            while true {
                let n = read(fd, &buffer, buffer.count)
                if n <= 0 { break }
                origin.update { $0.bytesReceived += n }
                Thread.sleep(forTimeInterval: delay)
            }
            close(fd)

        default:
            close(fd)
        }
    }
}
