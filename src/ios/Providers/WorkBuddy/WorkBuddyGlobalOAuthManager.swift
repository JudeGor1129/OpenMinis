import Foundation
import Combine
import CoreFoundation
import Security

/// The official global WorkBuddy AI product configuration pins these values.
/// They are intentionally independent of the China WorkBuddy API and Keychain item.
enum WorkBuddyGlobalAPI {
    static let origin = "https://www.workbuddy.ai"
    static let host = "www.workbuddy.ai"
    static let platform = "workbuddy-ai"
    static let prefix = "/v2/plugin"

    // Compatibility profile from public workbuddy-manager issue #502's A/B.
    // This is not a detected desktop version. Only /v3/config uses this identity.
    static let catalogUserAgent = "WorkBuddy/5.11.3 WorkBuddy AI/5.11.3 CLI/2.63.2"

    enum Route {
        case begin
        case token(String)
        // product.json selects cli-external-link -> ExternalLinkAuthenticationProvider.
        // Its account poll is state-bound; /account belongs to account-scoped-external-link.
        case loginAccount(String)
        case accounts
        case refresh
        case cliConfig
        case models(String?)

        var path: String {
            switch self {
            case .begin: return prefix + "/auth/state"
            case .token: return prefix + "/auth/token"
            case .loginAccount: return prefix + "/login/account"
            case .accounts: return prefix + "/accounts"
            case .refresh: return prefix + "/auth/token/refresh"
            case .cliConfig: return "/v3/config"
            case .models(let enterprise):
                // Account catalog used by the international web model picker;
                // /config/models is a separate CLI enterprise config feed.
                return "/console/enterprises/\(enterprise ?? "personal")/models"
            }
        }

        var method: String {
            switch self {
            case .begin, .refresh: return "POST"
            default: return "GET"
            }
        }

        var query: [URLQueryItem] {
            switch self {
            case .begin: return [.init(name: "platform", value: platform)]
            case .token(let state), .loginAccount(let state): return [.init(name: "state", value: state)]
            default: return []
            }
        }

        var unauthenticated: Bool {
            switch self {
            case .begin, .token: return true
            default: return false
            }
        }

        var excludesAccountContext: Bool {
            switch self {
            case .begin, .token, .loginAccount: return true
            default: return false
            }
        }
    }

    // Fixed local stage codes only. Never include server bodies, state, UID or tokens.
    enum LoginStage: String {
        case begin = "WBAI-01", token = "WBAI-02", account = "WBAI-03"
    }

    static func parseLoginReply<T>(_ reply: Reply, stage: LoginStage,
                                   parse: ([String: Any]) throws -> T) throws -> T {
        do { return try parse(reply.payload()) }
        catch WorkBuddyGlobalError.invalidResponse {
            throw WorkBuddyGlobalError.invalidLoginResponse(stage)
        }
    }

    /// Use the public CLI's fallback when model capability metadata is absent.
    /// Our catalog does not retain caps.maxTokensField; preserve the CLI's five
    /// completion-token prefix exceptions rather than forcing every model to legacy.
    static func chatCompletionBody(_ body: [String: Any]) -> [String: Any] {
        guard let model = body["model"] as? String, !model.isEmpty else { return body }
        let completion = ["o1", "o3", "o4", "gpt-4.1", "gpt-5"].contains { model.hasPrefix($0) }
        let target = completion ? "max_completion_tokens" : "max_tokens"
        let source = completion ? "max_tokens" : "max_completion_tokens"
        guard let limit = body[source] else { return body }
        var result = body
        result.removeValue(forKey: source)
        if result[target] == nil { result[target] = limit }
        return result
    }

    static func chatCompletionBodyAddingInitialSystem(_ body: [String: Any]) -> [String: Any] {
        guard let messages = body["messages"] as? [[String: Any]],
              messages.first?["role"] as? String != "system" else { return body }
        var result = body
        // This is a neutral protocol fallback, not a copy or reconstruction of
        // any user/system prompt. Existing history is retained in its original order.
        result["messages"] = [["role": "system", "content": "You are an AI assistant."]] + messages
        return result
    }

    static func conversationHeaderValue(_ candidate: String?, fallback: String) -> String {
        guard let candidate, !candidate.isEmpty, candidate.utf8.count <= 128,
              candidate.utf8.allSatisfy({ $0 >= 0x21 && $0 <= 0x7E }) else { return fallback }
        return candidate
    }

