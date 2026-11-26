import Darwin
import Foundation
import GreedProtocol
import Synchronization

/// A unix-socket server that speaks usbmuxd's plist protocol, so the Mac link layer can be exercised without a phone.
///
/// `Connect(device, port)` is answered by opening a TCP connection to `127.0.0.1:<mapped port>` (see `mapPort`) and
/// turning the socket into a raw pipe, which is exactly what usbmuxd does with a device port. It listens on a unix
/// path only, never on a network address. Blocking BSD sockets and a thread per connection: simple, and plenty for
/// tests and for the few hundred streams a manual load run opens.
public final class FakeUsbmuxd: @unchecked Sendable {
    public struct Device: Sendable, Equatable {
        public var deviceID: Int
        public var udid: String
        public var connectionType: String
        public var productID: Int

        public init(deviceID: Int, udid: String, connectionType: String = "USB", productID: Int = 0x12A8) {
            self.deviceID = deviceID
            self.udid = udid
            self.connectionType = connectionType
            self.productID = productID
        }
    }

    /// Misbehaviour to inject. Changes apply to the next request or the next byte, so a test can flip them mid-run.
    public struct Faults: Sendable, Equatable {
        /// Seconds to wait before answering a `Connect`.
        public var connectDelay: Double = 0
        /// Answer every `Connect` with this result code instead of doing the work (2 bad device, 3 refused, 6 bad version).
        public var connectResult: Int?
        /// Answer `Connect` with result 0 and then say nothing, ever: the suspended-app case.
        public var acceptThenSilent = false
        /// Cut a stream after this many bytes have gone from the device to the client.
        public var dropAfterDeviceBytes: Int?
        /// Seconds to wait before answering `ListDevices`.
        public var listDelay: Double = 0

        public init() {}
    }

    public struct ConnectRequest: Sendable, Equatable {
        public var deviceID: Int
        public var port: UInt16

        public init(deviceID: Int, port: UInt16) {
            self.deviceID = deviceID
            self.port = port
        }
    }

    public struct Counters: Sendable, Equatable {
        public var connects = 0
        public var activeStreams = 0
        public var bytesToDevice = 0
        public var bytesToClient = 0
        public var listeners = 0
    }

    public let socketPath: String

    private struct State {
        var devices: [Int: Device] = [:]
        var portMap: [UInt16: UInt16] = [:]
        var faults = Faults()
        var requests: [ConnectRequest] = []
        var counters = Counters()
        var running = false
        var listenFD: Int32 = -1
        /// Listen subscriptions, by fd.
        var listeners: Set<Int32> = []
        var streams: [Int: Stream] = [:]
        var nextStream = 0
        var clientFDs: Set<Int32> = []
    }

    private let state = Mutex(State())
    private let writeLock = Mutex(())

    /// A path short enough for `sockaddr_un` (104 bytes), unique per instance.
    public static func temporarySocketPath() -> String {
        "/tmp/greed-fake-\(getpid())-\(UInt32.random(in: 0...UInt32.max)).sock"
    }

    public init(socketPath: String = FakeUsbmuxd.temporarySocketPath(), devices: [Device] = [], portMap: [UInt16: UInt16] = [:]) {
        self.socketPath = socketPath
        state.withLock {
            for d in devices { $0.devices[d.deviceID] = d }
            $0.portMap = portMap
        }
    }

    // MARK: Control surface

    public var faults: Faults {
        get { state.withLock { $0.faults } }
        set { state.withLock { $0.faults = newValue } }
    }

    public var counters: Counters { state.withLock { $0.counters } }
    public var connectRequests: [ConnectRequest] { state.withLock { $0.requests } }
    public var devices: [Device] { state.withLock { $0.devices.values.sorted { $0.deviceID < $1.deviceID } } }

    /// Streams to phone port `phonePort` go to `127.0.0.1:tcpPort`. An unmapped port answers `Connect` with result 3.
    public func mapPort(phonePort: UInt16, to tcpPort: UInt16) { state.withLock { $0.portMap[phonePort] = tcpPort } }
    public func unmapPort(phonePort: UInt16) { state.withLock { $0.portMap[phonePort] = nil } }

