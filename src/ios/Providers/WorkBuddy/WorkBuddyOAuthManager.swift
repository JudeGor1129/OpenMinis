import Foundation
import Combine
import CoreFoundation
import Security

/// The vendor's account-scoped browser flow. Secrets are persisted as a single
/// per-instance Keychain value, never in the provider config or the browser UI.
struct WorkBuddyTokenStorage: Codable, Equatable, Sendable {
    let sessionID: UUID
    let grant: WorkBuddyGrant
    let account: WorkBuddyAccount
    /// A rotated grant is stored before its account check. A network failure
    /// retries the read-only confirmation, never consumes the old refresh again.
    var pendingGrant: WorkBuddyGrant? = nil
    var requiresSignIn = false
}

struct WorkBuddyGrant: Codable, Equatable, Sendable {
    let access: String
    let refresh: String?
    let expires: Date?
    let refreshExpires: Date?
    let domain: String

    static func parse(_ json: [String: Any], previous: Self? = nil, now: Date = Date()) throws -> Self {
        guard let access = WorkBuddyAPI.headerValue(json["accessToken"]) else { throw WorkBuddyError.invalidResponse }
        let domain: String
        if let value = json["domain"] {
            guard let parsed = WorkBuddyAPI.trustedDomain(value) else { throw WorkBuddyError.untrustedEndpoint }
            domain = parsed
        } else {
            domain = previous?.domain ?? WorkBuddyAPI.host
        }
        let refresh: String?
        if let value = json["refreshToken"], !(value is NSNull) {
            guard let valid = WorkBuddyAPI.headerValue(value) else { throw WorkBuddyError.invalidResponse }
            refresh = valid
        } else {
            refresh = previous?.refresh
        }
        // Absolute timestamps from the official client are UNIX milliseconds;
        // the separate *In fields are durations in seconds, not dates.
        func expiry(_ absolute: String, _ relative: String) throws -> Date? {
            if let value = json[absolute], !(value is NSNull) {
                guard let ms = WorkBuddyAPI.number(value), ms >= 1_000_000_000_000, ms < 100_000_000_000_000 else {
                    throw WorkBuddyError.invalidResponse
                }
                return Date(timeIntervalSince1970: ms / 1_000)
            }
            if let value = json[relative], !(value is NSNull) {
                guard let seconds = WorkBuddyAPI.number(value), seconds > 0, seconds <= 315_576_000 else {
                    throw WorkBuddyError.invalidResponse
                }
                return now.addingTimeInterval(seconds)
            }
            return nil
        }
        let expires = try expiry("expiresAt", "expiresIn")
        let refreshExpires = try expiry("refreshExpiresAt", "refreshExpiresIn")
        guard expires.map({ $0 > now }) ?? true else { throw WorkBuddyError.signInRequired }
        return .init(access: access, refresh: refresh, expires: expires,
                     refreshExpires: refreshExpires ?? (refresh == previous?.refresh ? previous?.refreshExpires : nil),
                     domain: domain)
    }
}

struct WorkBuddyAccount: Codable, Equatable, Sendable {
    let uid: String
    let nickname: String?

