import Foundation

/// Typed protocol selected by the compiled, versioned profile.
enum ProviderAdapterWireProtocol: String, Sendable {
    case chatCompletions = "openai-chat"
    case responses = "openai-responses"
}

enum ProviderAdapterRuntimeError: Error, LocalizedError, Equatable {
    case unsupportedProtocol
    case unsafeEndpoint
    case missingCredential
    case invalidCredential
    case reservedHeader
    case reservedBodyKey
    case invalidHeader
    case nonPostRequest
    case toolCallsDisabled
    case perCallEndpointOverrideUnsupported
    case unsupportedProviderAuthentication
    case unsupportedOperation
    case invalidConfiguration
    case modelsEndpointNotConfigured
    case invalidCatalog
    case credentialSaveFailed

    var errorDescription: String? {
        switch self {
        case .unsupportedProtocol: return AppLocalized("This custom provider protocol is not supported.")
        case .unsafeEndpoint: return AppLocalized("The custom provider endpoint is not safe to use.")
        case .missingCredential: return AppLocalized("Add an API key for this custom provider.")
        case .invalidCredential: return AppLocalized("The custom provider credential contains invalid characters.")
        case .reservedHeader: return AppLocalized("A custom provider header conflicts with authentication or request routing.")
        case .reservedBodyKey: return AppLocalized("A custom provider default cannot replace a required request field.")
        case .invalidHeader: return AppLocalized("A custom provider header is invalid.")
        case .nonPostRequest: return AppLocalized("Custom provider adapters only support POST inference requests.")
        case .toolCallsDisabled: return AppLocalized("This custom provider profile does not allow tool calls.")
        case .perCallEndpointOverrideUnsupported: return AppLocalized("A per-request endpoint override cannot be combined with this custom provider profile.")
        case .unsupportedProviderAuthentication: return AppLocalized("Custom provider adapters require an API-key credential.")
        case .unsupportedOperation: return AppLocalized("This custom provider adapter only supports text inference.")
        case .invalidConfiguration: return AppLocalized("This custom provider adapter configuration is invalid or unavailable.")
        case .credentialSaveFailed: return AppLocalized("The adapter key could not be saved on this device.")
        case .invalidCatalog: return AppLocalized("The model list was empty or invalid. Existing models were kept.")
        case .modelsEndpointNotConfigured: return AppLocalized("This custom provider does not declare a models endpoint.")
        }
    }
}

/// Applies an already-compiled declarative profile to the existing OpenAI wire
/// encoders. It never stores or logs the credential and performs no I/O.
struct ProviderAdapterRuntime: Sendable {
    let compiled: CompiledProviderAdapter

    init(compiled: CompiledProviderAdapter) throws {
        guard ProviderAdapterWireProtocol(rawValue: compiled.wireProtocol) != nil else {
            throw ProviderAdapterRuntimeError.unsupportedProtocol
        }
        try Self.validate(endpoint: compiled.inferenceURL)
        if let modelsURL = compiled.modelsURL { try Self.validate(endpoint: modelsURL) }
        switch compiled.authentication {
        case "bearer", "api-key": break
        default: throw ProviderAdapterRuntimeError.unsupportedProviderAuthentication
        }
        if let models = compiled.modelsURL {
            let inference = compiled.inferenceURL
            guard models.scheme == inference.scheme, models.host == inference.host,
                  models.port == inference.port else { throw ProviderAdapterRuntimeError.unsafeEndpoint }
        }
        try Self.checkHeaders(compiled.headers)
        for key in compiled.bodyDefaults.keys where ProviderAdapterCompiler.protectedBodyKeys.contains(key) {
            throw ProviderAdapterRuntimeError.reservedBodyKey
        }
        let jsonDefaults = compiled.bodyDefaults.mapValues(Self.foundationValue)
        guard JSONSerialization.isValidJSONObject(jsonDefaults) else {
            throw ProviderAdapterRuntimeError.invalidConfiguration
        }
        self.compiled = compiled
    }

    func endpoint(for wireProtocol: ProviderAdapterWireProtocol) throws -> URL {
        guard compiled.wireProtocol == wireProtocol.rawValue else {
            throw ProviderAdapterRuntimeError.unsupportedProtocol
        }
        return compiled.inferenceURL
    }

    static func validateCredential(_ value: String) throws {
        guard !value.isEmpty else { throw ProviderAdapterRuntimeError.missingCredential }
        guard value.utf8.count <= 16_384, value.utf8.allSatisfy({ (33...126).contains($0) }) else {
            throw ProviderAdapterRuntimeError.invalidCredential
        }
    }

    private static func checkHeaders(_ headers: [String: String]) throws {
        do { _ = try ProviderAdapterCompiler.normalizeHeaders(headers) }
        catch ProviderAdapterError.reservedHeader { throw ProviderAdapterRuntimeError.reservedHeader }
        catch { throw ProviderAdapterRuntimeError.invalidHeader }
    }

