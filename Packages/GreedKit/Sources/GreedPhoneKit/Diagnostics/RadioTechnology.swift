/// Names for the CoreTelephony radio access technology strings. The constants are plain strings in the SDK, so the
/// mapping needs no CoreTelephony import and can be tested anywhere.
public enum RadioTechnology {
    public static func describe(_ raw: String) -> String {
        switch raw {
        case "CTRadioAccessTechnologyNR": "5G"
        case "CTRadioAccessTechnologyNRNSA": "5G (non-standalone)"
        case "CTRadioAccessTechnologyLTE": "LTE"
        case "CTRadioAccessTechnologyWCDMA": "3G (WCDMA)"
        case "CTRadioAccessTechnologyHSDPA": "3G (HSDPA)"
        case "CTRadioAccessTechnologyHSUPA": "3G (HSUPA)"
        case "CTRadioAccessTechnologyCDMA1x": "2G (CDMA 1x)"
        case "CTRadioAccessTechnologyCDMAEVDORev0", "CTRadioAccessTechnologyCDMAEVDORevA", "CTRadioAccessTechnologyCDMAEVDORevB":
            "3G (EV-DO)"
        case "CTRadioAccessTechnologyeHRPD": "3G (eHRPD)"
        case "CTRadioAccessTechnologyGPRS": "2G (GPRS)"
        case "CTRadioAccessTechnologyEdge": "2G (EDGE)"
        default: raw.hasPrefix("CTRadioAccessTechnology") ? String(raw.dropFirst("CTRadioAccessTechnology".count)) : raw
        }
    }
}