    static func parse(_ json: [String: Any]) throws -> Self {
        guard let kind = (json["type"] as? String)?.lowercased(), let uid = WorkBuddyAPI.identifier(json["uid"]) else {
            throw WorkBuddyError.invalidResponse
        }
        // The credits/check-in surface is personal-account-only in the official
        // web client. Do not reinterpret a team or tenant as a personal account.
        let enterprise = json["enterpriseId"]
        guard kind == "personal", json["pluginEnabled"] as? Bool != false,
              enterprise == nil || enterprise is NSNull || (enterprise as? String) == "" else {
            throw WorkBuddyError.unsupportedAccount
        }
        let nickname = (json["nickname"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return .init(uid: uid, nickname: nickname.flatMap { $0.isEmpty ? nil : String($0.prefix(80)) })
    }

    static func confirm(_ uid: String, with json: [String: Any]) throws -> Self {
        guard let accounts = json["accounts"] as? [[String: Any]] else { throw WorkBuddyError.invalidResponse }
        let matching = accounts.compactMap { try? parse($0) }.filter { $0.uid == uid }
        guard matching.count == 1, let account = matching.first else { throw WorkBuddyError.accountChanged }
        return account
    }
}

/// A separate, device-only Keychain item: do not copy a rotating session into
/// provider exports, iCloud, backups, or the general token-paste mechanism.
enum WorkBuddySessionStore {
    private static func query(_ id: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "com.openminis.app.provider.\(id)",
         kSecAttrAccount as String: "workbuddy-session", kSecAttrSynchronizable as String: false]
    }

    static func load(_ id: String) -> WorkBuddyTokenStorage? {
        var request = query(id)
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(request as CFDictionary, &result) == errSecSuccess, let data = result as? Data,
              let value = try? JSONDecoder().decode(WorkBuddyTokenStorage.self, from: data),
              WorkBuddyAPI.headerValue(value.grant.access) != nil,
              WorkBuddyAPI.trustedDomain(value.grant.domain) != nil,
              WorkBuddyAPI.identifier(value.account.uid) != nil else { return nil }
        return value
    }

    static func save(_ value: WorkBuddyTokenStorage, for id: String) -> Bool {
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

enum WorkBuddyError: LocalizedError {
    case untrustedEndpoint, invalidResponse, signInRequired, timedOut, unsupportedAccount, accountChanged, storage
    case rejected(Int)
    case http(Int)
    case network

    var errorDescription: String? {
        switch self {
        case .untrustedEndpoint: return AppLocalized("WorkBuddy endpoint is not trusted.")
        case .invalidResponse: return AppLocalized("WorkBuddy returned an invalid response.")
        case .signInRequired: return AppLocalized("WorkBuddy authorization expired. Sign in again.")
        case .timedOut: return AppLocalized("WorkBuddy authorization timed out. Try again.")
        case .unsupportedAccount: return AppLocalized("Use a personal WorkBuddy account. Team and enterprise accounts are not supported.")
        case .accountChanged: return AppLocalized("WorkBuddy account changed while the request was running.")
        case .storage: return AppLocalized("WorkBuddy credentials could not be saved to the Keychain.")
        case .rejected(let code): return String(format: AppLocalized("WorkBuddy rejected the request (code %ld)."), code)
        case .http(let status): return String(format: AppLocalized("WorkBuddy request failed (HTTP %ld)."), status)
        case .network: return AppLocalized("Could not connect to WorkBuddy. Check your connection and try again.")
        }
    }
}

/// This origin is the vendor's China production API. Never construct a request
/// origin from a user setting, a response domain, or a Location header.
enum WorkBuddyAPI {
    static let host = "www.workbuddy.cn"
    static let origin = "https://" + host
    private static let coreDomains: Set<String> = [host, "copilot.tencent.com", "wb.tencentbuddy.com"]
    private static let browserHosts = coreDomains.union([
        "workbuddy.cn", "www.codebuddy.cn", "tencent.sso.copilot.tencent.com", "tencent.sso.codebuddy.cn"
    ])

    enum Route: Sendable {
        case begin, token(String), loginAccount(String), refresh, accounts, models, credits, checkInStatus, checkInActivityStatus, claim

        var path: String {
            switch self {
            case .begin: return "/v2/plugin/auth/state"
            case .token: return "/v2/plugin/auth/token"
            case .loginAccount: return "/v2/plugin/login/account"
            case .refresh: return "/v2/plugin/auth/token/refresh"
            case .accounts: return "/v2/plugin/accounts"
            case .models: return "/console/enterprises/personal/models"
            case .credits: return "/billing/meter/get-user-resource-summary"
            // Keep login/models on their verified routes; the CN plugin billing APIs use /v2.
            case .checkInStatus: return "/v2/billing/meter/checkin-status"
            case .checkInActivityStatus: return "/v2/billing/meter/checkin-activity-status"
            case .claim: return "/v2/billing/meter/daily-checkin"
            }
        }
        var isPost: Bool {
            switch self {
            case .begin, .refresh, .credits, .checkInStatus, .checkInActivityStatus, .claim: return true
            default: return false
            }
        }
        var query: [URLQueryItem]? {
            switch self {
            // CodeBuddy's shipped CLI manifest uses this external-link flow and
            // /plugin prefix. We do not impersonate the desktop UA or its device token.
            case .begin: return [.init(name: "platform", value: "CLI")]
            case .token(let state), .loginAccount(let state): return [.init(name: "state", value: state)]
            default: return nil
            }
        }
    }

    struct Reply {
        let http: Int
        let json: [String: Any]
        let bodyIsEmpty: Bool
        let bodyIsJSONObject: Bool

        init(http: Int, json: [String: Any], bodyIsEmpty: Bool = false, bodyIsJSONObject: Bool = true) {
            self.http = http
            self.json = json
            self.bodyIsEmpty = bodyIsEmpty
            self.bodyIsJSONObject = bodyIsJSONObject
        }

        var code: Int? { WorkBuddyAPI.code(in: json) }
        var isUnsupportedRoute: Bool {
            guard (404...405).contains(http), json["data"] == nil else { return false }
            if bodyIsEmpty { return json.isEmpty }
            return bodyIsJSONObject && json["code"] != nil && code == 0
        }
        static func decodeReply(http: Int, body: Data) throws -> Reply {
            let decoded = try? JSONSerialization.jsonObject(with: body)
            let json = decoded as? [String: Any] ?? [:]
            let bodyIsJSONObject = decoded is [String: Any]
            let bodyIsEmpty = body.isEmpty
            if (200..<300).contains(http), (bodyIsEmpty || !bodyIsJSONObject || json.isEmpty) {
                throw WorkBuddyError.invalidResponse
            }
            return Reply(http: http, json: json, bodyIsEmpty: bodyIsEmpty,
                         bodyIsJSONObject: bodyIsJSONObject)
        }
        func success() throws -> [String: Any] {
            guard (200..<300).contains(http) else { throw WorkBuddyError.http(http) }
            if let code, code != 0 { throw WorkBuddyError.rejected(code) }
            guard json["code"] == nil || code != nil else { throw WorkBuddyError.invalidResponse }
            return json
        }
        func payload() throws -> [String: Any] {
            guard let data = try success()["data"] as? [String: Any] else { throw WorkBuddyError.invalidResponse }
            return data
        }
        func isPending(_ expected: Int) -> Bool {
            code == expected && ((200..<300).contains(http) || (400..<500).contains(http) && http != 429)
        }
    }

    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                        completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    static func makeSession(timeout: TimeInterval, tag: String? = nil) -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = max(timeout, 30)
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        if let tag {
            return NetworkSessionFactory.makeSession(tag: tag, config: config, delegate: NoRedirect(), delegateQueue: nil)
        }
        return URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
    }
    private static let metadataSession = makeSession(timeout: 15)

    static func makeRequest(_ route: Route, headers: [String: String] = [:]) throws -> URLRequest {
        var url = URLComponents()
        url.scheme = "https"
        url.host = host
        url.path = route.path
        url.queryItems = route.query
        guard let target = url.url else { throw WorkBuddyError.untrustedEndpoint }
        var request = URLRequest(url: target)
        request.httpMethod = route.isPost ? "POST" : "GET"
        request.httpShouldHandleCookies = false
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Minis-WorkBuddy/1", forHTTPHeaderField: "User-Agent")
        if route.isPost {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = Data("{}".utf8)
        }
        for (name, value) in headers {
            guard headerValue(value, allowSpaces: true) != nil else { throw WorkBuddyError.invalidResponse }
            request.setValue(value, forHTTPHeaderField: name)
        }
        return request
    }

    /// Main-actor so the caller's final write-permission check can run here,
    /// immediately before scheduling a claim (no separate async auth lookup).
    @MainActor
    static func reply(_ route: Route, headers: [String: String] = [:],
                      beforeSend: (() throws -> Void)? = nil) async throws -> Reply {
        let request = try makeRequest(route, headers: headers)
        let config = metadataSession.configuration
        let routedSession: URLSession? = NetworkSessionFactory.apply(config, tag: NetworkSessionFactory.ambientTag) == nil
            ? nil : URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
        defer { routedSession?.finishTasksAndInvalidate() }
        try Task.checkCancellation()
        try beforeSend?()
        do {
            let (data, response) = try await (routedSession ?? metadataSession).data(for: request)
            try Task.checkCancellation()
            guard let http = response as? HTTPURLResponse else { throw WorkBuddyError.invalidResponse }
            return try WorkBuddyAPI.Reply.decodeReply(http: http.statusCode, body: data)
        } catch is CancellationError { throw CancellationError() }
        catch let error as URLError where error.code == .cancelled { throw CancellationError() }
        catch let error as WorkBuddyError { throw error }
        catch { throw WorkBuddyError.network }
    }

    static func authorization(from json: [String: Any]) throws -> (state: String, url: URL) {
        guard let state = identifier(json["state"], limit: 512),
              let raw = json["authUrl"] as? String, raw.count <= 4096,
              let parts = URLComponents(string: raw), let url = parts.url,
              isHTTPS(parts), let host = parts.host?.lowercased(), browserHosts.contains(host) else {
            throw WorkBuddyError.untrustedEndpoint
        }
        // If the browser handoff carries a state, it must be the same one
        // returned for this poll. Never consume a browser callback or its cookies.
        let browserStates = (parts.queryItems ?? []).filter { $0.name == "state" }
        guard browserStates.isEmpty || (browserStates.count == 1 && browserStates[0].value == state) else {
            throw WorkBuddyError.invalidResponse
        }
        return (state, url)
    }

    static func isChatURL(_ url: URL) -> Bool {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return false }
        return isHTTPS(parts) && parts.host?.lowercased() == host
            && parts.percentEncodedPath == "/v2/chat/completions" && parts.query == nil
    }

    private static func isHTTPS(_ parts: URLComponents) -> Bool {
        parts.scheme?.lowercased() == "https" && (parts.port == nil || parts.port == 443)
            && parts.user == nil && parts.password == nil && parts.fragment == nil
    }

    static func trustedDomain(_ value: Any?) -> String? {
        guard let raw = value as? String else { return nil }
        let input = raw.contains("://") ? raw : "https://" + raw
        guard let parts = URLComponents(string: input), isHTTPS(parts), parts.query == nil,
              parts.path.isEmpty || parts.path == "/", let name = parts.host?.lowercased(), coreDomains.contains(name) else {
            return nil
        }
        return name
    }

    static func headerValue(_ value: Any?, allowSpaces: Bool = false) -> String? {
        guard let text = value as? String, !text.isEmpty, text.utf8.count <= 16_384,
              text.utf8.allSatisfy({ $0 >= (allowSpaces ? 32 : 33) && $0 <= 126 }) else { return nil }
        return text
    }

    static func identifier(_ value: Any?, limit: Int = 256) -> String? {
        guard let text = value as? String, !text.isEmpty, text.utf8.count <= limit,
              text.range(of: "\\A[A-Za-z0-9._~-]+\\z", options: .regularExpression) != nil else { return nil }
        return text
    }

    static func number(_ value: Any?) -> Double? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              number.doubleValue.isFinite else { return nil }
        return number.doubleValue
    }

