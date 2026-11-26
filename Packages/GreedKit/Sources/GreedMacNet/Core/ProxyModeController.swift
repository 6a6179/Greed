#if os(macOS)
import Foundation
import GreedHelperProtocol

public struct ProxyRestoreOutcome: Equatable, Sendable {
    public var restored: [ServiceRef] = []
    public var leftAlone: [ServiceRef] = []
    public var missing: [ServiceRef] = []
    public init() {}
}

/// System-proxy mode: SCPreferences writes behind a journal. The journal is on stable storage before the first change,
/// and restore is three-way so a setting the user edited in the meantime is never clobbered.
public final class ProxyModeController: @unchecked Sendable {
    private let backends: HelperBackends
    private let identity: HelperIdentity
    private let log: HelperLog

    public init(backends: HelperBackends, identity: HelperIdentity, log: @escaping HelperLog) {
        self.backends = backends
        self.identity = identity
        self.log = log
    }

    public func journalStatus() -> JournalStatus { backends.journal.status() }

    public func enable(socksPort: UInt16, extraBypass: [String]) throws {
        // A journal that is still here means an earlier restore did not finish. Writing a new one over it would
        // record Greed's own values as the originals.
        if (try? backends.journal.load()) != nil {
            _ = try restore()
        }

        guard let global = try wrap({ try backends.store.value(forKey: DynamicStoreKeys.globalIPv4) }),
            global.dictValue?["PrimaryService"]?.stringValue != nil
        else {
            throw HelperProtocolError(.noPrimaryService, "System proxy needs a Mac network. Switch to Full tunnel?")
        }

        let session = try wrap { try backends.preferences.open() }
        try wrap { try session.lock() }
        defer { session.unlock() }

        let eligible = ProxyTemplate.eligible(try wrap { try session.services() })
        guard !eligible.isEmpty else {
            throw HelperProtocolError(.noServices, "No enabled network service can carry a system proxy.")
        }

        var entries: [JournalEntry] = []
        for service in eligible {
            let original = try wrap { try session.proxies(of: service.id) }
            entries.append(JournalEntry(
                serviceID: service.id, serviceName: service.name, original: original,
                applied: ProxyTemplate.applied(over: original, socksPort: socksPort, extraBypass: extraBypass)))
        }

        let journal = Journal(bootID: identity.bootID, socksPort: Int(socksPort), createdAt: isoTimestamp(backends.clock.wallClock()), entries: entries)
        try wrap { try backends.journal.writeDurably(journal) }

        do {
            for entry in entries { try session.setProxies(entry.applied, of: entry.serviceID) }
            try session.commit()
            try session.apply()
        } catch {
            log("proxy enable failed part-way, rolling back: \(error)")
            session.unlock()
            _ = try? restore()
            throw HelperProtocolError(.backendFailure, "could not write proxy settings: \(error)")
        }
        log("system proxy enabled on \(entries.count) service(s)")
    }

    /// Replays the journal. Safe to call with no journal. On a backend failure the journal stays, so a later call
    /// (disable, restart, boot) retries.
    @discardableResult
    public func restore() throws -> ProxyRestoreOutcome {
        var outcome = ProxyRestoreOutcome()
        guard let journal = try wrap({ try backends.journal.load() }) else { return outcome }

        let session = try wrap { try backends.preferences.open() }
        try wrap { try session.lock() }
        defer { session.unlock() }

        let present = Set(try wrap { try session.services() }.map(\.id))
        var wrote = false
        for entry in journal.entries {
            let ref = ServiceRef(id: entry.serviceID, name: entry.serviceName)
            guard present.contains(entry.serviceID) else {
                outcome.missing.append(ref)
                continue
            }
            let current = try wrap { try session.proxies(of: entry.serviceID) }
            let decision = ProxyTemplate.decide(current: current, entry: entry)
            switch decision {
            case .userEdited:
                outcome.leftAlone.append(ref)
                log("left \(entry.serviceName) alone: its proxy settings were changed after Greed wrote them")
            case .alreadyOriginal:
                outcome.restored.append(ref)
            case .unchanged, .onlyOtherKeysChanged:
                try wrap { try session.setProxies(ProxyTemplate.restoredValue(current: current, entry: entry, decision: decision), of: entry.serviceID) }
                wrote = true
                outcome.restored.append(ref)
            }
        }
        if wrote {
            try wrap { try session.commit() }
            try wrap { try session.apply() }
        }
        try wrap { try backends.journal.remove() }
        log("system proxy restored: \(outcome.restored.count) restored, \(outcome.leftAlone.count) left alone, \(outcome.missing.count) missing")
        return outcome
    }

    private func wrap<T>(_ body: () throws -> T) throws -> T {
        do {
            return try body()
        } catch let error as HelperProtocolError {
            throw error
        } catch {
            throw HelperProtocolError(.backendFailure, "\(error)")
        }
    }
}

func isoTimestamp(_ date: Date) -> String {
    ISO8601DateFormatter().string(from: date)
}
#endif
