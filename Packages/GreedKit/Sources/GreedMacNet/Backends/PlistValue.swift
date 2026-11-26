#if os(macOS)
import Foundation

/// A property-list value that is Sendable and Equatable. The dynamic store, SCPreferences and the journal all speak
/// property lists; this keeps `Any` out of the controllers and makes the three-way restore compare plain values.
public enum PlistValue: Equatable, Sendable {
    case string(String)
    case int(Int)
    case bool(Bool)
    case double(Double)
    case data(Data)
    case array([PlistValue])
    case dict([String: PlistValue])

    /// Converts a Foundation / CoreFoundation property-list object. Returns nil for types a plist cannot hold here.
    public init?(foundation object: Any) {
        switch object {
        case let v as String:
            self = .string(v)
        case let v as Data:
            self = .data(v)
        case let v as NSNumber:
            if CFGetTypeID(v) == CFBooleanGetTypeID() {
                self = .bool(v.boolValue)
            } else if CFNumberIsFloatType(v) {
                self = .double(v.doubleValue)
            } else {
                self = .int(v.intValue)
            }
        case let v as [Any]:
            var items: [PlistValue] = []
            for element in v {
                guard let item = PlistValue(foundation: element) else { return nil }
                items.append(item)
            }
            self = .array(items)
        case let v as [String: Any]:
            var items: [String: PlistValue] = [:]
            for (key, element) in v {
                guard let item = PlistValue(foundation: element) else { return nil }
                items[key] = item
            }
            self = .dict(items)
        default:
            return nil
        }
    }

    public var foundation: Any {
        switch self {
        case .string(let v): v
        case .int(let v): NSNumber(value: v)
        case .bool(let v): NSNumber(value: v)
        case .double(let v): NSNumber(value: v)
        case .data(let v): v
        case .array(let v): v.map(\.foundation)
        case .dict(let v): v.mapValues(\.foundation)
        }
    }

    public var stringValue: String? {
        if case .string(let v) = self { return v }
        return nil
    }

    public var dictValue: [String: PlistValue]? {
        if case .dict(let v) = self { return v }
        return nil
    }

    public var arrayValue: [PlistValue]? {
        if case .array(let v) = self { return v }
        return nil
    }

    public var stringArray: [String]? {
        guard let items = arrayValue else { return nil }
        var out: [String] = []
        for item in items {
            guard let s = item.stringValue else { return nil }
            out.append(s)
        }
        return out
    }
}

public enum PlistCoding {
    public static func serialize(_ value: PlistValue) throws -> Data {
        try PropertyListSerialization.data(fromPropertyList: value.foundation, format: .xml, options: 0)
    }

    public static func deserialize(_ data: Data) throws -> PlistValue {
        let object = try PropertyListSerialization.propertyList(from: data, options: [], format: nil)
        guard let value = PlistValue(foundation: object) else {
            throw BackendError("property list holds a type Greed does not use")
        }
        return value
    }
}
#endif
