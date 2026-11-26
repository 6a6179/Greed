import Foundation

struct ProcessOutput: Sendable, Equatable {
    var status: Int32
    var stdout: String
    var stderr: String
}

/// Runs a program by absolute path with an argv array and waits for it. The wait is a termination handler rather than
/// `waitUntilExit`, which can hang when called from a Swift concurrency thread.
nonisolated enum ProcessRunner {
    static func run(_ path: String, _ arguments: [String], environment: [String: String]? = nil) async throws -> ProcessOutput {
        try await withCheckedThrowingContinuation { continuation in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: path)
            process.arguments = arguments
            if let environment { process.environment = environment }
            let out = Pipe()
            let err = Pipe()
            process.standardOutput = out
            process.standardError = err
            process.standardInput = FileHandle.nullDevice
            // Read on background threads so a chatty child cannot fill a pipe and block.
            let collected = Collected()
            let group = DispatchGroup()
            for (pipe, keep) in [(out, true), (err, false)] {
                group.enter()
                DispatchQueue.global(qos: .utility).async {
                    let data = pipe.fileHandleForReading.readDataToEndOfFile()
                    collected.set(data, stdout: keep)
                    group.leave()
                }
            }
            process.terminationHandler = { finished in
                group.notify(queue: .global(qos: .utility)) {
                    let (o, e) = collected.values()
                    continuation.resume(returning: ProcessOutput(
                        status: finished.terminationStatus, stdout: String(decoding: o, as: UTF8.self), stderr: String(decoding: e, as: UTF8.self)
                    ))
                }
            }
            do {
                try process.run()
            } catch {
                // Without the write ends closed the two reader threads would wait forever.
                try? out.fileHandleForWriting.close()
                try? err.fileHandleForWriting.close()
                continuation.resume(throwing: error)
            }
        }
    }

    private final class Collected: @unchecked Sendable {
        private let lock = NSLock()
        private var out = Data()
        private var err = Data()
        func set(_ data: Data, stdout: Bool) {
            lock.lock()
            defer { lock.unlock() }
            if stdout { out = data } else { err = data }
        }
        func values() -> (Data, Data) {
            lock.lock()
            defer { lock.unlock() }
            return (out, err)
        }
    }
}
