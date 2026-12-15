import Foundation

// Fixture-only routing boundary. URLSession configuration/delegate lifetimes are
// real; the app's proxy runtime is deliberately absent. These declarations do
// not replace any production request builder, protocol or cancellation logic.
enum NetworkSessionFactory {
    static let tagHeader = "X-Minis-Net-Tag"
    @TaskLocal static var ambientTag = "default"
    static func tag(forProvider id: String) -> String { "prov:\(id)" }
    static func withProvider<R>(_ id: String, _ operation: () async throws -> R) async rethrows -> R {
        try await $ambientTag.withValue(tag(forProvider: id), operation: operation)
    }
    static func plain(tag: String = ambientTag) -> URLSession { .shared }
    static func apply(_ config: URLSessionConfiguration, tag: String) -> Bool? { nil }
    static func makeSession(tag: String, config: URLSessionConfiguration,
                            delegate: URLSessionDelegate? = nil, delegateQueue: OperationQueue? = nil) -> URLSession {
        URLSession(configuration: config, delegate: delegate, delegateQueue: delegateQueue)
    }
    static func session(_ purpose: String, tag: String,
                        make: () -> URLSessionConfiguration,
                        onCreate: (URLSession) -> Void = { _ in }) -> URLSession {
        let session = URLSession(configuration: make())
        onCreate(session)
        return session
    }
}