    static let chatErrorBodyLimit = 8 * 1024

    static func chatBadRequest(_ data: Data) -> WorkBuddyGlobalError {
        var code: Int?
        if data.count <= chatErrorBodyLimit,
           let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
           let value = Reply(status: 400, json: json).code, (1...99_999).contains(value) {
            code = value
        }
        return .requestFailed(stage: .chatCompletion, status: 400, code: code)
    }

    // Consume only a complete small envelope; transport errors do not turn a
    // partial JSON prefix into a business code or erase the known HTTP 400.
    static func chatBadRequest<Bytes: AsyncSequence>(reading bytes: Bytes) async throws -> WorkBuddyGlobalError
    where Bytes.Element == UInt8 {
        try Task.checkCancellation()
        var data = Data()
        do {
            for try await byte in bytes {
                guard data.count < chatErrorBodyLimit else {
                    data.removeAll()
                    break
                }
                data.append(byte)
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled {
            throw error
        } catch {
            data.removeAll()
        }
        try Task.checkCancellation()
        return chatBadRequest(data)
    }

    // Only finite local stage/status/code values are retained; never an
    // underlying Error, URL, token, OAuth state, UID or server message/body.
    enum RequestStage: String, CaseIterable {
        case tokenRefresh = "token_refresh"
        case accountsSnapshot = "accounts_snapshot"
        case modelCatalog = "model_catalog"
        case chatCompletion = "chat_completion"
    }

    static func requestError(_ error: Error, stage: RequestStage) -> Error {
        guard let failure = error as? WorkBuddyGlobalError else { return error }
        switch failure {
        case .response(let status, let code):
            return WorkBuddyGlobalError.requestFailed(stage: stage, status: status, code: code)
        case .network:
            return WorkBuddyGlobalError.requestFailed(stage: stage, status: nil, code: nil)
        case .invalidResponse:
            return WorkBuddyGlobalError.requestInvalid(stage)
        default:
            // Cancellation, trust, binding and already-staged failures retain
            // their semantics instead of being relabelled as a catalog failure.
            return failure
        }
    }

    struct Reply {
        let status: Int
        let json: [String: Any]

        var code: Int? {
            guard let value = json["code"] as? NSNumber,
                  CFGetTypeID(value) != CFBooleanGetTypeID(), value.doubleValue.isFinite else { return nil }
            return Int(exactly: value.doubleValue)
        }

        func pending(_ expected: Int) -> Bool {
            code == expected && ((200..<300).contains(status) || (400..<500).contains(status) && status != 429)
        }

        func dataValue() throws -> Any {
            guard (200..<300).contains(status), json["code"] == nil || code == 0 else {
                throw WorkBuddyGlobalError.response(status: status, code: code)
            }
            return json["data"] ?? json
        }

        func payload() throws -> [String: Any] {
            guard let data = try dataValue() as? [String: Any] else {
                throw WorkBuddyGlobalError.invalidResponse
            }
            return data
        }
    }

    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest,
                        completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 30
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: configuration, delegate: NoRedirect(), delegateQueue: nil)
    }()