    func validateOverrides(headers: [String: String], body: [String: Any]) throws {
        try Self.checkHeaders(headers)
        guard ProviderAdapterCompiler.protectedBodyKeys.isDisjoint(with: body.keys) else {
            throw ProviderAdapterRuntimeError.reservedBodyKey
        }
    }

    /// Start from a fresh request. No pre-existing Host, cookies, authorization,
    /// stale body, or service-specific headers survive the policy boundary.
    private func request(url: URL, method: String, credential: String,
                         headers: [String: String]) throws -> URLRequest {
        try Self.validateCredential(credential)
        try Self.checkHeaders(headers)
        var result = URLRequest(url: url)
        result.httpMethod = method
        result.httpShouldHandleCookies = false
        if method == "POST" { result.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        for (name, value) in compiled.headers { result.setValue(value, forHTTPHeaderField: name) }
        for (name, value) in headers { result.setValue(value, forHTTPHeaderField: name) }
        switch compiled.authentication {
        case "bearer": result.setValue("Bearer \(credential)", forHTTPHeaderField: "Authorization")
        case "api-key": result.setValue(credential, forHTTPHeaderField: "api-key")
        default: throw ProviderAdapterRuntimeError.unsupportedProviderAuthentication
        }
        return result
    }

    func apply(to request: inout URLRequest, credential: String,
               wireProtocol: ProviderAdapterWireProtocol, headers: [String: String] = [:]) throws {
        guard request.httpMethod == "POST" else { throw ProviderAdapterRuntimeError.nonPostRequest }
        request = try self.request(url: endpoint(for: wireProtocol), method: "POST", credential: credential, headers: headers)
    }

    func modelsRequest(credential: String) throws -> URLRequest {
        guard let modelsURL = compiled.modelsURL else { throw ProviderAdapterRuntimeError.modelsEndpointNotConfigured }
        return try request(url: modelsURL, method: "GET", credential: credential, headers: [:])
    }

    /// Only fill absent values. Enforce capability limits on the final merged body.
    func applyBodyDefaults(to body: inout [String: Any], wireProtocol: ProviderAdapterWireProtocol) throws {
        _ = try endpoint(for: wireProtocol)
        for (key, value) in compiled.bodyDefaults where body[key] == nil {
            body[key] = Self.foundationValue(value)
        }
        try validateContent(body)
    }

    private static func validate(endpoint: URL) throws {
        guard let c = URLComponents(url: endpoint, resolvingAgainstBaseURL: false),
              c.user == nil, c.password == nil, c.query == nil, c.fragment == nil,
              let rawHost = c.host, !rawHost.isEmpty else {
            throw ProviderAdapterRuntimeError.unsafeEndpoint
        }
        let host = rawHost.lowercased()
        let loopback = ["localhost", "127.0.0.1", "::1", "[::1]"].contains(host)
        guard c.scheme?.lowercased() == "https" || (c.scheme?.lowercased() == "http" && loopback) else {
            throw ProviderAdapterRuntimeError.unsafeEndpoint
        }
    }

    private static func foundationValue(_ value: AdapterJSONValue) -> Any {
        switch value {
        case .null: return NSNull()
        case .bool(let value): return value
        case .integer(let value): return value
        case .number(let value): return value
        case .string(let value): return value
        case .array(let values): return values.map(foundationValue)
        case .object(let values): return values.mapValues(foundationValue)
        }
    }

    private func validateContent(_ value: Any) throws {
        var pending: [Any] = [value]
        while let node = pending.popLast() {
            if let object = node as? [String: Any] {
                let type = object["type"] as? String ?? ""
                if ["image_url", "input_image", "input_audio", "input_file", "image_generation", "file", "video_url"].contains(type) {
                    throw ProviderAdapterRuntimeError.unsupportedOperation
                }
                if !compiled.allowsToolCalls {
                    if object["role"] as? String == "tool" || object["role"] as? String == "function" ||
                        ["function_call", "function_call_output", "tool_use", "tool_result"].contains(type) ||
                        object["function_call"] != nil || object["functions"] != nil {
                        throw ProviderAdapterRuntimeError.toolCallsDisabled
                    }
                    for key in ["tools", "tool_calls"] where object[key] != nil {
                        guard (object[key] as? [Any])?.isEmpty == true else { throw ProviderAdapterRuntimeError.toolCallsDisabled }
                    }
                    if let choice = object["tool_choice"], choice as? String != "none" {
                        throw ProviderAdapterRuntimeError.toolCallsDisabled
                    }
                }
                pending.append(contentsOf: object.values)
            } else if let array = node as? [Any] {
                pending.append(contentsOf: array)
            }
        }
    }
}

/// Adapter sessions reject every redirect. This is deliberately stricter than
/// relying on URLSession's per-header redirect stripping: custom auth schemes
/// and user headers must never follow credentials to another origin.
final class ProviderAdapterRedirectBlocker: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
