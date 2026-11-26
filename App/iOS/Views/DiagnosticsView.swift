import SwiftUI
import GreedPhoneKit
import GreedProtocol

struct DiagnosticsView: View {
    @Environment(PhoneController.self) private var phone
    @State private var includeSpeed = false
    @State private var exportURL: URL?
    @State private var exportError: String?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Button {
                        Task { await phone.runSelftest(options: SelftestOptions(includeSpeed: includeSpeed)) }
                    } label: {
                        HStack {
                            Label("Run self-test", systemImage: "play.circle")
                            if phone.isRunningSelftest { Spacer(); ProgressView() }
                        }
                    }
                    .disabled(phone.isRunningSelftest)
                    Toggle("Include speed test", isOn: $includeSpeed)
                } footer: {
                    Text(includeSpeed ? "Downloads up to \(SelftestOptions().speedBytes / 1_000_000) MB over the selected path, which counts against your cellular data." : "Checks which network each connection really uses and what public address it shows.")
                }

                if let report = phone.lastSelftest { reportSections(report) }

                Section("Session") {
                    LabeledContent("Uptime", value: phone.isRunning ? Fmt.duration(phone.uptimeSeconds) : "Stopped")
                    LabeledContent("Suspensions", value: "\(phone.suspensionCount)")
                    LabeledContent("Device sleeps", value: "\(phone.deviceSleepCount)")
                    if let gap = phone.lastSuspensionGapSeconds {
                        LabeledContent("Last gap", value: Fmt.duration(gap))
                    }
                    ForEach(phone.suspensions.suffix(5).reversed()) { r in
                        LabeledContent(r.at.formatted(date: .omitted, time: .standard),
                                       value: (r.deviceSlept ? "Device slept " : "Suspended ") + Fmt.duration(r.gapSeconds))
                            .font(.footnote)
                    }
                }

                if phone.sessions.refused > 0 {
                    Section {
                        ForEach(RefusalSummary.lines(phone.sessions), id: \.text) { line in
                            LabeledContent(line.text, value: "\(line.count)")
                            if !line.detail.isEmpty {
                                Text(line.detail.joined(separator: ", ")).font(.footnote).foregroundStyle(.secondary)
                            }
                        }
                    } header: {
                        Text("Refused connections")
                    } footer: {
                        Text("Counted since the app started.")
                    }
                }

                Section("Device") {
                    LabeledContent("Previous exit", value: phone.journal.previousExit.rawValue)
                    LabeledContent("Battery", value: phone.journal.batteryDescription)
                    LabeledContent("Thermal", value: phone.journal.thermalState.capitalized)
                    LabeledContent("Low Power Mode", value: phone.journal.lowPowerMode ? "On" : "Off")
                    LabeledContent("Memory warnings", value: "\(phone.journal.memoryWarningCount)")
                    LabeledContent("Hotspot", value: phone.hotspotActive ? "On" : "Off")
                    if !phone.egressInterfaces.isEmpty {
                        LabeledContent("Egress used", value: phone.egressInterfaces.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator: ", "))
                    }
                }

                Section {
                    if let url = exportURL {
                        ShareLink(item: url) { Label("Share log", systemImage: "square.and.arrow.up") }
                    }
                    Button { prepareExport() } label: {
                        Label(exportURL == nil ? "Prepare log export" : "Refresh log export", systemImage: "doc.text")
                    }
                    if let exportError { Text(exportError).font(.footnote).foregroundStyle(.red) }
                } header: {
                    Text("Log")
                } footer: {
                    Text(LogExport.warning)
                }
            }
            .navigationTitle("Diagnostics")
        }
    }

    @ViewBuilder
    private func reportSections(_ r: SelftestReport) -> some View {
        Section {
            LabeledContent("Finished", value: "in \(String(format: "%.1f", r.durationSeconds)) s")
            if let tech = r.radioTechnology { LabeledContent("Radio", value: tech) }
            if let differ = r.defaultAndPinnedDiffer {
                LabeledContent("Default vs pinned", value: differ ? "Different paths" : "Same path")
            }
            ForEach(r.contexts, id: \.name) { c in
                VStack(alignment: .leading, spacing: 2) {
                    HStack {
                        Text(Self.contextTitle(c.name))
                        Spacer()
                        if c.violatesPin {
                            Label("Pin violated", systemImage: "xmark.octagon.fill").foregroundStyle(.red).font(.footnote)
                        }
                    }
                    Text(contextDetail(c)).font(.footnote).foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine)
            }
            if let n = r.nat64 {
                LabeledContent("NAT64", value: n.ok ? (n.prefix ?? "No prefix") : (n.error ?? "Failed"))
            }
            if let s = r.speed {
                LabeledContent("Speed", value: s.ok ? Fmt.rate(s.bytesPerSecond) + (s.truncated == true ? " (stopped at the time limit)" : "") : (s.error ?? "Failed"))
            }
            ForEach(r.notes, id: \.self) { Text($0).font(.footnote).foregroundStyle(.secondary) }
        } header: {
            Text("Self-test result")
        }

        Section("Interfaces") {
            ForEach(r.interfaces, id: \.name) { i in
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(i.name)  \(i.functionalType)").font(.subheadline.monospaced())
                    if !i.addresses.isEmpty {
                        Text(i.addresses.joined(separator: ", ")).font(.caption).foregroundStyle(.secondary)
                    }
                }
                .accessibilityElement(children: .combine)
            }
        }
    }

    private static func contextTitle(_ name: String) -> String {
        switch name {
        case "defaultRoute": "Default route"
        case "cellularRequired": "Cellular only"
        case "wifiProhibited": "Anything but Wi-Fi"
        case "cellularInterface": "Pinned cellular interface"
        default: name
        }
    }

    private func contextDetail(_ c: ContextProbe) -> String {
        if let skipped = c.skippedReason { return "Skipped: " + skipped }
        guard let result = c.result else { return "No result" }
        guard result.ok else { return result.error ?? "Failed" }
        let address = result.address ?? "unknown address"
        let via = [result.interfaceName, result.interfaceType].compactMap { $0 }.joined(separator: ", ")
        return address + (via.isEmpty ? "" : " via " + via) + String(format: ", %.0f ms", result.milliseconds)
    }

    private func prepareExport() {
        do {
            exportURL = try phone.makeLogExportFile()
            exportError = nil
        } catch {
            exportError = "Could not write the export: \(error.localizedDescription)"
        }
    }
}
