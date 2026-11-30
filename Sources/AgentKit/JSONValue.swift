import Foundation

public enum JSONValue: Codable, Sendable, Equatable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let v = try? c.decode(Bool.self) { self = .bool(v) }
        else if let v = try? c.decode(Double.self) { self = .number(v) }
        else if let v = try? c.decode(String.self) { self = .string(v) }
        else if let v = try? c.decode([JSONValue].self) { self = .array(v) }
        else { self = .object(try c.decode([String: JSONValue].self)) }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .null: try c.encodeNil()
        case .bool(let v): try c.encode(v)
        case .number(let v): try c.encode(v)
        case .string(let v): try c.encode(v)
        case .array(let v): try c.encode(v)
        case .object(let v): try c.encode(v)
        }
    }

    public subscript(key: String) -> JSONValue? {
        if case .object(let o) = self { return o[key] }
        return nil
    }

    public var stringValue: String? { if case .string(let s) = self { s } else { nil } }
    public var boolValue: Bool? { if case .bool(let b) = self { b } else { nil } }

    public init?(any value: Any) {
        if value is NSNull {
            self = .null
        } else if let str = value as? String {
            self = .string(str)
        } else if let num = value as? NSNumber {
            if CFGetTypeID(num) == CFBooleanGetTypeID() {
                self = .bool(num.boolValue)
            } else {
                self = .number(num.doubleValue)
            }
        } else if let bool = value as? Bool {
            self = .bool(bool)
        } else if let arr = value as? [Any] {
            var converted: [JSONValue] = []
            converted.reserveCapacity(arr.count)
            for element in arr {
                guard let item = JSONValue(any: element) else { return nil }
                converted.append(item)
            }
            self = .array(converted)
        } else if let dict = value as? [String: Any] {
            var converted: [String: JSONValue] = [:]
            converted.reserveCapacity(dict.count)
            for (k, v) in dict {
                guard let item = JSONValue(any: v) else { return nil }
                converted[k] = item
            }
            self = .object(converted)
        } else {
            return nil
        }
    }

    public var anyValue: Any {
        switch self {
        case .null: return NSNull()
        case .bool(let b): return b
        case .number(let n): return n
        case .string(let s): return s
        case .array(let arr): return arr.map(\.anyValue)
        case .object(let dict): return dict.mapValues(\.anyValue)
        }
    }
}
