import Foundation

public enum JSON: Codable, Equatable, Sendable {
    case object([String: JSON]), array([JSON]), string(String), number(Double), bool(Bool), null

    public init(from decoder: Decoder) throws {
        let value = try decoder.singleValueContainer()
        if value.decodeNil() { self = .null }
        else if let x = try? value.decode(Bool.self) { self = .bool(x) }
        else if let x = try? value.decode(String.self) { self = .string(x) }
        else if let x = try? value.decode(Double.self) { self = .number(x) }
        else if let x = try? value.decode([JSON].self) { self = .array(x) }
        else { self = .object(try value.decode([String: JSON].self)) }
    }

    public func encode(to encoder: Encoder) throws {
        var value = encoder.singleValueContainer()
        switch self {
        case .object(let x): try value.encode(x)
        case .array(let x): try value.encode(x)
        case .string(let x): try value.encode(x)
        case .number(let x): try value.encode(x)
        case .bool(let x): try value.encode(x)
        case .null: try value.encodeNil()
        }
    }

    public subscript(_ key: String) -> JSON {
        guard case .object(let x) = self else { return .null }
        return x[key] ?? .null
    }
    public var string: String? { if case .string(let x) = self { return x }; return nil }
    public var array: [JSON] { if case .array(let x) = self { return x }; return [] }
    public var isNull: Bool { self == .null }
    public var pretty: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return (try? String(decoding: encoder.encode(self), as: UTF8.self)) ?? ""
    }
}

public struct ClientError: LocalizedError, Sendable {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

public struct JSONLines {
    private var buffer = Data()
    public static let maximumLineBytes = 16 * 1024 * 1024
    public init() {}

    public mutating func append(_ data: Data) throws -> [JSON] {
        buffer.append(data)
        var messages: [JSON] = []
        while let end = buffer.firstIndex(of: 10) {
            let line = buffer[..<end]
            guard line.count <= Self.maximumLineBytes else { throw ClientError("协议消息超过 16 MB。") }
            if !line.allSatisfy({ $0 == 13 || $0 == 32 || $0 == 9 }) {
                do { messages.append(try JSONDecoder().decode(JSON.self, from: Data(line))) }
                catch { throw ClientError("远端 stdout 包含非协议数据，请检查 shell 启动脚本或 Codex 版本。") }
            }
            buffer.removeSubrange(...end)
        }
        guard buffer.count <= Self.maximumLineBytes else { throw ClientError("协议消息超过 16 MB。") }
        return messages
    }
}
