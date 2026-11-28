#if os(macOS)
import Dispatch
import Foundation
import GreedMacNet
import GreedProtocol

/// Settings for the hotspot fallback and for leak visibility. The defaults change nothing: the supervisor behaves exactly as
/// the USB-only one until the app turns something on.
public struct LanOptions: Sendable {
    /// Use the phone over its hotspot (the LAN) when no USB device is attached or the attached one does not answer, and keep its addresses fresh over USB.
    public var enabled = false
    /// Count bytes that reach the phone's hotspot interface without going through Greed. Works over USB alone.
    public var monitorBypass = false
    /// The Mac's default routers, read-only.
    public var routers: any CandidateSource = SystemRouterSource()
    public var manualEntries: [String] = []
    public var resolver: any InterfaceResolver = CachingInterfaceResolver()
    public var counters: any InterfaceCounterSource = SystemInterfaceCounters()
    /// Builds the discovery for one cycle from the addresses the phone listed for itself.
    public var discovery: @Sendable (_ usbAddresses: [PhoneAddress], _ manual: [String]) -> LanDiscovery = LanOptions.systemDiscovery
    /// The port to dial for every candidate but a manual one. Nil means the phone's own (named by its status over USB) or,
    /// before that is known, `Wire.phoneProxyPort`. Tests set it.
    public var port: UInt16?
    /// Seconds. Injectable so tests can drive the bypass window.
    public var clock: @Sendable () -> Double = { Double(DispatchTime.now().uptimeNanoseconds) / 1e9 }
    /// How often the phone's addresses are re-read over USB.
    public var addressRefreshInterval: Double = 60
    public var connectTimeout: Double = 3
    public var requestDeadline: Double = 4
    public var bypassWindow: Double = 600

    public init() {}

    public static let systemDiscovery: @Sendable ([PhoneAddress], [String]) -> LanDiscovery = { addresses, manual in
        let table = SystemInterfaceTable()
        return LanDiscovery(
            sources: [SystemRouterSource(), UsbLearnedCandidateSource(addresses: addresses, table: table), ManualCandidateSource(entries: manual, table: table)],
            table: table
        )
    }

    var isActive: Bool { enabled || monitorBypass }
}

/// An address the phone listed for itself (from `/survey`, over USB).
public struct PhoneAddress: Sendable, Equatable {
    public var interface: String
    /// `"ipv4"` or `"ipv6"`.
    public var family: String
    public var address: String

    public init(interface: String, family: String, address: String) {
        self.interface = interface
        self.family = family
        self.address = address
    }
}

/// What the UI shows about the LAN leg and the bypass counter.
public struct LanStatus: Sendable, Equatable, Codable {
    public var enabled: Bool
    /// Candidates the last discovery found, as text.
    public var candidates: [String]
    public var activeCandidate: String?
    public var lastError: String?
    /// What the phone says about LAN access, from its last status.
    public var phoneLanAccess: LanAccess?
    public var bypassedBytes: UInt64
    public var bypassWindowMinutes: Int
    public var hotspotInterfaces: [String]

    public static let disabled = LanStatus(
        enabled: false, candidates: [], activeCandidate: nil, lastError: nil, phoneLanAccess: nil,
        bypassedBytes: 0, bypassWindowMinutes: 10, hotspotInterfaces: []
    )
}

/// Everything one LAN cycle needs, as values, so the network work can run off the supervisor.
struct LanCycleInput: Sendable {
    /// What the phone listed for itself over USB, empty before the first survey.
    var phoneAddresses: [PhoneAddress]
    /// The port for every candidate but a manual one.
    var port: UInt16
    var active: LinkCandidate?
    var options: LanOptions
}

struct LanCycleResult: Sendable {
    var candidates: [LinkCandidate]
    var chosen: LanProbeResult?
    var failures: [LanProbeResult]
}

enum LanCycle {
    /// The active candidate first; only when it fails is discovery run again and every candidate probed.
    static func run(_ input: LanCycleInput) async -> LanCycleResult {
        let prober = LanProber(
            resolver: input.options.resolver, connectTimeout: input.options.connectTimeout, requestDeadline: input.options.requestDeadline
        )
        if let active = input.active {
            let result = await prober.probe(active)
            if result.outcome.isUsable { return LanCycleResult(candidates: [active], chosen: result, failures: []) }
        }
        // The discovery sources only know the default port. A manual entry carries its own.
        let candidates = await input.options.discovery(input.phoneAddresses, input.options.manualEntries).candidates().map { candidate in
            var candidate = candidate
            if candidate.origin != .manual { candidate.port = input.port }
            return candidate
        }
        let results = await prober.probeAll(candidates)
        return LanCycleResult(candidates: candidates, chosen: LanProber.firstUsable(results), failures: results.filter { !$0.outcome.isUsable })
    }
}

/// The supervisor's LAN bookkeeping. A plain class owned by the supervisor actor: it never leaves it, and every method is
/// synchronous, so `LinkSupervisor.current()` can stay synchronous.
final class LanState {
    let options: LanOptions
    private(set) var active: LinkCandidate?
    private(set) var candidates: [LinkCandidate] = []
    private(set) var lastError: String?
    private(set) var phoneAddresses: [PhoneAddress] = []
    private(set) var hotspotInterfaces: Set<String> = []
    private var lastRefresh: Double = -.infinity
    private var tracker: BypassTracker
    private var phoneLanAccess: LanAccess?
    /// True once a LAN link worked in this run, so a later failure is a lost link and not simply "nothing there".
    private(set) var everActive = false
    /// The candidate that last answered (even with "too many connections"), and the phone's instance ID when it was known.
    /// It outlives `active`, which a miss clears, so a second miss in a row still has something to compare against.
    private var worked: (candidate: LinkCandidate, instanceID: String?)?
    /// The phone the USB link last answered as, and the one the stored addresses and port came from.
    private var usbInstanceID: String?
    private var surveyedInstanceID: String?
    /// The port the phone's status names for its listener, once USB has said.
    private var phonePort: UInt16?
    /// The last answering candidate, unless a different phone has been attached over USB since.
    var lastWorked: LinkCandidate? {
        guard let worked else { return nil }
        if let now = usbInstanceID, let then = worked.instanceID, now != then { return nil }
        return worked.candidate
    }

