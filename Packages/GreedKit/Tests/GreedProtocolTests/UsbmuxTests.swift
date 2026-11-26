import Foundation
import GreedProtocol
import Testing

private func le32(_ v: UInt32) -> [UInt8] { [UInt8(v & 0xff), UInt8((v >> 8) & 0xff), UInt8((v >> 16) & 0xff), UInt8(v >> 24)] }

private let plistHead = """
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">

"""

@Suite("usbmux codec")
struct UsbmuxTests {
    /// Packet as it should appear on the wire: header fields little-endian, then the plist text written out by hand.
    static func expectedPacket(tag: UInt32, dictBody: String) -> [UInt8] {
        let payload = bytes(plistHead + "<dict>\n" + dictBody + "</dict>\n</plist>\n")
        return le32(UInt32(16 + payload.count)) + le32(1) + le32(8) + le32(tag) + payload
    }

    @Test func listDevicesPacket() {
        let expected = Self.expectedPacket(tag: 1, dictBody: """
        \t<key>ClientVersionString</key>
        \t<string>greed-1</string>
        \t<key>MessageType</key>
        \t<string>ListDevices</string>
        \t<key>ProgName</key>
        \t<string>greed</string>
        \t<key>kLibUSBMuxVersion</key>
        \t<integer>3</integer>

        """)
        #expect(Usbmux.packet(for: .listDevices, tag: 1) == expected)
    }

    @Test func listenPacketWithCustomNames() {
        let expected = Self.expectedPacket(tag: 0x01020304, dictBody: """
        \t<key>ClientVersionString</key>
        \t<string>tool-9</string>
        \t<key>MessageType</key>
        \t<string>Listen</string>
        \t<key>ProgName</key>
        \t<string>tool</string>
        \t<key>kLibUSBMuxVersion</key>
        \t<integer>3</integer>

        """)
        let got = Usbmux.packet(for: .listen, tag: 0x01020304, progName: "tool", clientVersion: "tool-9")
        #expect(got == expected)
        #expect(Array(got[12..<16]) == [0x04, 0x03, 0x02, 0x01], "tag is little-endian")
    }

    @Test func connectPacketUsesHtonsPort() {
        // 41080 = 0xA078; htons gives 0x78A0 = 30880.
        let expected = Self.expectedPacket(tag: 7, dictBody: """
        \t<key>ClientVersionString</key>
        \t<string>greed-1</string>
        \t<key>DeviceID</key>
        \t<integer>5</integer>
        \t<key>MessageType</key>
        \t<string>Connect</string>
        \t<key>PortNumber</key>
        \t<integer>30880</integer>
        \t<key>ProgName</key>
        \t<string>greed</string>
        \t<key>kLibUSBMuxVersion</key>
        \t<integer>3</integer>

        """)
        #expect(Usbmux.packet(for: .connect(deviceID: 5, port: 41080), tag: 7) == expected)
        #expect(Usbmux.plist(for: .connect(deviceID: 1, port: 22))["PortNumber"] == .integer(0x1600))
        #expect(Usbmux.plist(for: .connect(deviceID: 1, port: 0x1234))["PortNumber"] == .integer(0x3412))
    }

    @Test func headerLengthCoversTheWholePacket() throws {
        let p = Usbmux.packet(for: .listDevices, tag: 9)
        let h = try Usbmux.decodeHeader(p)
        #expect(Int(h.length) == p.count)
        #expect(h.version == 1 && h.messageType == 8 && h.tag == 9)
        #expect(h.payloadLength == p.count - 16)
    }

