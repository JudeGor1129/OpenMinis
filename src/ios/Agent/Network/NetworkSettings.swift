import Foundation
import Security

/// Where connections of one kind go. Raw values are what the Go routing core
/// (deps/rclone-mobile/nethub) reads: "direct", "tailscale", "proxy:<id>",
/// and "default" for scopes that follow the default route.
enum NetworkRoute: Hashable {
    case followDefault
    case direct
    case tailscale
    case proxy(String)

    init(raw: String) {
        switch raw {
        case "direct": self = .direct
        case "tailscale": self = .tailscale
        case "", "default": self = .followDefault
        default:
            if raw.hasPrefix("proxy:") { self = .proxy(String(raw.dropFirst("proxy:".count))) }
            else { self = .followDefault }
        }
    }

    var raw: String {
        switch self {
        case .followDefault: return "default"
        case .direct: return "direct"
        case .tailscale: return "tailscale"
        case .proxy(let id): return "proxy:\(id)"
        }
    }
}

/// A user-configured upstream proxy. The password is NOT here: it lives in
/// the Keychain under the proxy's id (NetworkKeychain).
struct ProxyServer: Codable, Identifiable, Hashable {
    enum Kind: String, Codable, CaseIterable, Identifiable {
        case socks5, http, https
        var id: String { rawValue }
        var label: String {
            switch self {
            case .socks5: return "SOCKS5"
            case .http: return "HTTP"
            case .https: return "HTTPS"
            }
        }
    }

    var id: String = UUID().uuidString
    var name: String = ""
    var kind: Kind = .socks5
    var host: String = ""
    var port: Int = 1080
    var username: String = ""
    /// Hosts that skip this proxy: exact host, "*.suffix" / ".suffix", CIDR, IP.
    var bypass: [String] = []

    var displayName: String { name.isEmpty ? "\(host):\(port)" : name }
}

/// The scopes the user can route separately.
enum NetworkScope: String, CaseIterable, Identifiable {
    case shell, browser, mcp, backup
    var id: String { rawValue }
    /// The SOCKS username (policy tag) clients of this scope use.
    var tag: String { rawValue }
}

enum NetworkSettingsError: LocalizedError {
    case protectedDataUnavailable
    var errorDescription: String? { AppLocalized("Network settings are not writable until protected data is available.") }
}

