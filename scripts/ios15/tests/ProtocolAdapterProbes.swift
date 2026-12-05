
// This file is appended to the verbatim private production classes, so the
// probes can drive real delegate callbacks without widening production access.
private final class ProtocolClientProbe: NSObject, URLProtocolClient {
    private let lock = NSLock()
    private var storedEvents: [String] = []
    var events: [String] { lock.lock(); defer { lock.unlock() }; return storedEvents }
    private func record(_ event: String) { lock.lock(); defer { lock.unlock() }; storedEvents.append(event) }
    var stopOnResponse = false
    func urlProtocol(_ p: URLProtocol, wasRedirectedTo request: URLRequest, redirectResponse: URLResponse) { record("redirect") }
    func urlProtocol(_ p: URLProtocol, cachedResponseIsValid cachedResponse: CachedURLResponse) { record("cache") }
    func urlProtocol(_ p: URLProtocol, didReceive response: URLResponse, cacheStoragePolicy policy: URLCache.StoragePolicy) {
        record("response")
        if stopOnResponse { p.stopLoading() }
    }
    func urlProtocol(_ p: URLProtocol, didLoad data: Data) { record("data") }
    func urlProtocolDidFinishLoading(_ p: URLProtocol) { record("finish") }
    func urlProtocol(_ p: URLProtocol, didFailWithError error: Error) { record("error") }
    func urlProtocol(_ p: URLProtocol, didReceive challenge: URLAuthenticationChallenge) { record("challenge") }
    func urlProtocol(_ p: URLProtocol, didCancel challenge: URLAuthenticationChallenge) { record("cancel-challenge") }
}

struct ProtocolAdapterProbeResult {
    let events: [String]
    let dispositions: [URLSession.ResponseDisposition]
}
struct ProtocolAuthProbeResult {
    let events: [String]
    let fetchCount: Int
    let resolutionReturned: Bool
    let duplicateRejected: Bool
}
enum ProtocolAdapterFixture {
    // Only failure or already-cancelled success: NEVER run a successful live
    // upload. The non-network scheme is an extra safeguard against test drift.
    static func delayedOAuth(stopBeforeResolution: Bool, success: Bool = false) -> ProtocolAuthProbeResult {
        precondition(!success || stopBeforeResolution)
        let client = ProtocolClientProbe(), box = TokenBox()
        let identifier = UUID().uuidString
        TokenBoxRegistry.shared.register(id: identifier, box: box)
        defer { TokenBoxRegistry.shared.deregister(id: identifier) }
        var request = URLRequest(url: URL(string: "fixture-no-network://auth/messages")!)
        request.httpMethod = "POST"
        request.httpBody = Data("{}".utf8)
        request.setValue(identifier, forHTTPHeaderField: "X-Minis-OAuth-UUID")
        let proto = OAuthURLProtocol(request: request, cachedResponse: nil, client: client)
        proto.startLoading()
        let fetchCount = box.fetchCount
        if stopBeforeResolution { proto.stopLoading() }
        let finished = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            box.resolve(success ? .success("synthetic-test-token") : .failure(URLError(.userAuthenticationRequired)))
            finished.signal()
        }
        let returned = finished.wait(timeout: .now() + 2) == .success
        let duplicateRejected = returned && !box.resolve(.failure(URLError(.cancelled)))
        proto.stopLoading()
        return .init(events: client.events, fetchCount: fetchCount,
                     resolutionReturned: returned, duplicateRejected: duplicateRejected)
    }

    static func missingOAuthProvider(stopFirst: Bool) -> [String] {
        let client = ProtocolClientProbe()
        let request = URLRequest(url: URL(string: "fixture-no-network://auth/missing")!)
        let proto = OAuthURLProtocol(request: request, cachedResponse: nil, client: client)
        if stopFirst { proto.stopLoading() }
        proto.startLoading()
        proto.startLoading()
        proto.stopLoading()
        return client.events
    }

    static func exercise(_ name: String, stopFirst: Bool, stopOnResponse: Bool = false,
                         error: Bool = false) -> ProtocolAdapterProbeResult {
        let client = ProtocolClientProbe()
        client.stopOnResponse = stopOnResponse
        let request = URLRequest(url: URL(string: "https://fixture.invalid/v1/messages")!)
        let proto: URLProtocol
        let delegate: URLSessionDataDelegate
        switch name {
        case "oauth":
            let object = OAuthURLProtocol(request: request, cachedResponse: nil, client: client)
            proto = object; delegate = object
        case "eager":
            let object = EagerStreamingURLProtocol(request: request, cachedResponse: nil, client: client)
            proto = object; delegate = object
        default:
            let object = DualAuthURLProtocol(request: request, cachedResponse: nil, client: client)
            proto = object; delegate = object
        }
        let session = URLSession(configuration: .ephemeral)
        // Never resumed: callbacks below are synthetic, no DNS/HTTP executes.
        let task = session.dataTask(with: request)
        defer { task.cancel(); session.invalidateAndCancel() }
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [:])!
        if stopFirst { proto.stopLoading() }
        var dispositions: [URLSession.ResponseDisposition] = []
        delegate.urlSession?(session, dataTask: task, didReceive: response) { dispositions.append($0) }
        delegate.urlSession?(session, dataTask: task, didReceive: Data("data: {}\n\n".utf8))
        delegate.urlSession?(session, task: task, didCompleteWithError: error ? URLError(.timedOut) : nil)
        delegate.urlSession?(session, task: task, didCompleteWithError: nil)
        delegate.urlSession?(session, dataTask: task, didReceive: Data("late".utf8))
        proto.stopLoading()
        return .init(events: client.events, dispositions: dispositions)
    }
}
