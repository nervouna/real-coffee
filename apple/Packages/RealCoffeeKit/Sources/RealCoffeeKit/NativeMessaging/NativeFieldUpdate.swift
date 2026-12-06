import Foundation

public enum NativeFieldUpdate<Value: Codable & Sendable & Equatable>: Codable, Sendable, Equatable {
    case keep
    case clear
    case set(Value)

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        self = container.decodeNil() ? .clear : .set(try container.decode(Value.self))
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .keep, .clear:
            try container.encodeNil()
        case .set(let value):
            try container.encode(value)
        }
    }

    public func applied(to current: Value?) -> Value? {
        switch self {
        case .keep:
            return current
        case .clear:
            return nil
        case .set(let value):
            return value
        }
    }
}

extension KeyedDecodingContainer {
    func decode<Value>(
        _ type: NativeFieldUpdate<Value>.Type,
        forKey key: Key
    ) throws -> NativeFieldUpdate<Value> {
        guard contains(key) else {
            return .keep
        }
        return try decodeNil(forKey: key) ? .clear : .set(decode(Value.self, forKey: key))
    }
}

extension KeyedEncodingContainer {
    mutating func encode<Value>(
        _ value: NativeFieldUpdate<Value>,
        forKey key: Key
    ) throws {
        switch value {
        case .keep:
            return
        case .clear:
            try encodeNil(forKey: key)
        case .set(let wrapped):
            try encode(wrapped, forKey: key)
        }
    }
}
