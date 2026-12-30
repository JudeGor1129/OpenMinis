import Foundation
import Combine
import CryptoKit

struct PluginEntry: Codable, Identifiable {
    let id, name, author, version, digest: String
    var provenance: String? = nil
    var enabled = false
    var global = false
    var groups = Set<String>()
    var grants = Set<String>()
    var isolated = false
    // Reinstall and revocation invalidate previous auto-send consent, including
    // when a package has the same id and digest. Older entries have no epoch.
    var flowEpoch: UUID? = UUID()
    var flowGrant: String { digest + ":" + (flowEpoch?.uuidString ?? "legacy") }
    var location: String { id + "-" + digest + ".json" }
    var enabledSomewhere: Bool { enabled && !isolated && (global || !groups.isEmpty) }
    func includes(_ ctx: PluginContext) -> Bool {
        enabledSomewhere && (global || ctx.group.map(groups.contains) == true)
    }
}

struct PluginPreview: Identifiable {
    let manifest: PluginManifest
    let data: Data
    var provenance: String? = nil
    var id: String { manifest.id }
    var entry: PluginEntry {
        PluginEntry(id: id, name: manifest.name, author: manifest.author, version: manifest.version,
                    digest: PluginDisk.hash(data), provenance: provenance)
    }
    static func read(_ url: URL) throws -> PluginPreview {
        guard url.pathExtension.lowercased() == "minisplugin" else { throw PluginFailure("E_ARCHIVE", "请选择 .minisplugin 文件。") }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let data = try PluginArchive.manifest(from: PluginDisk.read(url, limit: 262144))
        return PluginPreview(manifest: try PluginManifest.parse(data), data: data)
    }
}

struct PluginIndex: Codable {
    var history: [String:[PluginEntry]]? = nil
    var sources: [PluginSource]? = nil
    var presets: [String:[String:String]]? = nil
    var suspended = false
    var preferred: String?
    var entries = [String: PluginEntry]()
}

