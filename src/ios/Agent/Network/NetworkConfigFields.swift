import Foundation

// Compatibility with the local ConfigField/ConfigCollection audit interface.
// No ConfigReadable types or global protocol changes are needed. The bridge
// confirms/audits ConfigValue; canonicalization and semantic validation happen
// again in write(), BEFORE a writer can mutate NetworkHub or the Keychain.
// Password/auth-key writes and collection add stay closed until that bridge
// can redact their keys AND validate add payloads before confirmation/auditing.

private struct NetworkConfigField: ConfigField {
    let path: String
    let displayName: String
    let description: String
    let valueSchema: ConfigValueSchema
    var access: ConfigAccess { .readwrite }
    var risk: ConfigRisk = .normal
    var revertable: Bool = true
    let reader: @MainActor () throws -> ConfigValue
    let writer: @MainActor (ConfigValue) throws -> Void
    var normalizer: @MainActor (ConfigValue) throws -> ConfigValue = { $0 }
    var validator: @MainActor (ConfigValue) throws -> Void = { _ in }

    @MainActor func read() throws -> ConfigValue { try reader() }

    @MainActor func write(_ value: ConfigValue) throws {
        let normalized = try normalizer(value)
        try valueSchema.validate(normalized)
        try validator(normalized)
        try writer(normalized)
    }
}

extension ConfigRegistry {
    // BEGIN registerNetworkRouting
    @MainActor
    static func registerNetworkRouting(into r: ConfigRegistry) {
        r.register(NetworkConfigField(
            path: "network.routingEnabled",
            displayName: "Network Routing",
            description: "Master switch. Turning it off connects directly, keeping saved routes and proxies.",
            valueSchema: .bool,
            risk: .sensitive,
            reader: { .bool(NetworkHub.shared.settings.routingEnabled) },
            writer: { v in
                guard case .bool(let on) = v else { throw ConfigError.typeMismatch(expected: "bool") }
                NetworkHub.shared.setRoutingEnabled(on)
            }
        ))
        r.register(NetworkConfigField(
            path: "network.defaultRoute",
            displayName: "Default Route",
            description: "direct, tailscale, or proxy:<id or unique name>. Cannot follow itself.",
            valueSchema: .string(maxLength: 128),
            risk: .sensitive,
            reader: { .string(NetworkHub.shared.settings.defaultRoute) },
            writer: { v in
                guard case .string(let raw) = v else { throw ConfigError.typeMismatch(expected: "string") }
                NetworkHub.shared.update { $0.defaultRoute = raw }
            },
            normalizer: { try NetworkConfigRoute.normalize($0) },
            validator: { try NetworkConfigRoute.validate($0, allowFollow: false) }
        ))
        for scope in NetworkScope.allCases {
            r.register(NetworkConfigField(
                path: "network.routes.\(scope.rawValue)",
                displayName: "Route for \(scope.rawValue)",
                description: "default (follow the default route), direct, tailscale, or proxy:<id or unique name>. Browser routing requires iOS 17 or later.",
                valueSchema: .string(maxLength: 128),
                risk: .sensitive,
                reader: { .string(NetworkHub.shared.settings.route(for: scope).raw) },
                writer: { v in
                    guard case .string(let raw) = v else { throw ConfigError.typeMismatch(expected: "string") }
                    NetworkHub.shared.update { $0.scopes[scope.rawValue] = raw }
                },
                normalizer: { try NetworkConfigRoute.normalize($0) },
                validator: { try NetworkConfigRoute.validate($0, allowFollow: true) }
            ))
        }
        r.register(ReadOnlyField(
            path: "network.status",
            displayName: "Network status",
            description: "Routing state, local entry port, applying state and last error. No endpoint credentials.",
            valueSchema: .json,
            reader: {
                let hub = NetworkHub.shared
                var out: [String: ConfigValue] = [
                    "routingEnabled": .bool(hub.settings.routingEnabled),
                    "entryListening": .bool(hub.entryPort != nil),
                    "applying": .bool(hub.isApplying),
                    "lastError": hub.lastError.map { .string($0) } ?? .null,
                ]
                if let port = hub.entryPort { out["entryPort"] = .int(port) }
                return .object(out)
            }
        ))
        registerTailscale(into: r)
        r.register(ProxiesCollection())
    }
    // END registerNetworkRouting

