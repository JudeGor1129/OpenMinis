import Foundation
import CryptoKit
import SwiftUI

struct PluginSource: Identifiable, Codable, Equatable {
    let address: String
    let key: String
    var id: String { address }
    var label: String { (URL(string: address)?.host ?? address) + " · " + String(key.prefix(12)) }
    static let invalid = PluginFailure("E_SOURCE", "需要 HTTPS 目录、有效的 Ed25519 公钥和同源文件。")
    static let signature = PluginFailure("E_SIGNATURE", "目录签名、包摘要或包身份不匹配，已拒绝。")
    func validate() throws -> (URL, Curve25519.Signing.PublicKey) {
        guard address.utf8.count <= 1024, let url = URL(string: address), url.scheme == "https", url.host != nil,
              url.user == nil, url.password == nil, url.fragment == nil, url.query == nil,
              let bytes = Data(base64Encoded: key), bytes.count == 32,
              let pk = try? Curve25519.Signing.PublicKey(rawRepresentation: bytes) else { throw Self.invalid }
        return (url, pk)
    }
    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
    }
    private func fetch(_ url: URL) async throws -> Data {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil; config.urlCredentialStorage = nil; config.urlCache = nil
        config.timeoutIntervalForResource = 25
        let session = URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (stream, response) = try await session.bytes(from: url)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              http.url == url, response.expectedContentLength <= 262144 else { throw Self.invalid }
        var data = Data()
        for try await byte in stream {
            guard data.count < 262144 else { throw PluginFailure.limit }
            data.append(byte)
        }
        return data
    }
    struct Listing: Decodable, Identifiable {
        let id, name, version, sha256: String
        var filename: String { id + "-" + version + ".minisplugin" }
    }
    struct Envelope: Decodable { let payload, signature: Data }
    func listings() async throws -> [Listing] {
        let (url, pk) = try validate()
        let raw = try await fetch(url)
        try PluginArchive.checkKeys(Array(raw))
        let envelope = try JSONDecoder().decode(Envelope.self, from: raw)
        guard pk.isValidSignature(envelope.signature, for: envelope.payload) else { throw Self.signature }
        try PluginArchive.checkKeys(Array(envelope.payload))
        let items = try JSONDecoder().decode([Listing].self, from: envelope.payload)
        guard items.count <= 100, Set(items.map(\.id)).count == items.count else { throw Self.invalid }
        for item in items {
            guard item.id.range(of: #"\A[a-z][a-z0-9]{1,11}[.][a-z][a-z0-9]{1,11}\z"#, options: .regularExpression) != nil,
                  item.version.range(of: #"\A[0-9]{1,4}[.][0-9]{1,4}[.][0-9]{1,4}\z"#, options: .regularExpression) != nil,
                  item.sha256.utf8.count == 64, item.sha256.allSatisfy(\.isHexDigit), !item.name.isEmpty, PluginManifest.validText(item.name, 64) else { throw Self.invalid }
        }
        return items
    }
    func preview(_ item: Listing) async throws -> PluginPreview {
        let (url, _) = try validate()
        let raw = try await fetch(url.deletingLastPathComponent().appendingPathComponent(item.filename))
        guard PluginDisk.hash(raw) == item.sha256 else { throw Self.signature }
        let data = try PluginArchive.manifest(from: raw)
        let m = try PluginManifest.parse(data)
        guard m.name == item.name, m.id == item.id, m.version == item.version else { throw Self.signature }
        return PluginPreview(manifest: m, data: data, provenance: "目录签名已验证 · " + label)
    }
}

extension PluginCenter {
    func rollbackPreview(_ historic: PluginEntry) throws -> PluginPreview {
        guard let original = index.history?[historic.id]?.first(where: { $0.digest == historic.digest }) else { throw PluginFailure.stale }
        let data = try PluginDisk.read(disk.package(original), limit: 65536)
        guard PluginDisk.hash(data) == original.digest else { throw PluginFailure.stale }
        let m = try PluginManifest.parse(data)
        guard m.id == original.id, m.version == original.version else { throw PluginFailure.stale }
        return PluginPreview(manifest: m, data: data, provenance: original.provenance)
    }
    // Presets remember versions, not grants. Applying one may only narrow the
    // user's existing approvals. Explicitly revoked grants stay revoked.
    func preset(_ name: String, save: Bool = false, delete: Bool = false) throws {
        var next = index, all = index.presets ?? [:]
        if delete { all[name] = nil }
        else if save {
            guard !name.isEmpty, name.utf8.count <= 64, all.count < 20, all[name] == nil else { throw PluginFailure.limit }
            all[name] = index.entries.filter { $0.value.enabledSomewhere }.mapValues(\.digest)
        } else {
            guard let selected = all[name] else { throw PluginFailure.stale }
            for (id, digest) in selected {
                guard let e = index.entries[id], e.digest == digest, !e.grants.isEmpty, !e.isolated,
                      e.global || !e.groups.isEmpty else { throw PluginFailure.stale }
            }
            for id in index.entries.keys { next.entries[id]?.enabled = selected[id] != nil }
            try validateCombination(next)
        }
        next.presets = all; try commit(next)
    }
    func validateCombination(_ next: PluginIndex) throws {
        let items = next.entries.values.filter(\.enabledSomewhere)
        var count = 0
        for a in items {
            let m = try disk.manifest(a)
            guard Set(m.permissions).subtracting(["model"]).isSubset(of: a.grants) else { throw PluginFailure.stale }
            if a.grants.contains("model") { count += m.tools.count }
            for b in items where b.id < a.id && (a.global || b.global || !a.groups.isDisjoint(with: b.groups)) {
                let other = try disk.manifest(b)
                guard m.handoff == nil || other.handoff == nil else { throw PluginFailure.handoffConflict }
                guard Set(m.commands.map(\.name)).isDisjoint(with: other.commands.map(\.name)),
                      Set(m.tools.map(\.name)).isDisjoint(with: other.tools.map(\.name)) else {
                    throw PluginFailure("E_CONFLICT", "预设内有重名命令或工具。")
                }
            }
        }
        guard items.count <= 24, count <= 24 else { throw PluginFailure.limit }
    }
}

@MainActor
struct PluginMarket: View {
    @ObservedObject private var center = PluginCenter.shared
    @State private var address = ""
    @State private var key = ""
    @State private var filter = ""
    @State private var busy = false
    @State private var source: PluginSource?
    @State private var results = [PluginSource.Listing]()
    @State private var preview: PluginPreview?
    @State private var message = ""
    func change(_ value: PluginSource, remove: Bool) {
        do {
            var next = center.index
            var sources = next.sources ?? []
            if remove {
                sources.removeAll { $0 == value }
                if source == value { results = []; source = nil }
            } else {
                _ = try value.validate()
                guard sources.count < 16, !sources.contains(where: { $0.address == value.address }) else { throw PluginSource.invalid }
                sources.append(value)
            }
            next.sources = sources; try center.commit(next)
            key = ""; address = ""; message = ""
        } catch { message = error.localizedDescription }
    }
    func request(_ s: PluginSource, _ item: PluginSource.Listing? = nil) {
        guard !busy else { return }
        busy = true; message = ""
        Task {
            defer { busy = false }
            do {
                if let item {
                    let checked = try await s.preview(item)
                    guard center.index.sources?.contains(s) == true else { throw PluginFailure.stale }
                    preview = checked
                }
                else { results = []; results = try await s.listings(); source = s }
            } catch { message = error is PluginFailure ? error.localizedDescription : "读取失败，请检查网络与目录格式。" }
        }
    }
    var body: some View {
        List {
            Section {
                TextField("HTTPS 目录地址", text: $address).keyboardType(.URL).disableAutocorrection(true).autocapitalization(.none)
                TextField("Ed25519 公钥（Base64）", text: $key).disableAutocorrection(true).autocapitalization(.none)
                Button("添加签名源") { change(PluginSource(address: address, key: key), remove: false) }
            } footer: { Text("请从可信渠道独立核验公钥。点按源才会联网，签名不代表作者可信。") }
            Section("已添加的源") {
                ForEach(center.index.sources ?? []) { s in
                    Button(s.label) { request(s) }.swipeActions {
                        Button("移除", role: .destructive) { change(s, remove: true) }
                    }
                }
            }.disabled(busy)
            if busy { ProgressView() }
            if !message.isEmpty { Text(message).foregroundColor(.red) }
            if let source {
                Section(source.label) {
                    ForEach(results.filter { filter.isEmpty || ($0.name + $0.id).localizedCaseInsensitiveContains(filter) }) { item in
                        Button { request(source, item) } label: {
                            VStack(alignment: .leading) {
                                Text(verbatim: item.name + " · v" + item.version)
                                if let old = center.index.entries[item.id] { Text("已安装 v" + old.version).font(.caption) }
                                Text(verbatim: item.id).font(.caption).foregroundColor(.secondary)
                            }
                        }.disabled(busy)
                    }
                }
            }
        }.navigationTitle("插件市场").searchable(text: $filter)
            .sheet(item: $preview) { p in
                PluginInstallSheet(preview: p, title: "安装预览")
            }
    }
}

@MainActor
struct PluginInstallSheet: View {
    let preview: PluginPreview
    let title: String
    @Environment(\.dismiss) private var dismiss
    @State private var message = ""
    var body: some View {
        MinisNavigationContainer {
            List {
                PluginSummary(m: preview.manifest, origin: preview.provenance)
                Text("将保留同 ID 设置与私有数据，清空权限并停用。更换来源前请先清理旧数据。")
                if let old = PluginCenter.shared.index.entries[preview.id] { Text("当前：v" + old.version + " · " + (old.provenance ?? "本地导入")) }
                if !message.isEmpty { Text(message).foregroundColor(.red) }
                Button("确认安装并保持关闭") {
                    do { try PluginCenter.shared.install(preview); dismiss() }
                    catch { message = error.localizedDescription }
                }
            }.navigationTitle(title).navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } } }
        }
    }
}

@MainActor
struct PluginPresets: View {
    @ObservedObject private var center = PluginCenter.shared
    @State private var name = ""
    @State private var message = ""
    func apply(_ id: String, save: Bool = false, delete: Bool = false) {
        do { try center.preset(id, save: save, delete: delete); name = ""; message = "已完成" }
        catch { message = error.localizedDescription }
    }
    var body: some View {
        List {
            Section {
                TextField("预设名称", text: $name)
                Button("保存当前启用组合") { apply(name, save: true) }
                if !message.isEmpty { Text(message) }
            } footer: { Text("应用时停用组合外插件，不恢复已撤销权限。更换版本或主动撤权后需重新授权。") }
            ForEach((center.index.presets ?? [:]).keys.sorted(), id: \.self) { id in
                Section(id) {
                    Text((center.index.presets?[id] ?? [:]).keys.sorted().joined(separator: "、")).font(.caption)
                    Button("应用组合") { apply(id) }
                    Button("删除预设", role: .destructive) { apply(id, delete: true) }
                }
            }
        }.navigationTitle("组合预设")
    }
}
