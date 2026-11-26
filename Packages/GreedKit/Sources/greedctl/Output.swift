import Foundation
import GreedProtocol
import Synchronization

/// Writes results as readable text or, with `--json`, as one JSON document per call.
struct Output {
    var json: Bool
    var showFullUDID: Bool

    init(_ args: Arguments) {
        json = args.flag("json")
        showFullUDID = args.flag("full-udid")
    }

    func emit<T: Encodable>(_ value: T, text: () -> String) {
        if json { print(Self.encode(value)) } else { print(text()) }
    }

    func line(_ text: String) {
        if !json { print(text) }
    }

    static func encode<T: Encodable>(_ value: T, pretty: Bool = true) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = pretty ? [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes] : [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(value) else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }

    /// Serial numbers identify a person's device, so they are shortened unless `--full-udid` is given.
    func udid(_ value: String) -> String {
        guard !showFullUDID, value.count > 10 else { return value }
        return "\(value.prefix(4))...\(value.suffix(4))"
    }
}

func printError(_ message: String) {
    FileHandle.standardError.write(Data((message + "\n").utf8))
}

func formatBytes(_ n: UInt64) -> String {
    let units = ["B", "KiB", "MiB", "GiB", "TiB"]
    var value = Double(n)
    var unit = 0
    while value >= 1024, unit < units.count - 1 {
        value /= 1024
        unit += 1
    }
    return unit == 0 ? "\(n) B" : String(format: "%.1f %@", value, units[unit])
}

func formatRate(_ bytesPerSecond: Double) -> String {
    String(format: "%.2f Mbit/s", bytesPerSecond * 8 / 1_000_000)
}

func percentile(_ sorted: [Double], _ p: Double) -> Double {
    guard !sorted.isEmpty else { return 0 }
    let index = min(sorted.count - 1, Int((Double(sorted.count - 1) * p).rounded()))
    return sorted[index]
}

/// Runs until SIGINT or SIGTERM, or until `limit` seconds pass, whichever is first.
func waitForInterrupt(limit: Double? = nil) async {
    signal(SIGINT, SIG_IGN)
    signal(SIGTERM, SIG_IGN)
    let (stream, wake) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
    let queue = DispatchQueue(label: "app.greed.greedctl.signals")
    let sources = [SIGINT, SIGTERM].map { number -> any DispatchSourceSignal in
        let source = DispatchSource.makeSignalSource(signal: number, queue: queue)
        source.setEventHandler { wake.yield() }
        source.resume()
        return source
    }
    if let limit { queue.asyncAfter(deadline: .now() + limit) { wake.yield() } }
    for await _ in stream { break }
    withExtendedLifetime(sources) {}
}

final class StopFlag: Sendable {
    private let storage = Mutex(false)
    var isSet: Bool { storage.withLock { $0 } }
    func set() { storage.withLock { $0 = true } }
}
