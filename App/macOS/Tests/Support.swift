import Foundation
import GreedLink
import GreedProtocol

enum TestSnapshot {
    /// `LinkSnapshot` has no public initialiser, but it is `Codable`, so tests build one from its wire shape.
    static func make(
        state: PhoneState = .ready, usbmuxReachable: Bool = true, link: LinkKind = .usb, port: UInt16? = 47080,
        phase: String = "listening", needsDeviceChoice: Bool = false, chosenDeviceMissing: Bool = false,
        warnings: [LinkWarning] = [], lan: LanStatus = .disabled, detail: String? = nil, phone: StatusResponse? = nil,
        phoneUDID: String? = nil, selectedUDID: String? = nil, usbSilent: Bool = false, phoneAtConnectionLimit: Bool = false
    ) throws -> LinkSnapshot {
        let encoder = JSONEncoder()
        let lanObject = try JSONSerialization.jsonObject(with: encoder.encode(lan))
        let warningObjects = try JSONSerialization.jsonObject(with: encoder.encode(warnings))
        var forwarder: [String: Any] = [
            "phase": phase, "fastReject": false, "activeSessions": 0, "totalSessions": 0, "rejectedSessions": 0,
            "dialFailures": 0, "bytesUp": 0, "bytesDown": 0, "upBytesPerSecond": 0, "downBytesPerSecond": 0,
        ]
        if let port { forwarder["port"] = port }
        var object: [String: Any] = [
            "usbmuxReachable": usbmuxReachable, "devices": [], "needsDeviceChoice": needsDeviceChoice,
            "chosenDeviceMissing": chosenDeviceMissing, "state": state.rawValue, "forwarder": forwarder,
            "link": link.rawValue, "lan": lanObject, "warnings": warningObjects, "usbSilent": usbSilent,
            "phoneAtConnectionLimit": phoneAtConnectionLimit,
        ]
        if let detail { object["detail"] = detail }
        if let phoneUDID { object["phoneUDID"] = phoneUDID }
        if let selectedUDID { object["selectedUDID"] = selectedUDID }
        if let phone { object["phone"] = try JSONSerialization.jsonObject(with: encoder.encode(phone)) }
        return try JSONDecoder().decode(LinkSnapshot.self, from: JSONSerialization.data(withJSONObject: object))
    }
}

extension StatusResponse {
    /// A phone status with the fields a test cares about; everything else is a plain default.
    static func sample(instanceID: String = "phone-1", isSimulator: Bool = false, signingExpiry: String?) -> StatusResponse {
        StatusResponse(
            appVersion: "1", gitSHA: "abc", instanceID: instanceID, isSimulator: isSimulator, uptimeSeconds: 1, appState: .active,
            listener: ListenerStatus(state: .ready, bindStrategy: .loopbackOnly, restarts: 0, port: 47081),
            sessions: SessionCounts(active: 0, total: 0, refused: 0), bytesUp: 0, bytesDown: 0, keepalive: KeepaliveStatus(),
            lastSuspensionGapSeconds: nil, suspensionCount: 0, egressPolicy: .cellularRequired,
            cellular: CellularStatus(status: .satisfied, interfaceName: "pdp_ip0", supportsIPv4: true, supportsIPv6: true),
            hotspotActive: false, labMode: false, lanAccess: .off, bundleID: "x.y", signingExpiry: signingExpiry, backgroundModes: ["audio"])
    }
}
