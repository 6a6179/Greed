import GreedHelperProtocol
import SwiftUI

/// Where the user reads exactly what installing or removing the helper does, before any password prompt.
struct HelperView: View {
    let model: AppModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                status
                if !model.canChangeHelper {
                    Label("A development helper is in use. Nothing here applies to it: it is a dry-run process, not an installation.", systemImage: "info.circle")
                        .foregroundStyle(.secondary)
                } else {
                    kindPicker
                    if let plan = model.helperPlan {
                        planView(plan)
                    } else if let problem = model.helperPlanProblem {
                        Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                    } else {
                        Text("Choose what to do above.").foregroundStyle(.secondary)
                    }
                    operationStatus
                }
                failPolicyTable
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(minWidth: 560, minHeight: 560)
        .onAppear {
            model.redetectHelper()
            if model.helperPlan == nil, model.helperPlanProblem == nil, model.canChangeHelper {
                model.prepareHelperPlan(model.helperSetup == .notInstalled ? .install : .uninstall)
            }
        }
    }

    private var status: some View {
        GroupBox("Helper status") {
            Grid(alignment: .leading, horizontalSpacing: 20, verticalSpacing: 4) {
                row("Installed", model.helperSetup.summary)
                row("Connected", model.client != nil ? "yes\(model.helperVersion.map { ", version \($0)" } ?? "")" : "no")
                row("Version match", model.helperCompatible ? "yes" : "no: update the helper")
                row("Helper files in this app", model.bundleHasHelperFiles ? "yes" : "no (build with make mac)")
            }
            .font(.callout)
            .padding(4)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var kindPicker: some View {
        Picker("Action", selection: Binding(
            get: { model.helperPlan?.kind ?? .install },
            set: { model.prepareHelperPlan($0) }
        )) {
            Text("Install").tag(HelperPlan.Kind.install)
            Text("Update").tag(HelperPlan.Kind.update)
            Text("Uninstall").tag(HelperPlan.Kind.uninstall)
        }
        .pickerStyle(.segmented)
    }

    private func planView(_ plan: HelperPlan) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(plan.headline).font(.title3.bold())
            ForEach(plan.explanation, id: \.self) { line in
                Text(line).fixedSize(horizontal: false, vertical: true)
            }
            GroupBox(plan.kind == .uninstall ? "What is removed" : "What is installed, and where") {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(plan.items, id: \.path) { item in
                        VStack(alignment: .leading, spacing: 0) {
                            Text(item.path).font(.system(.callout, design: .monospaced)).textSelection(.enabled)
                            Text(item.what).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                .padding(4)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            GroupBox("The command") {
                VStack(alignment: .leading, spacing: 6) {
                    Text("/bin/sh " + plan.shellArguments.map(AdminCommand.shellQuoted).joined(separator: " "))
                        .font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                    Text("This is the whole command macOS runs as root. It comes from this app's own Contents folder.")
                        .font(.caption).foregroundStyle(.secondary)
                    HStack {
                        Button("Show every step (no changes)") { model.loadDryRun() }
                        if let output = model.helperDryRun {
                            Button("Copy") { model.copyToPasteboard(output) }
                        }
                    }
                    if let output = model.helperDryRun {
                        ScrollView {
                            Text(output).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .frame(height: 170)
                    }
                }
                .padding(4)
            }
            HStack {
                Button(plan.kind == .uninstall ? "Remove helper…" : plan.kind == .update ? "Update helper…" : "Install helper…") {
                    model.runHelperOperation()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(isRunning)
                Text("macOS asks for an administrator password next.").font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var isRunning: Bool {
        if case .running = model.helperOperation { true } else { false }
    }

    @ViewBuilder
    private var operationStatus: some View {
        switch model.helperOperation {
        case .idle: EmptyView()
        case .running(let what): HStack { ProgressView().controlSize(.small); Text("\(what)…") }
        case .finished(let text): Label(text, systemImage: "checkmark.circle").foregroundStyle(.green)
        case .failed(let text): Label(text, systemImage: "xmark.octagon").foregroundStyle(.red).textSelection(.enabled)
        }
    }

    private var failPolicyTable: some View {
        GroupBox("What happens when something goes wrong") {
            VStack(alignment: .leading, spacing: 10) {
                ForEach([Mode.systemProxy, Mode.fullTunnel], id: \.self) { mode in
                    VStack(alignment: .leading, spacing: 3) {
                        Text(mode.title).font(.callout.bold())
                        ForEach(FailPolicyText.lines(for: mode), id: \.self) { Text($0).font(.caption).foregroundStyle(.secondary) }
                    }
                }
                Text(FailPolicyText.killSwitchNote).font(.caption).foregroundStyle(.secondary)
            }
            .padding(4)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func row(_ label: String, _ value: String) -> some View {
        GridRow {
            Text(label).foregroundStyle(.secondary)
            Text(value).textSelection(.enabled)
        }
    }
}