    static func code(in json: [String: Any]) -> Int? {
        number(json["code"]).flatMap { Int(exactly: $0) }
    }
}

@MainActor
final class WorkBuddyOAuthManager: ObservableObject {
    static let shared = WorkBuddyOAuthManager()
    private init() {}

    struct Binding: Sendable, Equatable {
        let instanceID: String
        let sessionID: UUID
        let revision: UInt
        let uid: String
    }
    private struct Refresh {
        let id: UUID
        let task: Task<WorkBuddyTokenStorage, Error>
    }
    private var revisions: [String: UInt] = [:]
    private var logins: [String: UInt] = [:]
    private var refreshes: [String: Refresh] = [:]

    func sessionRevision(instanceId: String) -> UInt { revisions[instanceId] ?? 0 }

    private func stored(_ instanceId: String) -> WorkBuddyTokenStorage? {
        WorkBuddySessionStore.load(instanceId)
    }

    func isAuthenticated(instanceId: String) -> Bool { stored(instanceId) != nil }

    func needsReauthentication(instanceId: String) -> Bool {
        stored(instanceId)?.requiresSignIn == true
    }

    func accountLabel(instanceId: String) -> String? {
        stored(instanceId).map { $0.account.nickname ?? AppLocalized("Authenticated") }
    }

