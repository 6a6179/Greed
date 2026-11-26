import Foundation
import GreedProtocol
import GreedTestSupport
import Network
import Testing

@testable import GreedLink

private let iproxyPath = "/opt/homebrew/bin/iproxy"

extension LinkTests {
    /// Points the real `iproxy` at the fake: if libusbmuxd's own client can list, connect and move bytes through it, the
    /// fake speaks the protocol well enough to stand in for usbmuxd.
    @Suite struct IproxyCrossCheck {
        @Test(.enabled(if: FileManager.default.isExecutableFile(atPath: iproxyPath), "iproxy is not installed"))
        func realIproxyForwardsThroughTheFake() async throws {
            let origin = try await LocalOrigin.start(.echo)
            defer { origin.stop() }
            let mux = FakeUsbmuxd(devices: [.init(deviceID: 1, udid: fakeUDID)], portMap: [Wire.phoneProxyPort: origin.port])
            try mux.start()
            defer { mux.stop() }

            // A free port for iproxy's listening socket.
            let probe = try await StubServer(response: [])
            let local = probe.port
            probe.stop()
            try await Task.sleep(for: .milliseconds(150))

            let process = Process()
            process.executableURL = URL(fileURLWithPath: iproxyPath)
            process.arguments = ["-u", fakeUDID, "-s", "127.0.0.1", "\(local):\(Wire.phoneProxyPort)"]
            process.environment = ["USBMUXD_SOCKET_ADDRESS": "UNIX:\(mux.socketPath)", "PATH": "/usr/bin:/bin"]
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            defer { process.terminate() }

            // iproxy only opens its listening socket once it has talked to the daemon.
            var echoed: String?
            _ = await waitUntil(timeout: 8) {
                guard let reply = try? await echoOnce(port: local, text: "through iproxy") else { return false }
                echoed = reply
                return true
            }
            guard let echoed else {
                Issue.record("real iproxy did not forward through the fake (requests seen: \(mux.connectRequests.count)); fake may not honour USBMUXD_SOCKET_ADDRESS handling")
                return
            }
            #expect(echoed == "through iproxy")
            #expect(mux.connectRequests.contains(.init(deviceID: 1, port: Wire.phoneProxyPort)))
        }
    }
}

private func echoOnce(port: UInt16, text: String) async throws -> String {
    let connection = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
    defer { connection.cancel() }
    return try await withDeadline(3, onExpire: { connection.cancel() }) {
        try await connection.awaitReady(queue: DispatchQueue(label: "echo"))
        try await connection.sendAll(Array(text.utf8))
        return String(decoding: try await connection.receiveExactly(text.utf8.count), as: UTF8.self)
    }
}
