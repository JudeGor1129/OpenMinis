import Foundation
import CryptoKit
import WebKit

typealias MPObject = [String: Any]
struct MPFailure: LocalizedError, Equatable {
    let message: String
    init(_ text: String = "Provider 无法运行。请检查定义、权限、连接与配置。") { message = text }
    var errorDescription: String? { message }
    static let invalidConfiguration = MPFailure("本机没有可用的 JavaScript 定义，请重新添加。")
}
struct MPManifest: Codable {
    struct Field: Codable {
        let key, type, label, initial: String
        let help: String?, required: Bool?, options: [String]?
    }
    let id, name, version, capabilities: String
    let computer, terminal: Bool
    let format: String?
    let fields: [Field]
}
struct MPProfile: Codable {
    var source: String
    var origin: String
    var manifest: MPManifest?
    var config: [String:String] = [:]
    var pin = ""
    var endpoint = ""
    var digest: String { SHA256.hash(data: Data(source.utf8)).map { String(format: "%02x", $0) }.joined() }
    var ssh: Bool { digest == "62c7f09e465152832698227e16a357e45d30a4f6b47af7c2e724f5965cbec066" }
    var micro: Bool { digest == "0fe12c80aeeb83e799b662af6461e1b1585fc14f9b22d1d25db88f6fb5d4adcf" }
    var server: String { config["baseURL"] ?? config["url"] ?? endpoint }
    var encoded: String { get throws { String(decoding: try JSONEncoder().encode(self), as: UTF8.self) } }
    static func load(_ id: String) throws -> Self {
        guard let json = ProviderKeychainHelper.definitionKey(instanceId: id) else { throw MPFailure.invalidConfiguration }
        let p = try JSONDecoder().decode(Self.self, from: Data(json.utf8))
        try p.validate()
        return p
    }
    func validate() throws {
        guard let m = manifest, !source.isEmpty, source.utf8.count <= 262144, m.fields.count <= 64,
              Set(m.fields.map(\.key)).count == m.fields.count, m.computer || ["openai-chat", "openai-responses"].contains(m.format ?? "") else { throw MPFailure.invalidConfiguration }
        for f in m.fields {
            let v = config[f.key] ?? ""
            guard f.required != true || !v.isEmpty, f.type != "select" || f.options?.contains(v) == true,
                  f.type != "number" || v.isEmpty || Double(v)?.isFinite == true else { throw MPFailure("请检查字段：" + f.label) }
        }
        if ssh { guard !pin.isEmpty else { throw MPFailure("请先核对 SSH 指纹。") }; return }
        if micro { return }
        guard let u = URL(string: server), u.query == nil, u.fragment == nil, permits(u) else { throw MPFailure("请输入 HTTPS 地址。仅内置 Ollama 允许私有 IPv4 局域网 HTTP。") }
    }
    func permits(_ u: URL) -> Bool {
        guard let h = u.host?.lowercased(), !h.isEmpty, u.user == nil, u.password == nil, !h.hasSuffix("localhost"), !h.hasPrefix("127."), h != "::1", h != "[::1]", h != "0.0.0.0" else { return false }
        if micro { return u.scheme == "https" && ["raw.githubusercontent.com","cdn.jsdelivr.net","fastly.jsdelivr.net","dl-cdn.alpinelinux.org"].contains(h) }
        guard let target = URL(string: server), target.host?.lowercased() == h, u.port == target.port, u.scheme == target.scheme else { return false }
        if u.scheme == "https" { return true }
        let ip = h.components(separatedBy: ".").compactMap { UInt8($0) }
        return digest == "89aa14000fee945029855e90a8cef1d01d388c910de2bd8f8d83d0897f6a87a7" && u.scheme == "http" && ip.count == 4 && ip.map { String($0) }.joined(separator: ".") == h && (ip[0] == 10 || (ip[0] == 192 && ip[1] == 168) || (ip[0] == 172 && (16...31).contains(ip[1])))
    }
    static func resource(_ path: String) throws -> String {
        guard let root = Bundle.main.resourceURL else { throw MPFailure() }
        return try String(contentsOf: root.appendingPathComponent("MinisProviders/" + path), encoding: .utf8)
    }
}

// Only an opaque receipt is committed with the parent. Legacy JSON is never interpreted as code.
struct MPReceipt: Equatable, Sendable {
    let rawJSON: Data
    init(_ p: MPProfile) { rawJSON = Data(("js-v1:" + p.digest).utf8) }
}

final class MPNoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
    static func session() -> URLSession {
        let c = URLSessionConfiguration.ephemeral
        c.urlCredentialStorage = nil; c.httpCookieStorage = nil; c.urlCache = nil
        c.timeoutIntervalForRequest = 120
        return URLSession(configuration: c, delegate: MPNoRedirect(), delegateQueue: nil)
    }
}
