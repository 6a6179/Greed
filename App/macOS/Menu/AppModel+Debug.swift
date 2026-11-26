import AppKit
import Foundation
import GreedLink
import SwiftUI

/// The verification aids: a JSON state dump and signals that drive the app without clicking.
extension AppModel {
    /// `-greed.dumpState YES` prints one JSON line per change to stdout; SIGUSR1 prints the current state on demand.
    /// SIGUSR2 reads a mode name from the `greed.debug.modeRequest` default (off, direct, proxy, tunnel), clears it and
    /// switches to that mode: a scripted run can change modes without a click. Nothing in the UI sets that default.
    func installSignalHandlers() {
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
        watch(SIGUSR2) { model in
            let defaults = UserDefaults.standard
            if let directory = defaults.string(forKey: "greed.debug.snapshotDir") {
                defaults.removeObject(forKey: "greed.debug.snapshotDir")
                model.writeSnapshots(to: directory)
                return
            }
            guard let name = defaults.string(forKey: "greed.debug.modeRequest"), let requested = Mode(argument: name) else { return }
            defaults.removeObject(forKey: "greed.debug.modeRequest")
            model.select(requested)
        }
    }

    /// Renders the menu, the helper window and Diagnostics to PNG files so a scripted run can look at the layout.
    func writeSnapshots(to directory: String) {
        try? FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        if helperPlan == nil { prepareHelperPlan(.install) }
        func render<V: View>(_ view: V, width: CGFloat, name: String) {
            let host = NSHostingView(rootView: view)
            host.frame = NSRect(x: 0, y: 0, width: width, height: 10)
            let height = max(host.fittingSize.height, 200)
            host.frame = NSRect(x: 0, y: 0, width: width, height: min(height, 1800))
            let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
            host.cacheDisplay(in: host.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: directory).appendingPathComponent("\(name).png"))
        }
        render(MenuContentView(model: self).background(Color(nsColor: .windowBackgroundColor)), width: 360, name: "menu")
        render(HelperView(model: self).background(Color(nsColor: .windowBackgroundColor)), width: 600, name: "helper")
        render(DiagnosticsView(model: self).background(Color(nsColor: .windowBackgroundColor)), width: 700, name: "diagnostics")
    }

    func stateDictionary() -> [String: Any] {
        let p = presentation
        var out: [String: Any] = [
            "on": isOn, "mode": mode.rawValue, "glyph": p.glyph.rawValue, "headline": p.headline, "warnings": p.warnings,
            "probes": history.count, "killSwitch": killSwitch, "lanFallback": lanFallback,
        ]
        if let fix = p.fix { out["fix"] = fix }
        if let line = p.modeLine { out["modeLine"] = line }
        if let consequence = p.consequence { out["consequence"] = consequence }
        if let switchingTo { out["switchingTo"] = switchingTo.rawValue }
        if let startError { out["startError"] = startError }
        out["noticeIDs"] = notices.map(\.id)
        out["notices"] = notices.map { ["id": $0.id, "severity": $0.severity.rawValue, "title": $0.title, "body": $0.body] }
        if !recentFailures.isEmpty { out["failures"] = recentFailures.texts }
        out["modes"] = Dictionary(uniqueKeysWithValues: Mode.allCases.map { target -> (String, String) in
            (target.rawValue, availability(of: target).reason.map { "unavailable: \($0)" } ?? "available")
        })

        var helper: [String: Any] = ["setup": helperSetup.summary, "connected": client != nil, "compatible": helperCompatible]
        if let helperVersion { helper["version"] = helperVersion }
        if let s = helperState {
            helper["mode"] = s.mode.rawValue
            if let interface = s.tunnelInterface { helper["tunnelInterface"] = interface }
            if let port = s.socksPort { helper["socksPort"] = port }
            helper["journal"] = s.journal.present
            helper["conflicts"] = s.conflicts.count
        }
        out["helper"] = helper
        out["staleProxies"] = macFacts.staleProxies.map(\.serviceName)

        if let s = snapshot {
            out["phoneState"] = s.state.rawValue
            out["usbmuxReachable"] = s.usbmuxReachable
            out["devices"] = s.devices.count
            out["needsDeviceChoice"] = s.needsDeviceChoice
            out["isSimulator"] = s.isSimulator
            out["link"] = s.link.rawValue
            if let udid = s.selectedUDID { out["selected"] = Format.shortUDID(udid) }
            let f = s.forwarder
            var forwarder: [String: Any] = [
                "phase": f.phase.rawValue, "fastReject": f.fastReject, "active": f.activeSessions,
                "total": f.totalSessions, "rejected": f.rejectedSessions, "dialFailures": f.dialFailures,
                "bytesUp": f.bytesUp, "bytesDown": f.bytesDown,
            ]
            if let port = f.port { forwarder["port"] = port }
            out["forwarder"] = forwarder
            out["lan"] = [
                "paired": s.lan.paired, "candidates": s.lan.candidates.count, "bypassedBytes": s.lan.bypassedBytes,
                "hotspotInterfaces": s.lan.hotspotInterfaces, "phoneLanAccess": s.lan.phoneLanAccess?.rawValue ?? "unknown",
            ] as [String: Any]
        }
        return out
    }

    private func stateLine(includingCounters: Bool) -> String {
        var dict = stateDictionary()
        if !includingCounters {
            if var f = dict["forwarder"] as? [String: Any] {
                for key in ["bytesUp", "bytesDown", "total", "active", "rejected", "dialFailures"] { f[key] = nil }
                dict["forwarder"] = f
            }
            if var lan = dict["lan"] as? [String: Any] {
                lan["bypassedBytes"] = nil
                dict["lan"] = lan
            }
            dict["probes"] = nil
        }
        let data = (try? JSONSerialization.data(withJSONObject: dict, options: [.sortedKeys])) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }

    func dumpIfChanged() {
        let signature = stateLine(includingCounters: false)
        guard signature != lastDumpedSignature else { return }
        lastDumpedSignature = signature
        let publicLine = publicSignature()
        logger.info("\(publicLine, privacy: .public)")
        if dumpsState { printState() }
    }

    /// The state line for the unified log: the same, reduced to fixed vocabulary and counts (see PublicState).
    private func publicSignature() -> String {
        PublicState.line(from: stateDictionary())
    }

    func printState() {
        FileHandle.standardOutput.write(Data((stateLine(includingCounters: true) + "\n").utf8))
    }

    func reportJSON() -> String {
        let data = (try? JSONSerialization.data(withJSONObject: stateDictionary(), options: [.prettyPrinted, .sortedKeys])) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }
}
