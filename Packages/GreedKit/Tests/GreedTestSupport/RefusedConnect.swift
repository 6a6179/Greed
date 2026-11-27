#if os(macOS)
import Darwin
import Foundation
import Synchronization

/// What the system shows when a test's connect to a loopback listener is refused with "address in use".
///
/// Why the system does that is not established. What is ruled out, by experiment on macOS 26: a new connection is not
/// handed a local port that another connection to the same listener still holds, open or in TIME_WAIT, with or without
/// address reuse; and a listener asking for any port is not handed one that a connection holds. So the first few
/// refusals in a run print the sockets that have either port, which is what the next explanation has to fit.
public enum RefusedConnect {
    private static let reports = Mutex(0)

    /// Prints a report for the first three refusals of a run. `state` is the connection's own description of its state.
    public static func report(port: UInt16, state: String, attempt: Int) {
        guard reports.withLock({ count in count += 1; return count <= 3 }) else { return }
        let plain = plainConnect(port: port)
        var lines = ["connect to 127.0.0.1:\(port) was refused with \"address in use\" (connection state \(state), attempt \(attempt))",
                     "  a plain socket's connect to it: \(plain.result), from local port \(plain.localPort)"]
        var byState: [String: Int] = [:]
        var involved: [String] = []
        for line in socketTable().split(separator: "\n") {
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
        let result = status == 0 ? "worked" : "\(String(cString: strerror(code))) (\(code))"
        return (result, UInt16(bigEndian: bound.sin_port))
    }

    private static func socketTable() -> String {
        let netstat = Process()
        netstat.executableURL = URL(fileURLWithPath: "/usr/sbin/netstat")
        netstat.arguments = ["-anv", "-p", "tcp"]
        let pipe = Pipe()
        netstat.standardOutput = pipe
        netstat.standardError = FileHandle.nullDevice
        do { try netstat.run() } catch { return "" }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        netstat.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }
}
#endif
