#if os(iOS)
import AVFoundation
import Foundation
@testable import GreedPhoneKit
import GreedProtocol
import Testing

/// The layers against the simulator's real AVFoundation and UIKit. What iOS does with a silent stream in the
/// background cannot be tested here; these check the parts that must not trap or lie.
@Suite("Keepalive layers in the simulator", .serialized)
@MainActor
struct KeepaliveLayerTests {
    let stripped = InfoPlistAudit(backgroundModes: [], hasLocationUsageDescription: true)
    let intact = InfoPlistAudit(backgroundModes: ["audio", "location"], hasLocationUsageDescription: true)

    @Test func strippedModesMakeAudioAndLocationUnavailableWithoutTrapping() {
        let coordinator = KeepaliveCoordinator(audit: stripped)
        coordinator.start(KeepaliveConfig())
        let status = coordinator.status
        #expect(status.silentAudio.phase == .unavailable)
        #expect(status.silentAudio.detail?.contains("audio") == true)
        #expect(status.location.phase == .unavailable)
        #expect(status.location.detail?.contains("location") == true)
        #expect(coordinator.audio.state != .active)
        coordinator.stop()
        #expect(coordinator.status.silentAudio.phase == .off && coordinator.status.location.phase == .off)
    }

    @Test func smokeModeRunsNothing() {
        let coordinator = KeepaliveCoordinator(audit: intact, smoke: true)
        coordinator.start(KeepaliveConfig())
        #expect(coordinator.status == KeepaliveStatus())
        #expect(coordinator.audio.state == .off && coordinator.location.state == .off && coordinator.awake.state == .off)
        coordinator.stop()
    }

    @Test func audioLayerArmsPlaysAndStopsCleanly() async throws {
        let audio = AudioKeepalive()
        audio.start(variant: .silence, availability: .available)
        // The simulator has an audio session; if the host denies it the layer must say failed, not crash.
        switch audio.state {
        case .active:
            audio.watchdogTick()
            #expect(audio.state == .active)
        case .failed(let reason):
            Issue.record("audio did not arm in the simulator: \(reason)")
        default:
            Issue.record("unexpected state \(audio.state)")
        }
        // An unchanged variant (an egress edit over the API, say) must not rebuild the engine or count as a re-arm.
        let rearms = audio.rearmCount
        audio.start(variant: .silence, availability: .available)
        #expect(audio.rearmCount == rearms)
        audio.start(variant: .lowNoise, availability: .available)
        #expect(audio.variant == .lowNoise)
        #expect(audio.rearmCount == rearms + 1)
        audio.stop()
        #expect(audio.state == .off)
    }

    @Test func audioBuffersAreSilentOrNearlySo() throws {
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1))
        let silent = try #require(AudioKeepalive.makeBuffer(format: format, variant: .silence))
        let noisy = try #require(AudioKeepalive.makeBuffer(format: format, variant: .lowNoise))
        #expect(silent.frameLength == 44_100 && noisy.frameLength == 44_100)
        let s = UnsafeBufferPointer(start: try #require(silent.floatChannelData)[0], count: 44_100)
        let n = UnsafeBufferPointer(start: try #require(noisy.floatChannelData)[0], count: 44_100)
        #expect(s.allSatisfy { $0 == 0 })
        #expect(n.contains { $0 != 0 })
        #expect(n.allSatisfy { abs($0) <= 3.2e-5 })
    }

    @Test func interruptionReasonsAreDescribed() {
        #expect(AudioKeepalive.describe(reasonRaw: nil) == "unknown reason")
        #expect(AudioKeepalive.describe(reasonRaw: 0).contains("another app"))
        #expect(AudioKeepalive.describe(reasonRaw: 999) == "reason 999")
    }

    @Test func locationLayerRefusesToStartWithoutItsBackgroundMode() {
        let location = LocationKeepalive()
        location.start(availability: .unavailable("no mode"), requestPermission: false)
        #expect(location.state == .unavailable("no mode"))
        location.stop()
        #expect(location.state == .off)
    }

    @Test func stopWithoutStartIsHarmless() {
        let coordinator = KeepaliveCoordinator(audit: intact)
        coordinator.stop()
        coordinator.stop()
        #expect(!coordinator.isRunning)
    }
}
#endif
