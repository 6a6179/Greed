import Foundation
import GreedHelperProtocol
import GreedMacNet

/// Reads the real Mac with no privileges: the dynamic store and `netstat`, `ifconfig`, `scutil` in their read-only form.
nonisolated enum MacProbe {
    static func read(includeConflicts: Bool, ourInterface: String?) -> MacFacts {
        guard let store = try? SCDynamicStoreBackend(name: "app.greed.mac.probe") else { return .unknown }
        let primary = (try? store.value(forKey: DynamicStoreKeys.globalIPv4))?.dictValue?["PrimaryService"]?.stringValue != nil

        var services: [(id: String, name: String?, proxies: [String: PlistValue])] = []
        let prefix = "Setup:/Network/Service/"
        for key in (try? store.keys(matching: "Setup:/Network/Service/[^/]+/Proxies")) ?? [] {
            let id = key.dropFirst(prefix.count).split(separator: "/").first.map(String.init) ?? ""
            guard !id.isEmpty, let proxies = (try? store.value(forKey: key))?.dictValue else { continue }
            let name = (try? store.value(forKey: "\(prefix)\(id)"))?.dictValue?["UserDefinedName"]?.stringValue
            services.append((id, name, proxies))
        }

        var conflicts: [ConflictReport] = []
        if includeConflicts {
            conflicts = ConflictDetector(commands: ProcessCommandRunner(scope: .readOnly), store: store).detect(ourInterface: ourInterface)
        }
        return MacFacts(hasPrimaryService: primary, conflicts: conflicts, staleProxies: StaleProxyDetector.find(in: services))
    }
}