    @MainActor
    private static func registerTailscale(into r: ConfigRegistry) {
        r.register(NetworkConfigField(
            path: "network.tailscale.enabled",
            displayName: "Use Tailscale",
            description: "Run the in-app Tailscale node. Requires network routing. Log in through Settings or the status login link.",
            valueSchema: .bool,
            risk: .sensitive,
            reader: { .bool(NetworkHub.shared.settings.tailscaleEnabled) },
            writer: { v in
                guard case .bool(let on) = v else { throw ConfigError.typeMismatch(expected: "bool") }
                NetworkHub.shared.update { $0.tailscaleEnabled = on }
            }
        ))
        r.register(NetworkConfigField(
            path: "network.tailscale.hostname",
            displayName: "Device Name",
            description: "Letters, digits and hyphens; empty selects an automatic name. Changing it restarts the node.",
            valueSchema: .string(maxLength: 63),
            reader: { .string(NetworkHub.shared.settings.hostname) },
            writer: { v in
                guard case .string(let name) = v else { throw ConfigError.typeMismatch(expected: "string") }
                NetworkHub.shared.update { $0.hostname = name }
            },
            normalizer: NetworkConfigTailscale.trimmedString,
            validator: { try ConfigValueSchema.string(maxLength: 63, regex: "^[A-Za-z0-9-]*$").validate($0) }
        ))
        r.register(NetworkConfigField(
            path: "network.tailscale.controlURL",
            displayName: "Control Server",
            description: "Empty = Tailscale. An HTTPS Headscale URL selects a self-hosted server. Changing it clears the node identity; log in again.",
            valueSchema: .string(maxLength: 512),
            risk: .destructive,
            reader: { .string(NetworkHub.shared.settings.controlURL) },
            writer: { v in
                guard case .string(let url) = v else { throw ConfigError.typeMismatch(expected: "string") }
                do { _ = try NetworkHub.shared.setControlServer(url) }
                catch let error as NetworkHub.ControlServerError {
                    throw ConfigError.invalidValue(error.errorDescription ?? "Invalid control server URL")
                }
            },
            normalizer: { v in
                guard case .string(let raw) = v else { throw ConfigError.typeMismatch(expected: "string") }
                switch TailscaleControlServer.normalize(raw) {
                case .success(let url): return .string(url)
                case .failure: throw ConfigError.invalidValue("Control server must be an HTTPS URL without credentials, query or fragment")
                }
            }
        ))
        let flags: [(String, String, WritableKeyPath<NetworkSettings, Bool>)] = [
            ("acceptRoutes", "Use Subnet Routes", \.acceptRoutes),
            ("exitNodeDNS", "Use Exit Node DNS for Shell", \.exitNodeDNS),
            ("exitNodeFailClosed", "Block Shell Traffic When Exit Node Is Unreachable", \.exitNodeFailClosed),
        ]
        for (leaf, label, keyPath) in flags {
            r.register(NetworkConfigField(
                path: "network.tailscale.\(leaf)", displayName: label,
                description: label + ". Applies through the network hub.", valueSchema: .bool,
                reader: { .bool(NetworkHub.shared.settings[keyPath: keyPath]) },
                writer: { v in
                    guard case .bool(let on) = v else { throw ConfigError.typeMismatch(expected: "bool") }
                    NetworkHub.shared.update { $0[keyPath: keyPath] = on }
                }
            ))
        }
        r.register(NetworkConfigField(
            path: "network.tailscale.exitNode", displayName: "Exit Node",
            description: "Empty or none clears the exit node; otherwise use an advertised exit node's IP, device name or MagicDNS name. Stored as IPv4.",
            valueSchema: .string(maxLength: 253), risk: .sensitive,
            reader: { .string(NetworkHub.shared.settings.exitNodeIP ?? "") },
            writer: { v in
                guard case .string(let ip) = v else { throw ConfigError.typeMismatch(expected: "string") }
                NetworkHub.shared.update { $0.exitNodeIP = ip.isEmpty ? nil : ip }
            },
            normalizer: { try NetworkConfigTailscale.normalizeExitNode($0) },
            validator: { try NetworkConfigTailscale.validateExitNode($0) }
        ))
        r.register(NetworkConfigField(
            path: "network.tailscale.loggedIn", displayName: "Tailscale login",
            description: "Set false to sign out, keeping the device identity. Log in through Settings or the status login link, not by setting true.",
            valueSchema: .bool, risk: .sensitive, revertable: false,
            reader: { .bool(NetworkConfigTailscale.status().isLoggedIn) },
            writer: { v in
                guard case .bool(false) = v else { throw ConfigError.invalidValue("Use Settings or the login link to sign in") }
                NetworkHub.shared.logout()
            }
        ))
        r.register(HiddenField(
            path: "network.tailscale.authKey", displayName: "Tailscale auth key",
            description: "Auth keys are configured only in Settings > Network > Tailscale.",
            reason: "The current audit/confirmation bridge cannot redact authKey; use Settings to log in"
        ))
        r.register(NetworkConfigField(
            path: "network.tailscale.signOutAndClear", displayName: "Sign Out and Clear",
            description: "Write true to sign out, disable Tailscale and delete the device identity. Reads false.",
            valueSchema: .bool, risk: .destructive, revertable: false,
            reader: { .bool(false) },
            writer: { v in
                if case .bool(true) = v { NetworkHub.shared.clearTailscale() }
            }
        ))
        r.register(ReadOnlyField(
            path: "network.tailscale.status", displayName: "Tailscale status",
            description: "Node state, login link when needed, tailnet, addresses, DNS name and devices.",
            valueSchema: .json, reader: { NetworkConfigTailscale.statusValue() }
        ))
    }
}

