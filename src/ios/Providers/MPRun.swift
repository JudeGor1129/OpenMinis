import Foundation
import WebKit
import CryptoKit

@_silgen_name("MPComputerCall") private func mpCall(_ p: UnsafePointer<CChar>) -> UnsafeMutablePointer<CChar>?
enum MPNative {
    static func call(_ args: MPObject) async throws -> Any {
        let data = try JSONSerialization.data(withJSONObject: args)
        let json = String(decoding: data, as: UTF8.self)
        let reply: Data = try await withCheckedThrowingContinuation { c in
            DispatchQueue.global(qos: .userInitiated).async {
                guard let ptr = json.withCString({ mpCall($0) }) else { c.resume(throwing: MPFailure()); return }
                defer { free(ptr) }
                c.resume(returning: Data(bytes: ptr, count: strlen(ptr)))
            }
        }
        let result = try JSONSerialization.jsonObject(with: reply, options: .fragmentsAllowed)
        if (result as? MPObject)?["error"] != nil { throw MPFailure() }
        return result
    }
}

// Workers have neither a DOM nor native object access. Disable direct networking;
// provider code is passed as a structured argument, never interpolated into HTML.
@MainActor final class MPRun: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
    let profile: MPProfile, instance: String
    private let nonce = UUID().uuidString, token = UUID().uuidString
    private var web: WKWebView?, page: WKWebView?
    private var waiting: CheckedContinuation<Void, Error>?
    private var timer: Task<Void, Never>?
    private var input: MPObject = [:], inspect = false, stopping = false
    private var onValue: ((Any) throws -> Void)?
    private var pipes: [String: MPReader] = [:]
    private let session = MPNoRedirect.session()
    private var storeKey: String { "mp-store-" + instance + profile.digest }
    private var requests = 0, bytes = 0
    private var ready: CheckedContinuation<Void, Error>?
    private var native = false
    init(_ profile: MPProfile, _ instance: String = UUID().uuidString) {
        self.profile = profile; self.instance = instance
    }
    private static let html = """
    <!doctype html><meta http-equiv="Content-Security-Policy" content="default-src 'none'; script-src 'unsafe-inline' 'unsafe-eval' blob:; worker-src blob:; child-src blob:; connect-src 'none'">
    <script>
    let w;
    function boot(source,params){
      const url=URL.createObjectURL(new Blob([source],{type:'text/javascript'}));
      w=new Worker(url);
      const send=m=>window.webkit.messageHandlers.provider.postMessage(JSON.stringify(m));
      w.onmessage=e=>send(e.data); w.onerror=()=>send({failed:true});w.postMessage(params);
    }
    </script>
    """
    func start(_ op: String, req: MPObject = [:], timeout: Int = 180, yield: @escaping (Any) throws -> Void) async throws {
        try Task.checkCancellation()
        inspect = op == "inspect"
        guard !profile.source.isEmpty, profile.source.utf8.count <= 262144 else { throw MPFailure() }
        input = ["source":profile.source, "op":op, "req":req, "instance":instance,
                 "app":["platform":"ios", "osVersion":UIDevice.current.systemVersion, "memoryMB":Int(ProcessInfo.processInfo.physicalMemory >> 20)] as MPObject]
        if !inspect {
            try profile.validate()
            guard let m = profile.manifest, m.computer == ["exec","terminal","test"].contains(op) else { throw MPFailure() }
            input["id"] = m.id; input["computer"] = m.computer; input["config"] = profile.config; input["format"] = m.format
            if let store = ProviderKeychainHelper.definitionKey(instanceId: storeKey) {
                input["store"] = try? JSONSerialization.jsonObject(with: Data(store.utf8))
            }
            if profile.ssh || profile.micro {
                _ = try await MPNative.call(["op":"init", "id":nonce, "token":token]); native = true
                input["token"] = token; input["names"] = ["minis-info", "apple-time"]
            }
        }
        onValue = yield
        let cfg = WKWebViewConfiguration(); cfg.websiteDataStore = .nonPersistent()
        cfg.userContentController.add(self, name: "provider")
        let w = WKWebView(frame: .zero, configuration: cfg); web = w; w.navigationDelegate = self
        try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                waiting = c
                timer = Task { [weak self] in
                    do { try await Task.sleep(nanoseconds: UInt64(min(max(timeout,1),86400)) * 1_000_000_000) } catch { return }
                    self?.stop()
                }
                if Task.isCancelled { stop() } else { w.loadHTMLString(Self.html, baseURL: nil) }
            }
        }, onCancel: { Task { @MainActor in self.stop() } })
    }
    func write(_ line: String) { post(["input":line]) }
    func stop() {
        guard waiting != nil, !stopping else { return }
        stopping = true; post(["abort":true])
        Task { try? await Task.sleep(nanoseconds: 1_800_000_000); finish(CancellationError()) }
    }
    private func finish(_ error: Error? = nil) {
        guard let c = waiting else { return }
        waiting = nil; timer?.cancel(); timer = nil; session.invalidateAndCancel(); pipes.removeAll()
        web?.configuration.userContentController.removeScriptMessageHandler(forName: "provider")
        web?.stopLoading(); web = nil; page?.stopLoading(); page = nil; onValue = nil
        ready?.resume(throwing: MPFailure()); ready = nil
        if native { let id = nonce; Task { _ = try? await MPNative.call(["op":"shutdown", "id":id]) } }
        if stopping { c.resume(throwing: CancellationError()) } else if let error { c.resume(throwing: error) } else { c.resume() }
    }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { finish(MPFailure("脚本进程已结束。")) }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        if webView === page { ready?.resume(); ready = nil; return }
        do {
            let source = try MPProfile.resource("worker.js")
            webView.callAsyncJavaScript("boot(source,params)", arguments: ["source":source,"params":input], in:nil, in:.page) { [weak self] result in
                if case .failure = result { self?.finish(MPFailure()) }
            }
        } catch { finish(error) }
    }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { finish(MPFailure()) }
    private func post(_ data: MPObject) {
        web?.callAsyncJavaScript("w.postMessage(data)", arguments:["data":data], in:nil, in:.page, completionHandler:nil)
    }
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.webView === web, waiting != nil, let text = message.body as? String, text.utf8.count <= 16_777_216,
              let msg = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? MPObject else { finish(MPFailure()); return }
        if msg["done"] as? Bool == true { if !stopping { finish() }; return }
        if msg["failed"] as? Bool == true {
            let status = msg["status"] as? Int ?? 0
            if !stopping { finish(status > 0 ? MPFailure("HTTP \(status)") : MPFailure()) }; return
        }
        guard let seq = msg["seq"] as? Int, let method = msg["method"] as? String, let args = msg["payload"] as? MPObject else { finish(MPFailure()); return }
        if method == "emit" {
            bytes += text.utf8.count
            do {
                guard bytes <= 32_000_000, let value = args["value"] else { throw MPFailure() }
                try onValue?(value); post(["seq":seq,"result":true])
            } catch { finish(error) }
            return
        }
        guard !inspect else { finish(MPFailure()); return }
        Task {
            do { let v = try await handle(method,args); post(["seq":seq,"result":v]) }
            catch { post(["seq":seq,"error":true]) }
        }
    }
    private func handle(_ method: String, _ args: MPObject) async throws -> Any {
        guard waiting != nil else { throw MPFailure() }
        switch method {
        case "hash":
            let b = Data((args["s"] as? String ?? "").utf8)
            if let key = args["key"] as? String { return HMAC<SHA256>.authenticationCode(for: b, using: SymmetricKey(data: Data(key.utf8))).map { String(format:"%02x", $0) }.joined() }
            return SHA256.hash(data:b).map { String(format:"%02x", $0) }.joined()
        case "store":
            let data = try JSONSerialization.data(withJSONObject:args)
            guard data.count <= 65536, ProviderKeychainHelper.storeNewDefinitionKey(String(decoding:data,as:UTF8.self), instanceId:storeKey, replace:true) else { throw MPFailure() }
            return true
        case "fetch": return try await fetch(args)
        case "line":
            guard let k = args["handle"] as? String, let stream = pipes.removeValue(forKey:k) else { throw MPFailure() }
            if let line = try await stream.line() { pipes[k] = stream; return line }; return NSNull()
        case "ssh" where profile.ssh:
            var a = args
            a["id"] = nonce
            if args["op"] as? String == "connect" {
                for k in ["host","user","password","privateKey"] { a[k] = profile.config[k] }
                a["port"] = Int(profile.config["port"] ?? "22") ?? 22; a["pin"] = profile.pin
            }
            return try await MPNative.call(a)
        case "phone" where profile.micro:
            guard let k = args["op"] as? String, let op = ["connect":"pipe","read":"read","write":"writePipe","end":"end","close":"closePipe"][k] else { throw MPFailure() }
            return try await MPNative.call(["op":op,"channel":args["id"] as? String ?? "","data":args["data"] as? String ?? "","id":nonce])
        case "browser" where profile.micro: return try await browser(args)
        default: throw MPFailure()
        }
    }
    private func fetch(_ a: MPObject) async throws -> MPObject {
        requests += 1
        guard requests <= 64, let url = URL(string:a["url"] as? String ?? ""), profile.permits(url), !profile.ssh else { throw MPFailure() }
        var r = URLRequest(url:url); r.httpMethod = a["method"] as? String ?? "GET"
        guard ["GET","POST","PUT","DELETE","PATCH"].contains(r.httpMethod ?? "") else { throw MPFailure() }
        if let ms = a["timeout"] as? Int { r.timeoutInterval = Double(min(180000,max(ms,500)))/1000 }
        if let body = a["body"] {
            r.httpBody = try (body as? String).map { Data($0.utf8) } ?? JSONSerialization.data(withJSONObject:body,options:.fragmentsAllowed)
            r.setValue("application/json",forHTTPHeaderField:"Content-Type")
        }
        for (k,v) in a["headers"] as? [String:String] ?? [:] {
            guard k.range(of:"^[A-Za-z0-9-]+$",options:.regularExpression) != nil, !["host","content-length","connection","transfer-encoding","cookie","proxy-authorization"].contains(k.lowercased()), v.rangeOfCharacter(from:.controlCharacters) == nil else { throw MPFailure() }
            r.setValue(v, forHTTPHeaderField:k)
        }
        let (stream,res) = try await session.bytes(for:r)
        guard let response = res as? HTTPURLResponse else { throw MPFailure() }
        var out: MPObject = ["status":response.statusCode]
        if a["stream"] as? Bool == true {
            let id = UUID().uuidString; pipes[id] = MPReader(stream); out["handle"] = id
        } else { out["text"] = try await MPReader.text(stream,limit:4194304) }
        return out
    }
    private func browser(_ a: MPObject) async throws -> Any {
        let op = a["op"] as? String ?? ""
        if op == "open" {
            if page != nil { return ["reused":true] }
            let root = try FileManager.default.url(for:.cachesDirectory,in:.userDomainMask,appropriateFor:nil,create:true)
            var params = a; params["op"] = "browser"; params["id"] = nonce; params["root"] = root.appendingPathComponent("MinisEmulator").path
            guard let reply = try await MPNative.call(params) as? MPObject, let address = reply["url"] as? String, let url = URL(string:address), waiting != nil else { throw MPFailure() }
            let cfg = WKWebViewConfiguration()
            let bridge = """
            const queues=new Map();globalThis.minis={post:async(k,v)=>{const q=queues.get(k);if(!q||q.items.length>128)return false;if(q.next){q.next(v);q.next=null;}else q.items.push(v);return true;}};
            globalThis.mpRead=(op,k)=>{if(op==='subscribe'){queues.set(k,{items:[]});return true;}const q=queues.get(k);if(!q)return null;if(op==='unsubscribe'){if(q.next)q.next(null);queues.delete(k);return true;}if(q.items.length)return q.items.shift();return new Promise(r=>q.next=r);};
            """
            cfg.userContentController.addUserScript(WKUserScript(source:bridge,injectionTime:.atDocumentStart,forMainFrameOnly:true))
            let w = WKWebView(frame:.zero,configuration:cfg); page = w; w.navigationDelegate = self
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void,Error>) in ready = c; w.load(URLRequest(url:url)) }
            return ["reused":false]
        }
        if op == "alive" { return page != nil }
        guard let w = page else { throw MPFailure() }
        if op == "close" { page = nil; w.stopLoading(); return true }
        let code = op == "eval" ? "return await eval(code)" : "return await mpRead(op,channel)"
        return try await w.callAsyncJavaScript(code, arguments:a, in:nil, in:.page) ?? NSNull()
    }
}