    /// A device appears: every Listen subscriber hears `Attached`.
    public func attach(_ device: Device) {
        // Written under the lock, here and below: a subscriber leaves `listeners` under this lock before its descriptor is
        // closed, so a number in the set is still that subscriber's. A snapshot written to later could be a number some
        // other socket in the test run has been given since.
        state.withLock { s in
            s.devices[device.deviceID] = device
            broadcast(Self.attachedPlist(device), to: Array(s.listeners))
        }
    }

    /// The device goes away: subscribers hear `Detached` and every stream to it is cut.
    public func detach(deviceID: Int) {
        state.withLock { s in
            s.devices[deviceID] = nil
            for stream in s.streams.values where stream.deviceID == deviceID { stream.abort() }
            broadcast(.dictionary(["DeviceID": .integer(deviceID), "MessageType": .string("Detached")]), to: Array(s.listeners))
        }
    }

    /// Announces that the device finished pairing (what usbmuxd sends once the user taps Trust).
    public func announcePaired(deviceID: Int) {
        state.withLock { s in
            broadcast(.dictionary(["DeviceID": .integer(deviceID), "MessageType": .string("Paired")]), to: Array(s.listeners))
        }
    }

    /// Cuts every Listen subscription without touching devices, like a usbmuxd restart would.
    public func dropListeners() {
        state.withLock { s in for fd in s.listeners { shutdown(fd, SHUT_RDWR) } }
    }

    /// Cuts every stream, leaving the devices attached.
    public func dropStreams() {
        state.withLock { s in for stream in s.streams.values { stream.abort() } }
    }

    // MARK: Lifecycle

    public func start() throws {
        guard !state.withLock({ $0.running }) else { return }
        unlink(socketPath)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(socketPath.utf8CString)
        guard pathBytes.count <= MemoryLayout.size(ofValue: addr.sun_path) else {
            close(fd)
            throw POSIXError(.ENAMETOOLONG)
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            for (i, b) in pathBytes.enumerated() { raw[i] = UInt8(bitPattern: b) }
        }
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard bound == 0, listen(fd, 128) == 0 else {
            let code = POSIXErrorCode(rawValue: errno) ?? .EIO
            close(fd)
            throw POSIXError(code)
        }
        chmod(socketPath, 0o600)
        // A connection that goes away between poll() and accept() must not leave the accept thread blocked for ever.
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        state.withLock {
            $0.running = true
            $0.listenFD = fd
        }
        Thread.detachNewThread { [self] in acceptLoop(fd) }
    }

    /// Stops accepting, cuts every connection and removes the socket file. `start()` can be called again.
    public func stop() {
        // Inside the lock: a serving thread leaves `clientFDs` and a pump leaves `streams` under this lock before closing
        // its descriptors, so everything listed here is still open and a shutdown cannot land on a reused number.
        state.withLock { s in
            s.running = false
            for stream in s.streams.values { stream.abort() }
            for fd in s.clientFDs { shutdown(fd, SHUT_RDWR) }
        }
        unlink(socketPath)
    }

    private func isRunning() -> Bool { state.withLock { $0.running } }

    private func acceptLoop(_ listenFD: Int32) {
        while isRunning() {
            var pfd = pollfd(fd: listenFD, events: Int16(POLLIN), revents: 0)
            let ready = poll(&pfd, 1, 100)
            guard ready > 0 else { continue }
            let client = accept(listenFD, nil, nil)
            guard client >= 0 else { continue }
            // The listener is non-blocking (see start()); the accepted socket inherits that and must not keep it.
            _ = fcntl(client, F_SETFL, fcntl(client, F_GETFL) & ~O_NONBLOCK)
            var on: Int32 = 1
            setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
            _ = state.withLock { $0.clientFDs.insert(client) }
            Thread.detachNewThread { [self] in serve(client) }
        }
        close(listenFD)
    }

    // MARK: Protocol

