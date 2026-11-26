import Foundation
import GreedProtocol
import GreedProxy
import GreedSupport
import Synchronization

/// The control API's window onto the phone. The engine calls these on its own queue and needs answers at once, so
/// everything here reads a lock-protected copy that `PhoneController` keeps current from the main actor. Slow work
/// (the self-test) and anything that must touch the UI goes out through hooks.
public final class PhoneControlProvider: ControlProvider {
    public struct Hooks: Sendable {
        /// The router already applied the config to the engine; persist it and re-arm the keepalive layers.
        public var labConfigApplied: @Sendable (LabConfig) -> Void = { _ in }
        /// Runs a self-test as asked and calls back exactly once. Nil means the phone cannot run one.
        public var selftest: (@Sendable (SelftestRequest, @escaping @Sendable (SelftestReport) -> Void) -> Void)?

        public init() {}
    }

    private struct State {
        var labMode: Bool
        var fields: PhoneStatusFields
        var lastSelftest: SelftestReport?
        var hooks = Hooks()
    }

    private let state: Mutex<State>
    private let log: LogStore
    private let now: @Sendable () -> Date

    public init(
        log: LogStore, fields: PhoneStatusFields = PhoneStatusFields(), labMode: Bool = false,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.log = log
        self.now = now
        self.state = Mutex(State(labMode: labMode, fields: fields))
    }

    // MARK: Written by the controller

    public func setFields(_ fields: PhoneStatusFields) { state.withLock { $0.fields = fields } }
    public func setLabMode(_ on: Bool) { state.withLock { $0.labMode = on } }
    public func setHooks(_ hooks: Hooks) { state.withLock { $0.hooks = hooks } }
    public func setLastSelftest(_ report: SelftestReport?) { state.withLock { $0.lastSelftest = report } }
    public var lastSelftest: SelftestReport? { state.withLock { $0.lastSelftest } }

    // MARK: ControlProvider

    public var labMode: Bool { state.withLock { $0.labMode } }

    public func phoneStatus() -> PhoneStatusFields { state.withLock { $0.fields } }

    public func labConfigApplied(_ lab: LabConfig) {
        let hook = state.withLock { $0.hooks.labConfigApplied }
        hook(lab)
    }

    public func recordMark(_ label: String) {
        log.info("mark", "mark", fields: ["label": label])
    }

    public func logEntries(since: UInt64, limit: Int) -> LogResponse {
        let entries = log.recent(afterSequence: since, limit: limit)
        return LogResponse(entries: entries, lastSequence: entries.last?.seq ?? since)
    }

    public func exportLog() -> [UInt8] {
        let (fields, selftest) = state.withLock { ($0.fields, $0.lastSelftest) }
        let header = LogExport.Header(
            appVersion: fields.appVersion, gitSHA: fields.gitSHA,
            generatedAt: SigningInfo.isoString(now()), isSimulator: fields.isSimulator
        )
        return Array(LogExport.build(header: header, logJSONL: log.exportJSONL(), selftest: selftest))
    }

    public func survey() -> SurveyResponse { InterfaceInventory.survey() }

    public func runSelftest(reply: @escaping @Sendable (ControlResponse) -> Void) {
        runSelftest(request: SelftestRequest(), reply: reply)
    }

    public func runSelftest(request: SelftestRequest, reply: @escaping @Sendable (ControlResponse) -> Void) {
        guard let run = state.withLock({ $0.hooks.selftest }) else {
            reply(ControlResponse(status: 501, body: (try? GreedJSON.encode(ErrorResponse(error: "selftest unavailable"))) ?? []))
            return
        }
        run(request) { [weak self] report in
            self?.setLastSelftest(report)
            if let body = try? GreedJSON.encode(report) {
                reply(ControlResponse(body: body))
            } else {
                reply(ControlResponse(status: 500, body: (try? GreedJSON.encode(ErrorResponse(error: "selftest encoding failed"))) ?? []))
            }
        }
    }
}