// MARK: - Route helpers (also usable by provider route fields)

enum NetworkConfigRoute {
    @MainActor
    static func normalize(_ value: ConfigValue) throws -> ConfigValue {
        guard case .string(let input) = value else { throw ConfigError.typeMismatch(expected: "string") }
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        switch text.lowercased() {
        case "default", "follow", "followdefault", "follow-default", "follow default": return .string("default")
        case "direct": return .string("direct")
        case "tailscale": return .string("tailscale")
        default: break
        }
        let ref = text.lowercased().hasPrefix("proxy:") ? String(text.dropFirst(6)) : text
        if let id = proxyId(matching: ref) { return .string("proxy:\(id)") }
        return .string(text)
    }

    @MainActor
    static func validate(_ value: ConfigValue, allowFollow: Bool) throws {
        guard case .string(let raw) = value else { throw ConfigError.typeMismatch(expected: "string") }
        switch raw {
        case "direct", "tailscale": return
        case "default" where allowFollow: return
        default: break
        }
        let proxies = NetworkHub.shared.settings.proxies
        if raw.hasPrefix("proxy:"), proxies.contains(where: { "proxy:\($0.id)" == raw }) { return }
        throw ConfigError.invalidValue("Unknown route; use direct, tailscale, an existing proxy:<id or unique name>" + (allowFollow ? ", or default" : ""))
    }

    @MainActor static func phrase(_ value: ConfigValue) -> String {
        guard case .string(let raw) = value else { return value.displayString }
        switch NetworkRoute(raw: raw) {
        case .followDefault: return "Follow Default"
        case .direct: return "Direct"
        case .tailscale: return "Tailscale"
        case .proxy(let id): return NetworkHub.shared.settings.proxies.first { $0.id == id }?.displayName ?? raw
        }
    }