/// A package is compiled down to its checked manifest. Nothing from a ZIP is
/// unpacked to a caller-supplied path. Only the atomic index commit selects it.
struct PluginDisk {
    let root: URL
    var index: URL { root.appendingPathComponent("index.json") }
    func package(_ item: PluginEntry) -> URL {
        let safe = item.id.range(of: #"\A[a-z][a-z0-9]{1,11}[.][a-z][a-z0-9]{1,11}\z"#, options: .regularExpression) != nil && item.digest.count == 64 && item.digest.allSatisfy(\.isHexDigit)
        return root.appendingPathComponent("packages").appendingPathComponent(safe ? item.location : "invalid")
    }
    func dataRoot(_ id: String) -> URL { root.appendingPathComponent("data").appendingPathComponent(Self.hash(Data(id.utf8))) }
    func file(_ id: String, _ scope: String) -> URL { dataRoot(id).appendingPathComponent(Self.hash(Data(scope.utf8))) }
    static func hash(_ bytes: Data) -> String {
        SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }
    static func read(_ url: URL, limit: Int) throws -> Data {
        let res = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard res.isRegularFile == true, res.isSymbolicLink != true, let n = res.fileSize, n <= limit else { throw PluginFailure.limit }
        let fh = try FileHandle(forReadingFrom: url)
        defer { try? fh.close() }
        let bytes = try fh.read(upToCount: limit + 1) ?? Data()
        guard bytes.count == n else { throw PluginFailure.io }
        return bytes
    }
    func put(_ bytes: Data, at url: URL) throws {
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try bytes.write(to: url, options: .atomic)
        } catch { throw PluginFailure.io }
    }
    func load() throws -> PluginIndex {
        guard FileManager.default.fileExists(atPath: index.path) else { return PluginIndex() }
        let snapshot = try JSONDecoder().decode(PluginIndex.self, from: Self.read(index, limit: 524288))
        guard snapshot.entries.count <= 100, snapshot.entries.allSatisfy({ key, value in
            key == value.id && key.range(of: #"\A[a-z][a-z0-9]{1,11}[.][a-z][a-z0-9]{1,11}\z"#, options: .regularExpression) != nil &&
            value.digest.count == 64 && value.digest.allSatisfy(\.isHexDigit)
        }) else { throw PluginFailure.invalid }
        return snapshot
    }
    func manifest(_ entry: PluginEntry) throws -> PluginManifest {
        let data = try Self.read(package(entry), limit: 65536)
        guard Self.hash(data) == entry.digest else { throw PluginFailure("E_ARCHIVE", "已安装的资源损坏，请重新导入。") }
        let m = try PluginManifest.parse(data)
        guard m.id == entry.id, m.version == entry.version else { throw PluginFailure.invalid }
        return m
    }
    func values(_ id: String, _ scope: String) throws -> PluginValues {
        let url = file(id, scope)
        guard FileManager.default.fileExists(atPath: url.path) else { return PluginValues() }
        do { return try JSONDecoder().decode(PluginValues.self, from: Self.read(url, limit: 65536)) }
        catch { throw PluginFailure.io }
    }
    func save(_ values: PluginValues, id: String, scope: String) throws {
        let bytes = try JSONEncoder().encode(values)
        let url = file(id, scope)
        let count = (try? FileManager.default.contentsOfDirectory(atPath: dataRoot(id).path).count) ?? 0
        guard bytes.count <= 65536, values.state.utf8.count <= 4096,
              values.fields.count <= 8, values.fields.values.allSatisfy({ PluginManifest.validText($0, 512) }),
              count < 64 || FileManager.default.fileExists(atPath: url.path) else { throw PluginFailure.limit }
        try put(bytes, at: url)
    }
}

// Separate from preferences, legacy state and automatic handoff documents.
// A script may propose data, never a URL. One validated map = one atomic write.
struct PluginMap {
    var items: [String:String] = [:]
    func encoded() throws -> Data {
        guard items.count <= 32 else { throw PluginFailure.limit }
        for (key, value) in items {
            guard key.range(of: #"\A[a-z][a-z0-9_]{0,15}\z"#, options: .regularExpression) != nil,
                  !value.utf8.contains(0) else { throw PluginFailure.invalid }
            guard value.utf8.count <= 4096 else { throw PluginFailure.limit }
        }
        let bytes = try JSONEncoder().encode(items)
        guard bytes.count <= 16384 else { throw PluginFailure.limit }
        return bytes
    }
    mutating func apply(_ rule: PluginManifest.Action, _ output: String) throws {
        var next = items
        let bad = PluginFailure("E_OUTPUT", "请检查整数或要合并的键值对象。")
        if rule.kind == "patch" {
            let bytes = Data(output.utf8)
            guard bytes.count <= 4096, (try? PluginArchive.checkKeys(Array(bytes))) != nil,
                  let patch = try? JSONDecoder().decode([String:String].self, from: bytes),
                  !patch.isEmpty else { throw bad }
            next.merge(patch) { _, new in new }
        } else {
            guard let key = rule.key else { throw PluginFailure.invalid }
            switch rule.kind {
            case "set": next[key] = output
            case "append": next[key, default: ""] += output
            case "remove": next[key] = nil
            case "increment":
                func parse(_ text: String) throws -> Int {
                    guard let n = Int(text), String(n) == text, n.magnitude <= 9007199254740991 else { throw bad }
                    return n
                }
                let sum = try parse(next[key] ?? "0") + parse(output)
                guard sum.magnitude <= 9007199254740991 else { throw bad }
                next[key] = String(sum)
            default: throw PluginFailure.invalid
            }
        }
        _ = try PluginMap(items: next).encoded()
        items = next
    }
}

extension PluginDisk {
    func mapRoot(_ id: String) -> URL {
        root.appendingPathComponent("maps").appendingPathComponent(Self.hash(Data(id.utf8)))
    }
    func mapURL(_ id: String, _ ctx: PluginContext, _ scope: String) throws -> URL {
        guard scope == "group" || (scope == "session" && !ctx.session.isEmpty) else { throw PluginFailure.invalid }
        let parts = [scope, ctx.scope] + (scope == "session" ? [ctx.session] : [])
        return mapRoot(id).appendingPathComponent(Self.hash(try JSONEncoder().encode(parts)))
    }
    func map(_ url: URL) throws -> PluginMap {
        guard FileManager.default.fileExists(atPath: url.path) else { return PluginMap() }
        let bytes = try Self.read(url, limit: 16384)
        let result = PluginMap(items: try JSONDecoder().decode([String:String].self, from: bytes))
        _ = try result.encoded()
        return result
    }
    func saveMap(_ value: PluginMap, at url: URL) throws {
        let fm = FileManager.default, parent = url.deletingLastPathComponent()
        if !fm.fileExists(atPath: url.path), fm.fileExists(atPath: parent.path) {
            guard try fm.contentsOfDirectory(atPath: parent.path).count < 128 else { throw PluginFailure.limit }
        }
        try put(value.encoded(), at: url)
    }
}

struct PluginRecord: Identifiable {
    let id = UUID()
    let at = Date()
    let plugin, version, reason, result: String
    let ms: Int
}

struct PluginBinding {
    let m: PluginManifest
    let context: PluginContext
    let token: String
    func toolID(_ name: String) -> String {
        "mp_" + m.id.replacingOccurrences(of: ".", with: "_") + "_" + name + "_" + token
    }
}

@MainActor
final class PluginCenter: ObservableObject {
    static let shared = PluginCenter(root: ContainerLocator.applicationSupportDirectory.appendingPathComponent("MinisPluginStore-v1"), safeLaunch: UserDefaults.standard.bool(forKey: "MinisPluginSafeLaunch"))
    let disk: PluginDisk
    @Published private(set) var index = PluginIndex()
    @Published private(set) var records = [PluginRecord]()
    @Published private(set) var paused = Set<String>()
    @Published private(set) var revision = UUID()
    @Published var warning: String?
    private var loaded = [String: PluginManifest]()
    private var failures = [String: Int]()
    private var running = Set<String>()
    private var last = [String: TimeInterval]()
    private var seen = [String]()
    private var eventsInFlight = [UUID: Task<Void,Never>]()
    private var coolingUntil: TimeInterval = 0
    @Published private(set) var skippedEvents = 0
    func underPressure() {
        coolingUntil = ProcessInfo.processInfo.systemUptime + 12
        trim(); invalidate()
    }
    private func cancelEvents() {
        for job in eventsInFlight.values { job.cancel() }
        eventsInFlight.removeAll(); tail = nil
    }
    private var tail: Task<Void,Never>?
    func enqueue(_ operation: @escaping @MainActor () async -> Void) {
        guard active else { return }
        guard eventsInFlight.count < 24, ProcessInfo.processInfo.systemUptime >= coolingUntil else {
            skippedEvents += 1; return
        }
        let id = UUID(), prior = tail
        let job = Task { @MainActor [weak self] in
            await prior?.value
            guard let self else { return }
            defer {
                self.eventsInFlight[id] = nil
                if self.eventsInFlight.isEmpty { self.tail = nil }
            }
            guard !Task.isCancelled else { return }
            await operation()
        }
        eventsInFlight[id] = job; tail = job
    }
    func skipEvent() { skippedEvents += 1 }
    private var readOnly = false
    private(set) var safeMode = false
    var active: Bool { !index.suspended && !readOnly && index.entries.values.contains(where: \.enabledSomewhere) }

