import Foundation
import GreedProtocol
import GreedSupport

/// The shareable log: one JSONL stream with a header line first and, when there is one, the last self-test last.
/// The log store scrubs registered secrets; the public IP in the self-test is not, so the warning travels with it.
public enum LogExport {
    public static let warning = "This export contains this phone's public IP address (in the self-test) and timing that can identify your carrier connection. Do not post it publicly."

    public struct Header: Codable, Sendable, Equatable {
        public var export = "greed-log"
        public var apiVersion = Wire.apiVersion
        public var appVersion: String
        public var gitSHA: String
        public var generatedAt: String
        public var isSimulator: Bool
        public var warning = LogExport.warning

        public init(appVersion: String, gitSHA: String, generatedAt: String, isSimulator: Bool) {
            self.appVersion = appVersion
            self.gitSHA = gitSHA
            self.generatedAt = generatedAt
            self.isSimulator = isSimulator
        }
    }

    private struct SelftestLine: Codable {
        var selftest: SelftestReport
    }

    public static func build(header: Header, logJSONL: Data, selftest: SelftestReport?) -> Data {
        var out = Data()
        out.append(line(header))
        out.append(logJSONL)
        if let last = logJSONL.last, last != 0x0A { out.append(0x0A) }
        if let selftest { out.append(line(SelftestLine(selftest: selftest))) }
        return out
    }

    private static func line(_ value: some Encodable) -> Data {
        var data = (try? GreedJSON.encoder().encode(value)) ?? Data()
        data.append(0x0A)
        return data
    }

    public static func fileName(generatedAt: Date) -> String {
        let stamp = SigningInfo.isoString(generatedAt).replacingOccurrences(of: ":", with: "").replacingOccurrences(of: "-", with: "")
        return "greed-log-\(stamp).jsonl"
    }
}