    @MainActor
    private static func proxyId(matching ref: String) -> String? {
        let proxies = NetworkHub.shared.settings.proxies
        if let proxy = proxies.first(where: { $0.id == ref }) { return proxy.id }
        let matches = proxies.filter { $0.displayName.caseInsensitiveCompare(ref) == .orderedSame }
        return matches.count == 1 ? matches[0].id : nil
    }
}

// MARK: - Tailscale helpers

enum NetworkConfigTailscale {
    @MainActor
    static func status() -> TailscaleStatus {
        guard NetworkHub.shared.settings.wantsNode,
              let json = try? TailscaleNode.shared.status() else { return TailscaleStatus() }
        return TailscaleStatus(json: json)
    }

    @MainActor static func statusValue() -> ConfigValue {
        let hub = NetworkHub.shared
        let st = status()
        let state: String
        if !hub.settings.wantsNode { state = "off" }
        else if st.isLoggedIn { state = "connected" }
        else if st.needsLogin { state = "needsLogin" }
        else if st.running { state = "connecting" }
        else { state = "starting" }
        var result: [String: ConfigValue] = [
            "state": .string(state), "tailnet": .string(st.tailnet),
            "ips": .array(st.ips.map { .string($0) }), "dnsName": .string(st.dnsName),
            "devices": .array(st.peers.map { peer in .object([
                "name": .string(peer.displayName), "dnsName": .string(peer.dnsName),
                "ips": .array(peer.ips.map { .string($0) }), "os": .string(peer.os),
                "online": .bool(peer.online), "exitNodeOption": .bool(peer.exitNodeOption),
                "exitNode": .bool(peer.exitNode),
            ]) }),
        ]
        if st.needsLogin, let url = st.authURL { result["loginURL"] = .string(url) }
        if let error = st.error, !error.isEmpty { result["error"] = .string(error) }
        return .object(result)
    }