    static func makeRequest(_ route: Route, accessToken: String? = nil,
                            refreshToken: String? = nil, extraHeaders: [String: String] = [:]) throws -> URLRequest {
        if case .models(let enterprise) = route, let enterprise,
           identifier(enterprise) == nil || [".", "..", "personal"].contains(enterprise) {
            throw WorkBuddyGlobalError.untrustedEndpoint
        }
        switch route {
        case .token(let state), .loginAccount(let state):
            guard identifier(state) != nil else { throw WorkBuddyGlobalError.untrustedEndpoint }
        default: break
        }
        if route.excludesAccountContext {
            guard extraHeaders.keys.allSatisfy({ !["x-user-id", "x-enterprise-id"].contains($0.lowercased()) }) else {
                throw WorkBuddyGlobalError.invalidResponse
            }
        }
        var components = URLComponents(string: origin + route.path)
        if !route.query.isEmpty { components?.queryItems = route.query }
        guard let url = components?.url else { throw WorkBuddyGlobalError.untrustedEndpoint }
        var request = URLRequest(url: url)
        request.httpMethod = route.method
        request.httpShouldHandleCookies = false
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(host, forHTTPHeaderField: "X-Domain")
        if case .cliConfig = route {
            guard refreshToken == nil else { throw WorkBuddyGlobalError.invalidResponse }
            request.setValue(catalogUserAgent, forHTTPHeaderField: "User-Agent")
            request.setValue("SaaS", forHTTPHeaderField: "X-Product")
        }
        if route.method == "POST" {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = Data("{}".utf8)
        }
        if route.unauthenticated {
            request.setValue("true", forHTTPHeaderField: "X-No-Authorization")
        }
        if route.excludesAccountContext {
            request.setValue("true", forHTTPHeaderField: "X-No-User-Id")
            request.setValue("true", forHTTPHeaderField: "X-No-Enterprise-Id")
            request.setValue("true", forHTTPHeaderField: "X-No-Department-Info")
            request.setValue("true", forHTTPHeaderField: "X-No-Tenant-Id")
        }
        if let accessToken {
            guard let value = headerValue(accessToken) else { throw WorkBuddyGlobalError.invalidResponse }
            request.setValue("Bearer \(value)", forHTTPHeaderField: "Authorization")
        }
        if let refreshToken {
            guard let value = headerValue(refreshToken) else { throw WorkBuddyGlobalError.invalidResponse }
            request.setValue(value, forHTTPHeaderField: "X-Refresh-Token")
            request.setValue("plugin", forHTTPHeaderField: "X-Auth-Refresh-Source")
        }
        let allowedHeaders = Set(["x-user-id", "x-enterprise-id", "x-requested-with", "x-request-id"])
        for (name, value) in extraHeaders {
            guard allowedHeaders.contains(name.lowercased()), headerValue(value) != nil else {
                throw WorkBuddyGlobalError.invalidResponse
            }
            request.setValue(value, forHTTPHeaderField: name)
        }
        return request
    }

    static func reply(_ route: Route, accessToken: String? = nil,
                      refreshToken: String? = nil, extraHeaders: [String: String] = [:],
                      beforeSend: (() throws -> Void)? = nil) async throws -> Reply {
        let request = try makeRequest(route, accessToken: accessToken,
                                      refreshToken: refreshToken, extraHeaders: extraHeaders)
        let config = session.configuration
        let routedSession: URLSession? = NetworkSessionFactory.apply(config, tag: NetworkSessionFactory.ambientTag) == nil
            ? nil : URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
        defer { routedSession?.finishTasksAndInvalidate() }
        try Task.checkCancellation()
        try beforeSend?()
        do {
            let (body, response) = try await (routedSession ?? session).data(for: request)
            try Task.checkCancellation()
            guard let http = response as? HTTPURLResponse else { throw WorkBuddyGlobalError.invalidResponse }
            let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
            return Reply(status: http.statusCode, json: json)
        } catch is CancellationError { throw CancellationError() }
        catch let error as URLError where error.code == .cancelled { throw CancellationError() }
        catch let error as WorkBuddyGlobalError { throw error }
        catch { throw WorkBuddyGlobalError.network }
    }

    static func handoff(_ json: [String: Any]) throws -> (state: String, url: URL) {
        guard let state = identifier(json["state"]),
              let raw = json["authUrl"] as? String, raw.utf8.count <= 4096,
              let components = URLComponents(string: raw),
              components.scheme?.lowercased() == "https",
              components.host?.lowercased() == host,
              components.port == nil || components.port == 443,
              components.user == nil, components.password == nil, components.fragment == nil else {
            throw WorkBuddyGlobalError.untrustedEndpoint
        }
        let states = (components.queryItems ?? []).filter { $0.name == "state" }
        guard states.isEmpty || (states.count == 1 && states[0].value == state),
              let url = components.url else { throw WorkBuddyGlobalError.invalidResponse }
        return (state, url)
    }