    init(root: URL, safeLaunch: Bool = false) {
        disk = PluginDisk(root: root)
        do {
            index = try disk.load()
            if safeLaunch {
                index.suspended = true
                warning = "安全启动：本次启动已锁定第三方插件。请在系统设置中关闭安全启动，重新启动应用。"
                safeMode = true
            }
        }
        catch {
            index.suspended = true; readOnly = true
            warning = "插件索引不可读，已安全停用。请检查空间或重启后重试。"
        }
    }
    func manifest(_ e: PluginEntry) throws -> PluginManifest {
        if let item = loaded[e.digest] { return item }
        let item = try disk.manifest(e)
        if e.enabledSomewhere && !index.suspended { loaded[e.digest] = item }
        return item
    }
    // Durable writes are independent of the lossy extension event queue and of
    // the chat VM which owns the provider loop. Do not invalidate all views.
    private let meterUpdates = PassthroughSubject<PluginMeterUpdate, Never>()
    private var handoffJobs = [String: Task<String, Error>]()
    private func invalidate() {
        for job in handoffJobs.values { job.cancel() }
        cancelEvents(); loaded.removeAll(); revision = UUID()
    }
    func trim() { loaded.removeAll(); records = Array(records.prefix(10)) }
    func commit(_ next: PluginIndex) throws {
        guard !readOnly else { throw PluginFailure.io }
        if safeMode && !next.suspended { throw PluginFailure("E_SAFE", "安全启动期间不能恢复执行。") }
        let bytes = try JSONEncoder().encode(next)
        guard bytes.count <= 524288, next.entries.count <= 100 else { throw PluginFailure.limit }
        try disk.put(bytes, at: disk.index)
        index = next; invalidate()
    }
    func suspend(_ value: Bool) throws {
        var next = index; next.suspended = value
        do { try commit(next) } catch {
            if value { index.suspended = true; invalidate() }
            throw error
        }
    }
    func pause(_ sid: String, _ value: Bool) {
        if value { paused.insert(sid) } else { paused.remove(sid) }
        invalidate()
    }
    func prefer(_ id: String?) throws {
        var next = index; next.preferred = id; try commit(next)
    }
    func install(_ preview: PluginPreview) throws {
        let e = preview.entry
        let old = index.entries[e.id]
        let prior = index.history?[e.id] ?? []
        let url = disk.package(e)
        try disk.put(preview.data, at: url)
        do {
            _ = try disk.manifest(e)
            var next = index
            // Local packages have no verified identity. Never inherit grants,
            // even for an update with the exact same permission names.
            if let old, old.digest != e.digest {
                var history = next.history ?? [:]
                history[e.id] = Array(([old] + (history[e.id] ?? [])).filter { $0.digest != e.digest }.prefix(5))
                next.history = history
            }
            next.entries[e.id] = e
            if next.preferred == e.id { next.preferred = nil }
            try commit(next)
        } catch {
            if old?.digest != e.digest && !prior.contains(where: { $0.digest == e.digest }) { try? FileManager.default.removeItem(at: url) }
            throw error
        }
        let keep = Set((index.history?[e.id] ?? []).map(\.digest))
        for previous in prior where !keep.contains(previous.digest) && previous.digest != e.digest {
            try? FileManager.default.removeItem(at: disk.package(previous))
        }
        failures[e.id] = nil
    }
    func configure(_ e: PluginEntry) throws {
        guard let old = index.entries[e.id], old.digest == e.digest else { throw PluginFailure.stale }
        var e = e
        // A stale settings view cannot restore an old auto-send grant.
        e.flowEpoch = old.flowEpoch
        if !e.grants.contains("handoff") || (old.global && !e.global) || (!e.global && !old.groups.isSubset(of: e.groups)) {
            e.flowEpoch = UUID()
        }
        if e.enabled {
            let m = try disk.manifest(e)
            guard e.enabledSomewhere, Set(m.permissions).isSuperset(of: e.grants),
                  Set(m.permissions).subtracting(["model"]).isSubset(of: e.grants),
                  m.handoff != nil || !m.commands.isEmpty || !m.events.isEmpty || e.grants.contains("model") else {
                throw PluginFailure("E_PERMISSION", "请选择范围并确认所需权限。仅工具插件需要模型授权。")
            }
            var n = 0, tools = 0
            for other in index.entries.values where other.enabledSomewhere && other.id != e.id {
                n += 1
                let om = try manifest(other)
                if other.grants.contains("model") { tools += om.tools.count }
                guard e.global || other.global || !e.groups.isDisjoint(with: other.groups) else { continue }
                guard m.handoff == nil || om.handoff == nil else { throw PluginFailure.handoffConflict }
                if !Set(om.commands.map(\.name)).isDisjoint(with: m.commands.map(\.name)) || !Set(om.tools.map(\.name)).isDisjoint(with: m.tools.map(\.name)) {
                    throw PluginFailure("E_CONFLICT", "与 \(other.id) 的命令或工具重名，请更换名称或范围。")
                }
            }
            guard n < 24, tools + (e.grants.contains("model") ? m.tools.count : 0) <= 24 else { throw PluginFailure.limit }
        }
        var next = index; next.entries[e.id] = e; try commit(next); failures[e.id] = nil
    }
    func uninstall(_ e: PluginEntry, erase: Bool) throws {
        guard index.entries[e.id]?.digest == e.digest else { throw PluginFailure.stale }
        let prior = index.history?[e.id] ?? []
        var next = index; next.entries[e.id] = nil; next.history?[e.id] = nil
        if next.preferred == e.id { next.preferred = nil }
        try commit(next)
        try? FileManager.default.removeItem(at: disk.package(e))
        for old in prior { try? FileManager.default.removeItem(at: disk.package(old)) }
        if erase { try clear(e.id) }
    }
    func clear(_ id: String) throws {
        for url in [disk.dataRoot(id), disk.handoffRoot(id), disk.mapRoot(id)] where FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
        invalidate()
    }
    func settings(_ id: String, scope: String, fields: [String:String], flow: PluginHandoffFlow? = nil,
                  digest: String? = nil) throws {
        guard let entry = index.entries[id], digest == nil || digest == entry.digest else { throw PluginFailure.stale }
        let m = try manifest(entry)
        let spec = m.settings
        if let flow {
            guard let rule = m.handoff, digest == entry.digest, entry.enabledSomewhere,
                  entry.grants.contains("handoff"), entry.global || entry.groups.contains(where: { scope == "group:" + $0 })
            else { throw PluginFailure("E_ACCESS", "请先为本组确认权限并启用自动交接插件。") }
            try flow.validate(unit: fields[rule.unitKey])
        }
        for (key,value) in fields {
            guard spec.first(where: { $0.key == key })?.accepts(value) == true else { throw PluginFailure.invalid }
        }
        var v = try disk.values(id, scope); v.fields = fields
        v.handoffFlow = flow
        v.flowGrant = flow == nil ? nil : entry.flowGrant
        try disk.save(v, id: id, scope: scope); invalidate()
    }
    func registrations(_ ctx: PluginContext) -> [PluginBinding] {
        guard active, !paused.contains(ctx.session) else { return [] }
        let identity = revision.uuidString + ":" + ctx.session + ":" + ctx.scope
        let token = String(PluginDisk.hash(Data(identity.utf8)).prefix(16))
        return index.entries.values.sorted { $0.id < $1.id }.compactMap { e in
            guard e.includes(ctx), let m = try? manifest(e), Set(m.permissions).subtracting(["model"]).isSubset(of: e.grants) else { return nil }
            return PluginBinding(m: m, context: ctx, token: token)
        }
    }

