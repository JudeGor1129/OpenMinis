import Foundation

/// Typed request defaults, kept separate from legacy string-only overrides.
/// Nothing in this file reads credentials, persists settings or sends requests.
indirect enum AdapterJSONValue: Codable, Equatable, Sendable {
    case null
    case bool(Bool)
    case integer(Int64)
    case number(Double)
    case string(String)
    case array([AdapterJSONValue])
    case object([String: AdapterJSONValue])

    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let value = try? c.decode(Bool.self) { self = .bool(value) }
        else if let value = try? c.decode(Int64.self) { self = .integer(value) }
        else if let value = try? c.decode(Double.self), value.isFinite { self = .number(value) }
        else if let value = try? c.decode(String.self) { self = .string(value) }
        else if let value = try? c.decode([AdapterJSONValue].self) { self = .array(value) }
        else if let value = try? c.decode([String: AdapterJSONValue].self) { self = .object(value) }
        else { throw DecodingError.dataCorruptedError(in: c, debugDescription: "Invalid adapter JSON value") }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .null: try c.encodeNil()
        case .bool(let value): try c.encode(value)
        case .integer(let value): try c.encode(value)
        case .number(let value): try c.encode(value)
        case .string(let value): try c.encode(value)
        case .array(let value): try c.encode(value)
        case .object(let value): try c.encode(value)
        }
    }
}

/// A secret-free immutable revision once compiled. Protocol and authentication
/// use raw strings so a future value can be retained before rejecting its use.
/// These types are not wired to ProviderInstance until persistence is complete.
struct ProviderAdapterProfile: Codable, Equatable, Sendable {
    let schemaVersion: Int
    let profileID: String
    let revision: Int
    let wireProtocol: String
    let inferencePath: String
    let modelsPath: String?
    let authentication: String
    let headers: [String: String]
    let bodyDefaults: [String: AdapterJSONValue]
    let allowsToolCalls: Bool
}

/// Destination is an instance decision, not silently inherited from a template.
struct ProviderAdapterDestination: Codable, Equatable, Sendable {
    let origin: String
    let basePath: String
    /// Explicitly limited to loopback; never permits cleartext to an arbitrary LAN host.
    let allowsLoopbackHTTP: Bool
}

enum ProviderAdapterError: String, Error {
    case unsupportedSchema, unsupportedProtocol, unsupportedAuthentication
    case invalidIdentity, invalidEndpoint, reservedHeader, invalidHeader
    case reservedBodyKey, invalidJSONValue, configurationTooLarge
}

/// Internal immutable compilation result. Runtime construction, final request
/// enforcement and persistence are separate milestones, not enabled here.
struct CompiledProviderAdapter: Equatable, Sendable {
    let profileID: String
    let revision: Int
    let wireProtocol: String
    let inferenceURL: URL
    let modelsURL: URL?
    let authentication: String
    let headers: [String: String]
    let bodyDefaults: [String: AdapterJSONValue]
    let allowsToolCalls: Bool
}
