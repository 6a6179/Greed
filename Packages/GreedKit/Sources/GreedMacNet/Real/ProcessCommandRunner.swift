#if os(macOS)
import Dispatch
import Foundation

/// Runs allowed tools by absolute path with an argv array and an empty environment. Never a shell.
public final class ProcessCommandRunner: CommandRunning, @unchecked Sendable {
    private let scope: CommandPolicy.Scope
    private let timeout: Double
    private static let outputCap = 2 * 1024 * 1024

    public init(scope: CommandPolicy.Scope, timeout: Double = 15) {
        self.scope = scope
        self.timeout = timeout
    }

    public func run(_ path: String, _ arguments: [String]) throws -> CommandResult {
        try CommandPolicy.check(path, arguments, scope: scope)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        process.environment = [:]
        process.standardInput = FileHandle.nullDevice
        let out = Pipe()
        let err = Pipe()
        process.standardOutput = out
        process.standardError = err

        let collected = Guarded<(out: Data, err: Data)>((Data(), Data()))
        let group = DispatchGroup()
        func drain(_ pipe: Pipe, isStderr: Bool) {
            group.enter()
            DispatchQueue.global(qos: .utility).async {
                let handle = pipe.fileHandleForReading
                while true {
                    let chunk = handle.availableData
                    if chunk.isEmpty { break }
                    collected.with { s in
                        if isStderr {
                            if s.err.count < Self.outputCap { s.err.append(chunk) }
                        } else if s.out.count < Self.outputCap {
                            s.out.append(chunk)
                        }
                    }
                }
                group.leave()
            }
        }

        do { try process.run() } catch { throw BackendError("could not start \(path): \(error)") }
        // The parent's copies of the write ends must close or the readers never see EOF.
        try? out.fileHandleForWriting.close()
        try? err.fileHandleForWriting.close()
        drain(out, isStderr: false)
        drain(err, isStderr: true)

        let watchdog = DispatchWorkItem { if process.isRunning { process.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: watchdog)
        process.waitUntilExit()
        watchdog.cancel()
        group.wait()

        let (outData, errData) = collected.with { ($0.out, $0.err) }
        return CommandResult(
            status: process.terminationStatus, stdout: String(decoding: outData, as: UTF8.self), stderr: String(decoding: errData, as: UTF8.self))
    }
}
#endif