    enum Trigger { case command(String), tool(String), event(String, name: String = "turn.ended") }
    func invoke(_ b: PluginBinding, trigger: Trigger, input: String = "", preview: Bool = false,
                lease: PluginFileLease? = nil, stats: PluginStats? = nil, refreshing: Bool = false,
                stillCurrent: @escaping @MainActor () async -> Bool) async throws -> (String, String) {
        let id = b.m.id, ctx = b.context
        func allowed() -> Bool {
            !Task.isCancelled && registrations(ctx).contains { $0.m.id == id && $0.token == b.token }
        }
        guard allowed(), let entry = index.entries[id] else { throw PluginFailure.stale }
        guard ProcessInfo.processInfo.systemUptime >= coolingUntil else { throw PluginFailure("E_BUSY", "内存压力较高，插件已暂缓运行。") }
        let rule: PluginManifest.Action, reason: String, status: String
        var fileCommand: String?
        var eventName = ""
        var tool: PluginManifest.Tool?
        switch trigger {
        case .command(let name):
            guard let c = b.m.commands.first(where: { $0.name == name }), entry.grants.contains("command") else { throw PluginFailure.stale }
            // Only the host's local chat command router can perform these actions.
            guard !PluginManifest.handoffCommands.contains(c.action.kind) else { throw PluginFailure.stale }
            if c.file == true {
                guard lease != nil, entry.grants.contains("file"), input.isEmpty else { throw PluginFailure.stale }
                fileCommand = c.name
            } else {
                guard c.input ? !input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty : input.isEmpty else { throw PluginFailure.input }
            }
            rule = c.action; reason = "/" + name; status = ""
        case .tool(let key):
            guard entry.grants.contains("model"), let t = b.m.tools.first(where: { b.toolID($0.name) == key }) else { throw PluginFailure.stale }
            guard !input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw PluginFailure.input }
            rule = t.action; reason = "AI · " + t.name; status = ""; tool = t
        case .event(let state, let name):
            guard entry.grants.contains("event"), let event = b.m.events.first(where: { $0.name == name }),
                  PluginManifest.eventStates[name]?.contains(state) == true,
                  event.when == "always" || event.when == state else { throw PluginFailure.stale }
            rule = event.action; reason = name + " · " + state; status = state; eventName = name
        }
        guard (lease == nil) == (fileCommand == nil) else { throw PluginFailure.stale }
        if refreshing {
            guard case .command = trigger, rule.live == true, rule.kind == "card", !preview,
                  fileCommand == nil, input.isEmpty, entry.grants.contains("event") else { throw PluginFailure.stale }
        }
        let snapshot = rule.context == true ? (preview ? PluginStats() : stats) : nil
        if rule.context == true && (snapshot == nil || !entry.grants.contains("context")) { throw PluginFailure.stale }
        let mapURL = try rule.scope.map { try disk.mapURL(id, ctx, $0) }
        let key = id + ":" + ctx.scope
        guard input.utf8.count <= 2048 else { throw PluginFailure.input }
        guard running.count < 16, running.insert(key).inserted else { throw PluginFailure("E_LIMIT", "插件忙，请稍后重试。") }
        defer { running.remove(key) }
        let start = ProcessInfo.processInfo.systemUptime
        let store = disk
        var result = "完成"
        defer {
            // Do not wake every plugin observer or displace the audit trail every second.
            if !refreshing || !["完成", "E_STALE", "E_CONDITION", "E_BUSY"].contains(result) {
                records.insert(PluginRecord(plugin: id, version: b.m.version, reason: (preview ? "模拟 · " : "") + reason,
                    result: result, ms: Int((ProcessInfo.processInfo.systemUptime - start) * 1000)), at: 0)
                if records.count > 100 { records.removeLast() }
            }
        }
        do {
            let typedTool = tool, eventKey = eventName, selectedCommand = fileCommand
            let work = Task.detached(priority: .utility) { () throws -> (String, PluginValues, PluginMap?) in
                try Task.checkCancellation()
                var v = try store.values(id, ctx.scope)
                if rule.kind == "return" { v.state = "" }
                if let condition = rule.condition,
                   b.m.settings.first(where: { $0.key == condition.key })?.resolved(v.fields) != condition.equals {
                    throw PluginFailure("E_CONDITION", "未满足本组设置条件，未执行动作。")
                }
                var args = [String:PluginScalar]()
                if let fields = typedTool?.parameters { args = try PluginScalar.parse(input, schema: fields) }
                try Task.checkCancellation()
                var actual = input
                var file: PluginFileInfo?
                if let lease, let selectedCommand {
                    let read = try lease.consume(b, selectedCommand)
                    actual = read.0; file = read.1
                    try Task.checkCancellation()
                }
                var map = try mapURL.map { try store.map($0) }
                let output = try PluginInvocation(manifest: b.m, action: rule, values: v, input: actual,
                                                  status: status, file: file, event: eventKey, args: args,
                                                  stats: snapshot, entries: map?.items).evaluate()
                if rule.writesKV {
                    guard map != nil else { throw PluginFailure.invalid }
                    try map?.apply(rule, output)
                }
                if let fields = typedTool?.output { _ = try PluginScalar.parse(output, schema: fields, output: true) }
                return (output, v, map)
            }
            let (output, initial, updated) = try await withTaskCancellationHandler(operation: {
                try await work.value
            }, onCancel: { work.cancel() })
            guard await stillCurrent(), allowed() else { throw PluginFailure.stale }
            if rule.writesKV, !preview {
                guard let mapURL, let updated else { throw PluginFailure.invalid }
                try store.saveMap(updated, at: mapURL)
            }
            if rule.kind == "store" && !preview {
                var v = initial; v.state = output
                try store.save(v, id: id, scope: ctx.scope)
            }
            if !preview && !refreshing { failures[id] = nil }
            return (rule.kind, output)
        } catch {
            let issue = error as? PluginFailure ?? PluginFailure.io
            result = issue.code
            if !preview && allowed() && !["E_STALE", "E_BUSY", "E_CONDITION", "E_INPUT", "E_FILE"].contains(issue.code) {
                failures[id, default: 0] += 1
                if failures[id, default: 0] >= 3 {
                    var next = index; next.entries[id]?.isolated = true
                    do { try commit(next) } catch { index = next; invalidate() }
                    warning = "E_QUARANTINE · \(id) 连续出错，已隔离，请检查后重新启用。"
                }
            }
            throw issue
        }
    }

