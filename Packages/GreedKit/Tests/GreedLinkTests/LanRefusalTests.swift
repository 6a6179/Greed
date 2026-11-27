import Darwin
import Foundation
import GreedProtocol
import Network
import Synchronization
import Testing

@testable import GreedLink

/// A phone that sends the challenge and then ends the connection in a chosen way, on a plain loopback socket so the way
/// it ends is exact. It never checks the answer: the point is what the Mac makes of each ending.
final class ChallengeEndingPhone: Sendable {
    enum Ending: Sendable {
        /// Reads the answer and the request, then closes in order.
        case closeAfterRequest
        /// Reads the answer and the request, then resets.
        case resetAfterRequest
        /// Reads the answer and resets at once, before the request is read.
        case resetAfterAnswer
        /// Reads the answer and then says nothing.
        case silentAfterAnswer
        /// Sends only the start of the greeting and resets.
        case resetInsideGreeting
        /// Sends the start of a response and resets.
        case resetInsideResponse
        /// Answers the request with a server error.
        case serverError
    }

    let port: UInt16
    private let listener: Int32
    private let stopped = Mutex(false)
    private let finished = Mutex(false)
    private let listenerClosed = Mutex(false)
    private let clients = Mutex<[Int32]>([])

    init(_ ending: Ending) throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw TestFailure("socket failed") }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = UInt32(0x7F00_0001).bigEndian
        address.sin_port = 0
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bound == 0, listen(fd, 4) == 0 else { close(fd); throw TestFailure("bind or listen failed") }
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
        }
        listener = fd
        port = UInt16(bigEndian: address.sin_port)
        let thread = Thread { [self] in acceptLoop(ending) }
        thread.start()
    }

    /// True once the phone has done what the ending says, including closing the connection.
    var done: Bool { finished.withLock { $0 } }

    /// Ends the phone and waits until its listening socket is closed. Descriptors are closed only by the phone's own
    /// thread, once each, so a number the system has handed out again is never closed by mistake.
    func stop() {
        stopped.withLock { $0 = true }
        clients.withLock { for fd in $0 { shutdown(fd, SHUT_RDWR) } }
        for _ in 0..<200 where !listenerClosed.withLock({ $0 }) { Thread.sleep(forTimeInterval: 0.01) }
    }

    func candidate() -> LinkCandidate {
        LinkCandidate(host: "127.0.0.1", interface: nil, origin: .manual, port: port)
    }

    var pairing: PairRecord {
        PairRecord(instanceID: "refusal-test-instance", token: AuthToken.generate().base64URL, port: port, addresses: [])
    }

    private func acceptLoop(_ ending: Ending) {
        defer {
            close(listener)
            listenerClosed.withLock { $0 = true }
        }
        while !stopped.withLock({ $0 }) {
            var poller = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
            guard poll(&poller, 1, 100) > 0 else { continue }
            let client = accept(listener, nil, nil)
            guard client >= 0 else { continue }
            clients.withLock { $0.append(client) }
            var timeout = timeval(tv_sec: 5, tv_usec: 0)
            setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
            var quiet: Int32 = 1
            setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &quiet, socklen_t(MemoryLayout<Int32>.size))
            serve(client, ending)
            release(client)
            return
        }
    }

    private func serve(_ fd: Int32, _ ending: Ending) {
        let greeting = Wire.Auth.magic + [UInt8](repeating: 7, count: Wire.Auth.nonceLength)
        if case .resetInsideGreeting = ending {
            write(fd, Array(greeting.prefix(Wire.Auth.magic.count)))
            reset(fd)
            return
        }
        write(fd, greeting)
        guard readExactly(fd, Wire.Auth.responseLength) else { return }
        switch ending {
        case .resetAfterAnswer:
            reset(fd)
        case .silentAfterAnswer:
            finished.withLock { $0 = true }
            // The request is read and ignored; the connection stays open until the phone is stopped.
            var byte: UInt8 = 0
            while read(fd, &byte, 1) > 0 {}
        case .closeAfterRequest:
            readRequest(fd)
            release(fd)
            finished.withLock { $0 = true }
        case .resetAfterRequest:
            readRequest(fd)
            reset(fd)
        case .resetInsideResponse:
            readRequest(fd)
            write(fd, Array("HTTP/1.1 200 OK\r\nContent-Length: 100\r\n\r\nabc".utf8))
            Thread.sleep(forTimeInterval: 0.5)
            reset(fd)
        case .serverError:
            readRequest(fd)
            write(fd, Array("HTTP/1.1 500 Internal Server Error\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8))
            Thread.sleep(forTimeInterval: 0.05)
            release(fd)
            finished.withLock { $0 = true }
        case .resetInsideGreeting:
            break
        }
    }

    /// Closing with a linger of zero sends a reset instead of an orderly close.
    private func reset(_ fd: Int32) {
        var linger = linger(l_onoff: 1, l_linger: 0)
        setsockopt(fd, SOL_SOCKET, SO_LINGER, &linger, socklen_t(MemoryLayout<linger>.size))
        release(fd)
        finished.withLock { $0 = true }
    }

    /// Closes an accepted connection, once.
    private func release(_ fd: Int32) {
        let owned = clients.withLock { list -> Bool in
            guard let index = list.firstIndex(of: fd) else { return false }
            list.remove(at: index)
            return true
        }
        if owned { close(fd) }
    }

    private func write(_ fd: Int32, _ bytes: [UInt8]) {
        _ = bytes.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, bytes.count) }
    }

    private func readExactly(_ fd: Int32, _ count: Int) -> Bool {
        var buffer = [UInt8](repeating: 0, count: count)
        var got = 0
        while got < count {
            let n = buffer.withUnsafeMutableBytes { read(fd, $0.baseAddress! + got, count - got) }
            if n <= 0 { return false }
            got += n
        }
        return true
    }

    /// Reads up to the blank line that ends the request head, so nothing is left unread when the phone closes.
    private func readRequest(_ fd: Int32) {
        var seen: [UInt8] = []
        var byte: UInt8 = 0
        while !seen.suffix(4).elementsEqual([13, 10, 13, 10]) {
            if read(fd, &byte, 1) <= 0 { return }
            seen.append(byte)
        }
    }
}