private final class MPReader {
    private var it: URLSession.AsyncBytes.AsyncIterator
    init(_ bytes: URLSession.AsyncBytes) { it = bytes.makeAsyncIterator() }
    func line() async throws -> String? {
        var data = Data()
        while let byte = try await it.next() {
            if byte == 10 { return String(decoding:data,as:UTF8.self) }
            if byte != 13 { data.append(byte) }
            guard data.count < 2_097_152 else { throw MPFailure() }
        }
        return data.isEmpty ? nil : String(decoding:data,as:UTF8.self)
    }
    static func text(_ bytes: URLSession.AsyncBytes, limit: Int) async throws -> String {
        var data = Data()
        for try await byte in bytes { guard data.count < limit else { throw MPFailure() }; data.append(byte) }
        guard let text = String(data:data,encoding:.utf8) else { throw MPFailure() }; return text
    }
}

extension MPRun {
    static func download(_ link: String) async throws -> String {
        guard let u = URL(string:link), u.scheme == "https", u.host != nil, u.user == nil, u.password == nil else { throw MPFailure() }
        let s = MPNoRedirect.session(); defer { s.invalidateAndCancel() }
        let (bytes,response) = try await s.bytes(from:u)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw MPFailure() }
        return try await MPReader.text(bytes,limit:262144)
    }
    static func models(_ profile: MPProfile, id: String) async throws -> [LLMModel] {
        var result: [LLMModel] = []
        try await MPRun(profile,id).start("models") { value in
            guard let items = value as? [MPObject], items.count <= 10000 else { throw MPFailure() }
            var seen = Set<String>()
            for m in items {
                guard let key = m["id"] as? String, !key.isEmpty, key.utf8.count <= 512 else { throw MPFailure() }
                if seen.insert(key).inserted { result.append(LLMModel(id:key,displayName:m["name"] as? String ?? key,provider:"JavaScript",modalityOverride:.textOnly)) }
            }
        }
        guard !result.isEmpty else { throw MPFailure("模型列表为空") }; return result
    }
    nonisolated static func stream(_ p: MPProfile, id: String, body: MPObject) -> AsyncThrowingStream<String,Error> {
        AsyncThrowingStream { c in
            let t = Task { @MainActor in
                do {
                    guard try MPProfile.load(id).digest == p.digest else { throw MPFailure() }
                    try await MPRun(p,id).start("send", req:["body":body], timeout:600) { part in
                        guard let obj = part as? MPObject, obj["error"] == nil else { throw MPFailure() }
                        let data = try JSONSerialization.data(withJSONObject:obj)
                        c.yield("data: " + String(decoding:data,as:UTF8.self))
                    }
                    c.yield("data: [DONE]"); c.finish()
                } catch { c.finish(throwing:error) }
            }
            c.onTermination = { _ in t.cancel() }
        }
    }
}
