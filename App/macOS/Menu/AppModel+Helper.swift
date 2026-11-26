import AppKit
import Foundation
import GreedHelperProtocol
import GreedLink

/// Installing, updating and removing the helper, and clearing proxy settings Greed left behind.
extension AppModel {
    // MARK: What is on the Mac

    func refreshFacts() async {
        let includeConflicts: Bool
        if case .development = endpoint { includeConflicts = false } else { includeConflicts = true }
        let ours = helperState?.tunnelInterface
        let facts = await Task.detached(priority: .utility) { MacProbe.read(includeConflicts: includeConflicts, ourInterface: ours) }.value
        if facts != macFacts { macFacts = facts }
        dumpIfChanged()
    }

    /// Re-reads the files the installer leaves. Does nothing while a development helper is in use.
    func redetectHelper() {
        if case .development = endpoint { return }
        let detected = HelperSetup(HelperInstallation.detect())
        if detected != helperSetup {
            helperSetup = detected
            if case .installed = detected { helperCompatible = true }
        }
        refreshHelperFreshness()
    }

    /// Compares the installed helper files with the ones in this app. Reads two small files; called when the Helper
    /// window opens and after an install, not on a timer.
    func refreshHelperFreshness() {
        var matches = true
        if case .installed = helperSetup { matches = HelperFreshness.installedMatches(pins: HelperPinData.pins) }
        if matches != helperMatchesBundle { helperMatchesBundle = matches }
    }

    /// At launch: if the helper restored something on its own since the last run (a boot-time journal replay, after a
    /// crash), say so. Only the installed helper is asked; a development helper has no history worth showing.
    func reportBootRecovery() async {
        guard case .installed = endpoint, case .installed = helperSetup else { return }
        guard let record = await HelperClient.lastRestore(socketPath: endpoint.socketPath), record.reason.isAutomatic, !record.report.isEmpty else { return }
        // The helper keeps the record on disk until the next mode starts, so it would come back at every launch.
        let defaults = UserDefaults.standard
        guard defaults.string(forKey: Self.shownRestoreKey) != record.at else { return }
        post(NoticeFactory.restoredByHelper(record, mode: RestoredMode.infer(from: record.report)))
        defaults.set(record.at, forKey: Self.shownRestoreKey)
    }

    static let shownRestoreKey = "greed.lastShownRestoreAt"

    // MARK: Proxy settings left behind

    var staleRestoreCommand: String? {
        guard let port = macFacts.staleProxies.first?.port,
              let script = Bundle.main.resourceURL?.appendingPathComponent("greed-restore.sh").path,
              FileManager.default.fileExists(atPath: script)
        else { return nil }
        return "sudo \(AdminCommand.shellQuoted(script)) \(port)"
    }

    /// One click: ask the helper to restore. Without a helper, or when it had nothing to restore, the notice keeps the
    /// terminal command on offer.
    func restoreStaleProxy() {
        Task {
            do {
                let restorer = HelperClient(socketPath: endpoint.socketPath, pingInterval: nil)
                defer { restorer.close() }
                let hello = try await restorer.connect()
                guard hello.compatible else { throw HelperClientError.versionMismatch(helper: hello.helperVersion, client: HelperProtocolInfo.version) }
                let result = try await restorer.restore()
                await refreshFacts()
                if macFacts.staleProxies.isEmpty {
                    post(Notice(
                        id: "stale-restored", severity: .info, title: "Proxy settings restored",
                        body: result.restore.map { NoticeFactory.restoreSummary(RestoreRecord(reason: .requested, at: "", report: $0)) } ?? "Done.",
                        actions: [.dismiss]
                    ))
                } else {
                    post(Notice(
                        id: "stale-restore-empty", severity: .warning, title: "Setting still stale",
                        body: "The helper has no record of it. Clear it in System Settings > Network > Proxies, or use the command.",
                        actions: staleRestoreCommand.map { [.copy(label: "Copy command", text: $0), .dismiss] } ?? [.dismiss]
                    ))
                }
            } catch {
                post(NoticeFactory.failed(error as? HelperClientError ?? .disconnected("\(error)"), mode: .systemProxy))
            }
        }
    }

    // MARK: The helper window

    func prepareHelperPlan(_ kind: HelperPlan.Kind) {
        helperDryRun = nil
        helperOperation = .idle
        do {
            helperPlan = try HelperPlan.make(kind: kind, bundle: Bundle.main.bundleURL, uid: getuid(), pins: HelperPinData.pins)
            helperPlanProblem = nil
        } catch {
            helperPlan = nil
            helperPlanProblem = "\(error)"
            recordProblem(id: "helper-plan", severity: .error, text: "The helper plan could not be made: \(error)")
        }
    }

    var canChangeHelper: Bool {
        if case .development = endpoint { return false }
        return true
    }