extension LinkTests {
    /// What the Mac makes of the phone ending a connection after the challenge was answered. A phone refuses a wrong
    /// answer by dropping the connection, and the system reports a drop in several ways depending on timing.
    @Suite struct LanRefusalTests {
        private func probe(_ ending: ChallengeEndingPhone.Ending, requestDeadline: Double = 4) async throws -> LanProbeOutcome {
            let phone = try ChallengeEndingPhone(ending)
            defer { phone.stop() }
            return await LanProber(pairing: phone.pairing, requestDeadline: requestDeadline).probe(phone.candidate()).outcome
        }

        private func expectRejected(_ outcome: LanProbeOutcome) {
            guard case .rejected = outcome else {
                Issue.record("expected rejected, got \(outcome.summary)")
                return
            }
        }

        private func expectFailed(_ outcome: LanProbeOutcome) {
            guard case .failed = outcome else {
                Issue.record("expected failed, got \(outcome.summary)")
                return
            }
        }

        @Test func aPhoneThatClosesInOrderAfterTheAnswerHasRefused() async throws {
            expectRejected(try await probe(.closeAfterRequest))
        }

        @Test func aPhoneThatResetsAfterTheRequestHasRefused() async throws {
            expectRejected(try await probe(.resetAfterRequest))
        }

        @Test func aPhoneThatResetsRightAfterTheAnswerHasRefused() async throws {
            expectRejected(try await probe(.resetAfterAnswer))
        }

