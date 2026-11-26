import Foundation
import GreedProtocol
import GreedProxy
import GreedSupport
import Network
import Synchronization
#if os(iOS)
import CoreTelephony
#endif

/// Gathers the phone's evidence: interfaces, public IP per connection context, NAT64, radio technology. Nothing here
/// blocks the main actor; every probe is a plain async call with its own timeout.
public struct DiagnosticsCollector: Sendable {
    public var endpoints: DiagnosticsEndpoints
    /// Called with the time of the report so tests can pin it.
    private let now: @Sendable () -> Date

    public init(endpoints: DiagnosticsEndpoints = DiagnosticsEndpoints(), now: @escaping @Sendable () -> Date = { Date() }) {
        self.endpoints = endpoints
        self.now = now
    }

    // MARK: Pieces

    public func survey() -> SurveyResponse {
        InterfaceInventory.survey()
    }

    /// The access technology of the current data service, without any entitlement. Nil when the SIM state is unknown
    /// or on a platform without CoreTelephony.
    public func radioTechnology() -> String? {
        #if os(iOS)
        let info = CTTelephonyNetworkInfo()
        let values = info.serviceCurrentRadioAccessTechnology ?? [:]
        let named = values.sorted { $0.key < $1.key }.map { RadioTechnology.describe($0.value) }
        return named.isEmpty ? nil : named.joined(separator: ", ")
        #else
        return nil
        #endif
    }

    /// The cellular `NWInterface`, found with a short-lived path monitor restricted to cellular.
    public func cellularInterface(timeout: Double = 2) async -> NWInterface? {
        await withCheckedContinuation { (continuation: CheckedContinuation<NWInterface?, Never>) in
            let monitor = NWPathMonitor(requiredInterfaceType: .cellular)
            let queue = DispatchQueue(label: "app.greed.diag.cellular-lookup")
            let finished = Mutex(false)
            let finish: @Sendable (NWInterface?) -> Void = { value in
                let first = finished.withLock { done in
                    if done { return false }
                    done = true
                    return true
                }
                guard first else { return }
                monitor.cancel()
                continuation.resume(returning: value)
            }
            monitor.pathUpdateHandler = { path in
                finish(path.availableInterfaces.first { $0.type == .cellular })
            }
            monitor.start(queue: queue)
            queue.asyncAfter(deadline: .now() + timeout) { finish(nil) }
        }
    }

    public func probe(
        name: String, policy: EgressPolicy, cellularInterface: NWInterface? = nil, timeout: Double = 10
    ) async -> ContextProbe {
        let expectsCellular = policy == .cellularRequired || policy == .cellularInterface
        let result = await DiagnosticsProbes.publicIP(
            egress: policy, cellularInterface: cellularInterface, endpoint: endpoints.publicIP, timeout: timeout
        )
        let local = result.interfaceName.flatMap { Self.localAddress(ofInterfaceNamed: $0) }
        let violates = expectsCellular && result.ok && result.interfaceType != "cellular"
        return ContextProbe(
            name: name, policy: policy, result: result, localAddress: local, expectsCellular: expectsCellular, violatesPin: violates
        )
    }

    /// The first IPv4 address of the interface, else its first IPv6 address.
    public static func localAddress(ofInterfaceNamed name: String, in interfaces: [NetworkInterface] = InterfaceInventory.snapshot()) -> String? {
        guard let iface = interfaces.first(where: { $0.name == name }) else { return nil }
        let addresses = iface.addresses.map(\.address)
        let v4 = addresses.first { $0.isIPv4 }
        return (v4 ?? addresses.first)?.description
    }

    // MARK: Self-test

    public func runSelftest(context: SelftestContext, options: SelftestOptions = SelftestOptions()) async -> SelftestReport {
        let started = MonotonicClock.continuousSeconds()
        var notes: [String] = []
        let interfaces = InterfaceInventory.snapshot()
        let survey = InterfaceInventory.survey(interfaces)

        let cellularInterface = context.isSimulator ? nil : await cellularInterface()
        let timeout = options.probeTimeout

        var contexts: [ContextProbe] = []
        async let defaultRoute = probe(name: "defaultRoute", policy: .systemDefault, timeout: timeout)
        if context.isSimulator {
            contexts.append(await defaultRoute)
            for (name, policy) in [("cellularRequired", EgressPolicy.cellularRequired), ("cellularInterface", .cellularInterface)] {
                contexts.append(ContextProbe(
                    name: name, policy: policy, skippedReason: "The simulator has no cellular interface.",
                    expectsCellular: true, violatesPin: false
                ))
            }
            notes.append("Simulator: pinned probes were skipped.")
        } else {
            async let required = probe(name: "cellularRequired", policy: .cellularRequired, timeout: timeout)
            async let wifiProhibited = probe(name: "wifiProhibited", policy: .wifiProhibited, timeout: timeout)
            contexts.append(await defaultRoute)
            contexts.append(await required)
            if let cellularInterface {
                contexts.append(await probe(name: "cellularInterface", policy: .cellularInterface, cellularInterface: cellularInterface, timeout: timeout))
            } else {
                contexts.append(ContextProbe(
                    name: "cellularInterface", policy: .cellularInterface, skippedReason: "No cellular interface was found.",
                    expectsCellular: true, violatesPin: false
                ))
                notes.append("No cellular interface was reported by the path monitor.")
            }
            contexts.append(await wifiProhibited)
        }
        if contexts.contains(where: \.violatesPin) { notes.append("A pinned connection left on a non-cellular interface.") }

        let nat64 = await DiagnosticsProbes.nat64(interfaceIndex: cellularInterface.map { UInt32($0.index) })
        var speed: SpeedResult?
        if options.includeSpeed {
            let result = await DiagnosticsProbes.downloadSpeed(
                egress: context.egressPolicy, cellularInterface: cellularInterface,
                endpoint: endpoints.speed ?? .download(bytes: options.speedBytes), timeout: options.speedSeconds, byteLimit: options.speedBytes
            )
            speed = result
            notes.append("Speed test moved \(result.bytes) bytes in \(String(format: "%.1f", result.seconds)) s over \(result.interfaceName ?? "an unknown interface")\(result.truncated == true ? ", stopped at the time limit" : "").")
        }

        let defaultIP = contexts.first { $0.name == "defaultRoute" }?.result?.address
        let pinnedIP = contexts.first { $0.name == "cellularRequired" }?.result?.address
        var differ: Bool?
        if let defaultIP, let pinnedIP { differ = defaultIP != pinnedIP }

        return SelftestReport(
            generatedAt: SigningInfo.isoString(now()), durationSeconds: MonotonicClock.continuousSeconds() - started,
            isSimulator: context.isSimulator, egressPolicy: context.egressPolicy, cellular: context.cellular,
            radioTechnology: radioTechnology(), hotspotActive: survey.hotspotActive, interfaces: survey.interfaces,
            contexts: contexts, defaultAndPinnedDiffer: differ, nat64: nat64, speed: speed, notes: notes
        )
    }
}
