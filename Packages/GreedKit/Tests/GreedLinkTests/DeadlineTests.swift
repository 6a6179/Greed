import Foundation
import Synchronization
import Testing

@testable import GreedLink

/// Lets a test's body wait until its deadline has fired, the way a read waits until its connection is cancelled.
private final class Gate: Sendable {
    private let state = Mutex<(open: Bool, waiter: CheckedContinuation<Void, Never>?)>((false, nil))

    func wait() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let openAlready = state.withLock { state -> Bool in
                if state.open { return true }
                state.waiter = continuation
                return false
            }
            if openAlready { continuation.resume() }
        }
    }

    func open() {
        let waiter = state.withLock { state -> CheckedContinuation<Void, Never>? in
            state.open = true
            defer { state.waiter = nil }
            return state.waiter
        }
        waiter?.resume()
    }
}

/// Counts how often a deadline fired.
private final class Counter: Sendable {
    private let count = Mutex(0)
    func add() { count.withLock { $0 += 1 } }
    var value: Int { count.withLock { $0 } }
}

extension LinkTests {
    @Suite struct DeadlineTests {
        /// What `onExpire` does in these tests: lets the body go, then holds the timer back long enough for the body's
        /// end to reach the caller first. That is the order a cancelled read can come back in on a busy machine. The
        /// body ends only when this runs, so the tests that use it carry a time limit: without the deadline firing
        /// they would wait for ever instead of failing.
        private static func releaseAndLinger(_ gate: Gate, _ fired: Counter) -> @Sendable () -> Void {
            {
                fired.add()
                gate.open()
                Thread.sleep(forTimeInterval: 0.1)
            }
        }

        @Test(.timeLimit(.minutes(1))) func aBodyEndedByTheDeadlineIsATimeoutEvenWhenItReturnsFirst() async {
            let gate = Gate()
            let fired = Counter()
            // The body returns nil, as a read does when its connection is cancelled.
            await #expect(throws: StreamError.timeout) {
                _ = try await withDeadline(0.05, onExpire: Self.releaseAndLinger(gate, fired)) { () -> [UInt8]? in
                    await gate.wait()
                    return nil
                }
            }
            #expect(fired.value == 1)
        }

        @Test(.timeLimit(.minutes(1))) func aBodyEndedByTheDeadlineIsATimeoutEvenWhenItThrowsFirst() async {
            let gate = Gate()
            let fired = Counter()
            await #expect(throws: StreamError.timeout) {
                _ = try await withDeadline(0.05, onExpire: Self.releaseAndLinger(gate, fired)) { () -> Int in
                    await gate.wait()
                    throw StreamError.cancelled
                }
            }
            #expect(fired.value == 1)
        }

        @Test func aBodyThatEndsInTimeKeepsItsAnswer() async throws {
            let fired = Counter()
            let value = try await withDeadline(5, onExpire: { fired.add() }) { 7 }
            #expect(value == 7)
            #expect(fired.value == 0)
        }

        @Test func anOrderlyEndInTimeIsNotATimeout() async throws {
            // nil is a real answer here (the peer's orderly end), not the timer's.
            let value = try await withDeadline(5, onExpire: {}) { () -> [UInt8]? in nil }
            #expect(value == nil)
        }

        @Test func aBodysOwnErrorInTimeIsKept() async {
            await #expect(throws: StreamError.refused) {
                _ = try await withDeadline(5, onExpire: {}) { () -> Int in throw StreamError.refused }
            }
        }

        @Test func theRaceIsDecidedOnce() {
            let endedFirst = DeadlineRace()
            endedFirst.bodyEnded()
            #expect(endedFirst.expire() == false)
            #expect(endedFirst.expired == false)

            let expiredFirst = DeadlineRace()
            #expect(expiredFirst.expire() == true)
            expiredFirst.bodyEnded()
            #expect(expiredFirst.expired == true)
            #expect(expiredFirst.expire() == false)
        }
    }
}