    func binding(instanceId: String) -> Binding? {
        guard logins[instanceId] == nil, let token = stored(instanceId),
              !token.requiresSignIn else { return nil }
        return .init(instanceID: instanceId, sessionID: token.sessionID,
                     revision: sessionRevision(instanceId: instanceId), uid: token.account.uid)
    }

    func isCurrent(_ value: Binding) -> Bool { binding(instanceId: value.instanceID) == value }

    private func advance(_ instanceId: String) -> UInt {
        revisions[instanceId, default: 0] &+= 1
        refreshes.removeValue(forKey: instanceId)?.task.cancel()
        return sessionRevision(instanceId: instanceId)
    }

    func cancelLogin(instanceId: String) {
        guard logins.removeValue(forKey: instanceId) != nil else { return }
        _ = advance(instanceId)
        objectWillChange.send()
    }

    func logout(instanceId: String) {
        logins.removeValue(forKey: instanceId)
        _ = advance(instanceId)
        WorkBuddySessionStore.delete(instanceId)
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
            guard ProcessInfo.processInfo.systemUptime < deadline else { throw WorkBuddyError.timedOut }
        }
        let start = try await WorkBuddyAPI.reply(.begin, headers: ["X-Domain": WorkBuddyAPI.host])
        try requireCurrent()
        let handoff = try WorkBuddyAPI.authorization(from: start.payload())
        present(handoff.url)

