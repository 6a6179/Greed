import Foundation

/// Property-list value limited to the types usbmuxd speaks.
public enum PlistValue: Sendable, Equatable {
    case string(String)
    case integer(Int)
    case bool(Bool)
    case data([UInt8])
    case array([PlistValue])
    case dictionary([String: PlistValue])

    /// XML 1.0 plist with dictionary keys in byte order, so output is deterministic.
    public func xml() -> [UInt8] {
        var out = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">

        """
        write(into: &out, indent: 0)
        out += "</plist>\n"
        return Array(out.utf8)
    }

    private func write(into out: inout String, indent: Int) {
        let pad = String(repeating: "\t", count: indent)
        switch self {
        case .string(let s): out += "\(pad)<string>\(Self.escape(s))</string>\n"
        case .integer(let n): out += "\(pad)<integer>\(n)</integer>\n"
        case .bool(let b): out += "\(pad)<\(b ? "true" : "false")/>\n"
        case .data(let d): out += "\(pad)<data>\(Data(d).base64EncodedString())</data>\n"
        case .array(let items):
            if items.isEmpty { out += "\(pad)<array/>\n"; return }
            out += "\(pad)<array>\n"
            for item in items { item.write(into: &out, indent: indent + 1) }
            out += "\(pad)</array>\n"
        case .dictionary(let dict):
            if dict.isEmpty { out += "\(pad)<dict/>\n"; return }
            out += "\(pad)<dict>\n"
            for key in dict.keys.sorted(by: { Array($0.utf8).lexicographicallyPrecedes(Array($1.utf8)) }) {
                out += "\(pad)\t<key>\(Self.escape(key))</key>\n"
                dict[key]!.write(into: &out, indent: indent + 1)
            }
            out += "\(pad)</dict>\n"
        }
    }

    private static func escape(_ s: String) -> String {
        var out = ""
        for ch in s {
            switch ch {
            case "&": out += "&amp;"
            case "<": out += "&lt;"
            case ">": out += "&gt;"
            default: out.append(ch)
            }
        }
        return out
    }

    /// Reads an XML or binary property list.
    public init(parsing bytes: some Sequence<UInt8>) throws {
        let object: Any
        do {
            object = try PropertyListSerialization.propertyList(from: Data(bytes), options: [], format: nil)
        } catch {
            throw Usbmux.DecodeError.malformedPlist
        }
        guard let value = PlistValue(foundation: object) else { throw Usbmux.DecodeError.malformedPlist }
        self = value
    }

    private init?(foundation object: Any) {
        switch object {
        case let s as String: self = .string(s)
        case let d as Data: self = .data(Array(d))
        case let a as [Any]:
            var items: [PlistValue] = []
            for element in a {
                guard let v = PlistValue(foundation: element) else { return nil }
                items.append(v)
            }
            self = .array(items)
        case let d as [String: Any]:
            var dict: [String: PlistValue] = [:]
            for (k, v) in d {
                guard let value = PlistValue(foundation: v) else { return nil }
                dict[k] = value
            }
            self = .dictionary(dict)
        case let n as NSNumber:
            if CFGetTypeID(n) == CFBooleanGetTypeID() { self = .bool(n.boolValue) } else { self = .integer(n.intValue) }
        default:
            return nil
        }
    }

    public subscript(key: String) -> PlistValue? {
        if case .dictionary(let d) = self { return d[key] }
        return nil
    }

    public var stringValue: String? { if case .string(let s) = self { s } else { nil } }
    public var integerValue: Int? { if case .integer(let n) = self { n } else { nil } }
}

public struct UsbmuxDevice: Sendable, Hashable {
    public var deviceID: Int
    /// The UDID.
    public var serialNumber: String
    public var connectionType: String
    public var productID: Int?
    public var locationID: Int?

    public init(deviceID: Int, serialNumber: String, connectionType: String, productID: Int? = nil, locationID: Int? = nil) {
        self.deviceID = deviceID
        self.serialNumber = serialNumber
        self.connectionType = connectionType
        self.productID = productID
        self.locationID = locationID
    }

    public var isUSB: Bool { connectionType == "USB" }
}

public enum UsbmuxResult: Sendable, Equatable {
    case ok
    case badCommand
    case badDevice
    case connectionRefused
    case badVersion
    case other(Int)

    public init(code: Int) {
        switch code {
        case 0: self = .ok
        case 1: self = .badCommand
        case 2: self = .badDevice
        case 3: self = .connectionRefused
        case 6: self = .badVersion
        default: self = .other(code)
        }
    }

    public var code: Int {
        switch self {
        case .ok: 0
        case .badCommand: 1
        case .badDevice: 2
        case .connectionRefused: 3
        case .badVersion: 6
        case .other(let n): n
        }
    }
}

public enum UsbmuxRequest: Sendable, Equatable {
    case listDevices
    case listen
    case connect(deviceID: Int, port: UInt16)
}

public enum UsbmuxMessage: Sendable, Equatable {
    case result(UsbmuxResult)
    case deviceList([UsbmuxDevice])
    case attached(UsbmuxDevice)
    case detached(deviceID: Int)
    case paired(deviceID: Int)
    case other(messageType: String)
}

/// usbmuxd wire format, as pure functions over bytes: a 16-byte little-endian header
/// `{length including header, version 1, message type 8, tag}` followed by an XML plist.
public enum Usbmux {
    public static let headerLength = 16
    public static let protocolVersion: UInt32 = 1
    public static let plistMessageType: UInt32 = 8
    /// `kLibUSBMuxVersion` as libusbmuxd sends it.
    public static let libraryVersion = 3
    /// Sanity bound for a single packet; a device list is far smaller.
    public static let maxPacketLength = 1 << 20

    public static let defaultProgName = "greed"
    public static let defaultClientVersion = "greed-1"

    public struct Header: Sendable, Equatable {
        public var length: UInt32
        public var version: UInt32
        public var messageType: UInt32
        public var tag: UInt32

        public init(length: UInt32, version: UInt32 = Usbmux.protocolVersion, messageType: UInt32 = Usbmux.plistMessageType, tag: UInt32) {
            self.length = length
            self.version = version
            self.messageType = messageType
            self.tag = tag
        }

        /// Bytes still to read after the header. Read exactly this many so no stream bytes are swallowed.
        public var payloadLength: Int { Int(length) - Usbmux.headerLength }
    }

    public enum DecodeError: Error, Sendable, Equatable {
        case shortHeader
        case invalidLength(UInt32)
        case unsupportedVersion(UInt32)
        case malformedPlist
        case missingField(String)
    }

    // MARK: Encoding

    public static func encodePacket(tag: UInt32, plist: PlistValue) -> [UInt8] {
        let payload = plist.xml()
        var out: [UInt8] = []
        out.reserveCapacity(headerLength + payload.count)
        appendLE(UInt32(headerLength + payload.count), to: &out)
        appendLE(protocolVersion, to: &out)
        appendLE(plistMessageType, to: &out)
        appendLE(tag, to: &out)
        out += payload
        return out
    }

    public static func plist(
        for request: UsbmuxRequest, progName: String = defaultProgName, clientVersion: String = defaultClientVersion
    ) -> PlistValue {
        var dict: [String: PlistValue] = [
            "ClientVersionString": .string(clientVersion),
            "ProgName": .string(progName),
            "kLibUSBMuxVersion": .integer(libraryVersion),
        ]
        switch request {
        case .listDevices:
            dict["MessageType"] = .string("ListDevices")
        case .listen:
            dict["MessageType"] = .string("Listen")
        case .connect(let deviceID, let port):
            dict["MessageType"] = .string("Connect")
            dict["DeviceID"] = .integer(deviceID)
            dict["PortNumber"] = .integer(Int(port.bigEndian))  // htons: usbmuxd expects the port in network byte order
        }
        return .dictionary(dict)
    }

    public static func packet(
        for request: UsbmuxRequest, tag: UInt32,
        progName: String = defaultProgName, clientVersion: String = defaultClientVersion
    ) -> [UInt8] {
        encodePacket(tag: tag, plist: plist(for: request, progName: progName, clientVersion: clientVersion))
    }

    // MARK: Decoding

    public static func decodeHeader(_ bytes: some Collection<UInt8>) throws -> Header {
        guard bytes.count >= headerLength else { throw DecodeError.shortHeader }
        let b = Array(bytes.prefix(headerLength))
        let header = Header(length: readLE(b, 0), version: readLE(b, 4), messageType: readLE(b, 8), tag: readLE(b, 12))
        guard Int(header.length) >= headerLength, Int(header.length) <= maxPacketLength else {
            throw DecodeError.invalidLength(header.length)
        }
        guard header.version == protocolVersion else { throw DecodeError.unsupportedVersion(header.version) }
        return header
    }

    public static func decodeMessage(payload: some Sequence<UInt8>) throws -> UsbmuxMessage {
        let root = try PlistValue(parsing: payload)
        if case .array(let list)? = root["DeviceList"] {
            return .deviceList(try list.map(device(from:)))
        }
        guard let type = root["MessageType"]?.stringValue else { throw DecodeError.missingField("MessageType") }
        switch type {
        case "Result":
            guard let n = root["Number"]?.integerValue else { throw DecodeError.missingField("Number") }
            return .result(UsbmuxResult(code: n))
        case "Attached":
            return .attached(try device(from: root))
        case "Detached":
            guard let id = root["DeviceID"]?.integerValue else { throw DecodeError.missingField("DeviceID") }
            return .detached(deviceID: id)
        case "Paired":
            guard let id = root["DeviceID"]?.integerValue else { throw DecodeError.missingField("DeviceID") }
            return .paired(deviceID: id)
        default:
            return .other(messageType: type)
        }
    }

    private static func device(from value: PlistValue) throws -> UsbmuxDevice {
        guard let id = value["DeviceID"]?.integerValue ?? value["Properties"]?["DeviceID"]?.integerValue else {
            throw DecodeError.missingField("DeviceID")
        }
        guard let props = value["Properties"] else { throw DecodeError.missingField("Properties") }
        guard let serial = props["SerialNumber"]?.stringValue else { throw DecodeError.missingField("SerialNumber") }
        return UsbmuxDevice(
            deviceID: id, serialNumber: serial,
            connectionType: props["ConnectionType"]?.stringValue ?? "",
            productID: props["ProductID"]?.integerValue, locationID: props["LocationID"]?.integerValue
        )
    }

    // MARK: Little-endian helpers

    private static func appendLE(_ v: UInt32, to out: inout [UInt8]) {
        out += [UInt8(truncatingIfNeeded: v), UInt8(truncatingIfNeeded: v >> 8), UInt8(truncatingIfNeeded: v >> 16), UInt8(truncatingIfNeeded: v >> 24)]
    }

    private static func readLE(_ b: [UInt8], _ at: Int) -> UInt32 {
        UInt32(b[at]) | UInt32(b[at + 1]) << 8 | UInt32(b[at + 2]) << 16 | UInt32(b[at + 3]) << 24
    }
}

/// Splits a byte stream into usbmux packets. For a socket that must stay a clean byte stream after `Connect`,
/// do not use this on the connection that issued it: read with exact lengths instead (`Usbmux.headerLength`, then
/// `Header.payloadLength`).
public struct UsbmuxFramer: Sendable {
    private var buffer: [UInt8] = []

    public init() {}

    public mutating func append<C: Collection>(_ bytes: C) where C.Element == UInt8 {
        buffer.append(contentsOf: bytes)
    }

    /// The next complete packet, or nil when more bytes are needed. Throws on a header that cannot be valid.
    public mutating func next() throws -> (header: Usbmux.Header, payload: [UInt8])? {
        guard buffer.count >= Usbmux.headerLength else { return nil }
        let header = try Usbmux.decodeHeader(buffer)
        guard buffer.count >= Int(header.length) else { return nil }
        let payload = Array(buffer[Usbmux.headerLength..<Int(header.length)])
        buffer.removeFirst(Int(header.length))
        return (header, payload)
    }

    public var bufferedByteCount: Int { buffer.count }
}