/// Everything in Settings > Network, persisted as protected JSON.
/// Codable with defaults for every field, so older or partial data decodes.
struct NetworkSettings: Codable, Equatable {
    /// [T-net-hardening] Master switch ("emergency direct"). Off = every
    /// change of the Network module is bypassed: node and local entry stopped,
    /// sessions / shell / browser / rclone exactly as before the module.
    /// The rest of the settings is kept for when it is turned back on.
    var routingEnabled = true
    var tailscaleEnabled = false
    /// Node name in the tailnet; empty = derived from the device.
    var hostname = ""
    var acceptRoutes = false
    /// Tailscale IP of the exit node in use; nil = none.
    var exitNodeIP: String?
    /// Raw NetworkRoute (never "default").
    var defaultRoute = "direct"
    /// NetworkScope.rawValue -> raw NetworkRoute ("default" = follow).
    var scopes: [String: String] = [:]
    var proxies: [ProxyServer] = []
    /// Provider instance id -> raw NetworkRoute ("default" = follow).
    /// Device-local on purpose: routes name this device's proxies and
    /// tailnet, so they are not part of the synced ProviderInstance record.
    var providerRoutes: [String: String] = [:]
    /// [FEAT-261019-10] Local discovery: `minis-bonjour` may browse,
    /// advertise and connect to Bonjour services (Wi-Fi and AWDL). On by
    /// default; independent of the routing master switch.
    var bonjourEnabled = true
    /// [T-xnet-stage2] Exit node privacy, both off by default. With an exit
    /// node in use: exitNodeFailClosed makes a shell connection or datagram
    /// the local entry cannot take fail (ENETUNREACH) instead of leaving
    /// directly from the device's own address; exitNodeDNS sends the shell's
    /// DNS for non-tailnet names through the exit node too, instead of to the
    /// device's own resolver (which then sees every name the shell looks up,
    /// but keeps answers and resolvers that only work on this device).
    var exitNodeFailClosed = false
    var exitNodeDNS = false
    /// [FEAT-261108-01] OpenMinis/OpenMinis#508: the Tailscale coordination
    /// server (a self-hosted Headscale / private login server), normalized by
    /// `TailscaleControlServer.normalize`. Empty = Tailscale's own server,
    /// the default and the behaviour before this setting existed.
    /// Device-local like the rest of these settings.
    var controlURL = ""

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        routingEnabled = try c.decodeIfPresent(Bool.self, forKey: .routingEnabled) ?? true
        tailscaleEnabled = try c.decodeIfPresent(Bool.self, forKey: .tailscaleEnabled) ?? false
        hostname = try c.decodeIfPresent(String.self, forKey: .hostname) ?? ""
        acceptRoutes = try c.decodeIfPresent(Bool.self, forKey: .acceptRoutes) ?? false
        exitNodeIP = try c.decodeIfPresent(String.self, forKey: .exitNodeIP)
        defaultRoute = try c.decodeIfPresent(String.self, forKey: .defaultRoute) ?? "direct"
        scopes = try c.decodeIfPresent([String: String].self, forKey: .scopes) ?? [:]
        proxies = try c.decodeIfPresent([ProxyServer].self, forKey: .proxies) ?? []
        providerRoutes = try c.decodeIfPresent([String: String].self, forKey: .providerRoutes) ?? [:]
        bonjourEnabled = try c.decodeIfPresent(Bool.self, forKey: .bonjourEnabled) ?? true
        exitNodeFailClosed = try c.decodeIfPresent(Bool.self, forKey: .exitNodeFailClosed) ?? false
        exitNodeDNS = try c.decodeIfPresent(Bool.self, forKey: .exitNodeDNS) ?? false
        controlURL = try c.decodeIfPresent(String.self, forKey: .controlURL) ?? ""
    }

    func route(for scope: NetworkScope) -> NetworkRoute { NetworkRoute(raw: scopes[scope.rawValue] ?? "default") }

    func route(forProvider id: String) -> NetworkRoute { NetworkRoute(raw: providerRoutes[id] ?? "default") }

    /// Policy tag -> raw route, as the Go core and NetworkRuntime read it.
    var tagRoutes: [String: String] {
        var tags: [String: String] = [:]
        for scope in NetworkScope.allCases { tags[scope.tag] = route(for: scope).raw }
        for (id, r) in providerRoutes { tags[NetworkSessionFactory.tag(forProvider: id)] = r }
        return tags
    }

    /// The route actually used for `route` (followDefault resolved).
    func resolved(_ route: NetworkRoute) -> NetworkRoute {
        route == .followDefault ? NetworkRoute(raw: defaultRoute) : route
    }

    /// Tailscale node wanted (and not bypassed by the master switch).
    var wantsNode: Bool { routingEnabled && tailscaleEnabled }

    /// Whether anything needs the local entry at all.
    var needsEntry: Bool {
        guard routingEnabled else { return false }
        if tailscaleEnabled { return true }
        if NetworkRoute(raw: defaultRoute) != .direct { return true }
        return (Array(scopes.values) + Array(providerRoutes.values)).contains { r in
            let n = NetworkRoute(raw: r)
            return n != .direct && n != .followDefault
        }
    }

    // MARK: Persistence

    static let defaultsKey = "network.settings.v1"
    static var storeURL: URL {
        AppDirectories.applicationSupport.appendingPathComponent("network-settings.json")
    }

    /// Load configuration without treating protected, corrupt or inaccessible
    /// data as an empty configuration. Only a confirmed missing store after
    /// first unlock can start empty; the legacy defaults key is migration-only.
    static func loadDecision(protectedDataAvailable: Bool = ProtectedDataGate.isAvailable) -> ProtectedLoadDecision<NetworkSettings> {
        let fileRead = ProtectedFile.read(storeURL).map { try JSONDecoder().decode(NetworkSettings.self, from: $0) }
        switch fileRead {
        case .missing:
            guard protectedDataAvailable else { return .wait("protected data unavailable") }
            if let legacy = UserDefaults.standard.data(forKey: defaultsKey) {
                let legacyRead = ProtectedRead<Data>.value(legacy).map { try JSONDecoder().decode(NetworkSettings.self, from: $0) }
                return ProtectedLoadDecision.decide(legacyRead, protectedDataAvailable: true)
            }
            return .startEmpty
        default:
            return ProtectedLoadDecision.decide(fileRead, protectedDataAvailable: protectedDataAvailable)
        }
    }

    func save() throws {
        guard ProtectedDataGate.isAvailable else { throw NetworkSettingsError.protectedDataUnavailable }
        let data = try JSONEncoder().encode(self)
        let directory = Self.storeURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]
        )
        try data.write(to: Self.storeURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        UserDefaults.standard.removeObject(forKey: Self.defaultsKey)
    }
}

