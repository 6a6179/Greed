#if os(macOS)
import Darwin
import Foundation
import Network
import Synchronization

/// What the system shows when a test's connect to a loopback listener is refused with "address in use".
///
/// What is known, by experiment on macOS 26 (see `LeftoverFlow`): once a listener in this process has accepted a
/// connection whose far end was 127.0.0.1:B, a new connection to 127.0.0.1:B that requires the loopback interface
/// type is refused with "address in use" for about 30 seconds, and reports as its local port the port of the old
/// listener. A plain socket and a connection with no interface requirement connect normally. Test clients therefore
/// set no requirement, so a refusal reported here is something other than that. The lines below that say "with the
/// loopback requirement" try the requirement on purpose, to show whether the known cause is also present.
///
/// The report also tries the same listener in other ways and prints the sockets that have either port.
public enum RefusedConnect {
    private static let reports = Mutex(0)
    private static let queue = DispatchQueue(label: "app.greed.refused-connect")

    /// Prints a report for the first three refusals of a run. `state` is the connection's own description of its state.
    public static func report(port: UInt16, state: String, attempt: Int) {
        guard reports.withLock({ count in count += 1; return count <= 3 }) else { return }
        let plain = plainConnect(port: port)
        var lines = ["connect to 127.0.0.1:\(port) was refused with \"address in use\" (connection state \(state), attempt \(attempt))",
                     "  a plain socket's connect to it: \(plain.result), from local port \(plain.localPort)",
                     "  with the loopback requirement: \(networkConnect(host: "127.0.0.1", port: port, loopbackOnly: true))",
                     "  without any requirement: \(networkConnect(host: "127.0.0.1", port: port, loopbackOnly: false))",
                     "  to ::1 instead, with the loopback requirement: \(networkConnect(host: "::1", port: port, loopbackOnly: true))",
                     "  descriptors open in this process: \(openDescriptors())"]
        var byState: [String: Int] = [:]
        var involved: [String] = []
        for line in run("/usr/sbin/netstat", ["-anv", "-p", "tcp"]).split(separator: "\n") {
            let f = line.split(separator: " ", omittingEmptySubsequences: true)
            guard f.count >= 6, f[0].hasPrefix("tcp") else { continue }
            byState[String(f[5]), default: 0] += 1
            let local = f[3], foreign = f[4]
            // Loopback and wildcard sockets only: a test run has no business printing the machine's other addresses.
            guard ["127.0.0.1.", "*.", "::1."].contains(where: { local.hasPrefix($0) }) else { continue }
            let ends = [".\(port)", ".\(plain.localPort)"]
            guard ends.contains(where: { local.hasSuffix($0) || foreign.hasSuffix($0) }) else { continue }
            let owner = f.count > 10 ? String(f[10]) : "?"
            let options = f.count > 12 ? String(f[12]) : "?"
            involved.append("    \(f[0]) \(local) -> \(foreign) \(f[5]) owner \(owner) options \(options)")
        }
        lines.append("  sockets with port \(port) or \(plain.localPort) on either side:" + (involved.isEmpty ? " none" : ""))
        lines += involved
        lines.append("  all TCP sockets by state: " + byState.sorted { $0.value > $1.value }.map { "\($0.value) \($0.key)" }.joined(separator: ", "))
        // The kernel names a refused connect in its log on some builds. Only its own lines about that are kept: its
        // summaries of other connections also match loosely and are nobody's business here.
        let kernel = run("/usr/bin/log", ["show", "--last", "20s", "--style", "compact", "--predicate",
                                          "process == \"kernel\" AND (eventMessage CONTAINS \"EADDRINUSE\" OR eventMessage CONTAINS \"tcp_connect:\")"])
            .split(separator: "\n").filter { $0.contains("kernel") && !$0.contains("summary") }.suffix(12)
        lines.append("  kernel log lines about a refused connect in the last 20 s:" + (kernel.isEmpty ? " none" : ""))
        lines += kernel.map { "    \($0)" }
        FileHandle.standardError.write(Data(lines.map { "note: \($0)\n" }.joined().utf8))
    }

    /// One blocking connect from an ordinary socket, closed at once. A refused connect keeps the local port it was
    /// given, which is the port to look for in the table.
    private static func plainConnect(port: UInt16) -> (result: String, localPort: UInt16) {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return ("no socket", 0) }
        defer { close(fd) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        address.sin_port = port.bigEndian
        let size = socklen_t(MemoryLayout<sockaddr_in>.size)
        let status = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, size) } }
        let code = errno
        var bound = sockaddr_in()
        var length = size
        _ = withUnsafeMutablePointer(to: &bound) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) } }
        let result = status == 0 ? "worked (descriptor \(fd))" : "\(String(cString: strerror(code))) (\(code)) (descriptor \(fd))"
        return (result, UInt16(bigEndian: bound.sin_port))
    }

    /// One connect through Network.framework, given two seconds, cancelled at once.
    private static func networkConnect(host: String, port: UInt16, loopbackOnly: Bool) -> String {
        guard let port = NWEndpoint.Port(rawValue: port) else { return "no such port" }
        let parameters = NWParameters.tcp
        if loopbackOnly { parameters.requiredInterfaceType = .loopback }
        let connection = NWConnection(host: NWEndpoint.Host(host), port: port, using: parameters)
        let done = DispatchSemaphore(value: 0)
        let result = Mutex("no answer in 2 s")
        connection.stateUpdateHandler = { state in
            switch state {
            case .ready: result.withLock { $0 = "worked" }
            case .failed(let error): result.withLock { $0 = "failed, \(error)" }
            case .waiting(let error): result.withLock { $0 = "waiting, \(error)" }
            default: return
            }
            done.signal()
        }
        connection.start(queue: queue)
        _ = done.wait(timeout: .now() + 2)
        let local = connection.currentPath?.localEndpoint.map { "\($0)" } ?? "-"
        connection.stateUpdateHandler = nil
        connection.cancel()
        return "\(result.withLock { $0 }), local end \(local)"
    }

    /// How many descriptors the process has open and the highest number among them.
    private static func openDescriptors() -> String {
        let numbers = ((try? FileManager.default.contentsOfDirectory(atPath: "/dev/fd")) ?? []).compactMap { Int($0) }
        return "\(numbers.count), highest \(numbers.max() ?? -1)"
    }

    private static func run(_ tool: String, _ arguments: [String]) -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return "" }
        // The log tool can take its time; nothing here is worth more than ten seconds.
        let limit = DispatchWorkItem { if process.isRunning { process.terminate() } }
        queue.asyncAfter(deadline: .now() + 10, execute: limit)
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        limit.cancel()
        return String(decoding: data, as: UTF8.self)
    }
}
#endif
