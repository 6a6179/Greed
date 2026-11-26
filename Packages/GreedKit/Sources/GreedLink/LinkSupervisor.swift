#if os(macOS)
import Foundation
import GreedProtocol
import Synchronization

public struct LinkConfiguration: Sendable {
    public var usbmux: UsbmuxClient
    public var phonePort: UInt16
    /// 0 picks any free port, which tests want; the app uses the default and falls back to the next free one.
    public var forwarderPort: UInt16
    /// The UDID remembered from an earlier choice. With none, the only attached USB device is used.
    public var preferredUDID: String?
    public var healthyInterval: Double
    /// Delays between probes while the phone is not answering, then the last one repeats.
    public var unhealthyBackoff: [Double]
    /// How long to wait for a device to appear when none is attached and no event arrives.
    public var idleInterval: Double
    public var silenceDeadline: Double
    public var probeDeadline: Double

    public init(
        usbmux: UsbmuxClient = UsbmuxClient(), phonePort: UInt16 = Wire.phoneProxyPort,
        forwarderPort: UInt16 = Wire.macForwarderPort, preferredUDID: String? = nil, healthyInterval: Double = 5,
        unhealthyBackoff: [Double] = [0.5, 1, 2], idleInterval: Double = 10, silenceDeadline: Double = 2, probeDeadline: Double = 5
    ) {
        self.usbmux = usbmux
        self.phonePort = phonePort
        self.forwarderPort = forwarderPort
        self.preferredUDID = preferredUDID
        self.healthyInterval = healthyInterval
        self.unhealthyBackoff = unhealthyBackoff
        self.idleInterval = idleInterval
        self.silenceDeadline = silenceDeadline
        self.probeDeadline = probeDeadline
    }
}

public struct LinkDevice: Sendable, Equatable, Codable {
    public var deviceID: Int
    public var udid: String
    public var productID: Int?
}

/// Everything a menu bar UI needs, in one value.
public struct LinkSnapshot: Sendable, Equatable, Codable {
    /// False while usbmuxd cannot be reached.
    public var usbmuxReachable: Bool
    public var devices: [LinkDevice]
    public var selectedUDID: String?
    /// More than one device is attached and none is chosen.
    public var needsDeviceChoice: Bool
    public var state: PhoneState
    public var detail: String?
    /// The phone's last good status. Cleared once the phone stops answering.
    public var phone: StatusResponse?
    public var forwarder: LinkForwarder.Snapshot
    public var lastProbeAt: Date?
    public var lastProbeMilliseconds: Double?

    public var isSimulator: Bool { phone?.isSimulator ?? false }
}

