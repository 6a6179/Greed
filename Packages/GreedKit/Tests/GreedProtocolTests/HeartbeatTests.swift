import Foundation
import GreedSupport
import Testing

@Suite("Heartbeat classifier")
struct HeartbeatTests {
    func make() -> (ManualHeartbeatClock, HeartbeatMonitor) {
        let clock = ManualHeartbeatClock()
        return (clock, HeartbeatMonitor(clock: clock))
    }

    @Test func normalJitterIsNotAGap() {
        let (clock, monitor0) = make()
        var monitor = monitor0
        for delta in [1.0, 1.02, 0.97, 1.4, 2.9, 0.2] {
            clock.advance(awake: .seconds(delta))
            guard case .normal = monitor.tick() else { Issue.record("\(delta)s should be normal"); continue }
        }
        #expect(monitor.suspensionCount == 0 && monitor.deviceSleepCount == 0)
        #expect(monitor.lastSuspensionGapSeconds == nil)
    }

    @Test func latenessIsReportedAgainstTheInterval() {
        let (clock, monitor0) = make()
        var monitor = monitor0
        clock.advance(awake: .milliseconds(1250))
        #expect(monitor.tick() == .normal(lateness: .milliseconds(250)))
    }

    @Test func gapInBothClocksMeansTheProcessWasSuspended() {
        let (clock, monitor0) = make()
        var monitor = monitor0
        clock.advance(awake: .seconds(45))
        #expect(monitor.tick() == .processSuspended(duration: .seconds(45)))
        #expect(monitor.suspensionCount == 1)
        #expect(monitor.deviceSleepCount == 0)
        #expect(monitor.lastSuspensionGapSeconds == 45)
    }

    @Test func continuousGapMuchLargerThanSuspendingGapMeansTheDeviceSlept() {
        let (clock, monitor0) = make()
        var monitor = monitor0
        clock.advance(deviceAsleep: .seconds(600))
        clock.advance(awake: .seconds(1))
        #expect(monitor.tick() == .deviceSlept(asleep: .seconds(600), awake: .seconds(1)))
        #expect(monitor.deviceSleepCount == 1)
        #expect(monitor.suspensionCount == 0, "a device sleep is not counted as a process suspension")
        #expect(monitor.lastSuspensionGapSeconds == nil)
        #expect(monitor.lastDeviceSleep == .seconds(600))
    }

    @Test func mixedGapIsClassifiedByWhicheverDominates() {
        let (clock, monitor0) = make()
        var monitor = monitor0
        // 10 s suspended while awake then 60 s asleep: sleep is most of the gap.
        clock.advance(awake: .seconds(10))
        clock.advance(deviceAsleep: .seconds(60))
        #expect(monitor.tick() == .deviceSlept(asleep: .seconds(60), awake: .seconds(10)))

        // 90 s suspended while awake and 5 s asleep: the process was suspended.
        clock.advance(awake: .seconds(90))
        clock.advance(deviceAsleep: .seconds(5))
        #expect(monitor.tick() == .processSuspended(duration: .seconds(95)))
        #expect(monitor.suspensionCount == 1 && monitor.deviceSleepCount == 1)
    }

    @Test func thresholdIsInclusiveAndConfigurable() {
        let clock = ManualHeartbeatClock()
        var monitor = HeartbeatMonitor(clock: clock)
        clock.advance(awake: .milliseconds(2999))
        #expect(monitor.tick() == .normal(lateness: .milliseconds(1999)))
        clock.advance(awake: .seconds(3))
        #expect(monitor.tick() == .processSuspended(duration: .seconds(3)))

        let strict = ManualHeartbeatClock()
        var tight = HeartbeatMonitor(clock: strict, configuration: HeartbeatConfiguration(gapThreshold: .milliseconds(1500)))
        strict.advance(awake: .seconds(2))
        #expect(tight.tick() == .processSuspended(duration: .seconds(2)))
    }

    @Test func eachTickMeasuresFromTheLastTick() {
        let (clock, monitor0) = make()
        var monitor = monitor0
        clock.advance(awake: .seconds(20))
        _ = monitor.tick()
        clock.advance(awake: .seconds(1))
        #expect(monitor.tick() == .normal(lateness: .zero))
        clock.advance(awake: .seconds(8))
        #expect(monitor.tick() == .processSuspended(duration: .seconds(8)))
        #expect(monitor.suspensionCount == 2)
        #expect(monitor.lastSuspensionGapSeconds == 8)
    }

    @Test func systemClockProducesNormalTicks() {
        var monitor = HeartbeatMonitor()
        #expect(monitor.tick() != .deviceSlept(asleep: .seconds(1), awake: .zero))
        guard case .normal = monitor.tick() else { Issue.record("two immediate ticks must be normal"); return }
    }

    @Test func rawClocksAreMonotonicAndConsistent() {
        // Suspending first: on a machine that has never slept the two clocks are equal, so whichever is read second
        // is a few nanoseconds ahead.
        let s1 = MonotonicClock.suspendingNanoseconds(), c1 = MonotonicClock.continuousNanoseconds()
        let s2 = MonotonicClock.suspendingNanoseconds(), c2 = MonotonicClock.continuousNanoseconds()
        #expect(c2 >= c1 && s2 >= s1)
        #expect(c1 >= s1, "the continuous clock never reads behind the suspending clock")
        #expect(Duration.seconds(2).totalSeconds == 2)
        #expect(Duration.milliseconds(1500).totalSeconds == 1.5)
    }
}

@Suite struct HeartbeatRebaseline {
    @Test func rebaselineDropsTheIdleTimeButKeepsTheCounters() {
        let clock = ManualHeartbeatClock()
        var monitor = HeartbeatMonitor(clock: clock)
        clock.advance(awake: .seconds(10))
        if case .processSuspended = monitor.tick() {} else { Issue.record("expected a suspension") }
        #expect(monitor.suspensionCount == 1)

        clock.advance(awake: .seconds(300))
        monitor.rebaseline()
        clock.advance(awake: .seconds(1))
        if case .normal = monitor.tick() {} else { Issue.record("the idle time before rebaseline must not count") }
        #expect(monitor.suspensionCount == 1)
    }
}
