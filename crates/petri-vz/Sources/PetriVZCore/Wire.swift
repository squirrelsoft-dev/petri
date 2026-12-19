import Foundation

/// A structurally-typed JSON value, used to carry dispatch frames through the
/// helper without knowing the protocol schema.
///
/// The helper is a pass-through for `dispatch` payloads: the Rust side owns the
/// petri protocol, and re-declaring it here would mean two definitions to keep
/// in sync. Decoding to `JSONValue` and re-encoding preserves any frame the
/// Rust side can produce.
enum JSONValue: Codable {
    case string(String)
    case number(Double)
    case bool(Bool)
    case object([String: JSONValue])
    case array([JSONValue])
    case null

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        // Order matters: `Bool` is tried before `Double` because JSONDecoder
        // will happily decode `true` as `1.0`, which would silently rewrite
        // booleans into numbers on the way back out.
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Double.self) {
            self = .number(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([JSONValue].self) {
            self = .array(value)
        } else {
            self = .object(try container.decode([String: JSONValue].self))
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .string(let value):
            try container.encode(value)
        case .number(let value):
            try container.encode(value)
        case .bool(let value):
            try container.encode(value)
        case .object(let value):
            try container.encode(value)
        case .array(let value):
            try container.encode(value)
        case .null:
            try container.encodeNil()
        }
    }
}

/// A request arriving on the control socket from the `petri` CLI.
enum HelperRequest: Decodable {
    case status
    case dispatch(JSONValue)
    case stop
    case teardown

    private enum CodingKeys: String, CodingKey {
        case type
        case request
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let type = try container.decode(String.self, forKey: .type)
        switch type {
        case "status":
            self = .status
        case "dispatch":
            self = .dispatch(try container.decode(JSONValue.self, forKey: .request))
        case "stop":
            self = .stop
        case "teardown":
            self = .teardown
        default:
            throw HelperError("unknown request type '\(type)'")
        }
    }
}

/// A response written back on the control socket.
///
/// The `status` strings are a cross-language contract: `crates/petri` matches
/// on them by exact spelling, so they are covered by tests rather than left to
/// the encoder's defaults.
enum HelperResponse: Encodable {
    case starting
    case ready
    case stopped
    case teardownComplete
    case dispatchResult(JSONValue)
    case error(String)

    private enum CodingKeys: String, CodingKey {
        case status
        case result
        case message
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .starting:
            try container.encode("starting", forKey: .status)
        case .ready:
            try container.encode("ready", forKey: .status)
        case .stopped:
            try container.encode("stopped", forKey: .status)
        case .teardownComplete:
            try container.encode("teardown_complete", forKey: .status)
        case .dispatchResult(let result):
            try container.encode("dispatch_result", forKey: .status)
            try container.encode(result, forKey: .result)
        case .error(let message):
            try container.encode("error", forKey: .status)
            try container.encode(message, forKey: .message)
        }
    }
}
