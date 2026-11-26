import AppKit
import Foundation
import GreedLink
import GreedProtocol
import Observation
import OSLog

/// Everything the menu and the Diagnostics window show. The link logic lives in `LinkSupervisor`; this class only
/// decides when it runs and turns its snapshots into UI state.
@MainActor @Observable
final class AppModel {
    struct ProbeRecord: Identifiable, Equatable {
        let id: Int
        let at: Date
        let state: PhoneState
        let milliseconds: Double?
        let detail: String?
    }

    enum EgressCheck: Equatable {
        case idle
        case running
        case found(String)
        case unavailable(String)
    }

    private static let preferredUDIDKey = "greed.preferredUDID"
    private static let historyLimit = 200

    private(set) var isOn = false
    private(set) var snapshot: LinkSnapshot?
    private(set) var startError: String?
    private(set) var history: [ProbeRecord] = []
    private(set) var egress = EgressCheck.idle
    private(set) var selftestText: String?
    private(set) var chromeError: String?
    private(set) var preferredUDID: String?

    var presentation: Presentation { .make(isOn: isOn, startError: startError, snapshot: snapshot) }
    var boundPort: UInt16? { snapshot?.forwarder.port }

    @ObservationIgnored private var session: Session?
    @ObservationIgnored private var previousStop: Task<Void, Never>?
    @ObservationIgnored private var activity: (any NSObjectProtocol)?
    @ObservationIgnored private var nextRecordID = 0
    @ObservationIgnored private var wakeObserver: (any NSObjectProtocol)?
    @ObservationIgnored private var signalSources: [DispatchSourceSignal] = []
    @ObservationIgnored private var lastDumpedSignature = ""
    @ObservationIgnored private let dumpsState = UserDefaults.standard.bool(forKey: "greed.dumpState")
    @ObservationIgnored private let logger = Logger(subsystem: "app.greed.mac", category: "state")

    private final class Session {
        let supervisor: LinkSupervisor
        var runner: Task<Void, Never>?
        var ticker: Task<Void, Never>?
        init(supervisor: LinkSupervisor) { self.supervisor = supervisor }
    }

    init() {
        preferredUDID = UserDefaults.standard.string(forKey: Self.preferredUDIDKey)
    }

