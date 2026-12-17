import Foundation

/// Local form state only. The credential is never a field of this type.
struct ProviderAdapterDraft: Equatable {
    var origin = ""
    var base = "/v1"
    var responses = false
    var inference = "chat/completions"
    var models = "models"
    var apiKeyHeader = false
    var allowsTools = true
    var allowLoopback = false
    var headers = "{}"
    var defaults = "{}"
    private var identifier = "minis.custom"
    private var revision = 0

    init() {}

    init(binding: ProviderAdapterBinding) throws {
        let verified = try binding.verifiedSnapshot()
        let profile = verified.profile
        origin = verified.destination.origin
        base = verified.destination.basePath
        allowLoopback = verified.destination.allowsLoopbackHTTP
        responses = profile.wireProtocol == ProviderAdapterWireProtocol.responses.rawValue
        inference = profile.inferencePath
        models = profile.modelsPath ?? ""
        apiKeyHeader = profile.authentication == "api-key"
        allowsTools = profile.allowsToolCalls
        identifier = profile.profileID
        revision = profile.revision
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        headers = String(decoding: try encoder.encode(profile.headers), as: UTF8.self)
        defaults = String(decoding: try encoder.encode(profile.bodyDefaults), as: UTF8.self)
    }

    mutating func selectProtocol(responses next: Bool) {
        if inference == (responses ? "responses" : "chat/completions") {
            inference = next ? "responses" : "chat/completions"
        }
        responses = next
    }

    mutating func resetOptions() {
        let old = self
        self = Self()
        origin = old.origin
        allowLoopback = old.allowLoopback
        identifier = old.identifier
        revision = old.revision
    }

    private func object<T: Decodable>(_ text: String, as type: T.Type) throws -> T {
        guard text.utf8.count <= ProviderAdapterCompiler.maximumBytes else { throw ProviderAdapterError.configurationTooLarge }
        let data = Data(text.utf8)
        // Preflight nesting and node count before decoding recursive JSON values.
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ProviderAdapterError.invalidJSONValue
        }
        var work: [(Any, Int)] = [(root, 0)]
        var visited = 0
        while let (node, level) = work.popLast() {
            visited += 1
            guard visited <= 513, level <= 17 else { throw ProviderAdapterError.configurationTooLarge }
            if let dict = node as? [String: Any] {
                for (key, value) in dict {
                    let field = key.lowercased()
                    guard !["api_key", "api-key", "apikey", "authorization", "password", "access_token", "cookie", "secret", "credential"].contains(field) else {
                        throw ProviderAdapterError.reservedHeader
                    }
                    work.append((value, level + 1))
                }
            } else if let array = node as? [Any] {
                for value in array { work.append((value, level + 1)) }
            }
        }
        guard let decoded = try? JSONDecoder().decode(T.self, from: data) else { throw ProviderAdapterError.invalidJSONValue }
        return decoded
    }

    func makeBinding() throws -> ProviderAdapterBinding {
        guard revision < Int.max else { throw ProviderAdapterError.invalidIdentity }
        let profile = ProviderAdapterProfile(schemaVersion: 1, profileID: identifier, revision: revision + 1,
            wireProtocol: (responses ? ProviderAdapterWireProtocol.responses : .chatCompletions).rawValue,
            inferencePath: inference, modelsPath: models.isEmpty ? nil : models,
            authentication: apiKeyHeader ? "api-key" : "bearer",
            headers: try object(headers, as: [String: String].self),
            bodyDefaults: try object(defaults, as: [String: AdapterJSONValue].self), allowsToolCalls: allowsTools)
        let destination = ProviderAdapterDestination(origin: origin, basePath: base, allowsLoopbackHTTP: allowLoopback)
        let result = try ProviderAdapterBinding.make(profile: profile, destination: destination)
        _ = try ProviderAdapterRuntime(compiled: result.resolve())
        return result
    }

    static func message(_ error: Error) -> String {
        switch error {
        case ProviderAdapterError.invalidEndpoint: return AppLocalized("Check the server origin and paths. Use HTTPS without a query or embedded credentials.")
        case ProviderAdapterError.reservedHeader: return ProviderAdapterRuntimeError.reservedHeader.localizedDescription
        case ProviderAdapterError.invalidHeader: return ProviderAdapterRuntimeError.invalidHeader.localizedDescription
        case ProviderAdapterError.reservedBodyKey: return ProviderAdapterRuntimeError.reservedBodyKey.localizedDescription
        case ProviderAdapterError.invalidJSONValue: return AppLocalized("Use JSON objects. Header values must be strings.")
        case ProviderAdapterError.configurationTooLarge: return AppLocalized("Reduce the size or nesting of the adapter settings.")
        case ProviderAdapterBindingStorage.Failure.conflict: return AppLocalized("The adapter changed elsewhere. Reopen it before saving.")
        case let reason as ProviderAdapterRuntimeError: return reason.localizedDescription
        default: return ProviderAdapterRuntimeError.invalidConfiguration.localizedDescription
        }
    }
}

extension AdapterJSONValue {
    var typeLabel: String {
        switch self {
        case .null: return "null"
        case .bool: return "boolean"
        case .integer: return "integer"
        case .number: return "number"
        case .string: return "string"
        case .array: return "array"
        case .object: return "object"
        }
    }
}
