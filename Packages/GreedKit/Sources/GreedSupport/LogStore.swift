import Foundation
import Synchronization

public enum LogLevel: String, Codable, Sendable, Comparable, CaseIterable {
    case debug, info, warning, error

    private var rank: Int {
        switch self {
        case .debug: 0
        case .info: 1
        case .warning: 2
        case .error: 3
        }
    }

    public static func < (l: LogLevel, r: LogLevel) -> Bool { l.rank < r.rank }
}

public struct LogEntry: Codable, Sendable, Equatable {
    /// Increases by one per entry within a process; `LogStore.recent(afterSequence:)` pages on it.
    public var seq: UInt64
    /// ISO 8601 UTC with milliseconds.
    public var time: String
    public var level: LogLevel
    public var category: String
    public var message: String
    public var fields: [String: String]

    private enum CodingKeys: String, CodingKey {
        case seq, time = "t", level = "lvl", category = "cat", message = "msg", fields = "f"
    }
}

/// JSON-lines log with size-capped rotation and an in-memory tail. Safe to call from any thread.
///
/// Files in `directory`: `greed.log` (current) and `greed.1.log` ... `greed.<maxFiles-1>.log` (1 is the newest of the
/// rotated ones). Disk use never exceeds about `maxFileBytes * maxFiles`.
public final class LogStore: Sendable {
    public struct Configuration: Sendable, Equatable {
        public var maxFileBytes: Int
        public var maxFiles: Int
        public var ringCapacity: Int
        public var minimumLevel: LogLevel

        public init(maxFileBytes: Int = 1 << 20, maxFiles: Int = 5, ringCapacity: Int = 2000, minimumLevel: LogLevel = .info) {
            precondition(maxFileBytes > 0 && maxFiles >= 1 && ringCapacity > 0)
            self.maxFileBytes = maxFileBytes
            self.maxFiles = maxFiles
            self.ringCapacity = ringCapacity
            self.minimumLevel = minimumLevel
        }
    }

    private struct State {
        var handle: FileHandle?
        var currentSize: Int
        var nextSeq: UInt64 = 1
        var ring: [LogEntry] = []
        var redaction: RedactionPolicy
        var writeFailures = 0
    }

    public let directory: URL
    public let configuration: Configuration
    private let now: @Sendable () -> Date
    private let state: Mutex<State>
    private let encoder: JSONEncoder

    public init(
        directory: URL, configuration: Configuration = Configuration(),
        redaction: RedactionPolicy = .default, now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.directory = directory
        self.configuration = configuration
        self.now = now
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        self.encoder = enc

        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let current = directory.appendingPathComponent("greed.log")
        if !FileManager.default.fileExists(atPath: current.path) {
            FileManager.default.createFile(atPath: current.path, contents: nil)
        }
        let handle = try? FileHandle(forWritingTo: current)
        let size = (try? handle?.seekToEnd()).map { Int($0) } ?? 0
        self.state = Mutex(State(handle: handle, currentSize: size, redaction: redaction))
    }

    deinit {
        state.withLock { try? $0.handle?.close() }
    }

    public var redaction: RedactionPolicy {
        get { state.withLock { $0.redaction } }
        set { state.withLock { $0.redaction = newValue } }
    }

    public var writeFailureCount: Int { state.withLock { $0.writeFailures } }

    public func log(_ level: LogLevel, _ category: String, _ message: String, fields: [String: String] = [:]) {
        guard level >= configuration.minimumLevel else { return }
        let stamp = Self.timestamp(now())
        state.withLock { s in
            let policy = s.redaction
            var scrubbed: [String: String] = [:]
            for (k, v) in fields { scrubbed[k] = policy.scrub(v) }
            let entry = LogEntry(
                seq: s.nextSeq, time: stamp, level: level, category: category,
                message: policy.scrub(message), fields: scrubbed
            )
            s.nextSeq += 1
            s.ring.append(entry)
            if s.ring.count > configuration.ringCapacity { s.ring.removeFirst(s.ring.count - configuration.ringCapacity) }

            guard var line = try? encoder.encode(entry) else { return }
            line.append(0x0A)
            if s.currentSize > 0 && s.currentSize + line.count > configuration.maxFileBytes { rotate(&s) }
            do {
                try s.handle?.write(contentsOf: line)
                s.currentSize += line.count
            } catch {
                s.writeFailures += 1
            }
        }
    }

    public func debug(_ category: String, _ message: String, fields: [String: String] = [:]) { log(.debug, category, message, fields: fields) }
    public func info(_ category: String, _ message: String, fields: [String: String] = [:]) { log(.info, category, message, fields: fields) }
    public func warning(_ category: String, _ message: String, fields: [String: String] = [:]) { log(.warning, category, message, fields: fields) }
    public func error(_ category: String, _ message: String, fields: [String: String] = [:]) { log(.error, category, message, fields: fields) }

    /// Entries from the in-memory tail with a sequence number above `afterSequence`, oldest first.
    public func recent(afterSequence: UInt64 = 0, limit: Int = 500) -> [LogEntry] {
        state.withLock { s in
            let matching = s.ring.filter { $0.seq > afterSequence }
            return Array(matching.suffix(max(0, limit)))
        }
    }

    /// Every retained line on disk, oldest first, as one JSONL blob.
    public func exportJSONL() -> Data {
        state.withLock { try? $0.handle?.synchronize() }
        var out = Data()
        for url in fileURLs.reversed() {
            if let d = try? Data(contentsOf: url) { out.append(d) }
        }
        return out
    }

    /// Log files on disk, newest first.
    public var fileURLs: [URL] {
        var urls = [directory.appendingPathComponent("greed.log")]
        for i in 1..<max(configuration.maxFiles, 1) {
            let u = rotatedURL(i)
            if FileManager.default.fileExists(atPath: u.path) { urls.append(u) }
        }
        return urls
    }

    /// Deletes every log file and clears the tail.
    public func removeAll() {
        state.withLock { s in
            try? s.handle?.close()
            for i in 1..<max(configuration.maxFiles, 1) { try? FileManager.default.removeItem(at: rotatedURL(i)) }
            let current = directory.appendingPathComponent("greed.log")
            try? FileManager.default.removeItem(at: current)
            FileManager.default.createFile(atPath: current.path, contents: nil)
            s.handle = try? FileHandle(forWritingTo: current)
            s.currentSize = 0
            s.ring.removeAll()
        }
    }

    // MARK: Internals

    private func rotatedURL(_ index: Int) -> URL {
        directory.appendingPathComponent("greed.\(index).log")
    }

    private func rotate(_ s: inout State) {
        let fm = FileManager.default
        try? s.handle?.close()
        s.handle = nil
        if configuration.maxFiles > 1 {
            try? fm.removeItem(at: rotatedURL(configuration.maxFiles - 1))
            var i = configuration.maxFiles - 2
            while i >= 1 {
                if fm.fileExists(atPath: rotatedURL(i).path) { try? fm.moveItem(at: rotatedURL(i), to: rotatedURL(i + 1)) }
                i -= 1
            }
            let current = directory.appendingPathComponent("greed.log")
            try? fm.moveItem(at: current, to: rotatedURL(1))
        } else {
            try? fm.removeItem(at: directory.appendingPathComponent("greed.log"))
        }
        let current = directory.appendingPathComponent("greed.log")
        fm.createFile(atPath: current.path, contents: nil)
        s.handle = try? FileHandle(forWritingTo: current)
        s.currentSize = 0
    }

    private static func timestamp(_ date: Date) -> String {
        Date.ISO8601FormatStyle(includingFractionalSeconds: true).format(date)
    }
}
