import Foundation

public enum JSONValue: Codable, Equatable, Sendable {
    case object([String: Self]), array([Self]), string(String), integer(Int64), number(Double), bool(Bool), null

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() { self = .null }
        else if let value = try? container.decode(Bool.self) { self = .bool(value) }
        else if let value = try? container.decode(Int64.self) { self = .integer(value) }
        else if let value = try? container.decode(Double.self) { self = .number(value) }
        else if let value = try? container.decode(String.self) { self = .string(value) }
        else if let value = try? container.decode([String: Self].self) { self = .object(value) }
        else { self = .array(try container.decode([Self].self)) }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .object(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .string(let value): try container.encode(value)
        case .integer(let value): try container.encode(value)
        case .number(let value): try container.encode(value)
        case .bool(let value): try container.encode(value)
        case .null: try container.encodeNil()
        }
    }

    public static func encode<T: Encodable>(_ value: T) throws -> Self {
        try JSONDecoder().decode(Self.self, from: JSONEncoder().encode(value))
    }

    public func decode<T: Decodable>(_ type: T.Type) throws -> T {
        try JSONDecoder().decode(type, from: JSONEncoder().encode(self))
    }
}

public struct SessionMessage: Codable, Equatable, Sendable {
    public let v: Int
    public let type: String
    public let sessionId: UUID?
    public let seq: Int64?
    public let commandId: UUID?
    public let payload: JSONValue

    public init(type: String, sessionId: UUID? = nil, seq: Int64? = nil, commandId: UUID? = nil, payload: JSONValue) {
        v = 1
        self.type = type
        self.sessionId = sessionId
        self.seq = seq
        self.commandId = commandId
        self.payload = payload
    }
}
