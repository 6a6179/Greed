import Foundation
import GreedProtocol
import Testing

@testable import GreedLink

private let candidate = LinkCandidate(host: "172.20.10.1", interface: "en5", origin: .defaultRouter)

extension LinkTests {
    @Suite struct LinkSelectionTests {
        @Test func theSelectionMatrix() {
            struct Row {
                var usb: UsbAvailability
                var lanEnabled: Bool
                var usable: Bool
                var expect: LinkKind
            }
            let rows: [Row] = [
                // USB present: always USB, whatever the LAN state.
                Row(usb: .selected(deviceID: 1), lanEnabled: true, usable: true, expect: .usb),
                Row(usb: .selected(deviceID: 1), lanEnabled: true, usable: false, expect: .usb),
                Row(usb: .selected(deviceID: 1), lanEnabled: false, usable: true, expect: .usb),
                // USB absent: LAN only when enabled and a candidate answered.
                Row(usb: .absent, lanEnabled: true, usable: true, expect: .lan),
                Row(usb: .absent, lanEnabled: true, usable: false, expect: .none),
                Row(usb: .absent, lanEnabled: false, usable: true, expect: .none),
                Row(usb: .absent, lanEnabled: false, usable: false, expect: .none),
                // Several devices and no choice: the user decides, the Mac does not fall to another link.
                Row(usb: .needsChoice, lanEnabled: true, usable: true, expect: .none),
            ]
            for row in rows {
                let choice = LinkSelector.choose(usb: row.usb, lanEnabled: row.lanEnabled, usableCandidate: row.usable ? candidate : nil)
                #expect(choice.kind == row.expect, "\(row)")
                #expect(choice.lanCandidate == (row.expect == .lan ? candidate : nil))
                #expect(choice.usbDeviceID == (row.expect == .usb ? 1 : nil))
                #expect(!choice.reason.isEmpty)
            }
        }

        @Test func aMissSaysWhyThereIsNoLan() {
            #expect(LinkSelector.choose(usb: .absent, lanEnabled: false, usableCandidate: nil).reason == "no USB device attached")
            #expect(LinkSelector.choose(usb: .absent, lanEnabled: true, usableCandidate: nil).reason.contains("no hotspot candidate answered"))
        }
    }
}