        let grant: WorkBuddyGrant = try await poll(.token(handoff.state), pending: 11217,
                                                   headers: [:], requireCurrent: requireCurrent) {
            try WorkBuddyGrant.parse($0)
        }
        let account: WorkBuddyAccount = try await poll(.loginAccount(handoff.state), pending: 12151,
                                                      headers: tokenHeaders(grant), requireCurrent: requireCurrent) {
            try WorkBuddyAccount.parse($0)
        }
        try requireCurrent()
        // A sync/import or another login cannot land on top of this exchange.
        guard stored(instanceId) == previous else { throw WorkBuddyError.accountChanged }
        try save(.init(sessionID: UUID(), grant: grant, account: account), instanceId: instanceId)
    }

    private func poll<T>(_ route: WorkBuddyAPI.Route, pending: Int, headers: [String: String],
                         requireCurrent: () throws -> Void, parse: ([String: Any]) throws -> T) async throws -> T {
        while true {
            try requireCurrent()
            try await Task.sleep(nanoseconds: 2_000_000_000)
            try requireCurrent()
            let reply = try await WorkBuddyAPI.reply(route, headers: headers)
            try requireCurrent()
            if reply.isPending(pending) { continue }
            return try parse(reply.payload())
        }
    }

    func chatHeaders(for bound: Binding) async throws -> [String: String] {
        func requireEnabled() throws {
            guard let instance = ProviderConfigStore.shared.instance(for: bound.instanceID),
                  instance.providerType == .workBuddy, instance.isEnabled else { throw CancellationError() }
        }
        try requireEnabled()
        let headers = try await authorizedHeaders(for: bound)
        try requireEnabled()
        return headers
    }

    func authorizedHeaders(for bound: Binding) async throws -> [String: String] {
        try await NetworkSessionFactory.withProvider(bound.instanceID) {
            try await authorizedHeadersRouted(for: bound)
        }
    }

    private func authorizedHeadersRouted(for bound: Binding) async throws -> [String: String] {
        try Task.checkCancellation()
        guard isCurrent(bound), let current = stored(bound.instanceID) else { throw WorkBuddyError.signInRequired }
        let needed = current.grant.expires.map { $0.timeIntervalSinceNow < 120 } ?? false
        let value: WorkBuddyTokenStorage
        if current.pendingGrant != nil || (needed && current.grant.refresh != nil
            && (current.grant.refreshExpires.map { $0 > Date() } ?? true)) {
            value = try await refreshSingleFlight(bound, previous: current)
        } else {
            value = current
        }
        try Task.checkCancellation()
        guard isCurrent(bound), let latest = stored(bound.instanceID), latest.sessionID == value.sessionID else {
            throw WorkBuddyError.accountChanged
        }
        guard latest.grant.expires.map({ $0 > Date() }) ?? true else {
            markForSignIn(latest, bound: bound)
            throw WorkBuddyError.signInRequired
        }
        var headers = tokenHeaders(latest.grant)
        if let uid = WorkBuddyAPI.identifier(latest.account.uid) { headers["X-User-Id"] = uid }
        headers["User-Agent"] = "Minis-WorkBuddy/1"
        return headers
    }

    private func refreshSingleFlight(_ bound: Binding, previous: WorkBuddyTokenStorage) async throws -> WorkBuddyTokenStorage {
        let instanceId = bound.instanceID
        if let flight = refreshes[instanceId] { return try await flight.task.value }
        let flightID = UUID()
        let task = Task { try await self.refresh(bound, previous: previous) }
        refreshes[instanceId] = .init(id: flightID, task: task)
        defer { if refreshes[instanceId]?.id == flightID { refreshes[instanceId] = nil } }
        return try await task.value
    }

    private func refresh(_ bound: Binding, previous: WorkBuddyTokenStorage) async throws -> WorkBuddyTokenStorage {
        guard isCurrent(bound) else { throw WorkBuddyError.signInRequired }
        var expected = previous
        let grant: WorkBuddyGrant
        if let pending = previous.pendingGrant {
            grant = pending
        } else {
            guard let secret = WorkBuddyAPI.headerValue(previous.grant.refresh) else { throw WorkBuddyError.signInRequired }
            let reply = try await WorkBuddyAPI.reply(.refresh, headers: [
                "X-Refresh-Token": secret, "X-Auth-Refresh-Source": "plugin", "X-Domain": previous.grant.domain
            ])
            try Task.checkCancellation()
            guard isCurrent(bound), let persisted = stored(bound.instanceID) else { throw WorkBuddyError.accountChanged }
            if persisted != previous { return persisted }
            if reply.http == 401 {
                // A transport or policy failure must not invalidate a credential.
                markForSignIn(previous, bound: bound)
                throw WorkBuddyError.signInRequired
            }
            grant = try WorkBuddyGrant.parse(reply.payload(), previous: previous.grant)
            expected.pendingGrant = grant
            try save(expected, instanceId: bound.instanceID)
        }
        let confirmationState = expected
        let accounts = try await WorkBuddyAPI.reply(.accounts, headers: tokenHeaders(grant), beforeSend: {
            guard self.isCurrent(bound), self.stored(bound.instanceID) == confirmationState else { throw WorkBuddyError.accountChanged }
        })
        let account = try WorkBuddyAccount.confirm(bound.uid, with: accounts.payload())
        try Task.checkCancellation()
        guard isCurrent(bound), let latest = stored(bound.instanceID) else { throw WorkBuddyError.accountChanged }
        if latest != expected { return latest }
        let rotated = WorkBuddyTokenStorage(sessionID: bound.sessionID, grant: grant, account: account)
        try save(rotated, instanceId: bound.instanceID)
        return rotated
    }

    private func markForSignIn(_ current: WorkBuddyTokenStorage, bound: Binding) {
        guard isCurrent(bound), stored(bound.instanceID) == current else { return }
        var marked = current
        marked.requiresSignIn = true
        if WorkBuddySessionStore.save(marked, for: bound.instanceID) { objectWillChange.send() }
    }

    private func save(_ value: WorkBuddyTokenStorage, instanceId: String) throws {
        guard WorkBuddySessionStore.save(value, for: instanceId), stored(instanceId) == value else {
            throw WorkBuddyError.storage
        }
    }

    private func tokenHeaders(_ grant: WorkBuddyGrant) -> [String: String] {
        ["Authorization": "Bearer \(grant.access)", "X-Domain": grant.domain]
    }
}
