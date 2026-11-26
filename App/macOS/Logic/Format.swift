import Foundation

enum Format {
    static func bytes(_ count: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(clamping: count), countStyle: .file)
    }

    static func rate(_ bytesPerSecond: Double) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(bytesPerSecond.rounded()), countStyle: .file) + "/s"
    }

    static func duration(_ seconds: Double) -> String {
        let total = Int(max(0, seconds))
        if total < 60 { return "\(total) s" }
        if total < 3600 { return "\(total / 60) min" }
        if total < 86_400 { return "\(total / 3600) h \((total % 3600) / 60) min" }
        return "\(total / 86_400) d \((total % 86_400) / 3600) h"
    }

    /// The whole serial number identifies a device, so the UI shows only its tail.
    static func shortUDID(_ udid: String) -> String {
        udid.count <= 6 ? udid : String(udid.suffix(6))
    }

    static func clock(_ date: Date) -> String {
        date.formatted(.dateTime.hour().minute().second())
    }
}