    /// Runs the install script with `--dry-run`: it prints every action and performs none, and needs no privileges.
    func loadDryRun() {
        guard let plan = helperPlan else { return }
        helperDryRun = "Working it out…"
        Task {
            do {
                let result = try await ProcessRunner.run("/bin/sh", plan.dryRunArguments)
                let text = (result.stdout + result.stderr).trimmingCharacters(in: .whitespacesAndNewlines)
                helperDryRun = result.status == 0 ? text : "The preview exited with status \(result.status).\n\(text)"
            } catch {
                helperDryRun = "Could not run the preview: \(error)"
            }
        }
    }

    /// The only place the app asks macOS for administrator rights. It runs after the user has read the plan and pressed
    /// the button in the helper window; nothing else calls it.
    func runHelperOperation() {
        guard let plan = helperPlan, canChangeHelper, helperOperation != .running(plan.headline) else { return }
        helperOperation = .running(plan.headline)
        Task {
            if plan.kind == .uninstall {
                // A running helper removes itself over its own socket: no password needed.
                await disconnectHelper()
                switch await uninstallThroughHelper() {
                case .removed(let leftAlone):
                    finishOperation(plan, ok: true, detail: "The helper removed itself.", leftAlone: leftAlone)
                    return
                case .refused(let why):
                    // The helper is up and would not delete the only record of the original proxy settings. Asking for a
                    // password to run the script would not change that, so stop and say why.
                    failHelperOperation(NoticeFactory.uninstallRefused(why))
                    return
                case .unreachable:
                    break
                }
            }
            do {
                let result = try await ProcessRunner.run("/usr/bin/osascript", try plan.adminOsascriptArguments())
                let detail = (result.stdout + result.stderr).trimmingCharacters(in: .whitespacesAndNewlines)
                if result.status == 0 {
                    finishOperation(plan, ok: true, detail: detail)
                } else if detail.contains("-128") || detail.localizedCaseInsensitiveContains("canceled") {
                    helperOperation = .failed("Cancelled. Nothing was changed.")
                } else {
                    finishOperation(plan, ok: false, detail: detail)
                }
            } catch {
                failHelperOperation("Could not start the installer: \(error)")
            }
        }
    }

    /// An install or uninstall that did not work: shown in the helper window, and kept with the other problems.
    private func failHelperOperation(_ text: String) {
        helperOperation = .failed(text)
        recordProblem(id: "helper-operation", severity: .error, text: text)
    }

    private enum SelfUninstall {
        /// `leftAlone` names services whose proxy settings were changed after Greed wrote them and so were not touched.
        case removed(leftAlone: [String])
        /// No helper answered; fall back to the script.
        case unreachable
        /// The helper answered and declined (its restore did not finish).
        case refused(String)
    }

    private func uninstallThroughHelper() async -> SelfUninstall {
        // The helper serves one client at a time and frees the slot only after it has processed our own hang-up and
        // restored, so a first attempt can be turned away as busy. That is not "not installed": wait it out.
        let deadline = Date().addingTimeInterval(3)
        while true {
            let remover = HelperClient(socketPath: endpoint.socketPath, pingInterval: nil, requestTimeout: 20)
            defer { remover.close() }
            do {
                _ = try await remover.connect()
            } catch HelperClientError.helper(let body) where body.code == .busy && Date() < deadline {
                try? await Task.sleep(for: .milliseconds(150))
                continue
            } catch {
                return .unreachable
            }
            do {
                let result = try await remover.uninstall()
                return .removed(leftAlone: result.restore?.proxyLeftAlone.map(\.name) ?? [])
            } catch HelperClientError.helper(let body) {
                return .refused(body.message)
            } catch {
                return .unreachable
            }
        }
    }

    private func finishOperation(_ plan: HelperPlan, ok: Bool, detail: String, leftAlone: [String] = []) {
        // Detection reads files the daemon removes or writes a moment after the script returns.
        Task {
            try? await Task.sleep(for: .milliseconds(500))
            redetectHelper()
            if ok, plan.kind == .uninstall, case .installed = helperSetup {
                // The helper said it was removing itself, but its files are still there.
                failHelperOperation("The helper reported success but its files are still installed. Run sudo sh scripts/uninstall-helper.sh in Terminal.")
            } else if ok, plan.kind == .uninstall, !leftAlone.isEmpty {
                helperOperation = .finished("The helper is removed, but Greed left the proxy settings of \(leftAlone.joined(separator: ", ")) alone because they were changed after Greed set them. They may still point at a port nobody serves. Check System Settings, Network, Proxies, or run scripts/greed-restore.sh.")
            } else {
                if ok {
                    helperOperation = .finished(plan.kind == .uninstall ? "The helper is removed." : "The helper is installed. \(detail)")
                } else {
                    failHelperOperation(detail.isEmpty ? "The script failed." : detail)
                }
            }
            helperCompatible = true
            dumpIfChanged()
        }
    }
}
