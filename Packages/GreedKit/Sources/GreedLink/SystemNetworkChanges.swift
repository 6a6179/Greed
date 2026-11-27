#if os(macOS)
import Dispatch
import Foundation
import Network
import Synchronization

/// Where path updates come from. The real one is a path monitor; tests use a fake that fires by hand.
protocol PathUpdateSource: Sendable {
    func start(_ handler: @escaping @Sendable () -> Void)
    func cancel()
}

/// The Mac's network changing, as a stream the link supervisor can read. It never writes to the network.
public enum SystemNetworkChanges {
    /// One element for each path update after the first. The first is the current path, which the monitor reports as soon
    /// as it starts, and that is no change. Updates are not compared with each other: two networks can look the same
    /// (same interface, same gateway address), and the supervisor's settle time absorbs a repeat. A stream keeps only the
    /// newest element, and ending it (or cancelling whoever reads it) cancels the monitor.
    /// UNVERIFIED here: that the first update is the current path. The header says the handler is called with the
    /// current path when the monitor starts, "one or more times", and a listen-only run saw the first call a few
    /// milliseconds after start; a second call at start would cost one extra wake.
    public static func stream() -> AsyncStream<Void> { stream(source: NWPathUpdateSource()) }

    static func stream(source: some PathUpdateSource) -> AsyncStream<Void> {
        let (stream, continuation) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        // The handler runs on the monitor's serial queue; the lock is only for the type checker.
        let seenFirst = Mutex(false)
        continuation.onTermination = { _ in source.cancel() }
        source.start {
            if seenFirst.withLock({ seen in defer { seen = true }; return seen }) { continuation.yield(()) }
        }
        return stream
    }
}

/// A path monitor that is started once: a cancelled one cannot be restarted.
final class NWPathUpdateSource: PathUpdateSource {
    private let monitor = NWPathMonitor()
    private let queue = DispatchQueue(label: "greed.network-changes")

    func start(_ handler: @escaping @Sendable () -> Void) {
        monitor.pathUpdateHandler = { _ in handler() }
        monitor.start(queue: queue)
    }

    func cancel() { monitor.cancel() }
}
#endif