    static func isChatURL(_ url: URL) -> Bool {
        guard let value = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return false }
        return value.scheme?.lowercased() == "https"
            && value.host?.lowercased() == host
            && (value.port == nil || value.port == 443)
            && value.user == nil && value.password == nil && value.fragment == nil
            && value.percentEncodedPath == "/v2/chat/completions" && value.query == nil
    }

    static func headerValue(_ value: Any?) -> String? {
        guard let text = value as? String, !text.isEmpty, text.utf8.count <= 16_384,
              text.utf8.allSatisfy({ $0 >= 33 && $0 <= 126 }) else { return nil }
        return text
    }

    static func identifier(_ value: Any?, limit: Int = 256) -> String? {
        guard let text = value as? String, !text.isEmpty, text.utf8.count <= limit,
              text.range(of: "\\A[A-Za-z0-9._~-]+\\z", options: .regularExpression) != nil else { return nil }
        return text
    }
}

/// Request identifiers scoped to one chat VM. The agent loop calls
/// `beginUserTurn()` only for a fresh user turn; provider rebuilds and tool
/// continuations share its request ID, while each outbound model call gets a
/// distinct message ID. A live persisted session ID always supersedes the
/// stable per-context fallback conversation ID (including draft promotion).
final class WorkBuddyGlobalChatRequestContext: @unchecked Sendable {
    private let lock = NSLock()
    private let fallbackConversationID = UUID().uuidString
    private let preservesRequestIDAcrossCalls: Bool
    private var activeRequestID: String?

    init(preservesRequestIDAcrossCalls: Bool = true) {
        self.preservesRequestIDAcrossCalls = preservesRequestIDAcrossCalls
    }

    func beginUserTurn() {
        lock.lock()
        activeRequestID = UUID().uuidString
        lock.unlock()
    }

    /// Snapshot turn/message identity before refresh can suspend. Resolve the
    /// conversation afterward so draft promotion during refresh is still observed.
    func authorizedHeaders(
        resolveConversationID: @Sendable () -> String?,
        accountHeaders: @Sendable () async throws -> [String: String]
    ) async throws -> [String: String] {
        let identifiers = headers(conversationID: nil)
        var result = try await accountHeaders()
        try Task.checkCancellation()
        result.merge(identifiers) { _, identity in identity }
        result["X-Conversation-ID"] = WorkBuddyGlobalAPI.conversationHeaderValue(
            resolveConversationID(), fallback: fallbackConversationID)
        return result
    }

    func headers(conversationID: String?) -> [String: String] {
        lock.lock()
        let requestID: String
        if preservesRequestIDAcrossCalls {
            if activeRequestID == nil { activeRequestID = UUID().uuidString }
            requestID = activeRequestID!
        } else {
            // Standalone providers without an agent turn carrier get a fresh ID
            // for each independent call; only the fallback conversation stays stable.
            requestID = UUID().uuidString
        }
        lock.unlock()
        return [
            "X-Conversation-ID": WorkBuddyGlobalAPI.conversationHeaderValue(
                conversationID, fallback: fallbackConversationID),
            "X-Conversation-Request-ID": requestID,
            "X-Conversation-Message-ID": UUID().uuidString,
        ]
    }
}

struct WorkBuddyGlobalGrant: Codable, Equatable, Sendable {
    let accessToken: String
    let refreshToken: String?
    let expiresAt: Date?
    let refreshExpiresAt: Date?

    static func parse(_ json: [String: Any], previous: Self? = nil, now: Date = Date()) throws -> Self {
        guard let access = WorkBuddyGlobalAPI.headerValue(json["accessToken"]) else {
            throw WorkBuddyGlobalError.invalidResponse
        }
        func expiry(_ absolute: String, _ relative: String) throws -> Date? {
            if let value = json[absolute], !(value is NSNull) {
                guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                      number.doubleValue.isFinite,
                      number.doubleValue >= 1_000_000_000_000,
                      number.doubleValue < 100_000_000_000_000 else {
                    throw WorkBuddyGlobalError.invalidResponse
                }
                return Date(timeIntervalSince1970: number.doubleValue / 1_000)
            }
            if let value = json[relative], !(value is NSNull) {
                guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                      number.doubleValue.isFinite, number.doubleValue > 0, number.doubleValue <= 315_576_000 else {
                    throw WorkBuddyGlobalError.invalidResponse
                }
                return now.addingTimeInterval(number.doubleValue)
            }
            return nil
        }
        let refresh: String?
        if let value = json["refreshToken"], !(value is NSNull) {
            guard let parsed = WorkBuddyGlobalAPI.headerValue(value) else { throw WorkBuddyGlobalError.invalidResponse }
            refresh = parsed
        } else {
            refresh = previous?.refreshToken
        }
        let expires = try expiry("expiresAt", "expiresIn")
        let refreshExpires = try expiry("refreshExpiresAt", "refreshExpiresIn")
        guard expires.map({ $0 > now }) ?? true else { throw WorkBuddyGlobalError.signInRequired }
        return .init(accessToken: access, refreshToken: refresh, expiresAt: expires,
                     refreshExpiresAt: refreshExpires ?? (refresh == previous?.refreshToken ? previous?.refreshExpiresAt : nil))
    }
}