    static func trimmedString(_ value: ConfigValue) throws -> ConfigValue {
        guard case .string(let raw) = value else { throw ConfigError.typeMismatch(expected: "string") }
        return .string(raw.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    @MainActor
    static func normalizeExitNode(_ value: ConfigValue) throws -> ConfigValue {
        guard case .string(let input) = try trimmedString(value) else { throw ConfigError.typeMismatch(expected: "string") }
        if input.isEmpty || input.lowercased() == "none" { return .string("") }
        let matches = status().peers.filter { peer in
            peer.exitNodeOption && (peer.ips.contains(input)
                || peer.displayName.caseInsensitiveCompare(input) == .orderedSame
                || peer.hostName.caseInsensitiveCompare(input) == .orderedSame
                || (!peer.dnsName.isEmpty && peer.dnsName.caseInsensitiveCompare(input) == .orderedSame))
        }
        if matches.count == 1, let ip = ipv4(matches[0]) { return .string(ip) }
        return .string(input)
    }

    @MainActor
    static func validateExitNode(_ value: ConfigValue) throws {
        guard case .string(let ip) = value else { throw ConfigError.typeMismatch(expected: "string") }
        if ip.isEmpty { return }
        let st = status()
        guard st.isLoggedIn else { throw ConfigError.invalidValue("Tailscale must be connected before choosing an exit node") }
        guard st.peers.contains(where: { $0.exitNodeOption && ipv4($0) == ip }) else {
            throw ConfigError.invalidValue("Choose a device advertising an IPv4 exit node, or none")
        }
    }

    @MainActor static func exitNodePhrase(_ value: ConfigValue) -> String {
        guard case .string(let ip) = value else { return value.displayString }
        if ip.isEmpty { return "None" }
        let peer = NetworkHub.shared.tailscale.peers.first { $0.ips.contains(ip) }
        return peer.map { "\($0.displayName) (\(ip))" } ?? ip
    }

    private static func ipv4(_ peer: TailscalePeer) -> String? {
        peer.ips.first { !$0.contains(":") }
    }
}

// MARK: - Proxy metadata collection

@MainActor
struct ProxiesCollection: ConfigCollection {
    let basePath = "proxies"
    let displayName = "Proxies"
    let description = "HTTP, HTTPS and SOCKS5 proxy metadata. Add proxies and edit passwords in Settings > Network > Proxies. Existing metadata and removal are available here."
    let risk: ConfigRisk = .sensitive
    let addPayloadSchema: ConfigValueSchema = .json

    // The old bridge renders AND audits rejected add payloads before add().
    // A password/unknown-key check inside add() alone would therefore leak.
    // Keep CLI add closed before confirmation until bridge-level validation
    // and password/authKey redaction are integrated. The Settings UI still adds.
    var addable: Bool { false }

    func childIds() -> [String] { NetworkHub.shared.settings.proxies.map(\.id) }

    func fields(for id: String) -> [ConfigField] {
        guard proxy(id) != nil else { return [] }
        return [
            stringField(id, "name", "Name", "Empty = host:port.", max: 100,
                        get: { $0.name }, set: { $0.name = $1 }),
            NetworkConfigField(
                path: "proxies.\(id).type", displayName: "Type", description: "socks5, http or https.",
                valueSchema: .string(maxLength: 16), risk: .sensitive,
                reader: { proxy(id).map { .string($0.kind.rawValue) } ?? .null },
                writer: { v in
                    guard case .string(let raw) = v, let kind = ProxyServer.Kind(rawValue: raw) else {
                        throw ConfigError.invalidValue("Type must be socks5, http or https")
                    }
                    try mutate(id) { $0.kind = kind }
                },
                normalizer: { v in
                    guard case .string(let raw) = try NetworkConfigTailscale.trimmedString(v) else {
                        throw ConfigError.typeMismatch(expected: "string")
                    }
                    return .string(raw.lowercased())
                },
                validator: { try ConfigValueSchema.stringEnum(ProxyServer.Kind.allCases.map(\.rawValue)).validate($0) }
            ),
            stringField(id, "host", "Server", "Host name or IP, without a URL, credentials or port.", max: 253,
                        get: { $0.host }, set: { $0.host = $1 }),
            NetworkConfigField(
                path: "proxies.\(id).port", displayName: "Port", description: "1-65535.",
                valueSchema: .int(min: 1, max: 65535), risk: .sensitive,
                reader: { proxy(id).map { .int($0.port) } ?? .null },
                writer: { v in
                    guard case .int(let port) = v else { throw ConfigError.typeMismatch(expected: "int") }
                    try mutate(id) { $0.port = port }
                }
            ),
            stringField(id, "username", "Username", "Empty = no authentication. Set passwords in Settings.", max: 256,
                        get: { $0.username }, set: { $0.username = $1 }),
            HiddenField(
                path: "proxies.\(id).password", displayName: "Password",
                description: "Proxy passwords can only be edited in Settings > Network > Proxies.",
                reason: "The current audit/confirmation bridge cannot redact password; use Settings"
            ),
            NetworkConfigField(
                path: "proxies.\(id).bypass", displayName: "Bypass Hosts",
                description: "JSON string array of direct-connect hosts, wildcard domains, IPs or CIDRs; .append/.remove take one entry. Local addresses always bypass.",
                // Preserve the old bridge's array append/remove support and
                // reject non-string elements before confirmation as well.
                valueSchema: .array(.string(maxLength: 253)),
                reader: { proxy(id).map { .array($0.bypass.map { .string($0) }) } ?? .null },
                writer: { v in
                    guard case .array(let items) = v else { throw ConfigError.typeMismatch(expected: "array of strings") }
                    let list = try items.map { item -> String in
                        guard case .string(let host) = item else { throw ConfigError.typeMismatch(expected: "string") }
                        return host
                    }
                    try mutate(id) { $0.bypass = list }
                },
                normalizer: { try Self.normalizeBypass($0) },
                validator: { try ConfigValueSchema.array(.string(maxLength: 253)).validate($0) }
            ),
        ]
    }

    func add(_ payload: ConfigValue) throws -> String {
        // Defense in depth for direct callers bypassing addable. Never print
        // unknown keys or their values: they may themselves contain secrets.
        guard case .object(let values) = payload else { throw ConfigError.typeMismatch(expected: "object") }
        let allowed: Set<String> = ["type", "host", "port", "name", "username", "bypass"]
        guard Set(values.keys).isSubset(of: allowed) else {
            throw ConfigError.invalidValue("Unknown or credential fields are not allowed; use Settings to add a proxy")
        }
        throw ConfigError.permissionDenied(reason: "Proxy add requires audit/confirmation validation and credential redaction integration; use Settings > Network > Proxies")
    }

    func remove(id: String) throws {
        guard proxy(id) != nil else { throw ConfigError.unknownPath("proxies.\(id)") }
        guard NetworkHub.shared.deleteProxy(id) else {
            throw ConfigError.invalidValue(NetworkHub.shared.lastError ?? "Proxy removal failed")
        }
    }

    private func proxy(_ id: String) -> ProxyServer? {
        NetworkHub.shared.settings.proxies.first { $0.id == id }
    }

    // Change a VALUE copy, validate it completely, then commit through the hub.
    // nil password preserves the existing Keychain credential without reading it.
    private func mutate(_ id: String, _ change: (inout ProxyServer) -> Void) throws {
        guard var candidate = proxy(id) else { throw ConfigError.unknownPath("proxies.\(id)") }
        change(&candidate)
        try Self.validateProxy(candidate)
        guard NetworkHub.shared.saveProxy(candidate, password: nil) else {
            throw ConfigError.invalidValue(NetworkHub.shared.lastError ?? "Proxy update failed")
        }
    }

    private static func validateProxy(_ proxy: ProxyServer) throws {
        try ConfigValueSchema.string(maxLength: 100).validate(.string(proxy.name))
        try ConfigValueSchema.string(maxLength: 253).validate(.string(proxy.host))
        try ConfigValueSchema.string(maxLength: 256).validate(.string(proxy.username))
        try ConfigValueSchema.int(min: 1, max: 65535).validate(.int(proxy.port))
        guard !proxy.host.isEmpty,
              proxy.host.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil,
              !proxy.host.contains("@"), !proxy.host.contains("/"),
              !proxy.host.contains("?"), !proxy.host.contains("#") else {
            throw ConfigError.invalidValue("Proxy host must be a host name or IP without whitespace, URL parts or credentials")
        }
        try ConfigValueSchema.array(.string(maxLength: 253)).validate(.array(proxy.bypass.map { .string($0) }))
        for host in proxy.bypass {
            guard !host.isEmpty, host.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil else {
                throw ConfigError.invalidValue("Bypass entries must be non-empty hosts, wildcard domains, IPs or CIDRs without whitespace")
            }
        }
    }

    private func stringField(_ id: String, _ leaf: String, _ label: String, _ help: String,
                             max: Int, get: @escaping (ProxyServer) -> String,
                             set: @escaping (inout ProxyServer, String) -> Void) -> ConfigField {
        NetworkConfigField(
            path: "proxies.\(id).\(leaf)", displayName: label, description: help,
            valueSchema: .string(maxLength: max), risk: .sensitive,
            reader: { proxy(id).map { .string(get($0)) } ?? .null },
            writer: { v in
                guard case .string(let text) = v else { throw ConfigError.typeMismatch(expected: "string") }
                try mutate(id) { set(&$0, text) }
            },
            normalizer: NetworkConfigTailscale.trimmedString
        )
    }

    private static func normalizeBypass(_ value: ConfigValue) throws -> ConfigValue {
        guard case .array(let items) = value else { throw ConfigError.typeMismatch(expected: "array of strings") }
        let strings = try items.map { item -> String in
            guard case .string(let text) = item else { throw ConfigError.typeMismatch(expected: "string") }
            return text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return .array(strings.filter { !$0.isEmpty }.map { .string($0) })
    }
}
