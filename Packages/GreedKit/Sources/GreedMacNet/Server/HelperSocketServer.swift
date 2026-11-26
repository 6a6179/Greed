#if os(macOS)
import Darwin
import Dispatch
import Foundation
import GreedHelperProtocol

/// Accepts connections on the helper socket and feeds whole frames to a `HelperService`. Everything runs on one serial
/// queue, which is also the queue the service's clock fires on.
public final class HelperSocketServer: @unchecked Sendable {
    private final class Connection {
        let fd: Int32
        let source: any DispatchSourceRead
        var decoder = FrameDecoder()
        var sessionID: SessionID

        init(fd: Int32, source: any DispatchSourceRead, sessionID: SessionID) {
            self.fd = fd
            self.source = source
            self.sessionID = sessionID
        }
    }

    private let listenFD: Int32
    private let queue: DispatchQueue
    private let service: HelperService
    private let credentials: any PeerCredentialReading
    private let log: HelperLog
    private var acceptSource: (any DispatchSourceRead)?
    private var connection: Connection?

    public init(listenFD: Int32, queue: DispatchQueue, service: HelperService, credentials: any PeerCredentialReading, log: @escaping HelperLog) {
        self.listenFD = listenFD
        self.queue = queue
        self.service = service
        self.credentials = credentials
        self.log = log
        service.onSessionClosedByHelper = { [weak self] id in self?.closeIfCurrent(id) }
    }

    /// True when a client is already waiting in the accept queue (launchd started us for it).
    public func hasPendingConnection() -> Bool {
        var descriptor = pollfd(fd: listenFD, events: Int16(POLLIN), revents: 0)
        return poll(&descriptor, 1, 0) > 0 && descriptor.revents & Int16(POLLIN) != 0
    }

    public func start() {
        _ = fcntl(listenFD, F_SETFL, fcntl(listenFD, F_GETFL) | O_NONBLOCK)
        let source = DispatchSource.makeReadSource(fileDescriptor: listenFD, queue: queue)
        source.setEventHandler { [weak self] in self?.acceptReady() }
        source.resume()
        acceptSource = source
    }

    /// - Parameter listenerReleased: runs once the accept source has let go of the listening descriptor. Whoever owns
    ///   that descriptor must not close it before then: a number that is reused while a dispatch source still watches it
    ///   can leave the next source on that number without events.
    public func stop(listenerReleased: (@Sendable () -> Void)? = nil) {
        if let acceptSource {
            if let listenerReleased { acceptSource.setCancelHandler(handler: listenerReleased) }
            acceptSource.cancel()
        } else {
            listenerReleased?()
        }
        acceptSource = nil
        closeConnection()
    }

    // MARK: Accept

    private func acceptReady() {
        while true {
            let fd = accept(listenFD, nil, nil)
            if fd < 0 { return }
            _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
            _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
            var noSigPipe: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

            guard let peer = try? credentials.read(fd: fd) else {
                log("could not read peer credentials; dropping the connection")
                close(fd)
                continue
            }
            switch service.connect(peer: peer) {
            case .rejected(let response):
                send(response, on: fd)
                close(fd)
            case .accepted(let id):
                closeConnection()
                install(fd: fd, sessionID: id)
            }
        }
    }

    private func install(fd: Int32, sessionID: SessionID) {
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        let conn = Connection(fd: fd, source: source, sessionID: sessionID)
        source.setEventHandler { [weak self, weak conn] in
            guard let self, let conn else { return }
            self.readable(conn)
        }
        source.setCancelHandler { close(fd) }
        connection = conn
        source.resume()
    }

    // MARK: Read

    private func readable(_ conn: Connection) {
        guard connection === conn else { return }
        var buffer = [UInt8](repeating: 0, count: 16 * 1024)
        let n = read(conn.fd, &buffer, buffer.count)
        if n < 0 {
            if errno == EAGAIN || errno == EINTR { return }
            return peerGone(conn)
        }
        if n == 0 { return peerGone(conn) }
        conn.decoder.append(Data(buffer[0..<n]))

        while true {
            let frame: Data?
            do {
                frame = try conn.decoder.next()
            } catch {
                let e = error as? HelperProtocolError ?? HelperProtocolError(.badFrame, "bad frame")
                log("closing a connection after a bad frame: \(e.code.rawValue)")
                send(HelperResponse(id: nil, error: HelperErrorBody(code: e.code, message: e.message)), on: conn.fd)
                return peerGone(conn)
            }
            guard let frame else { return }
            guard handle(frame, on: conn) else { return }
        }
    }

    /// Returns false when the connection was closed.
    private func handle(_ frame: Data, on conn: Connection) -> Bool {
        let envelope: HelperEnvelope
        do {
            envelope = try HelperRequestParser.parse(frame)
        } catch {
            let e = error as? HelperProtocolError ?? HelperProtocolError(.badRequest, "bad request")
            send(HelperResponse(id: e.requestID, error: HelperErrorBody(code: e.code, message: e.message)), on: conn.fd)
            return true
        }
        let reply = service.handle(session: conn.sessionID, envelope: envelope)
        let sent = send(reply.response, on: conn.fd)
        if reply.closeSession || !sent {
            // The service already ended its side of the session. A write failure means the client is gone.
            if !reply.closeSession { service.disconnect(session: conn.sessionID) }
            closeConnection(conn)
            reply.afterReply?()
            return false
        }
        return true
    }

    private func peerGone(_ conn: Connection) {
        guard connection === conn else { return }
        service.disconnect(session: conn.sessionID)
        closeConnection(conn)
    }

    // MARK: Close and write

    private func closeIfCurrent(_ id: SessionID) {
        if let conn = connection, conn.sessionID == id { closeConnection(conn) }
    }

    private func closeConnection(_ conn: Connection? = nil) {
        guard let current = connection, conn == nil || conn === current else { return }
        connection = nil
        current.source.cancel()
    }

    @discardableResult
    private func send(_ response: HelperResponse, on fd: Int32) -> Bool {
        guard let frame = try? response.encodedFrame() else { return false }
        var offset = 0
        let deadline = Date().addingTimeInterval(2)
        return frame.withUnsafeBytes { raw in
            while offset < raw.count {
                let n = write(fd, raw.baseAddress!.advanced(by: offset), raw.count - offset)
                if n > 0 {
                    offset += n
                } else if n < 0 && errno == EINTR {
                    continue
                } else if n < 0 && errno == EAGAIN, deadline.timeIntervalSinceNow > 0 {
                    var descriptor = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                    _ = poll(&descriptor, 1, 200)
                } else {
                    return false
                }
            }
            return true
        }
    }
}
#endif
