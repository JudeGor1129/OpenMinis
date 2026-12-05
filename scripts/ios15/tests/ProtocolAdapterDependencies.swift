import Foundation

// Signatures only for unrelated app/SDK services. The three URLProtocol
// classes and ProtocolLoadLifetime are copied verbatim from production.
struct FixtureLogger {
    func info(_ value: String) {}
    func error(_ value: String) {}
    func debug(_ value: String) {}
}
private let logger = FixtureLogger()
final class CapturedAPIRequest {}
final class LastAPIRequestBody {
    static let shared = LastAPIRequestBody()
    func set(_ text: String) -> CapturedAPIRequest { CapturedAPIRequest() }
    func setRequestMeta(url: String?, method: String?, headers: [String: String]?, on: CapturedAPIRequest?) {}
    func setHTTPResponse(statusCode: Int, headers: [String: String], on: CapturedAPIRequest?) {}
    func appendResponseBody(_ text: String, on: CapturedAPIRequest?) {}
}
final class LastAPIErrorBody {
    static let shared = LastAPIErrorBody()
    func set(_ text: String, statusCode: Int) {}
}
final class AgentRequestTrace {
    static let shared = AgentRequestTrace()
    func step(_ name: String, detail: String) {}
    func setHTTPResponse(status: Int, body: String?) {}
    func finish(error: String) {}
}
// Controlled test-only auth callback; no credentials or external HTTP. The
// real TokenBox task/provider implementation is NOT exercised by this stub.
final class TokenBox {
    private let lock = NSLock()
    private var callback: ((Result<String, Error>) -> Void)?
    private(set) var fetchCount = 0
    func fetchToken(completion: @escaping (Result<String, Error>) -> Void) {
        lock.lock()
        fetchCount += 1
        callback = completion
        lock.unlock()
    }
    @discardableResult
    func resolve(_ result: Result<String, Error>) -> Bool {
        lock.lock()
        let pending = callback
        callback = nil
        lock.unlock()
        guard let pending else { return false }
        pending(result)
        return true
    }
}
final class TokenBoxRegistry {
    static let shared = TokenBoxRegistry()
    private let lock = NSLock()
    private var boxes: [String: TokenBox] = [:]
    func register(id: String, box: TokenBox) { lock.lock(); defer { lock.unlock() }; boxes[id] = box }
    func deregister(id: String) { lock.lock(); defer { lock.unlock() }; boxes.removeValue(forKey: id) }
    func box(for id: String) -> TokenBox? { lock.lock(); defer { lock.unlock() }; return boxes[id] }
}
enum ClaudeCLIMimicry { static func apply(to request: NSMutableURLRequest) {} }
func readRequestBodyData(from request: NSMutableURLRequest) -> Data? { request.httpBody }
enum RequestBodyPatcher {
    static func materializeBodyStream(_ request: NSMutableURLRequest) {}
    static func normalizeKeyOrder(in request: NSMutableURLRequest) {}
    static func stampRequestToken(onto request: NSMutableURLRequest) {}
    static func injectToolsCacheControl(into request: NSMutableURLRequest) {}
    static func injectEagerInputStreaming(into request: NSMutableURLRequest) {}
    static func injectUserAskNestedRequirements(into request: NSMutableURLRequest) {}
    static func patchToolResultsWithImages(into request: NSMutableURLRequest) {}
    static func injectCacheTTL(into request: NSMutableURLRequest) {}
    static func injectThinkingConfig(into request: NSMutableURLRequest) {}
    static func injectThinkingBlocksForCompatProxy(into request: NSMutableURLRequest) {}
}
