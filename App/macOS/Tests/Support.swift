import Foundation
import GreedLink
import GreedProtocol

enum TestSnapshot {
    /// `LinkSnapshot` has no public initialiser, but it is `Codable`, so tests build one from its wire shape.
    static func make(
        state: PhoneState = .ready, usbmuxReachable: Bool = true, link: LinkKind = .usb, port: UInt16? = 47080,
        phase: String = "listening", needsDeviceChoice: Bool = false, chosenDeviceMissing: Bool = false,
        warnings: [LinkWarning] = [], lan: LanStatus = .disabled, detail: String? = nil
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
            "link": link.rawValue, "lan": lanObject, "warnings": warningObjects,
        ]
        if let detail { object["detail"] = detail }
        return try JSONDecoder().decode(LinkSnapshot.self, from: JSONSerialization.data(withJSONObject: object))
    }
}
