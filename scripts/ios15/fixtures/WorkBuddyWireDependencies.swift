import Foundation
import Combine

#if os(macOS)
// Compile the unchanged iOS-only kernel query in this macOS fixture. The wire
// cases are small (<4 MiB), so reaching this hardware boundary is a fixture
// scope violation, NOT permission to bypass production memory protection.
func os_proc_available_memory() -> Int {
    preconditionFailure("Wire fixture must not query iOS process memory headroom")
}
#endif

// Fixture-only application service boundaries. The complete production
// OpenAIProvider, WorkBuddyGlobalAPI, context, errors and OAuth manager are
// compiled unchanged; no request/body/header/error/context implementation lives
// here. Unexpected use of account/network services must fail, not authenticate.
func AppLocalized(_ text: String) -> String { text }
enum ProviderType {
    case openAI, openAIResponses, anthropic, gemini, antigravity, openRouter
    case xAI, kimiCode, githubCopilot, workBuddy, workBuddyGlobal, customAdapter, unsupported

    var defaultModality: ModelModality {
        preconditionFailure("Wire fixture must not consult application capability defaults")
    }
}
enum ProviderCredential { case apiKey, oauth }
struct ProviderInstance {
    let id: String
    var isEnabled = true
    var credentialType: ProviderCredential = .oauth
    var customBaseURL: String? = nil
    var providerType: ProviderType = .workBuddyGlobal
}
enum ProviderKeychainHelper {
    static func loadOAuthString(instanceId: String, account: String, caller: String = #function) -> String? {
        preconditionFailure("Wire fixture must not read stored credentials")
    }
    static func notifyAuthChanged(instanceId: String) {
        preconditionFailure("Wire fixture must not mutate account state")
    }
}
@MainActor final class ProviderConfigStore {
    static let shared = ProviderConfigStore()
    var instances: [ProviderInstance] = []
    func instance(for id: String) -> ProviderInstance? {
        preconditionFailure("Wire fixture must not resolve stored accounts")
    }
}

// Logging/capture are intentionally inert: ordinary non-Global builder controls
// exercise DEBUG capture too, but must not persist bodies or invoke app services.
struct AppLogger {
    let category: String
    func debug(_ message: String) {}
    func info(_ message: String) {}
    func warning(_ message: String) {}
    func error(_ message: String) {}
}
final class CapturedAPIRequest: @unchecked Sendable {}
final class LastAPIRequestBody: @unchecked Sendable {
    static let shared = LastAPIRequestBody()
    @discardableResult
    func set(_ body: String?, provider: String = "Anthropic", tag: String? = nil) -> CapturedAPIRequest? { nil }
    func setRequestMeta(url: String?, method: String?, headers: [String: String]?) {}
    func setHTTPResponse(statusCode: Int, headers: [String: String]?) {}
    func appendResponseBody(_ chunk: String) {}
}

// These unrelated service APIs are needed to compile entire production files.
// They are not substitutes for model enrichment or network session management;
// reaching them means this request-only fixture accidentally crossed its scope.
enum ModelsDevAPI {
    static func enrichModel(_ model: LLMModel) -> LLMModel {
        preconditionFailure("Wire fixture must not load the application model catalog")
    }
}
final class LLMSessionRegistry: @unchecked Sendable {
    static let shared = LLMSessionRegistry()
    func register(_ session: URLSession) {
        preconditionFailure("Wire fixture must not initialize a transport session")
    }
}