/// The local SOCKS5 entry as clients use it.
struct SocksEndpoint: Equatable {
    let host = "127.0.0.1"
    let port: Int
    /// Policy tag (SOCKS username).
    let tag: String
    let password: String
    /// [FEAT-261020-04] The entry's HTTP proxy front (same password, tag and
    /// routing); nil when it is not listening.
    var httpPort: Int? = nil

    private static func enc(_ s: String) -> String {
        s.addingPercentEncoding(withAllowedCharacters: .urlUserAllowed) ?? s
    }

    /// socks5h://tag:password@127.0.0.1:port (remote DNS), for ALL_PROXY etc.
    var url: String {
        "socks5h://\(Self.enc(tag)):\(Self.enc(password))@\(host):\(port)"
    }

    /// http://tag:password@127.0.0.1:httpPort, for HTTP(S)_PROXY: clients
    /// that cannot speak SOCKS (BusyBox wget, apk, Python urllib / pip).
    var httpURL: String? {
        httpPort.map { "http://\(Self.enc(tag)):\(Self.enc(password))@\(host):\($0)" }
    }
}

/// Proxy passwords in the Keychain, one item per proxy id. Never logged.
enum NetworkKeychain {
    private static let service = "com.openminis.network.proxy"

    enum KeychainError: LocalizedError {
        case status(OSStatus)
        case invalidData
        var errorDescription: String? {
            switch self {
            case .status(let status): return AppLocalized("The proxy password could not be read or saved from Keychain (status \(String(status))).")
            case .invalidData: return AppLocalized("The proxy password in Keychain is not valid UTF-8.")
            }
        }
    }

    /// `nil` means the item is confirmed absent. Every other Keychain failure
    /// is thrown, never collapsed to an empty password.
    static func password(for id: String) throws -> String? {
        let q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: id,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var out: AnyObject?
        let status = SecItemCopyMatching(q as CFDictionary, &out)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw KeychainError.status(status) }
        guard let data = out as? Data, let value = String(data: data, encoding: .utf8) else {
            throw KeychainError.invalidData
        }
        return value
    }

    static func setPassword(_ password: String, for id: String) throws {
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: id,
        ]
        if password.isEmpty {
            try remove(for: id)
            return
        }
        let attributes: [String: Any] = [kSecValueData as String: Data(password.utf8)]
        let updateStatus = SecItemUpdate(base as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecSuccess { return }
        guard updateStatus == errSecItemNotFound else { throw KeychainError.status(updateStatus) }

        var add = base
        add[kSecValueData as String] = Data(password.utf8)
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let addStatus = SecItemAdd(add as CFDictionary, nil)
        if addStatus == errSecDuplicateItem {
            let retryStatus = SecItemUpdate(base as CFDictionary, attributes as CFDictionary)
            guard retryStatus == errSecSuccess else { throw KeychainError.status(retryStatus) }
            return
        }
        guard addStatus == errSecSuccess else { throw KeychainError.status(addStatus) }
    }

    static func remove(for id: String) throws {
        let q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: id,
        ]
        let status = SecItemDelete(q as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw KeychainError.status(status)
        }
    }
}

// BEGIN TailscaleControlServer
/// [FEAT-261108-01] Validation of the Tailscale coordination server URL, the
/// same rules as the Go side (tsnet.NormalizeControlURL), which still checks
/// the value before a start. Kept in Swift so the settings page can say why
/// a value is refused, in the user's language.
enum TailscaleControlServer {
    enum Problem: Error, Equatable {
        case invalid, notHTTPS, extraParts
    }

    /// The hosts that mean Tailscale's own server; they normalize to empty, so
    /// typing one never resets the node.
    static let officialHosts: Set<String> = ["controlplane.tailscale.com", "login.tailscale.com"]

    /// "" for the official server, else an https URL in lower-case host form
    /// without a trailing slash; or why the value is refused.
    static func normalize(_ raw: String) -> Result<String, Problem> {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.isEmpty { return .success("") }
        guard var c = URLComponents(string: s), let scheme = c.scheme,
              let host = c.host, !host.isEmpty else { return .failure(.invalid) }
        guard scheme.lowercased() == "https" else { return .failure(.notHTTPS) }
        if c.user != nil || c.password != nil || c.query != nil || c.fragment != nil {
            return .failure(.extraParts)
        }
        if officialHosts.contains(host.lowercased()) && (c.path.isEmpty || c.path == "/") {
            return .success("")
        }
        c.scheme = "https"
        c.host = host.lowercased()
        guard var out = c.string else { return .failure(.invalid) }
        while out.hasSuffix("/") { out.removeLast() }
        return .success(out)
    }
}
// END TailscaleControlServer