    private func serve(_ fd: Int32) {
        var handedOff = false
        defer {
            // Out of the set before the number is given back. A descriptor handed to a stream left the set when the stream
            // was registered; by now its number may be a new client's, so it is not touched here.
            if !handedOff {
                _ = state.withLock { $0.clientFDs.remove(fd) }
                close(fd)
            }
        }
        guard let (tag, request) = readRequest(fd) else { return }
        let type = request["MessageType"]?.stringValue ?? ""
        switch type {
        case "ListDevices":
            let delay = faults.listDelay
            if delay > 0 { Thread.sleep(forTimeInterval: delay) }
            let list = state.withLock { s in s.devices.values.sorted { $0.deviceID < $1.deviceID } }
            let plist = PlistValue.dictionary(["DeviceList": .array(list.map(Self.attachedPlist))])
            _ = send(fd, Usbmux.encodePacket(tag: tag, plist: plist))
        case "Listen":
            guard send(fd, Self.result(0, tag: tag)) else { return }
            let current = state.withLock { s -> [Device] in
                s.listeners.insert(fd)
                s.counters.listeners += 1
                return s.devices.values.sorted { $0.deviceID < $1.deviceID }
            }
            for device in current { _ = send(fd, Usbmux.encodePacket(tag: 0, plist: Self.attachedPlist(device))) }
            // The client sends nothing more; wait for it to hang up or for a forced shutdown.
            var scratch = [UInt8](repeating: 0, count: 256)
            while read(fd, &scratch, scratch.count) > 0 {}
            state.withLock { s in
                _ = s.listeners.remove(fd)
                s.counters.listeners -= 1
            }
        case "Connect":
            handedOff = handleConnect(fd, tag: tag, request: request)
        default:
            _ = send(fd, Self.result(1, tag: tag))
        }
    }

    /// Returns whether ownership of `fd` moved to a stream.
    private func handleConnect(_ fd: Int32, tag: UInt32, request: PlistValue) -> Bool {
        let deviceID = request["DeviceID"]?.integerValue ?? -1
        let wire = request["PortNumber"]?.integerValue ?? 0
        let port = UInt16(truncatingIfNeeded: wire).bigEndian
        let (faults, mapped, known) = state.withLock { s -> (Faults, UInt16?, Bool) in
            s.requests.append(ConnectRequest(deviceID: deviceID, port: port))
            s.counters.connects += 1
            return (s.faults, s.portMap[port], s.devices[deviceID] != nil)
        }
        if faults.connectDelay > 0 { Thread.sleep(forTimeInterval: faults.connectDelay) }
        if let forced = faults.connectResult {
            _ = send(fd, Self.result(forced, tag: tag))
            return false
        }
        guard known else {
            _ = send(fd, Self.result(2, tag: tag))
            return false
        }
        if faults.acceptThenSilent {
            guard send(fd, Self.result(0, tag: tag)) else { return false }
            // Never touch the upstream and never write again; hold the socket until the client leaves.
            let stream = register(Stream(deviceID: deviceID, a: fd, b: -1))
            var scratch = [UInt8](repeating: 0, count: 4096)
            while read(fd, &scratch, scratch.count) > 0 {}
            unregister(stream)
            return false
        }
        guard let mapped, let upstream = Self.dialLoopback(mapped) else {
            _ = send(fd, Self.result(3, tag: tag))
            return false
        }
        guard send(fd, Self.result(0, tag: tag)) else {
            close(upstream)
            return false
        }
        let stream = register(Stream(deviceID: deviceID, a: fd, b: upstream))
        pump(stream, dropAfter: faults.dropAfterDeviceBytes)
        return true
    }

    private func register(_ stream: Stream) -> Stream {
        state.withLock { s in
            stream.id = s.nextStream
            s.nextStream += 1
            s.streams[stream.id] = stream
            s.counters.activeStreams += 1
            // From here stop() reaches the client side through the stream, and the pump may close it at any moment.
            s.clientFDs.remove(stream.a)
        }
        return stream
    }

    private func unregister(_ stream: Stream) {
        state.withLock { s in
            if s.streams.removeValue(forKey: stream.id) != nil { s.counters.activeStreams -= 1 }
        }
    }

    /// Two threads, one per direction, each a blocking read-then-write loop. A FIN on one side becomes a half-close on
    /// the other, and the fds are closed once both loops have ended.
    private func pump(_ stream: Stream, dropAfter: Int?) {
        let remaining = ByteBox(2)
        let sent = ByteBox()
        @Sendable func finish() {
            if remaining.add(-1) == 0 {
                unregister(stream)
                close(stream.a)
                close(stream.b)
            }
        }
        // client -> device
        Thread.detachNewThread { [self] in
            copy(from: stream.a, to: stream.b, limit: nil, onBytes: { n in state.withLock { $0.counters.bytesToDevice += n } })
            shutdown(stream.b, SHUT_WR)
            finish()
        }
        // device -> client
        Thread.detachNewThread { [self] in
            copy(from: stream.b, to: stream.a, limit: dropAfter, counter: sent, onBytes: { n in state.withLock { $0.counters.bytesToClient += n } })
            if let dropAfter, sent.value >= dropAfter {
                stream.abort()
            } else {
                shutdown(stream.a, SHUT_WR)
            }
            finish()
        }
    }