    @Test func decodeHeaderValidation() {
        #expect(throws: Usbmux.DecodeError.shortHeader) { try Usbmux.decodeHeader([UInt8](repeating: 0, count: 15)) }
        #expect(throws: Usbmux.DecodeError.invalidLength(15)) { try Usbmux.decodeHeader(le32(15) + le32(1) + le32(8) + le32(0)) }
        #expect(throws: Usbmux.DecodeError.invalidLength(0)) { try Usbmux.decodeHeader(le32(0) + le32(1) + le32(8) + le32(0)) }
        #expect(throws: Usbmux.DecodeError.invalidLength(UInt32(Usbmux.maxPacketLength + 1))) {
            try Usbmux.decodeHeader(le32(UInt32(Usbmux.maxPacketLength + 1)) + le32(1) + le32(8) + le32(0))
        }
        #expect(throws: Usbmux.DecodeError.unsupportedVersion(2)) { try Usbmux.decodeHeader(le32(16) + le32(2) + le32(8) + le32(0)) }
        #expect((try? Usbmux.decodeHeader(le32(16) + le32(1) + le32(8) + le32(0) + [1, 2, 3])) != nil, "extra bytes after the header are ignored")
    }

    static func reply(_ body: String) -> [UInt8] {
        bytes(plistHead + body + "</plist>\n")
    }

    @Test func resultMessages() throws {
        let ok = Self.reply("<dict>\n\t<key>MessageType</key>\n\t<string>Result</string>\n\t<key>Number</key>\n\t<integer>0</integer>\n</dict>\n")
        #expect(try Usbmux.decodeMessage(payload: ok) == .result(.ok))
        for (code, expected) in [(1, UsbmuxResult.badCommand), (2, .badDevice), (3, .connectionRefused), (6, .badVersion), (9, .other(9))] {
            let m = Self.reply("<dict><key>MessageType</key><string>Result</string><key>Number</key><integer>\(code)</integer></dict>\n")
            #expect(try Usbmux.decodeMessage(payload: m) == .result(expected))
            #expect(UsbmuxResult(code: code).code == code)
        }
    }

    static let attachedBody = """
    <dict>
    \t<key>DeviceID</key>
    \t<integer>4</integer>
    \t<key>MessageType</key>
    \t<string>Attached</string>
    \t<key>Properties</key>
    \t<dict>
    \t\t<key>ConnectionSpeed</key>
    \t\t<integer>480000000</integer>
    \t\t<key>ConnectionType</key>
    \t\t<string>USB</string>
    \t\t<key>DeviceID</key>
    \t\t<integer>4</integer>
    \t\t<key>LocationID</key>
    \t\t<integer>335544320</integer>
    \t\t<key>ProductID</key>
    \t\t<integer>4776</integer>
    \t\t<key>SerialNumber</key>
    \t\t<string>00008110-001234567890801E</string>
    \t</dict>
    </dict>

    """

    @Test func attachedDetachedPairedEvents() throws {
        let device = UsbmuxDevice(deviceID: 4, serialNumber: "00008110-001234567890801E", connectionType: "USB", productID: 4776, locationID: 335544320)
        #expect(try Usbmux.decodeMessage(payload: Self.reply(Self.attachedBody)) == .attached(device))
        #expect(device.isUSB)
        let detached = Self.reply("<dict><key>DeviceID</key><integer>4</integer><key>MessageType</key><string>Detached</string></dict>\n")
        #expect(try Usbmux.decodeMessage(payload: detached) == .detached(deviceID: 4))
        let paired = Self.reply("<dict><key>DeviceID</key><integer>4</integer><key>MessageType</key><string>Paired</string></dict>\n")
        #expect(try Usbmux.decodeMessage(payload: paired) == .paired(deviceID: 4))
        let other = Self.reply("<dict><key>MessageType</key><string>Surprise</string></dict>\n")
        #expect(try Usbmux.decodeMessage(payload: other) == .other(messageType: "Surprise"))
    }

    @Test func deviceListReply() throws {
        let body = """
        <dict>
        \t<key>DeviceList</key>
        \t<array>
        \t\t<dict>
        \t\t\t<key>DeviceID</key><integer>1</integer>
        \t\t\t<key>MessageType</key><string>Attached</string>
        \t\t\t<key>Properties</key>
        \t\t\t<dict>
        \t\t\t\t<key>ConnectionType</key><string>USB</string>
        \t\t\t\t<key>DeviceID</key><integer>1</integer>
        \t\t\t\t<key>SerialNumber</key><string>AAAA</string>
        \t\t\t</dict>
        \t\t</dict>
        \t\t<dict>
        \t\t\t<key>DeviceID</key><integer>2</integer>
        \t\t\t<key>MessageType</key><string>Attached</string>
        \t\t\t<key>Properties</key>
        \t\t\t<dict>
        \t\t\t\t<key>ConnectionType</key><string>Network</string>
        \t\t\t\t<key>DeviceID</key><integer>2</integer>
        \t\t\t\t<key>SerialNumber</key><string>BBBB</string>
        \t\t\t</dict>
        \t\t</dict>
        \t</array>
        </dict>

        """
        let message = try Usbmux.decodeMessage(payload: Self.reply(body))
        guard case .deviceList(let list) = message else { Issue.record("expected a device list"); return }
        #expect(list.map(\.serialNumber) == ["AAAA", "BBBB"])
        #expect(list.map(\.isUSB) == [true, false])
        #expect(list.map(\.deviceID) == [1, 2])
        #expect(try Usbmux.decodeMessage(payload: Self.reply("<dict><key>DeviceList</key><array/></dict>\n")) == .deviceList([]))
    }

    @Test func binaryPlistsDecodeToo() throws {
        let object: [String: Any] = ["MessageType": "Result", "Number": 3]
        let data = try PropertyListSerialization.data(fromPropertyList: object, format: .binary, options: 0)
        #expect(try Usbmux.decodeMessage(payload: data) == .result(.connectionRefused))
    }

    @Test func malformedPayloadsThrow() {
        #expect(throws: Usbmux.DecodeError.malformedPlist) { try Usbmux.decodeMessage(payload: bytes("not a plist")) }
        #expect(throws: Usbmux.DecodeError.malformedPlist) { try Usbmux.decodeMessage(payload: [UInt8]()) }
        #expect(throws: Usbmux.DecodeError.missingField("MessageType")) { try Usbmux.decodeMessage(payload: Self.reply("<dict/>\n")) }
        #expect(throws: Usbmux.DecodeError.missingField("Number")) {
            try Usbmux.decodeMessage(payload: Self.reply("<dict><key>MessageType</key><string>Result</string></dict>\n"))
        }
        #expect(throws: Usbmux.DecodeError.missingField("SerialNumber")) {
            try Usbmux.decodeMessage(payload: Self.reply("<dict><key>MessageType</key><string>Attached</string><key>DeviceID</key><integer>1</integer><key>Properties</key><dict/></dict>\n"))
        }
    }

    @Test func plistEncoderRoundTripsThroughFoundation() throws {
        let value = PlistValue.dictionary([
            "s": .string("a<b>&\"c\""), "i": .integer(-5), "t": .bool(true), "f": .bool(false),
            "d": .data([0, 1, 2, 255]), "a": .array([.integer(1), .string("x"), .array([])]), "e": .dictionary([:]),
        ])
        #expect(try PlistValue(parsing: value.xml()) == value)
        let foundation = try PropertyListSerialization.propertyList(from: Data(value.xml()), options: [], format: nil) as! [String: Any]
        #expect(foundation["s"] as? String == "a<b>&\"c\"")
        #expect(foundation["i"] as? Int == -5)
    }

    @Test func framerHandlesSplitMergedAndPartialPackets() throws {
        let a = Usbmux.packet(for: .listDevices, tag: 1)
        let b = Usbmux.packet(for: .listen, tag: 2)
        let stream = a + b

        var whole = UsbmuxFramer()
        whole.append(stream)
        #expect(try whole.next()?.header.tag == 1)
        #expect(try whole.next()?.header.tag == 2)
        #expect(try whole.next() == nil)
        #expect(whole.bufferedByteCount == 0)

        var single = UsbmuxFramer()
        var tags: [UInt32] = []
        for byte in stream {
            single.append([byte])
            while let packet = try single.next() { tags.append(packet.header.tag) }
        }
        #expect(tags == [1, 2])

        var partial = UsbmuxFramer()
        partial.append(a.dropLast())
        #expect(try partial.next() == nil)
        partial.append([a.last!])
        let packet = try partial.next()
        #expect(packet?.payload == Array(a[16...]))
    }

    @Test func framerThrowsOnGarbageLength() {
        var f = UsbmuxFramer()
        f.append(le32(4) + le32(1) + le32(8) + le32(0))
        #expect(throws: Usbmux.DecodeError.invalidLength(4)) { try f.next() }
    }
}