    func events(_ ctx: PluginContext, turn: UUID, status: String, name: String = "turn.ended") -> [PluginBinding] {
        let key = name + ":" + turn.uuidString
        guard active, !paused.contains(ctx.session), !seen.contains(key),
              PluginManifest.eventStates[name]?.contains(status) == true else { return [] }
        seen = Array((seen + [key]).suffix(128))
        let matches = registrations(ctx).filter { binding in
            binding.m.events.contains { $0.name == name && ($0.when == "always" || $0.when == status) }
        }
        let cards = Set(matches.compactMap { b in
            b.m.events.contains(where: { $0.name == name && $0.action.kind == "card" }) ? b.m.id : nil
        })
        let now = ProcessInfo.processInfo.systemUptime
        if last.count > 512 { last = last.filter { now - $0.value < 1 } }
        return matches.filter { binding in
            if cards.count > 1 && cards.contains(binding.m.id) && index.preferred != binding.m.id { return false }
            let bucket = binding.m.api == 4 ? binding.token : ctx.scope
            let slot = binding.m.id + ":" + name + ":" + bucket
            guard now - (last[slot] ?? -10) >= 1 else { return false }
            last[slot] = now; return true
        }
    }
}

// MARK: - SDK 4: declarative handoff. Never serialize chat data into PluginSDK.
extension PluginFailure {
    static let handoffConflict = PluginFailure("E_CONFLICT", "同一范围只能启用一个自动交接插件。")
}

fileprivate struct PluginMeterUpdate {
    let context: PluginContext
    let source, token, line: String
    init(_ plan: PluginHandoffPlan, _ count: Int) {
        let binding = plan.binding
        context = binding.context; source = binding.m.id; token = binding.token
        line = plan.status(count)
    }
    func matches(_ other: Self) -> Bool {
        context == other.context && source == other.source && token == other.token
    }
}

/// The card owns its subscription. It can be on a different VM from the
/// running task, without retaining the writer, a chat, or the plugin package.
@MainActor
final class PluginHandoffMeter: ObservableObject {
    @Published private(set) var line: String
    fileprivate let identity: PluginMeterUpdate
    private var observation: AnyCancellable?

