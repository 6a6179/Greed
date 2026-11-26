#if os(iOS)
import AVFoundation
import Foundation
import GreedProtocol
import Observation

/// Silent playback that keeps the audio background mode, and with it the process, alive.
///
/// An `AVAudioPlayerNode` loops a one-second buffer of zeros (or of noise near -90 dBFS) through an `AVAudioEngine`;
/// there is no render callback. Whether iOS counts a silent stream as audio playing is exactly what the device
/// tests have to prove, so this layer reports what it observed instead of assuming.
@MainActor @Observable
public final class AudioKeepalive {
    public private(set) var state: KeepaliveLayerState = .off
    public private(set) var interruptionCount = 0
    public private(set) var lastReason: String?
    public private(set) var rearmCount = 0
    public private(set) var variant: AudioVariant = .silence
    @ObservationIgnored public var onChange: (() -> Void)?

    @ObservationIgnored private var engine: AVAudioEngine?
    @ObservationIgnored private var player: AVAudioPlayerNode?
    @ObservationIgnored private var observers: [any NSObjectProtocol] = []
    @ObservationIgnored private var engineObserver: (any NSObjectProtocol)?
    @ObservationIgnored private var watchdog: Task<Void, Never>?
    @ObservationIgnored private var wanted = false
    @ObservationIgnored private var interrupted = false
    @ObservationIgnored private var ticksSinceAttempt = 0

    public init() {}

    public static let watchdogInterval: Duration = .seconds(5)
    private static let sampleRate = 44_100.0
    /// About -90 dBFS.
    private static let noiseAmplitude: Float = 3.2e-5

    public func start(variant: AudioVariant, availability: LayerAvailability) {
        if case .unavailable(let reason) = availability {
            setState(.unavailable(reason))
            return
        }
        let variantChanged = variant != self.variant
        self.variant = variant
        guard !wanted else {
            // Re-applying an unchanged config (an egress edit, say) must not interrupt playback or inflate rearmCount.
            if variantChanged || engine == nil { rearm(reason: "variant changed") }
            return
        }
        wanted = true
        setState(.starting)
        installSessionObservers()
        rearm(reason: "start")
        startWatchdog()
    }

    public func stop() {
        wanted = false
        interrupted = false
        watchdog?.cancel()
        watchdog = nil
        removeObservers()
        let hadEngine = engine != nil
        teardownEngine()
        if hadEngine { try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation) }
        setState(.off)
    }

    // MARK: Engine

    private func rearm(reason: String) {
        ticksSinceAttempt = 0
        teardownEngine()
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try? session.setPrefersNoInterruptionsFromSystemAlerts(true)
            try session.setActive(true)

            let engine = AVAudioEngine()
            let player = AVAudioPlayerNode()
            engine.attach(player)
            guard let format = AVAudioFormat(standardFormatWithSampleRate: Self.sampleRate, channels: 1),
                  let buffer = Self.makeBuffer(format: format, variant: variant) else {
                setState(.failed("could not create the audio buffer"))
                return
            }
            engine.connect(player, to: engine.mainMixerNode, format: format)
            player.scheduleBuffer(buffer, at: nil, options: .loops)
            try engine.start()
            player.play()
            self.engine = engine
            self.player = player

            engineObserver = NotificationCenter.default.addObserver(
                forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.rearm(reason: "engine configuration change") }
            }
            if reason != "start" { rearmCount += 1 }
            interrupted = false
            setState(.active)
        } catch {
            teardownEngine()
            lastReason = "arm failed: \(error.localizedDescription)"
            setState(.failed(error.localizedDescription))
        }
    }

    static func makeBuffer(format: AVAudioFormat, variant: AudioVariant) -> AVAudioPCMBuffer? {
        let frames = AVAudioFrameCount(Self.sampleRate)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames),
              let channel = buffer.floatChannelData?[0] else { return nil }
        buffer.frameLength = frames
        switch variant {
        case .silence:
            for i in 0..<Int(frames) { channel[i] = 0 }
        case .lowNoise:
            var rng = SystemRandomNumberGenerator()
            for i in 0..<Int(frames) { channel[i] = Float.random(in: -noiseAmplitude...noiseAmplitude, using: &rng) }
        }
        return buffer
    }

    private func teardownEngine() {
        if let token = engineObserver { NotificationCenter.default.removeObserver(token) }
        engineObserver = nil
        player?.stop()
        engine?.stop()
        player = nil
        engine = nil
    }

    private var isPlaying: Bool {
        (engine?.isRunning ?? false) && (player?.isPlaying ?? false)
    }

    // MARK: Notifications and watchdog

    private func installSessionObservers() {
        let center = NotificationCenter.default
        let session = AVAudioSession.sharedInstance()
        observers.append(center.addObserver(forName: AVAudioSession.interruptionNotification, object: session, queue: .main) { [weak self] note in
            let type = (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt).flatMap(AVAudioSession.InterruptionType.init(rawValue:))
            let reasonRaw = note.userInfo?[AVAudioSessionInterruptionReasonKey] as? UInt
            MainActor.assumeIsolated { self?.interruption(type: type, reasonRaw: reasonRaw) }
        })
        observers.append(center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: session, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.lastReason = "media services were reset"
                self?.rearm(reason: "media services reset")
            }
        })
    }

    private func interruption(type: AVAudioSession.InterruptionType?, reasonRaw: UInt?) {
        guard wanted else { return }
        switch type {
        case .began:
            interruptionCount += 1
            interrupted = true
            let reason = Self.describe(reasonRaw: reasonRaw)
            lastReason = "interruption began: \(reason)"
            setState(.interrupted(reason))
        case .ended:
            // Resume whatever `shouldResume` says: this layer exists to keep running.
            lastReason = "interruption ended"
            rearm(reason: "interruption ended")
        case .none, .some:
            break
        }
    }

    static func describe(reasonRaw: UInt?) -> String {
        guard let reasonRaw else { return "unknown reason" }
        switch AVAudioSession.InterruptionReason(rawValue: reasonRaw) {
        case .default: return "another app or a call took the audio session"
        case .builtInMicMuted: return "built-in microphone muted"
        case .routeDisconnected: return "audio route disconnected"
        default: return "reason \(reasonRaw)"
        }
    }

    private func startWatchdog() {
        watchdog?.cancel()
        watchdog = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.watchdogInterval)
                guard let self, !Task.isCancelled else { return }
                self.watchdogTick()
            }
        }
    }

    func watchdogTick() {
        guard wanted else { return }
        ticksSinceAttempt += 1
        if isPlaying {
            if state != .active, !interrupted { setState(.active) }
            return
        }
        // While the system holds the session, trying every 5 s just fails; back off to every 15 s.
        if interrupted, ticksSinceAttempt < 3 { return }
        lastReason = "watchdog: engine was not playing"
        rearm(reason: "watchdog")
    }

    private func removeObservers() {
        for token in observers { NotificationCenter.default.removeObserver(token) }
        observers.removeAll()
    }

    private func setState(_ new: KeepaliveLayerState) {
        guard state != new else { return }
        state = new
        onChange?()
    }
}
#endif
