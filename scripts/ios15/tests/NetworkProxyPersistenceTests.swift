// NetworkProxyPersistence: Foundation-only mocks; production methods are injected verbatim.
// Swift 5 language mode, macOS host. No real Keychain, settings files, or network I/O.
import Foundation

// Match the app's interpolation-aware localization signature; Foundation only.
// This fixture tests persistence, not the language or bundle resolution policy.
func AppLocalized(_ key: String.LocalizationValue) -> String {
    String(localized: key)
}

struct ProxyServer: Equatable {
    var id: String
    var name: String
}
struct NetworkSettings: Equatable {
    var proxies: [ProxyServer] = []
    var defaultRoute = "direct"
    var scopes: [String: String] = [:]
}
@MainActor enum ProtectedDataGate { static var isAvailable = true }
@MainActor enum Probe { static var events: [String] = [] }
enum Injected: LocalizedError {
    case keychain
    var errorDescription: String? { "Injected Keychain failure" }
}
@MainActor final class FixtureLogger {
    var errors = 0
    func error(_ message: String) { errors += 1 } // Never print/store the message.
}
@MainActor enum NetworkKeychain {
    static var store: [String: String] = [:]
    static var attempts: [String: Int] = [:]
    static var failures: [String: Set<Int>] = [:]
    static var successfulWrites = 0
    static func reset(_ seed: [String: String]) {
        store = seed; attempts = [:]; failures = [:]; successfulWrites = 0
    }
    static func attempt(_ operation: String) throws {
        attempts[operation, default: 0] += 1
        Probe.events.append(operation)
        if failures[operation, default: []].contains(attempts[operation, default: 0]) {
            throw Injected.keychain // Failed operations throw BEFORE mutation.
        }
    }
    static func password(for id: String) throws -> String? {
        try attempt("read"); return store[id]
    }
    static func setPassword(_ password: String, for id: String) throws {
        try attempt("set")
        // Count calls made by the injected methods, not internal SecItem operations.
        if password.isEmpty { store.removeValue(forKey: id) } // Production API: empty clears.
        else { store[id] = password }
        successfulWrites += 1
    }
    static func remove(for id: String) throws {
        try attempt("remove"); store.removeValue(forKey: id); successfulWrites += 1
    }
    static func calls(_ read: Int, _ set: Int, _ remove: Int) -> Bool {
        attempts["read", default: 0] == read && attempts["set", default: 0] == set
            && attempts["remove", default: 0] == remove
    }
}
@MainActor final class NetworkHub {
    var settings: NetworkSettings
    var settingsAvailable = true
    var lastError: String?
    let logger = FixtureLogger()
    var failMetadata = false
    var updateCalls = 0
    var persistAttempts = 0
    var applyCalls = 0
    init(_ settings: NetworkSettings) { self.settings = settings }
    // Only update/apply are mocks: gate, value-copy, equality no-op, failed commit.
    // Does NOT model routingConfig/preflight, real persistence, or asynchronous apply.
    func update(_ change: (inout NetworkSettings) -> Void) {
        updateCalls += 1; Probe.events.append("update")
        guard settingsAvailable, ProtectedDataGate.isAvailable else {
            lastError = "Fixture gate refused update"; logger.error("gate"); return
        }
        var candidate = settings
        change(&candidate)
        guard candidate != settings else { return }
        persistAttempts += 1; Probe.events.append("persist")
        guard !failMetadata else {
            lastError = "Fixture metadata commit failed"; logger.error("commit"); return
        }
        settings = candidate
        apply()
    }
    func apply() { applyCalls += 1; Probe.events.append("apply") }
    // __PRODUCTION_PROXY_METHODS__
}