/// Ties device selection, usbmux events, probing and the forwarder together and publishes the result.
///
/// Usable from a `@MainActor` app: `snapshots()` is an `AsyncStream` to iterate in a task, and every method can be
/// awaited from any actor.
public actor LinkSupervisor {
    private let configuration: LinkConfiguration
    private let forwarder: LinkForwarder
    /// Read by the forwarder's dial closure on another thread, so it lives outside the actor.
    private let dialTarget = DialTarget()

    private var devices: [Int: UsbmuxDevice] = [:]
    private var preferredUDID: String?
    private var usbmuxReachable = false
    private var tracker = HealthTracker()
    private var lastProbeAt: Date?
    private var lastProbeMilliseconds: Double?
    private var subscribers: [Int: AsyncStream<LinkSnapshot>.Continuation] = [:]
    private var nextSubscriber = 0
    private var eventsTask: Task<Void, Never>?
    private var probeTask: Task<Void, Never>?
    private let wakeup = Wakeup()
    private var started = false
    private var settled = false

    public init(configuration: LinkConfiguration = LinkConfiguration()) {
        self.configuration = configuration
        preferredUDID = configuration.preferredUDID
        let target = dialTarget
        let client = configuration.usbmux
        let port = configuration.phonePort
        forwarder = LinkForwarder(dialer: PhoneDialer(label: "usbmux selected device") { queue in
            guard let id = target.value else { throw UsbmuxError.badDevice }
            return try await client.connect(deviceID: id, port: port, queue: queue)
        })
    }

    /// Starts the forwarder and the background work. Returns the forwarder's bound port.
    @discardableResult
    public func start() async throws -> UInt16 {
        let bound = try await forwarder.start(preferredPort: configuration.forwarderPort)
        guard !started else { return bound }
        started = true
        let client = configuration.usbmux
        eventsTask = Task { [self] in
            for await event in client.events() { handle(event) }
        }
        probeTask = Task { [self] in await probeLoop() }
        publish()
        return bound
    }

    public func stop() {
        eventsTask?.cancel()
        probeTask?.cancel()
        eventsTask = nil
        probeTask = nil
        started = false
        forwarder.stop()
        for continuation in subscribers.values { continuation.finish() }
        subscribers.removeAll()
    }

    public func snapshots() -> AsyncStream<LinkSnapshot> {
        let (stream, continuation) = AsyncStream.makeStream(of: LinkSnapshot.self, bufferingPolicy: .bufferingNewest(1))
        let id = nextSubscriber
        nextSubscriber += 1
        subscribers[id] = continuation
        continuation.onTermination = { [weak self] _ in
            Task { await self?.unsubscribe(id) }
        }
        continuation.yield(current())
        return stream
    }

    private func unsubscribe(_ id: Int) { subscribers[id] = nil }

    public func current() -> LinkSnapshot {
        let selection = selectedDevice()
        let choice = selection == nil && devices.count > 1
        return LinkSnapshot(
            usbmuxReachable: usbmuxReachable,
            devices: devices.values.sorted { $0.deviceID < $1.deviceID }.map {
                LinkDevice(deviceID: $0.deviceID, udid: $0.serialNumber, productID: $0.productID)
            },
            selectedUDID: selection?.serialNumber, needsDeviceChoice: choice, state: tracker.state,
            detail: choice ? "several devices are attached; choose one" : tracker.detail, phone: tracker.status,
            forwarder: forwarder.snapshot(), lastProbeAt: lastProbeAt, lastProbeMilliseconds: lastProbeMilliseconds
        )
    }

    /// Chooses the device to use (nil goes back to automatic selection) and re-probes at once.
    public func selectDevice(udid: String?) {
        preferredUDID = udid
        wakeup.signal()
    }

    /// Re-lists devices and probes straight away. Call it when the Mac wakes.
    public func noteWake() {
        wakeup.signal()
    }

    public func probeNow() { wakeup.signal() }

    // MARK: Selection and events

    private func selectedDevice() -> UsbmuxDevice? {
        if let preferredUDID { return devices.values.first { $0.serialNumber == preferredUDID } }
        return devices.count == 1 ? devices.values.first : nil
    }

    private func handle(_ event: UsbmuxEvent) {
        switch event {
        case .listening:
            usbmuxReachable = true
            // usbmuxd replays its devices right after this; give them a moment before concluding there are none.
            if !settled {
                settled = true
                Task { [wakeup] in
                    try? await Task.sleep(for: .milliseconds(300))
                    wakeup.signal()
                }
            }
        case .lost:
            usbmuxReachable = false
            devices.removeAll()
            settled = true
        case .attached(let device):
            if device.isUSB { devices[device.deviceID] = device }
        case .detached(let id):
            devices[id] = nil
        case .paired:
            break
        }
        if case .listening = event {} else { wakeup.signal() }
        publish()
    }

    // MARK: Probing

    private func probeLoop() async {
        var failures = 0
        // The first verdict waits for the first usbmux event, so a device that is already attached is not reported as missing.
        await wakeup.wait(timeout: 2)
        while !Task.isCancelled {
            let device = selectedDevice()
            dialTarget.value = device?.deviceID
            var outcome = ProbeOutcome.noDevice
            if let device {
                let probe = PhoneProbe(
                    dialer: .usbmux(client: configuration.usbmux, deviceID: device.deviceID, port: configuration.phonePort),
                    silenceDeadline: configuration.silenceDeadline, deadline: configuration.probeDeadline
                )
                let started = ContinuousClock.now
                outcome = await probe.probe()
                let elapsed = started.duration(to: .now)
                lastProbeMilliseconds = Double(elapsed.components.seconds) * 1000 + Double(elapsed.components.attoseconds) / 1e15
                lastProbeAt = Date()
                // The device may have changed while the probe ran; its answer then says nothing about the new one.
                if selectedDevice()?.deviceID != device.deviceID { continue }
            } else {
                lastProbeMilliseconds = nil
            }
            tracker.record(outcome)
            forwarder.setFastReject(!tracker.state.phoneIsServing)
            publish()

            let delay: Double
            if device == nil {
                failures = 0
                delay = configuration.idleInterval
            } else if outcome.isSuccess {
                failures = 0
                delay = configuration.healthyInterval
            } else {
                let steps = configuration.unhealthyBackoff
                delay = steps.isEmpty ? 2 : steps[min(failures, steps.count - 1)]
                failures += 1
            }
            await wakeup.wait(timeout: delay)
            if Task.isCancelled { break }
        }
    }

    private func publish() {
        guard !subscribers.isEmpty else { return }
        let snapshot = current()
        for continuation in subscribers.values { continuation.yield(snapshot) }
    }
}

final class DialTarget: Sendable {
    private let storage = Mutex<Int?>(nil)

    var value: Int? {
        get { storage.withLock { $0 } }
        set { storage.withLock { $0 = newValue } }
    }
}

/// A one-slot signal that cuts a sleep short. A signal that arrives while nobody waits is remembered for the next wait.
final class Wakeup: Sendable {
    private struct State {
        var pending = false
        var waiter: CheckedContinuation<Void, Never>?
    }

    private let state = Mutex(State())

    func signal() {
        let waiter = state.withLock { s -> CheckedContinuation<Void, Never>? in
            if let w = s.waiter {
                s.waiter = nil
                return w
            }
            s.pending = true
            return nil
        }
        waiter?.resume()
    }

    private func expire() {
        state.withLock { s -> CheckedContinuation<Void, Never>? in
            defer { s.waiter = nil }
            return s.waiter
        }?.resume()
    }

    func wait(timeout: Double) async {
        let timer = Task { [self] in
            try? await Task.sleep(for: .seconds(timeout))
            expire()
        }
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let immediate = state.withLock { s -> Bool in
                    if s.pending {
                        s.pending = false
                        return true
                    }
                    s.waiter = continuation
                    return false
                }
                if immediate { continuation.resume() }
            }
        } onCancel: {
            expire()
        }
        timer.cancel()
    }
}
#endif