        /// The reset is already known to the Mac when it writes the request, so the write is what fails. Which error the
        /// system reports for that write is its own choice (not connected or broken pipe), so the test only needs the
        /// reset to have arrived first.
        /// Asks for the status on a stream whose phone answered the challenge and then reset it, with the request held
        /// back until the reset has arrived, and returns what the client threw.
        private func statusErrorAfterAResetIsKnown(readsHangUpAsClosed: Bool) async throws -> PhoneClientError? {
            let phone = try ChallengeEndingPhone(.resetAfterAnswer)
            defer { phone.stop() }
            let pairing = phone.pairing
            let candidate = phone.candidate()
            var client = PhoneClient(dialer: PhoneDialer(label: "reset first") { queue in
                let connection = try await TCPLink.connect(
                    to: candidate, token: pairing.authToken!, instanceID: pairing.instanceID, resolver: NoInterfaces(), queue: queue,
                    connectTimeout: 3, authDeadline: 3
                )
                for _ in 0..<200 where !phone.done { try await Task.sleep(for: .milliseconds(10)) }
                try await Task.sleep(for: .milliseconds(300))
                return connection
            }, deadline: 4, silenceDeadline: 4)
            client.readsHangUpAsClosed = readsHangUpAsClosed
            do {
                _ = try await client.status()
                return nil
            } catch let error as PhoneClientError {
                return error
            }
        }

        @Test func aResetThatIsKnownBeforeTheRequestIsWrittenIsAClosedConnection() async throws {
            let error = try await statusErrorAfterAResetIsKnown(readsHangUpAsClosed: true)
            #expect(error == .closedWithoutResponse, "\(String(describing: error))")
        }

        @Test func theSameResetOnAStreamThatWasNotAuthenticatedStaysAFailure() async throws {
            // The cable's stream is not authenticated first, so there a hang-up is trouble with the transport.
            let error = try await statusErrorAfterAResetIsKnown(readsHangUpAsClosed: false)
            guard case .dial(.socketUnavailable) = error else {
                Issue.record("expected an unreachable socket, got \(String(describing: error))")
                return
            }
        }

        @Test func aPhoneThatStaysSilentAfterTheAnswerHasNotRefused() async throws {
            expectFailed(try await probe(.silentAfterAnswer, requestDeadline: 0.4))
        }

        @Test func aResetInsideTheGreetingIsNotARefusal() async throws {
            let outcome = try await probe(.resetInsideGreeting)
            switch outcome {
            case .unreachable, .noChallenge: break
            default: Issue.record("a reset before the answer is not a refusal: \(outcome.summary)")
            }
        }

        @Test func aResetInsideAResponseIsNotARefusal() async throws {
            expectFailed(try await probe(.resetInsideResponse))
        }

        @Test func aServerErrorAfterTheAnswerIsNotARefusal() async throws {
            expectFailed(try await probe(.serverError))
        }

        /// These cannot be forced through a socket (the system picks the code by timing), so the real error values are
        /// fed to the mapping directly. 57 is the value a hosted run reported.
        @Test func aHangUpIsRecognisedWhateverCodeTheSystemReportsIt() {
            for code in [POSIXErrorCode.ECONNRESET, .ENOTCONN, .EPIPE] {
                #expect(StreamError(NWError.posix(code)) == .peerEnded(code))
            }
        }

        @Test func transportTroubleIsNotMistakenForAHangUp() {
            for code in [POSIXErrorCode.ECONNABORTED, .ENETDOWN, .EHOSTUNREACH, .ETIMEDOUT, .ENETUNREACH] {
                guard case .failed = StreamError(NWError.posix(code)) else {
                    Issue.record("\(code) was taken for a hang-up")
                    continue
                }
            }
            #expect(StreamError(NWError.posix(.ECANCELED)) == .cancelled)
            #expect(StreamError(NWError.posix(.ECONNREFUSED)) == .refused)
        }

        @Test func aHangUpOnAnotherStreamStillReadsAsAnUnreachableSocket() {
            guard case .socketUnavailable(let why) = UsbmuxError(StreamError.peerEnded(.ENOTCONN)) else {
                Issue.record("expected socketUnavailable")
                return
            }
            #expect(why.contains("Socket is not connected"))
        }

        @Test func nothingListeningIsNotARefusal() async throws {
            let phone = try ChallengeEndingPhone(.closeAfterRequest)
            let candidate = phone.candidate()
            let pairing = phone.pairing
            phone.stop()
            let outcome = await LanProber(pairing: pairing).probe(candidate).outcome
            guard case .unreachable = outcome else {
                Issue.record("expected unreachable, got \(outcome.summary)")
                return
            }
        }
    }
}
