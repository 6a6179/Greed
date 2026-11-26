import GreedHelperProtocol
import SwiftUI

/// Where the user reads exactly what installing or removing the helper does, before any password prompt.
struct HelperView: View {
    let model: AppModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                status
                if !model.canChangeHelper {
                    Text("Dev helper (dry run). Nothing to install.").foregroundStyle(.secondary)
                } else {
                    details
                    if HelperPlan.kinds(for: model.helperSetup, installedMatches: model.helperMatchesBundle).count > 1 { kindPicker }
                    if let plan = model.helperPlan {
                        planView(plan)
                    } else if let problem = model.helperPlanProblem {
                        Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                    }
                    operationStatus
                }
                failPolicy
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(minWidth: 480, minHeight: 380)
        .onAppear {
            model.redetectHelper()
            // Open on the action that fits the setup: a plan left over from before an install or removal does not.
            let kinds = HelperPlan.kinds(for: model.helperSetup, installedMatches: model.helperMatchesBundle)
            guard model.canChangeHelper, let first = kinds.first else { return }
            if let plan = model.helperPlan {
                if !kinds.contains(plan.kind) { model.prepareHelperPlan(first) }
            } else if model.helperPlanProblem == nil {
                model.prepareHelperPlan(first)
            }
        }
    }

    private var status: some View {
        Text(HelperPlan.status(for: model.helperSetup, installedMatches: model.helperMatchesBundle)).font(.headline)
    }

    private var details: some View {
        DisclosureGroup("Details") {
            Grid(alignment: .leading, horizontalSpacing: 20, verticalSpacing: 4) {
                row("Installed", model.helperSetup.summary)
                row("Connected", model.client != nil ? "yes\(model.helperVersion.map { ", version \($0)" } ?? "")" : "no")
                row("Version match", model.helperCompatible ? "yes" : "no: update the helper")
                row("Helper files in this app", model.bundleHasHelperFiles ? "yes" : "no (build with make mac)")
            }
            .font(.callout)
            .padding(.top, 4)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var kindPicker: some View {
        Picker("Action", selection: Binding(
            get: { model.helperPlan?.kind ?? HelperPlan.kinds(for: model.helperSetup, installedMatches: model.helperMatchesBundle).first ?? .install },
            set: { model.prepareHelperPlan($0) }
        )) {
            ForEach(HelperPlan.kinds(for: model.helperSetup, installedMatches: model.helperMatchesBundle), id: \.self) { kind in
                Text(label(kind)).tag(kind)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
    }

    private func label(_ kind: HelperPlan.Kind) -> String {
        switch kind {
        case .install: if case .orphaned = model.helperSetup { "Repair" } else { "Install" }
        case .update: "Update"
        case .uninstall: "Uninstall"
        }
    }

    private func planView(_ plan: HelperPlan) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(plan.headline).font(.title3.bold())
            ForEach(plan.explanation, id: \.self) { line in
                Text(line).fixedSize(horizontal: false, vertical: true)
            }
            DisclosureGroup("Files", isExpanded: .constant(true)) {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(plan.items, id: \.path) { item in
                        VStack(alignment: .leading, spacing: 0) {
                            Text(item.path).font(.system(.callout, design: .monospaced)).textSelection(.enabled)
                            Text(item.what).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                .padding(.top, 4)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            DisclosureGroup("Command") {
                VStack(alignment: .leading, spacing: 6) {
                    Text("/bin/sh " + plan.shellArguments.map(AdminCommand.shellQuoted).joined(separator: " "))
                        .font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                    Text("Runs as root.").font(.caption).foregroundStyle(.secondary)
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
                .padding(.top, 4)
            }
            HStack {
                Button(plan.kind == .uninstall ? "Remove…" : plan.kind == .update ? "Update…" : "Install…") {
                    model.runHelperOperation()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(isRunning)
                Text("Asks for your password.").font(.caption).foregroundStyle(.secondary)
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

    private var failPolicy: some View {
        DisclosureGroup("If something fails") {
            VStack(alignment: .leading, spacing: 10) {
                ForEach([Mode.systemProxy, Mode.fullTunnel], id: \.self) { mode in
                    VStack(alignment: .leading, spacing: 3) {
                        Text(mode.title).font(.callout.bold())
                        ForEach(FailPolicyText.lines(for: mode), id: \.self) { Text($0).font(.caption).foregroundStyle(.secondary) }
                    }
                }
                Text(FailPolicyText.killSwitchNote).font(.caption).foregroundStyle(.secondary)
            }
            .padding(.top, 4)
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