@main
struct NetworkProxyPersistence {
    @MainActor static func expect(_ condition: Bool, _ label: String) {
        // Failure is a nonzero exit with no value diagnostics; only PASS labels escape.
        guard condition else { exit(1) }
        print("PASS \(label)")
    }
    @MainActor static func fresh(_ settings: NetworkSettings,
                                 _ seed: [String: String] = [:]) -> NetworkHub {
        ProtectedDataGate.isAvailable = true
        Probe.events = []
        NetworkKeychain.reset(seed)
        return NetworkHub(settings)
    }
    @MainActor static func main() {
        let p = ProxyServer(id: "p", name: "original")
        let revised = ProxyServer(id: "p", name: "revised") // MUST differ for commit failure.
        let other = ProxyServer(id: "p-more", name: "untouched")
        let added = ProxyServer(id: "fresh", name: "inserted")
        let oldSecret = UUID().uuidString, newSecret = UUID().uuidString
        let seed = [p.id: oldSecret, other.id: UUID().uuidString]
        let initial = NetworkSettings(proxies: [p, other], defaultRoute: "proxy:p",
            scopes: ["shell": "proxy:p", "browser": "proxy:p-more", "mcp": "direct", "backup": "default"])
        var deleted = initial
        deleted.proxies = [other]; deleted.defaultRoute = "direct"; deleted.scopes["shell"] = "default"

        var hub = fresh(NetworkSettings())
        expect(hub.saveProxy(p, password: newSecret), "save.insert.result")
        expect(hub.settings.proxies == [p] && NetworkKeychain.store == [p.id: newSecret]
            && NetworkKeychain.calls(1, 1, 0) && NetworkKeychain.successfulWrites == 1,
            "save.insert.state")
        expect(Probe.events == ["read", "set", "update", "persist", "apply", "apply"],
            "save.insert.order")

        hub = fresh(initial, seed)
        expect(hub.saveProxy(revised, password: nil) && hub.settings.proxies == [revised, other]
            && NetworkKeychain.store == seed && NetworkKeychain.calls(0, 0, 0)
            && hub.applyCalls == 1, "save.nil_password.preserves_credential")
        hub = fresh(NetworkSettings())
        NetworkKeychain.failures = ["read": [1]]
        expect(hub.saveProxy(added, password: nil) && hub.settings.proxies == [added]
            && NetworkKeychain.store.isEmpty && NetworkKeychain.calls(0, 0, 0),
            "save.absent_password.never_reads_keychain")
        hub = fresh(initial, seed); hub.failMetadata = true
        expect(hub.saveProxy(p, password: newSecret) && hub.settings == initial
            && hub.persistAttempts == 0 && hub.applyCalls == 1 && NetworkKeychain.store[p.id] == newSecret,
            "save.password_only.equality_noop_still_applies")
        hub = fresh(initial, seed)
        expect(hub.saveProxy(p, password: nil) && hub.persistAttempts == 0 && hub.applyCalls == 0
            && NetworkKeychain.calls(0, 0, 0), "save.unchanged_nil.no_side_effects")
        hub = fresh(initial, seed)
        expect(hub.saveProxy(p, password: "") && NetworkKeychain.store[p.id] == nil
            && NetworkKeychain.calls(1, 1, 0) && hub.applyCalls == 1, "save.empty_clears_password")

        hub = fresh(initial, seed)
        expect(hub.deleteProxy(p.id) && hub.settings == deleted && NetworkKeychain.store[p.id] == nil
            && NetworkKeychain.store[other.id] == seed[other.id], "delete.routes_exact_match_only")
        expect(Probe.events == ["read", "remove", "update", "persist", "apply"]
            && NetworkKeychain.successfulWrites == 1, "delete.success.order")
        let absentSeed = [other.id: seed[other.id]!]
        hub = fresh(initial, absentSeed)
        expect(hub.deleteProxy(p.id) && hub.settings == deleted && NetworkKeychain.store == absentSeed
            && NetworkKeychain.calls(1, 0, 1), "delete.missing_password.is_not_read_error")
        hub = fresh(initial, seed)
        expect(hub.deleteProxy("missing") && hub.settings == initial && NetworkKeychain.store == seed
            && NetworkKeychain.calls(0, 0, 0) && hub.updateCalls == 0 && hub.applyCalls == 0,
            "delete.missing_id.idempotent")

        for (index, gates) in [(false, true), (true, false), (false, false)].enumerated() {
            hub = fresh(initial, seed)
            hub.settingsAvailable = gates.0; ProtectedDataGate.isAvailable = gates.1
            expect(!hub.saveProxy(revised, password: newSecret) && !hub.saveProxy(added, password: nil)
                && !hub.deleteProxy(p.id) && !hub.deleteProxy("missing"), "gate.\(index).refuses_all")
            expect(hub.settings == initial && NetworkKeychain.store == seed && NetworkKeychain.calls(0, 0, 0)
                && NetworkKeychain.successfulWrites == 0 && hub.updateCalls == 0 && hub.applyCalls == 0
                && hub.lastError != nil, "gate.\(index).zero_credential_access")
        }

        hub = fresh(initial, seed)
        expect(hub.saveProxy(revised, password: newSecret) && hub.settings.proxies == [revised, other]
            && NetworkKeychain.store[p.id] == newSecret && NetworkKeychain.store[other.id] == seed[other.id]
            && NetworkKeychain.calls(1, 1, 0) && hub.applyCalls == 2, "save.replace.success")

        for (operation, deleting) in [("read", false), ("set", false), ("read", true), ("remove", true)] {
            hub = fresh(initial, seed)
            NetworkKeychain.failures = [operation: [1]]
            let result = deleting ? hub.deleteProxy(p.id) : hub.saveProxy(revised, password: newSecret)
            let label = "keychain.\(deleting ? "delete" : "save").\(operation)"
            expect(!result, label + ".refused")
            expect(hub.settings == initial && NetworkKeychain.store == seed && hub.updateCalls == 0
                && hub.applyCalls == 0 && hub.lastError != nil && hub.logger.errors == 1
                && NetworkKeychain.successfulWrites == 0
                && NetworkKeychain.calls(1, operation == "set" ? 1 : 0, operation == "remove" ? 1 : 0),
                label + ".no_metadata_side_effect")
        }

        hub = fresh(initial, seed); hub.failMetadata = true
        expect(!hub.saveProxy(revised, password: newSecret), "rollback.save_existing.false")
        expect(hub.settings == initial && NetworkKeychain.store == seed && NetworkKeychain.calls(1, 2, 0)
            && NetworkKeychain.successfulWrites == 2 && hub.applyCalls == 0 && hub.persistAttempts == 1
            && hub.lastError != nil && Probe.events == ["read", "set", "update", "persist", "set"],
            "rollback.save_existing.restores_old_password")

        for (index, base) in [initial, NetworkSettings(proxies: [other])].enumerated() {
            // Existing metadata without a password AND completely new proxy insertion.
            let candidate = index == 0 ? revised : added
            hub = fresh(base, absentSeed); hub.failMetadata = true
            expect(!hub.saveProxy(candidate, password: newSecret) && hub.settings == base
                && NetworkKeychain.store == absentSeed && NetworkKeychain.calls(1, 1, 1)
                && hub.applyCalls == 0 && hub.persistAttempts == 1
                && Probe.events == ["read", "set", "update", "persist", "remove"],
                "rollback.save_without_prior_password.\(index).cleans_new_item")
        }
        hub = fresh(initial, seed); hub.failMetadata = true
        expect(!hub.saveProxy(revised, password: nil) && hub.settings == initial
            && NetworkKeychain.store == seed && NetworkKeychain.calls(0, 0, 0)
            && hub.applyCalls == 0 && hub.persistAttempts == 1, "rollback.nil_save.no_credential_access")

        hub = fresh(initial, seed); hub.failMetadata = true
        expect(!hub.deleteProxy(p.id), "rollback.delete.false")
        expect(hub.settings == initial && NetworkKeychain.store == seed && NetworkKeychain.calls(1, 1, 1)
            && NetworkKeychain.successfulWrites == 2 && hub.applyCalls == 0 && hub.persistAttempts == 1
            && Probe.events == ["read", "remove", "update", "persist", "set"],
            "rollback.delete.restores_password_and_all_routes")
        hub = fresh(initial, absentSeed); hub.failMetadata = true
        expect(!hub.deleteProxy(p.id) && hub.settings == initial && NetworkKeychain.store == absentSeed
            && NetworkKeychain.calls(1, 0, 2) && hub.applyCalls == 0,
            "rollback.delete_absent_password.remains_absent")

        // Rollback itself is best-effort: never assert atomic recovery when it also throws.
        hub = fresh(initial, seed); hub.failMetadata = true
        NetworkKeychain.failures = ["set": [2]]
        expect(!hub.saveProxy(revised, password: newSecret) && hub.settings == initial
            && NetworkKeychain.store[p.id] == newSecret && NetworkKeychain.calls(1, 2, 0)
            && NetworkKeychain.successfulWrites == 1 && hub.logger.errors == 2 && hub.applyCalls == 0,
            "rollback.restore_failure.stays_false_and_logs")
        hub = fresh(initial, seed); hub.failMetadata = true
        NetworkKeychain.failures = ["remove": [1]]
        expect(!hub.saveProxy(added, password: newSecret) && hub.settings == initial
            && NetworkKeychain.store[added.id] == newSecret && NetworkKeychain.calls(1, 1, 1)
            && NetworkKeychain.successfulWrites == 1 && hub.logger.errors == 2 && hub.applyCalls == 0,
            "rollback.cleanup_failure.stays_false_and_logs")
        hub = fresh(initial, seed); hub.failMetadata = true
        NetworkKeychain.failures = ["set": [1]]
        expect(!hub.deleteProxy(p.id) && hub.settings == initial && NetworkKeychain.store[p.id] == nil
            && NetworkKeychain.calls(1, 1, 1) && NetworkKeychain.successfulWrites == 1
            && hub.logger.errors == 2 && hub.applyCalls == 0,
            "rollback.delete_restore_failure.stays_false_and_logs")
        print("PASS network_proxy_persistence_complete")
    }
}