    private func copy(from source: Int32, to sink: Int32, limit: Int?, counter: ByteBox? = nil, onBytes: (Int) -> Void) {
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            var want = buffer.count
            if let limit, let counter { want = min(want, limit - counter.value) }
            if want <= 0 { return }
            let n = read(source, &buffer, want)
            if n <= 0 { return }
            var offset = 0
            while offset < n {
                let w = buffer.withUnsafeBytes { Darwin.write(sink, $0.baseAddress! + offset, n - offset) }
                if w <= 0 { return }
                offset += w
            }
            counter?.add(n)
            onBytes(n)
        }
    }

    private func broadcast(_ plist: PlistValue, to fds: [Int32]) {
        let packet = Usbmux.encodePacket(tag: 0, plist: plist)
        for fd in fds { _ = send(fd, packet) }
    }

    // MARK: Wire helpers

    private func readRequest(_ fd: Int32) -> (UInt32, PlistValue)? {
        guard let headerBytes = Self.readFully(fd, count: Usbmux.headerLength),
            let header = try? Usbmux.decodeHeader(headerBytes),
            let payload = Self.readFully(fd, count: header.payloadLength),
            let plist = try? PlistValue(parsing: payload)
        else { return nil }
        return (header.tag, plist)
    }

    static func readFully(_ fd: Int32, count: Int) -> [UInt8]? {
        var out = [UInt8](repeating: 0, count: count)
        var got = 0
        while got < count {
            let n = out.withUnsafeMutableBytes { read(fd, $0.baseAddress! + got, count - got) }
            if n <= 0 { return nil }
            got += n
        }
        return out
    }

    @discardableResult
    private func send(_ fd: Int32, _ bytes: [UInt8]) -> Bool {
        writeLock.withLock { _ in
            var offset = 0
            while offset < bytes.count {
                let n = bytes.withUnsafeBytes { Darwin.write(fd, $0.baseAddress! + offset, bytes.count - offset) }
                if n <= 0 { return false }
                offset += n
            }
            return true
        }
    }

    private static func result(_ code: Int, tag: UInt32) -> [UInt8] {
        Usbmux.encodePacket(tag: tag, plist: .dictionary(["MessageType": .string("Result"), "Number": .integer(code)]))
    }

    private static func attachedPlist(_ d: Device) -> PlistValue {
        .dictionary([
            "DeviceID": .integer(d.deviceID),
            "MessageType": .string("Attached"),
            "Properties": .dictionary([
                "ConnectionType": .string(d.connectionType),
                "DeviceID": .integer(d.deviceID),
                "LocationID": .integer(0),
                "ProductID": .integer(d.productID),
                "SerialNumber": .string(d.udid),
            ]),
        ])
    }

    private static func dialLoopback(_ port: UInt16) -> Int32? {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = UInt32(0x7F00_0001).bigEndian
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        if rc != 0 {
            close(fd)
            return nil
        }
        return fd
    }

    /// A relayed pair of sockets. `abort` shuts both down without closing them, which wakes the copy threads; the last
    /// one out closes the descriptors.
    final class Stream: @unchecked Sendable {
        var id = 0
        let deviceID: Int
        let a: Int32
        let b: Int32

        init(deviceID: Int, a: Int32, b: Int32) {
            self.deviceID = deviceID
            self.a = a
            self.b = b
        }

        func abort() {
            shutdown(a, SHUT_RDWR)
            if b >= 0 { shutdown(b, SHUT_RDWR) }
        }
    }
}


private final class ByteBox: Sendable {
    private let storage: Mutex<Int>
    init(_ initial: Int = 0) { storage = Mutex(initial) }
    var value: Int { storage.withLock { $0 } }
    @discardableResult
    func add(_ n: Int) -> Int { storage.withLock { $0 += n; return $0 } }
}
