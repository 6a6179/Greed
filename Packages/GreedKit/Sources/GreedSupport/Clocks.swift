import Foundation
import Synchronization

/// Raw clock reads. Both are monotonic; they differ in what they do while the device sleeps.
public enum MonotonicClock {
    /// Keeps counting while the device sleeps (`mach_continuous_time`).
    public static func continuousNanoseconds() -> UInt64 {
        clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)
    }

    /// Stops while the device sleeps (`mach_absolute_time`).
    public static func suspendingNanoseconds() -> UInt64 {
        clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
    }

    public static func continuousSeconds() -> Double { Double(continuousNanoseconds()) / 1e9 }
    public static func suspendingSeconds() -> Double { Double(suspendingNanoseconds()) / 1e9 }
}

extension Duration {
    public var totalSeconds: Double {
        let c = components
        return Double(c.seconds) + Double(c.attoseconds) / 1e18
    }
}

public struct ClockReadings: Sendable, Equatable {
    /// Elapsed time on the clock that keeps counting while the device sleeps.
    public var continuous: Duration
    /// Elapsed time on the clock that stops while the device sleeps.
    public var suspending: Duration

    public init(continuous: Duration, suspending: Duration) {
        self.continuous = continuous
        self.suspending = suspending
    }
}

/// Source of the two clocks the heartbeat compares. Injectable so tests control time.
public protocol HeartbeatClock: Sendable {
    func read() -> ClockReadings
}

public struct SystemHeartbeatClock: HeartbeatClock {
    private let continuousStart = ContinuousClock.now
    private let suspendingStart = SuspendingClock.now

    public init() {}

    public func read() -> ClockReadings {
        ClockReadings(continuous: ContinuousClock.now - continuousStart, suspending: SuspendingClock.now - suspendingStart)
    }
}

/// Clock for tests. Time only moves when told to.
public final class ManualHeartbeatClock: HeartbeatClock, Sendable {
    private let state = Mutex<ClockReadings>(ClockReadings(continuous: .zero, suspending: .zero))

    public init() {}

    public func read() -> ClockReadings { state.withLock { $0 } }

    /// Time passes with the device awake: both clocks advance. This is what a normal tick looks like, and also what
    /// a process suspended on an awake device sees, because the device never slept.
    public func advance(awake duration: Duration) {
        state.withLock {
            $0.continuous += duration
            $0.suspending += duration
        }
    }

    /// The device slept: only the continuous clock advances.
    public func advance(deviceAsleep duration: Duration) {
        state.withLock { $0.continuous += duration }
    }
}

public struct HeartbeatConfiguration: Sendable, Equatable {
    /// Time between ticks.
    public var interval: Duration
    /// A continuous-clock delta at or above this is a gap rather than jitter.
    public var gapThreshold: Duration
    /// A gap counts as the device sleeping when the continuous clock ran ahead of the suspending clock by at least this
    /// fraction of the gap; otherwise both clocks saw it and the process was suspended.
    public var sleepFraction: Double

    public init(interval: Duration = .seconds(1), gapThreshold: Duration = .seconds(3), sleepFraction: Double = 0.5) {
        self.interval = interval
        self.gapThreshold = gapThreshold
        self.sleepFraction = sleepFraction
    }
}

public enum HeartbeatEvent: Sendable, Equatable {
    /// The tick arrived about on time. `lateness` may be zero or even slightly negative.
    case normal(lateness: Duration)
    /// Both clocks saw a gap of similar size: the process did not run, the device stayed awake.
    case processSuspended(duration: Duration)
    /// The continuous clock ran ahead of the suspending clock: the device slept for `asleep`, and was awake for `awake`.
    case deviceSlept(asleep: Duration, awake: Duration)
}

/// Compares the suspending and continuous clocks on every tick (the engine ticks at 1 Hz).
///
/// `mach_absolute_time` stops while the device sleeps, `mach_continuous_time` does not, and a suspended process
/// on an awake device sees the same gap on both. So a gap in both clocks means the process was suspended,
/// and a continuous gap much larger than the suspending gap means the device slept.
public struct HeartbeatMonitor: Sendable {
    private let clock: any HeartbeatClock
    public let configuration: HeartbeatConfiguration
    private var last: ClockReadings

    public private(set) var suspensionCount = 0
    public private(set) var deviceSleepCount = 0
    public private(set) var lastSuspensionGap: Duration?
    public private(set) var lastDeviceSleep: Duration?

    public init(clock: any HeartbeatClock = SystemHeartbeatClock(), configuration: HeartbeatConfiguration = HeartbeatConfiguration()) {
        self.clock = clock
        self.configuration = configuration
        self.last = clock.read()
    }

    public var lastSuspensionGapSeconds: Double? { lastSuspensionGap?.totalSeconds }

    /// Forgets the time since the last tick. Without this, the first tick after a start measures everything since the
    /// monitor was built (or since the previous stop) and reports it as a suspension. Counters are kept: they are evidence.
    public mutating func rebaseline() {
        last = clock.read()
    }

    public mutating func tick() -> HeartbeatEvent {
        let now = clock.read()
        let continuousDelta = now.continuous - last.continuous
        let suspendingDelta = now.suspending - last.suspending
        last = now

        guard continuousDelta >= configuration.gapThreshold else {
            return .normal(lateness: continuousDelta - configuration.interval)
        }

        let asleep = continuousDelta - suspendingDelta
        if asleep.totalSeconds >= configuration.sleepFraction * continuousDelta.totalSeconds {
            deviceSleepCount += 1
            lastDeviceSleep = asleep
            return .deviceSlept(asleep: asleep, awake: suspendingDelta)
        }
        suspensionCount += 1
        lastSuspensionGap = continuousDelta
        return .processSuspended(duration: continuousDelta)
    }
}