struct WorkBuddyGlobalAccount: Codable, Equatable, Sendable {
    let uid: String
    let nickname: String?
    let type: String
    let enterpriseID: String?

    var identityKey: String { uid + "|" + (enterpriseID ?? "") + "|" + type }

    static func parse(_ json: [String: Any]) throws -> Self {
        guard let uid = WorkBuddyGlobalAPI.identifier(json["uid"]),
              let type = (json["type"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              ["personal", "exclusive", "ultimate"].contains(type) else {
            throw WorkBuddyGlobalError.invalidResponse
        }
        if json["pluginEnabled"] as? Bool == false { throw WorkBuddyGlobalError.pluginDisabled }
        let enterpriseID: String?
        if let value = json["enterpriseId"], !(value is NSNull), let raw = value as? String, !raw.isEmpty {
            guard let checked = WorkBuddyGlobalAPI.identifier(raw) else { throw WorkBuddyGlobalError.invalidResponse }
            enterpriseID = checked
        } else {
            enterpriseID = nil
        }
        guard type == "personal" ? enterpriseID == nil : enterpriseID != nil else {
            throw WorkBuddyGlobalError.invalidResponse
        }
        let nickname = (json["nickname"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return .init(uid: uid, nickname: nickname.flatMap { $0.isEmpty ? nil : String($0.prefix(80)) },
                     type: type, enterpriseID: enterpriseID)
    }
}

struct WorkBuddyGlobalTokenStorage: Codable, Equatable, Sendable {
    let sessionID: UUID
    let grant: WorkBuddyGlobalGrant
    let account: WorkBuddyGlobalAccount
    var requiresSignIn = false
}

enum WorkBuddyGlobalSessionStore {
    private static func query(_ id: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "com.openminis.app.provider.\(id)",
         kSecAttrAccount as String: "workbuddy-global-session",
         kSecAttrSynchronizable as String: false]
    }

    static func load(_ id: String) -> WorkBuddyGlobalTokenStorage? {
        var request = query(id)
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(request as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data,
              let value = try? JSONDecoder().decode(WorkBuddyGlobalTokenStorage.self, from: data),
              WorkBuddyGlobalAPI.headerValue(value.grant.accessToken) != nil,
              WorkBuddyGlobalAPI.identifier(value.account.uid) != nil else { return nil }
        return value
    }

    static func save(_ value: WorkBuddyGlobalTokenStorage, for id: String) -> Bool {
        guard let data = try? JSONEncoder().encode(value) else { return false }
        let search = query(id)
        let attributes: [String: Any] = [kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
        let updated = SecItemUpdate(search as CFDictionary, attributes as CFDictionary)
        guard updated == errSecSuccess || updated == errSecItemNotFound else { return false }
        if updated == errSecItemNotFound {
            let item = search.merging(attributes) { _, new in new }
            guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess else { return false }
        }
        ProviderKeychainHelper.notifyAuthChanged(instanceId: id)
        return true
    }

    static func delete(_ id: String) {
        SecItemDelete(query(id) as CFDictionary)
        ProviderKeychainHelper.notifyAuthChanged(instanceId: id)
    }
}

enum WorkBuddyGlobalError: LocalizedError {
    case untrustedEndpoint, invalidResponse, signInRequired, timedOut, pluginDisabled, accountChanged, storage, network
    case response(status: Int, code: Int?)
    case requestFailed(stage: WorkBuddyGlobalAPI.RequestStage, status: Int?, code: Int?)
    case requestInvalid(WorkBuddyGlobalAPI.RequestStage)
    case invalidLoginResponse(WorkBuddyGlobalAPI.LoginStage)

    var errorDescription: String? {
        switch self {
        case .requestInvalid(let stage):
            return String(format: AppLocalized("WorkBuddy AI returned an invalid response at %@."), stage.rawValue)
        case .requestFailed(let stage, let status, let code):
            if let status {
                if let code {
                    return String(format: AppLocalized("WorkBuddy AI request failed at %@ (HTTP %ld, code %ld)."),
                                  stage.rawValue, status, code)
                }
                return String(format: AppLocalized("WorkBuddy AI request failed at %@ (HTTP %ld)."),
                              stage.rawValue, status)
            }
            return String(format: AppLocalized("Could not connect to WorkBuddy AI at %@. Check your connection and try again."),
                          stage.rawValue)
        case .invalidLoginResponse(let stage):
            return String(format: AppLocalized("WorkBuddy AI returned an invalid sign-in response (%@)."), stage.rawValue)
        case .untrustedEndpoint: return AppLocalized("WorkBuddy AI returned an untrusted endpoint.")
        case .invalidResponse: return AppLocalized("WorkBuddy AI returned an invalid response.")
        case .signInRequired: return AppLocalized("WorkBuddy AI authorization expired. Sign in again.")
        case .timedOut: return AppLocalized("WorkBuddy AI sign-in timed out. Try again.")
        case .pluginDisabled: return AppLocalized("WorkBuddy AI plugin access is disabled for this account.")
        case .accountChanged: return AppLocalized("WorkBuddy AI account changed during the request.")
        case .storage: return AppLocalized("WorkBuddy AI credentials could not be saved to the Keychain.")
        case .network: return AppLocalized("Could not connect to WorkBuddy AI. Check your connection and try again.")
        case .response(let status, let code):
            if let code {
                return String(format: AppLocalized("WorkBuddy AI request failed (HTTP %ld, code %ld)."),
                              status, code)
            }
            return String(format: AppLocalized("WorkBuddy AI request failed (HTTP %ld)."), status)
        }
    }
}

@MainActor
final class WorkBuddyGlobalOAuthManager: ObservableObject {
    static let shared = WorkBuddyGlobalOAuthManager()
    private init() {}

    struct Binding: Sendable, Equatable {
        let instanceID: String
        let sessionID: UUID
        let revision: UInt
        let accountKey: String
    }
    private struct Refresh {
        let id: UUID
        let task: Task<WorkBuddyGlobalTokenStorage, Error>
    }
    private var revisions: [String: UInt] = [:]
    private var logins: [String: UInt] = [:]
    private var refreshes: [String: Refresh] = [:]

    private func stored(_ id: String) -> WorkBuddyGlobalTokenStorage? { WorkBuddyGlobalSessionStore.load(id) }
    func sessionRevision(instanceId: String) -> UInt { revisions[instanceId] ?? 0 }
    func isAuthenticated(instanceId: String) -> Bool { stored(instanceId) != nil }
    func needsReauthentication(instanceId: String) -> Bool { stored(instanceId)?.requiresSignIn == true }
    func accountLabel(instanceId: String) -> String? {
        stored(instanceId).map { $0.account.nickname ?? AppLocalized("Authenticated") }
    }
    func account(instanceId: String) -> WorkBuddyGlobalAccount? { stored(instanceId)?.account }
    func binding(instanceId: String) -> Binding? {
        guard logins[instanceId] == nil, let value = stored(instanceId), !value.requiresSignIn else { return nil }
        return .init(instanceID: instanceId, sessionID: value.sessionID,
                     revision: sessionRevision(instanceId: instanceId), accountKey: value.account.identityKey)
    }
    func isCurrent(_ binding: Binding) -> Bool { self.binding(instanceId: binding.instanceID) == binding }

    private func advance(_ id: String) -> UInt {
        revisions[id, default: 0] &+= 1
        refreshes.removeValue(forKey: id)?.task.cancel()
        return sessionRevision(instanceId: id)
    }

    func cancelLogin(instanceId: String) {
        guard logins.removeValue(forKey: instanceId) != nil else { return }
        _ = advance(instanceId)
        objectWillChange.send()
    }

    func logout(instanceId: String) {
        logins.removeValue(forKey: instanceId)
        _ = advance(instanceId)
        WorkBuddyGlobalSessionStore.delete(instanceId)
        objectWillChange.send()
    }

    func login(instanceId: String, present: (URL) -> Void) async throws {
        guard logins[instanceId] == nil else { throw CancellationError() }
        let previous = stored(instanceId)
        let revision = advance(instanceId)
        logins[instanceId] = revision
        objectWillChange.send()
        defer {
            if logins[instanceId] == revision {
                logins.removeValue(forKey: instanceId)
                objectWillChange.send()
            }
        }
        let deadline = ProcessInfo.processInfo.systemUptime + 300
        func requireCurrent() throws {
            try Task.checkCancellation()
            guard logins[instanceId] == revision else { throw CancellationError() }
            guard ProcessInfo.processInfo.systemUptime < deadline else { throw WorkBuddyGlobalError.timedOut }
        }
        let beginReply = try await WorkBuddyGlobalAPI.reply(.begin)
        try requireCurrent()
        let handoff = try WorkBuddyGlobalAPI.parseLoginReply(beginReply, stage: .begin,
                                                            parse: WorkBuddyGlobalAPI.handoff)
        present(handoff.url)
        let grant = try await poll(.token(handoff.state), pending: 11217, accessToken: nil,
                                   stage: .token, requireCurrent: requireCurrent) { try WorkBuddyGlobalGrant.parse($0) }
        let account = try await poll(.loginAccount(handoff.state), pending: 12151, accessToken: grant.accessToken,
                                     stage: .account, requireCurrent: requireCurrent) { try WorkBuddyGlobalAccount.parse($0) }
        try requireCurrent()
        guard stored(instanceId) == previous else { throw WorkBuddyGlobalError.accountChanged }
        let value = WorkBuddyGlobalTokenStorage(sessionID: UUID(), grant: grant, account: account)
        guard WorkBuddyGlobalSessionStore.save(value, for: instanceId), stored(instanceId) == value else {
            throw WorkBuddyGlobalError.storage
        }
        objectWillChange.send()
    }

    private func poll<T>(_ route: WorkBuddyGlobalAPI.Route, pending: Int, accessToken: String?,
                         stage: WorkBuddyGlobalAPI.LoginStage, requireCurrent: () throws -> Void,
                         parse: ([String: Any]) throws -> T) async throws -> T {
        while true {
            try requireCurrent()
            try await Task.sleep(nanoseconds: 1_500_000_000)
            try requireCurrent()
            let response = try await WorkBuddyGlobalAPI.reply(route, accessToken: accessToken)
            try requireCurrent()
            if response.pending(pending) { continue }
            return try WorkBuddyGlobalAPI.parseLoginReply(response, stage: stage, parse: parse)
        }
    }

    func authorizedHeaders(for binding: Binding) async throws -> [String: String] {
        try await NetworkSessionFactory.withProvider(binding.instanceID) {
            try await authorizedHeadersRouted(for: binding)
        }
    }

    func authorizedHeadersRouted(for binding: Binding) async throws -> [String: String] {
        try Task.checkCancellation()
        guard isCurrent(binding), let current = stored(binding.instanceID) else { throw WorkBuddyGlobalError.signInRequired }
        let expiring = current.grant.expiresAt.map { $0.timeIntervalSinceNow < 120 } ?? false
        let value: WorkBuddyGlobalTokenStorage
        if expiring {
            value = try await refreshSingleFlight(binding, previous: current)
        } else {
            value = current
        }
        try Task.checkCancellation()
        guard isCurrent(binding), let latest = stored(binding.instanceID), latest.sessionID == value.sessionID,
              latest.account.identityKey == binding.accountKey else { throw WorkBuddyGlobalError.accountChanged }
        guard latest.grant.expiresAt.map({ $0 > Date() }) ?? true else {
            markForSignIn(latest, binding: binding)
            throw WorkBuddyGlobalError.signInRequired
        }
        var headers = ["Authorization": "Bearer \(latest.grant.accessToken)", "X-Domain": WorkBuddyGlobalAPI.host]
        guard let uid = Self.encodedHeader(latest.account.uid) else { throw WorkBuddyGlobalError.invalidResponse }
        headers["X-User-Id"] = uid
        if let enterprise = latest.account.enterpriseID { headers["X-Enterprise-Id"] = enterprise }
        return headers
    }

    func authorizedAccessToken(for binding: Binding) async throws -> String {
        let headers = try await authorizedHeaders(for: binding)
        guard let value = headers["Authorization"], value.hasPrefix("Bearer ") else {
            throw WorkBuddyGlobalError.invalidResponse
        }
        return String(value.dropFirst("Bearer ".count))
    }

    func chatHeaders(for binding: Binding) async throws -> [String: String] {
        func requireEnabled() throws {
            guard let instance = ProviderConfigStore.shared.instance(for: binding.instanceID),
                  instance.providerType == .workBuddyGlobal, instance.isEnabled,
                  instance.credentialType == .oauth,
                  instance.customBaseURL == nil else { throw CancellationError() }
        }
        try requireEnabled()
        let headers = try await authorizedHeaders(for: binding)
        try requireEnabled()
        return headers
    }

    private static func encodedHeader(_ raw: String) -> String? {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        return raw.addingPercentEncoding(withAllowedCharacters: allowed)
    }

    private func refreshSingleFlight(_ binding: Binding, previous: WorkBuddyGlobalTokenStorage) async throws -> WorkBuddyGlobalTokenStorage {
        let id = binding.instanceID
        if let flight = refreshes[id] { return try await flight.task.value }
        let flightID = UUID()
        let task = Task { try await self.refresh(binding, previous: previous) }
        refreshes[id] = .init(id: flightID, task: task)
        defer { if refreshes[id]?.id == flightID { refreshes[id] = nil } }
        return try await task.value
    }

    private func refresh(_ binding: Binding, previous: WorkBuddyGlobalTokenStorage) async throws -> WorkBuddyGlobalTokenStorage {
        guard isCurrent(binding) else { throw WorkBuddyGlobalError.signInRequired }
        guard let refresh = WorkBuddyGlobalAPI.headerValue(previous.grant.refreshToken),
              previous.grant.refreshExpiresAt.map({ $0 > Date() }) ?? true else {
            markForSignIn(previous, binding: binding)
            throw WorkBuddyGlobalError.signInRequired
        }
        var stage = WorkBuddyGlobalAPI.RequestStage.tokenRefresh
        do {
            let response = try await WorkBuddyGlobalAPI.reply(.refresh, refreshToken: refresh)
            try Task.checkCancellation()
            guard isCurrent(binding), let latest = stored(binding.instanceID) else { throw WorkBuddyGlobalError.accountChanged }
            if latest != previous { return latest }
            let grant = try WorkBuddyGlobalGrant.parse(response.payload(), previous: previous.grant)
            stage = .accountsSnapshot
            let accountsReply = try await WorkBuddyGlobalAPI.reply(.accounts, accessToken: grant.accessToken)
            try Task.checkCancellation()
            guard isCurrent(binding), stored(binding.instanceID) == previous else { throw WorkBuddyGlobalError.accountChanged }
            guard let accounts = try accountsReply.payload()["accounts"] as? [[String: Any]] else { throw WorkBuddyGlobalError.invalidResponse }
            let matches = accounts.compactMap { try? WorkBuddyGlobalAccount.parse($0) }
                .filter { $0.identityKey == previous.account.identityKey }
            guard matches.count == 1, let account = matches.first else { throw WorkBuddyGlobalError.accountChanged }
            let rotated = WorkBuddyGlobalTokenStorage(sessionID: previous.sessionID, grant: grant, account: account)
            guard WorkBuddyGlobalSessionStore.save(rotated, for: binding.instanceID),
                  stored(binding.instanceID) == rotated else { throw WorkBuddyGlobalError.storage }
            objectWillChange.send()
            return rotated
        } catch is CancellationError { throw CancellationError() }
        catch let error as WorkBuddyGlobalError {
            if case .response(let status, _) = error, status == 401 || status == 403 {
                markForSignIn(previous, binding: binding)
            }
            throw WorkBuddyGlobalAPI.requestError(error, stage: stage)
        } catch {
            throw WorkBuddyGlobalAPI.requestError(WorkBuddyGlobalError.network, stage: stage)
        }
    }

    private func markForSignIn(_ current: WorkBuddyGlobalTokenStorage, binding: Binding) {
        guard isCurrent(binding), stored(binding.instanceID) == current else { return }
        var marked = current
        marked.requiresSignIn = true
        if WorkBuddyGlobalSessionStore.save(marked, for: binding.instanceID) { objectWillChange.send() }
    }
}