    /// The port to dial: the option (tests), else what the phone's status said, else the default.
    var port: UInt16 { options.port ?? phonePort ?? Wire.phoneProxyPort }

    init(options: LanOptions) {
        self.options = options
        tracker = BypassTracker(window: options.bypassWindow)
    }

    func notePhone(_ status: StatusResponse?) { phoneLanAccess = status?.lanAccess }

    /// The USB link answered with `status`: that is the phone whose addresses are wanted, on the port it says it listens on.
    func noteUsbStatus(_ status: StatusResponse) {
        usbInstanceID = status.instanceID
        if let port = status.listener.port, port != 0 { phonePort = port }
    }

    func needsRefresh(now: Double, status: StatusResponse) -> Bool {
        guard options.isActive else { return false }
        // A survey that keeps failing (a phone that refuses) must not be retried every cycle.
        if options.enabled, surveyedInstanceID != status.instanceID { return now - lastRefresh >= min(10, options.addressRefreshInterval) }
        return now - lastRefresh >= options.addressRefreshInterval
    }

    func noteRefreshAttempt(now: Double) { lastRefresh = now }

    func noteSurvey(_ addresses: [PhoneAddress], instanceID: String) {
        phoneAddresses = addresses
        surveyedInstanceID = instanceID
        lastError = nil
    }

    func noteError(_ text: String) { lastError = text }

    func noteCycle(_ result: LanCycleResult) {
        if !result.candidates.isEmpty { candidates = result.candidates }
        if let chosen = result.chosen {
            active = chosen.candidate
            if case .answered(let status) = chosen.outcome { worked = (chosen.candidate, status.instanceID) } else { worked = (chosen.candidate, usbInstanceID) }
            everActive = true
            lastError = nil
        } else {
            active = nil
            if result.candidates.isEmpty {
                lastError = "no hotspot candidates: the Mac has no router or interface that can reach the phone"
            } else {
                lastError = result.failures.map { "\($0.candidate): \($0.outcome.summary)" }.joined(separator: "; ")
            }
        }
    }

    /// The phone answered that it is at its connection limit: it is still the active link, and that is no error.
    func noteAtCapacity(_ candidate: LinkCandidate) {
        active = candidate
        worked = (candidate, usbInstanceID)
        lastError = nil
    }

    /// What a cycle that found no usable candidate means. A link that never worked is just "nothing there". One that worked
    /// is lost; and it is `offNetwork` when this cycle's own candidates (not the kept list, which an empty cycle leaves
    /// alone) no longer include the address that worked, so the phone's network is gone. The address is compared alone:
    /// the interface can be renamed and the origin and port change from cycle to cycle. Manual entries are offered on every
    /// network, so they never show the phone's network is here. Limits, all of which stay `failed` (the "on the network
    /// and silent" text): a manual or link-local address that worked, a network that reuses the phone's address, and an
    /// address that discovery's cap on candidates cut off.
    func missOutcome(_ result: LanCycleResult) -> ProbeOutcome {
        guard everActive else { return .noDevice }
        let text = "Hotspot link lost: \(status().lastError ?? "no candidate answered")"
        guard let worked = lastWorked, let workedAddress = IPAddress(string: worked.host) else { return .failed(text) }
        if worked.origin == .manual, !result.candidates.isEmpty { return .failed(text) }
        if case .v6(let v6) = workedAddress, AddressClass.classify(v6) == .linkLocal, !result.candidates.isEmpty { return .failed(text) }
        let here = result.candidates.contains { $0.origin != .manual && IPAddress(string: $0.host) == workedAddress }
        return here ? .failed(text) : .offNetwork(text)
    }

    /// Samples the interface counters. `ownPayload` is everything the forwarder has relayed so far (up plus down).
    func sampleLeak(routers: [LinkCandidate], link: LinkKind, ownPayload: UInt64) {
        guard options.monitorBypass || options.enabled else { return }
        let watched = LeakWatch.hotspotInterfaces(routers: routers, phoneAddresses: phoneAddresses)
        // A LAN link over a plain router (not a phone hotspot) is not watched: all of that interface's direct traffic
        // would count as "bypass" and bury the real signal. Over a hotspot the router is a phone address, so it is
        // already in the set.
        var own: String?
        if link == .lan, let interface = active?.interface, watched.contains(interface) { own = interface }
        hotspotInterfaces = watched
        tracker.record(now: options.clock(), counters: options.counters.counters(), watched: watched, ownPayloadTotal: ownPayload, ownInterface: own)
    }

    func bypassedBytes() -> UInt64 { tracker.bypassedBytes(now: options.clock()) }

    func status() -> LanStatus {
        LanStatus(
            enabled: options.enabled, candidates: candidates.map(\.description),
            activeCandidate: active?.description, lastError: lastError, phoneLanAccess: phoneLanAccess, bypassedBytes: bypassedBytes(),
            bypassWindowMinutes: Int(options.bypassWindow / 60), hotspotInterfaces: hotspotInterfaces.sorted()
        )
    }
}
#endif