    fileprivate init(_ initial: PluginMeterUpdate, updates: PassthroughSubject<PluginMeterUpdate, Never>) {
        identity = initial
        line = initial.line
        observation = updates.sink { [weak self] update in self?.apply(update) }
    }
    fileprivate func apply(_ update: PluginMeterUpdate) {
        guard identity.matches(update), line != update.line else { return }
        line = update.line
    }
}

struct PluginHandoffProgress: Codable {
    var unit: String
    var count = 0
    var lastBoundary: String?
    var lastQuestion: String?
    // Identify the automatic user row across retries/reloads, never a replay request.
    var automaticUserID: String?
}

/// Never populated by a plugin manifest. Only a per-group host UI can grant
/// a literal continuation, and only for a complete question / answer boundary.
struct PluginHandoffFlow: Codable, Equatable {
    var skillID = ""
    var skillHash = ""
    var modelID = ""
    var message = "请根据压缩后的交接摘要，核对进度并继续尚未完成的任务。若已完成，简要说明结果即可。"

    func validate(unit: String?) throws {
        guard unit == "turn" else { throw PluginFailure("E_UNIT", "自动续发只支持 turn 完整问答。") }
        guard !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              PluginManifest.validText(message, 4096, multiline: true)
        else { throw PluginFailure("E_TEXT", "续发消息不能为空，限 4096 字节纯文本。") }
        guard PluginManifest.validText(skillID, 512), PluginManifest.validText(modelID, 1024),
              skillID.isEmpty ? skillHash.isEmpty : skillHash.utf8.count == 64 else { throw PluginFailure.invalid }
    }
}

extension PluginValues {
    func authorizedFlow(for entry: PluginEntry?) -> PluginHandoffFlow? {
        guard let entry, entry.grants.contains("handoff"), flowGrant == entry.flowGrant else { return nil }
        return handoffFlow
    }
}

struct PluginHandoffPlan {
    let flow: PluginHandoffFlow?
    let binding: PluginBinding
    let threshold: Int
    let unit: String
    let directory: URL
    var counter: URL { directory.appendingPathComponent("count.json") }
    var document: URL { directory.appendingPathComponent("PROJECT_STATE.md") }
    func status(_ count: Int) -> String { "本会话 · \(label) \(count)/\(threshold)" }
    var label: String { unit == "step" ? "模型轮次" : "对话回合" }
}

extension PluginDisk {
    func handoffRoot(_ id: String) -> URL {
        root.appendingPathComponent("handoffs").appendingPathComponent(Self.hash(Data(id.utf8)))
    }
    func progress(_ plan: PluginHandoffPlan) throws -> PluginHandoffProgress {
        if FileManager.default.fileExists(atPath: plan.counter.path) {
            let p = try JSONDecoder().decode(PluginHandoffProgress.self, from: Self.read(plan.counter, limit: 1024))
            guard (0...1000).contains(p.count) else { throw PluginFailure.io }
            if p.unit == plan.unit { return p }
        }
        return PluginHandoffProgress(unit: plan.unit)
    }
    func latest(_ plan: PluginHandoffPlan) throws -> String? {
        guard FileManager.default.fileExists(atPath: plan.document.path) else { return nil }
        let data = try Self.read(plan.document, limit: 65536)
        guard let text = String(data: data, encoding: .utf8), !text.isEmpty else { throw PluginFailure.io }
        return text
    }
}

extension PluginCenter {
    func handoffPlan(_ context: PluginContext) throws -> PluginHandoffPlan? {
        guard active, !context.session.isEmpty, !paused.contains(context.session),
              index.entries.values.contains(where: { $0.includes(context) && $0.grants.contains("handoff") }) else { return nil }
        let choices = registrations(context).filter { $0.m.handoff != nil }
        guard choices.count <= 1 else { throw PluginFailure.handoffConflict }
        guard let b = choices.first, let rule = b.m.handoff else { return nil }
        let values = try disk.values(b.m.id, context.scope)
        let fields = values.fields
        let flow = values.authorizedFlow(for: index.entries[b.m.id])
        func value(_ key: String) -> String { b.m.settings.first { $0.key == key }?.resolved(fields) ?? "" }
        let unit = value(rule.unitKey)
        try flow?.validate(unit: unit)
        guard let threshold = Int(value(rule.thresholdKey)), (1...1000).contains(threshold),
              ["turn", "step"].contains(unit) else { throw PluginFailure.invalid }
        let key = PluginDisk.hash(Data((context.scope + "\u{0}" + context.session).utf8))
        return PluginHandoffPlan(flow: flow, binding: b, threshold: threshold, unit: unit,
                                 directory: disk.handoffRoot(b.m.id).appendingPathComponent(key))
    }