    /// Called once at launch. `-greed.autostart YES` turns Greed on without a click, for scripted runs.
    func bootstrap() {
        installSignalHandlers()
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in await self?.session?.supervisor.noteWake() }
        }
        if UserDefaults.standard.bool(forKey: "greed.autostart") { turnOn() }
        dumpIfChanged()
    }

    // MARK: On and off

    func turnOn() {
        guard session == nil else { return }
        let supervisor = LinkSupervisor(configuration: LinkConfiguration(preferredUDID: preferredUDID))
        let current = Session(supervisor: supervisor)
        session = current
        isOn = true
        startError = nil
        snapshot = nil
        egress = .idle
        // Without this App Nap throttles the app's timers while it sits in the menu bar, and the probe slows down.
        activity = ProcessInfo.processInfo.beginActivity(
            options: .userInitiatedAllowingIdleSystemSleep, reason: "Forwarding traffic to the iPhone"
        )
        let earlierStop = previousStop
        current.runner = Task {
            // A listener that is still closing would make the new one skip to the next port.
            await earlierStop?.value
            do {
                try await supervisor.start()
            } catch {
                fail(current, error)
                return
            }
            for await next in await supervisor.snapshots() { apply(next, from: current) }
        }
        current.ticker = Task {
            // Rates and byte counts change between probes; the supervisor only publishes on events.
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                apply(await supervisor.current(), from: current)
            }
        }
        dumpIfChanged()
    }

    func turnOff() {
        previousStop = Task { await shutdown() }
    }

    /// Closes the listener and waits until it is closed. Quit calls this before exiting.
    func shutdown() async {
        guard let current = session else {
            await previousStop?.value
            return
        }
        session = nil
        isOn = false
        snapshot = nil
        egress = .idle
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
        activity = nil
        current.runner?.cancel()
        current.ticker?.cancel()
        await current.runner?.value
        await current.supervisor.stop()
        dumpIfChanged()
    }

    func quit() {
        Task {
            await shutdown()
            NSApplication.shared.terminate(nil)
        }
    }

    private func fail(_ current: Session, _ error: any Error) {
        guard session === current else { return }
        if case LinkForwarder.StartError.noFreePort(let first, let tried, _) = error {
            startError = "Ports \(first) to \(first + UInt16(tried - 1)) are all in use. Close the program using them, then turn Greed on again."
        } else {
            startError = "\(error)"
        }
        session = nil
        isOn = false
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
        activity = nil
        current.ticker?.cancel()
        dumpIfChanged()
    }

    // MARK: Snapshots

    private func apply(_ next: LinkSnapshot, from current: Session) {
        guard session === current else { return }
        if next != snapshot { snapshot = next }
        if let at = next.lastProbeAt, at != history.last?.at {
            history.append(ProbeRecord(id: nextRecordID, at: at, state: next.state, milliseconds: next.lastProbeMilliseconds, detail: next.detail))
            nextRecordID += 1
            if history.count > Self.historyLimit { history.removeFirst(history.count - Self.historyLimit) }
        }
        dumpIfChanged()
    }

    func selectDevice(udid: String?) {
        preferredUDID = udid
        UserDefaults.standard.set(udid, forKey: Self.preferredUDIDKey)
        Task { await session?.supervisor.selectDevice(udid: udid) }
    }

    func probeNow() {
        Task { await session?.supervisor.probeNow() }
    }

    // MARK: Phone self-test

    /// The self-test body is defined by the phone build, so this reads it as loose JSON and looks for a public IP.
    func runSelftest() {
        guard egress != .running, let snapshot, let udid = snapshot.selectedUDID,
              let device = snapshot.devices.first(where: { $0.udid == udid })
        else {
            egress = .unavailable("No iPhone selected")
            return
        }
        egress = .running
        let client = PhoneClient(
            dialer: .usbmux(client: UsbmuxClient(), deviceID: device.deviceID, port: Wire.phoneProxyPort), deadline: 120
        )
        Task {
            do {
                let body = try await client.selftest()
                selftestText = Self.pretty(body)
                if let ip = Self.findPublicIP(in: body) {
                    egress = .found(ip)
                } else {
                    egress = .unavailable("The self-test reported no public IP")
                }
            } catch PhoneClientError.http(let status, _) where status == 501 {
                egress = .unavailable("This iPhone build has no self-test yet")
            } catch {
                egress = .unavailable("\(error)")
            }
        }
    }

    nonisolated static func findPublicIP(in body: [UInt8]) -> String? {
        guard let object = try? JSONSerialization.jsonObject(with: Data(body)) else { return nil }
        func search(_ value: Any) -> String? {
            if let dict = value as? [String: Any] {
                for key in dict.keys.sorted() {
                    if key.lowercased().contains("publicip"), let text = dict[key] as? String, !text.isEmpty { return text }
                }
                for key in dict.keys.sorted() { if let hit = search(dict[key]!) { return hit } }
            } else if let list = value as? [Any] {
                for item in list { if let hit = search(item) { return hit } }
            }
            return nil
        }
        return search(object)
    }

    private nonisolated static func pretty(_ body: [UInt8]) -> String {
        if let object = try? JSONSerialization.jsonObject(with: Data(body)),
           let data = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys]),
           let text = String(data: data, encoding: .utf8) { return text }
        return String(decoding: body, as: UTF8.self)
    }

    // MARK: Actions

    func copyProxyEnvironment() {
        guard let port = boundPort else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(ProxyEnvironment.text(port: port), forType: .string)
    }

    func openChrome() {
        guard let port = boundPort else { return }
        chromeError = nil
        Task {
            do { try await ChromeLauncher.launch(port: port) } catch { chromeError = "Could not start Chrome: \(error.localizedDescription)" }
        }
    }

    // MARK: State dump (verification aid)

    /// `-greed.dumpState YES` prints one JSON line per change to stdout; SIGUSR1 prints the current state on demand.
    private func installSignalHandlers() {
        func watch(_ number: Int32, _ action: @escaping @MainActor (AppModel) -> Void) {
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
            source.setEventHandler { [weak self] in
                Task { @MainActor in if let self { action(self) } }
            }
            source.resume()
            signalSources.append(source)
        }
        // A graceful stop closes the listener before the process goes; the kernel would do it anyway, but this logs it.
        watch(SIGTERM) { $0.quit() }
        watch(SIGINT) { $0.quit() }
        watch(SIGUSR1) { $0.printState() }
    }

    func stateDictionary() -> [String: Any] {
        let p = presentation
        var out: [String: Any] = [
            "on": isOn, "glyph": p.glyph.rawValue, "headline": p.headline, "warnings": p.warnings,
            "probes": history.count,
        ]
        if let fix = p.fix { out["fix"] = fix }
        if let startError { out["startError"] = startError }
        if let s = snapshot {
            out["phoneState"] = s.state.rawValue
            out["usbmuxReachable"] = s.usbmuxReachable
            out["devices"] = s.devices.count
            out["needsDeviceChoice"] = s.needsDeviceChoice
            out["isSimulator"] = s.isSimulator
            if let udid = s.selectedUDID { out["selected"] = Format.shortUDID(udid) }
            let f = s.forwarder
            var forwarder: [String: Any] = [
                "phase": f.phase.rawValue, "fastReject": f.fastReject, "active": f.activeSessions,
                "total": f.totalSessions, "rejected": f.rejectedSessions, "dialFailures": f.dialFailures,
                "bytesUp": f.bytesUp, "bytesDown": f.bytesDown,
            ]
            if let port = f.port { forwarder["port"] = port }
            out["forwarder"] = forwarder
        }
        return out
    }

    private func stateLine(includingCounters: Bool) -> String {
        var dict = stateDictionary()
        if !includingCounters, var f = dict["forwarder"] as? [String: Any] {
            for key in ["bytesUp", "bytesDown", "total", "active", "rejected", "dialFailures"] { f[key] = nil }
            dict["forwarder"] = f
            dict["probes"] = nil
        }
        let data = (try? JSONSerialization.data(withJSONObject: dict, options: [.sortedKeys])) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }

    private func dumpIfChanged() {
        let signature = stateLine(includingCounters: false)
        guard signature != lastDumpedSignature else { return }
        lastDumpedSignature = signature
        logger.info("\(signature, privacy: .public)")
        if dumpsState { printState() }
    }

    func printState() {
        FileHandle.standardOutput.write(Data((stateLine(includingCounters: true) + "\n").utf8))
    }

    func reportJSON() -> String {
        let data = (try? JSONSerialization.data(withJSONObject: stateDictionary(), options: [.prettyPrinted, .sortedKeys])) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }
}
