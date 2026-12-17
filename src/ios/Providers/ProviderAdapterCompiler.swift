import Foundation

/// Pure validation only. No Keychain, URLSession, environment or global config.
/// A validated policy is NOT yet a sendable runtime or an enabled provider.
enum ProviderAdapterCompiler {
    static let maximumBytes = 65_536
    private static let protectedHeaders: Set<String> = [
        "authorization", "api-key", "x-api-key", "host", "cookie", "set-cookie",
        "content-type", "content-length", "connection", "transfer-encoding",
        "proxy-authorization", "accept", "accept-encoding", "anthropic-version",
        "x-minis-net-tag", "x-opencode-session", "x-conversation-id"
    ]
    static let protectedBodyKeys: Set<String> = [
        "model", "messages", "input", "instructions", "tools", "tool_choice",
        "stream", "previous_response_id", "conversation", "background", "functions",
        "function_call", "tool_calls", "modalities", "audio", "attachments", "files"
    ]

    static func compile(
        _ profile: ProviderAdapterProfile,
        destination: ProviderAdapterDestination
    ) throws -> CompiledProviderAdapter {
        guard profile.schemaVersion == 1 else { throw ProviderAdapterError.unsupportedSchema }
        guard ["openai-chat", "openai-responses"].contains(profile.wireProtocol) else {
            throw ProviderAdapterError.unsupportedProtocol
        }
        guard ["bearer", "api-key"].contains(profile.authentication) else {
            throw ProviderAdapterError.unsupportedAuthentication
        }
        let identityCharacters = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-")
        guard !profile.profileID.isEmpty, profile.profileID.utf8.count <= 128,
              profile.profileID.unicodeScalars.allSatisfy({ identityCharacters.contains($0) }),
              profile.revision > 0 else { throw ProviderAdapterError.invalidIdentity }
        guard profile.headers.count <= 32, profile.bodyDefaults.count <= 64 else {
            throw ProviderAdapterError.configurationTooLarge
        }
        let headers = try normalizeHeaders(profile.headers)
        var nodes = 0
        for (key, value) in profile.bodyDefaults {
            guard !protectedBodyKeys.contains(key) else { throw ProviderAdapterError.reservedBodyKey }
            try validateKey(key)
            try validateJSON(value, depth: 0, nodes: &nodes)
        }
        let encoded: Data
        do { encoded = try JSONEncoder().encode(profile) }
        catch { throw ProviderAdapterError.invalidJSONValue }
        guard encoded.count <= maximumBytes else { throw ProviderAdapterError.configurationTooLarge }
        let inference = try endpoint(destination, relativePath: profile.inferencePath)
        let models = try profile.modelsPath.map { try endpoint(destination, relativePath: $0) }
        return CompiledProviderAdapter(
            profileID: profile.profileID, revision: profile.revision,
            wireProtocol: profile.wireProtocol, inferenceURL: inference,
            modelsURL: models, authentication: profile.authentication,
            headers: headers, bodyDefaults: profile.bodyDefaults,
            allowsToolCalls: profile.allowsToolCalls
        )
    }

    private static func endpoint(_ destination: ProviderAdapterDestination, relativePath: String) throws -> URL {
        guard destination.origin.utf8.count <= 2048,
              destination.origin.unicodeScalars.allSatisfy({ $0.value >= 33 && $0.value <= 126 }),
              var c = URLComponents(string: destination.origin),
              let rawScheme = c.scheme, let rawHost = c.host,
              !rawHost.isEmpty, c.user == nil, c.password == nil,
              c.query == nil, c.fragment == nil,
              c.percentEncodedPath.isEmpty || c.percentEncodedPath == "/",
              !destination.origin.contains("%"), !destination.origin.contains("\\"),
              c.port.map({ (1...65535).contains($0) }) ?? true else {
            throw ProviderAdapterError.invalidEndpoint
        }
        let scheme = rawScheme.lowercased()
        let host = rawHost.lowercased()
        let isLoopback = ["localhost", "127.0.0.1", "::1", "[::1]"].contains(host)
        guard scheme == "https" || (scheme == "http" && destination.allowsLoopbackHTTP && isLoopback) else {
            throw ProviderAdapterError.invalidEndpoint
        }
        let base = try pathSegments(destination.basePath, isBase: true)
        let leaf = try pathSegments(relativePath, isBase: false)
        c.scheme = scheme
        c.path = "/" + (base + leaf).joined(separator: "/")
        guard let url = c.url, url.host?.lowercased() == host else { throw ProviderAdapterError.invalidEndpoint }
        return url
    }

    private static func pathSegments(_ path: String, isBase: Bool) throws -> [String] {
        guard path.utf8.count <= 2048 else { throw ProviderAdapterError.invalidEndpoint }
        if isBase && (path.isEmpty || path == "/") { return [] }
        guard isBase ? path.hasPrefix("/") : (!path.isEmpty && !path.hasPrefix("/")) else {
            throw ProviderAdapterError.invalidEndpoint
        }
        let value = isBase ? String(path.dropFirst()) : path
        let segments = value.split(separator: "/", omittingEmptySubsequences: false)
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._~-")
        guard !segments.isEmpty, segments.allSatisfy({ segment in
            !segment.isEmpty && segment != "." && segment != ".." &&
            segment.unicodeScalars.allSatisfy { allowed.contains($0) }
        }) else { throw ProviderAdapterError.invalidEndpoint }
        return segments.map(String.init)
    }

    static func normalizeHeaders(_ headers: [String: String]) throws -> [String: String] {
        let token = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789!#$%&'*+-.^_`|~")
        var result: [String: String] = [:]
        for (name, value) in headers {
            let key = name.lowercased()
            guard !protectedHeaders.contains(key), !key.hasPrefix("proxy-"),
                  !["credential", "token", "secret", "api-key", "apikey", "api_key", "password"].contains(where: { key.contains($0) }) else { throw ProviderAdapterError.reservedHeader }
            guard !name.isEmpty, name.utf8.count <= 128,
                  name.unicodeScalars.allSatisfy({ token.contains($0) }),
                  value.utf8.count <= 2048,
                  value.unicodeScalars.allSatisfy({ $0.value >= 32 && $0.value <= 126 }),
                  result[key] == nil else { throw ProviderAdapterError.invalidHeader }
            result[key] = value
        }
        return result
    }

    private static func validateKey(_ key: String) throws {
        guard !key.isEmpty, key.utf8.count <= 128,
              key.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) else {
            throw ProviderAdapterError.invalidJSONValue
        }
    }

    private static func validateJSON(_ value: AdapterJSONValue, depth: Int, nodes: inout Int) throws {
        nodes += 1
        guard depth <= 16, nodes <= 512 else { throw ProviderAdapterError.configurationTooLarge }
        switch value {
        case .number(let number):
            guard number.isFinite, abs(number) <= 9_007_199_254_740_991 else { throw ProviderAdapterError.invalidJSONValue }
        case .string(let text):
            guard text.utf8.count <= 8192 else { throw ProviderAdapterError.configurationTooLarge }
        case .array(let values):
            for child in values { try validateJSON(child, depth: depth + 1, nodes: &nodes) }
        case .object(let values):
            for (key, child) in values {
                try validateKey(key)
                try validateJSON(child, depth: depth + 1, nodes: &nodes)
            }
        case .null, .bool, .integer: break
        }
    }
}