    private func checkHandoff(_ plan: PluginHandoffPlan) throws {
        let b = plan.binding
        guard !Task.isCancelled, active, !paused.contains(b.context.session),
              registrations(b.context).contains(where: { $0.m.id == b.m.id && $0.token == b.token && $0.m.handoff != nil })
        else { throw PluginFailure.stale }
    }

    private func persistCounter(_ progress: PluginHandoffProgress, for plan: PluginHandoffPlan) throws {
        try disk.put(JSONEncoder().encode(progress), at: plan.counter)
        meterUpdates.send(PluginMeterUpdate(plan, progress.count))
    }

    // On foreground/reappearance reconcile once, not by polling count.json.
    func reconcile(_ meter: PluginHandoffMeter) throws {
        let id = meter.identity
        guard let plan = try handoffPlan(id.context),
              id.matches(PluginMeterUpdate(plan, 0)) else { throw PluginFailure.stale }
        try checkHandoff(plan)
        meter.apply(PluginMeterUpdate(plan, try disk.progress(plan).count))
    }

    func handoffCommand(_ b: PluginBinding, command: String) throws -> (String, String?, PluginHandoffMeter?) {
        guard let spec = b.m.commands.first(where: { $0.name == command }),
              let plan = try handoffPlan(b.context), plan.binding.m.id == b.m.id,
              plan.binding.token == b.token else { throw PluginFailure.stale }
        try checkHandoff(plan)
        switch spec.action.kind {
        case "handoffStatus":
            let initial = PluginMeterUpdate(plan, try disk.progress(plan).count)
            return (initial.line, nil, PluginHandoffMeter(initial, updates: meterUpdates))
        case "handoffReset":
            guard handoffJobs[b.context.session] == nil else { throw PluginFailure.stale }
            try persistCounter(PluginHandoffProgress(unit: plan.unit), for: plan)
            let initial = PluginMeterUpdate(plan, 0)
            return (initial.line, nil, PluginHandoffMeter(initial, updates: meterUpdates))
        case "handoffOpen":
            guard let text = try disk.latest(plan) else { return ("本会话尚无交接文档。", nil, nil) }
            return ("PROJECT_STATE.md · 最近一次成功的交接", text, nil)
        default: throw PluginFailure.invalid
        }
    }

