import Foundation
import Synchronization
import Testing

@testable import GreedLink

private final class FakePathSource: PathUpdateSource {
    private let handler = Locked<(@Sendable () -> Void)?>(nil)
    let cancelled = Locked(0)

    func start(_ handler: @escaping @Sendable () -> Void) { self.handler.withLock { $0 = handler } }
    func cancel() { cancelled.withLock { $0 += 1 } }
    func fire() { handler.withLock { $0 }?() }
}

/// Counts the elements that arrive, in the background.
private final class Elements: Sendable {
    private let seen = Locked(0)
    private let task: Task<Void, Never>

    init(_ stream: AsyncStream<Void>) {
        let count = seen
        task = Task { for await _ in stream { count.withLock { $0 += 1 } } }
    }

    var count: Int { seen.withLock { $0 } }
    func stop() { task.cancel() }
}

extension LinkTests {
    @Suite struct SystemNetworkChangesTests {
        @Test func theFirstUpdateIsOnlyTheBaselineAndEveryLaterOneIsAChange() async throws {
            let source = FakePathSource()
            let reader = Elements(SystemNetworkChanges.stream(source: source))
            defer { reader.stop() }
            source.fire()
            source.fire()
            #expect(await waitUntil(timeout: 15) { reader.count >= 1 })
            // Seconds of margin for a late second element (a lower bound on what the test can miss, never a flake).
            try await Task.sleep(for: .milliseconds(2000))
            #expect(reader.count == 1, "the baseline is no change, the second update is one")
        }

        @Test func anUpdateThatLooksLikeTheLastOneStillCounts() async throws {
            let source = FakePathSource()
            let stream = SystemNetworkChanges.stream(source: source)
            var iterator = stream.makeAsyncIterator()
            source.fire()
            for _ in 0..<3 {
                source.fire()
                #expect(await iterator.next() != nil)
            }
        }

        @Test func endingTheStreamCancelsTheSource() async throws {
            let source = FakePathSource()
            let stream = SystemNetworkChanges.stream(source: source)
            let task = Task { for await _ in stream {} }
            try await Task.sleep(for: .milliseconds(200))
            task.cancel()
            #expect(await waitUntil(timeout: 15) { source.cancelled.withLock { $0 } == 1 })
        }

        /// The real monitor, listened to and cancelled. What it delivers depends on the machine's network, so nothing is
        /// asserted about elements.
        @Test(.timeLimit(.minutes(1))) func theRealMonitorStartsAndStops() async {
            let task = Task { for await _ in SystemNetworkChanges.stream() {} }
            try? await Task.sleep(for: .milliseconds(300))
            task.cancel()
            await task.value
        }
    }
}