    // One durable tick per completed assistant response, not per tool or network retry.
    // Returns true only when this loop must stop before sending another request.
    func tickHandoff(_ plan: PluginHandoffPlan, boundary: String, finalAnswer: Bool,
                     questionID: String? = nil) throws -> Bool {
        try checkHandoff(plan)
        guard plan.unit == "step" || finalAnswer else { return false }
        if handoffJobs[plan.binding.context.session] != nil { throw PluginFailure.stale }
        var p = try disk.progress(plan)
        let stamp = PluginDisk.hash(Data(boundary.utf8))
        guard p.lastBoundary != stamp else { return false }
        if plan.flow != nil {
            // A resumed request enters a fresh loop. A persisted user ID, not
            // the text or the regenerated assistant row, identifies that turn.
            guard let questionID, !questionID.isEmpty, questionID != p.automaticUserID else { return false }
            let question = PluginDisk.hash(Data(questionID.utf8))
            guard p.lastQuestion != question else { return false }
            p.lastQuestion = question
        }
        p.lastBoundary = stamp
        p.count = min(plan.threshold, p.count + 1)
        try persistCounter(p, for: plan)
        return p.count >= plan.threshold
    }

    // Reserve the session until the provider completes. Never grant a script access
    // to the summary, a path, custom instructions or a model-routing primitive.
    func finishHandoff(_ plan: PluginHandoffPlan,
                       current: @escaping @MainActor () async -> Bool,
                       summarize: @escaping @MainActor () async throws -> String,
                       compact: (@MainActor (String) async throws -> Void)? = nil) async throws -> String {
        let b = plan.binding, session = plan.binding.context.session
        guard (plan.flow == nil) == (compact == nil) else { throw PluginFailure.stale }
        try checkHandoff(plan)
        var progress = try disk.progress(plan)
        guard progress.count >= plan.threshold, handoffJobs[session] == nil,
              ProcessInfo.processInfo.systemUptime >= coolingUntil else { throw PluginFailure.stale }
        let job = Task<String, Error> { @MainActor in
            guard await current() else { throw PluginFailure.stale }
            try self.checkHandoff(plan)
            let raw = try await summarize()
            let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, !text.utf8.contains(0), text.utf8.count <= 48000 else { throw PluginFailure.invalid }
            if let compact {
                guard await current() else { throw PluginFailure.stale }
                try self.checkHandoff(plan)
                try await compact(text)
                try Task.checkCancellation()
            }
            return text
        }
        handoffJobs[session] = job
        let started = ProcessInfo.processInfo.systemUptime
        var result = "未完成"
        let deadline = Task { @MainActor in
            let limit: UInt64 = compact == nil ? 180 : 1080
            do { try await Task.sleep(nanoseconds: limit * 1_000_000_000) } catch { return }
            job.cancel()
        }
        defer {
            deadline.cancel()
            handoffJobs[session] = nil
            records.insert(PluginRecord(plugin: b.m.id, version: b.m.version, reason: "自动交接", result: result,
                ms: Int((ProcessInfo.processInfo.systemUptime - started) * 1000)), at: 0)
            if records.count > 100 { records.removeLast() }
        }
        let output = try await withTaskCancellationHandler(operation: { try await job.value }, onCancel: { job.cancel() })
        guard !job.isCancelled, await current(), !job.isCancelled else { throw PluginFailure.stale }
        try checkHandoff(plan)
        let body = output
        let text = "# 进度交接 · \(plan.threshold) \(plan.label)\n\n\(ISO8601DateFormatter().string(from: Date()))\n\n" + body + "\n"
        try disk.put(Data(text.utf8), at: plan.document)
        guard try disk.latest(plan) == text else { throw PluginFailure.io }
        progress.count = 0
        // Reserve one durable identity together with the reset. Never replay
        // a reservation on launch; this is only used for deduplication.
        progress.automaticUserID = plan.flow == nil ? nil : UUID().uuidString
        try persistCounter(progress, for: plan)
        result = "已保存"
        return text
    }
}
