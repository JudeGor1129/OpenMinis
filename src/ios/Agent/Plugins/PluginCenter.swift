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
    private func invalidate() { cancelEvents(); loaded.removeAll(); revision = UUID() }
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
        guard index.entries[e.id]?.digest == e.digest else { throw PluginFailure.stale }
        if e.enabled {
            let m = try disk.manifest(e)
            guard e.enabledSomewhere, Set(m.permissions).isSuperset(of: e.grants),
                  Set(m.permissions).subtracting(["model"]).isSubset(of: e.grants),
                  !m.commands.isEmpty || !m.events.isEmpty || e.grants.contains("model") else {
                throw PluginFailure("E_PERMISSION", "请选择范围并确认所需权限。仅工具插件需要模型授权。")
            }
            var n = 0, tools = 0
            for other in index.entries.values where other.enabledSomewhere && other.id != e.id {
                n += 1
                let om = try manifest(other)
                if other.grants.contains("model") { tools += om.tools.count }
                guard e.global || other.global || !e.groups.isDisjoint(with: other.groups) else { continue }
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
        let url = disk.dataRoot(id)
        if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
        invalidate()
    }
    func settings(_ id: String, scope: String, fields: [String:String]) throws {
        guard let entry = index.entries[id] else { throw PluginFailure.stale }
        let spec = try manifest(entry).settings
        for (key,value) in fields {
            guard spec.first(where: { $0.key == key })?.accepts(value) == true else { throw PluginFailure.invalid }
        }
        var v = try disk.values(id, scope); v.fields = fields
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
                lease: PluginFileLease? = nil, stillCurrent: @escaping @MainActor () async -> Bool) async throws -> (String, String) {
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
        let key = id + ":" + ctx.scope
        guard input.utf8.count <= 2048 else { throw PluginFailure.input }
        guard running.count < 16, running.insert(key).inserted else { throw PluginFailure("E_LIMIT", "插件忙，请稍后重试。") }
        defer { running.remove(key) }
        let start = ProcessInfo.processInfo.systemUptime
        let store = disk
        var result = "完成"
        defer {
            records.insert(PluginRecord(plugin: id, version: b.m.version, reason: (preview ? "模拟 · " : "") + reason,
                result: result, ms: Int((ProcessInfo.processInfo.systemUptime - start) * 1000)), at: 0)
            if records.count > 100 { records.removeLast() }
        }
        do {
            let typedTool = tool, eventKey = eventName, selectedCommand = fileCommand
            let work = Task.detached(priority: .utility) { () throws -> (String, PluginValues) in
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
                let output = try PluginInvocation(manifest: b.m, action: rule, values: v, input: actual,
                                                  status: status, file: file, event: eventKey, args: args).evaluate()
                if let fields = typedTool?.output { _ = try PluginScalar.parse(output, schema: fields, output: true) }
                return (output, v)
            }
            let (output, initial) = try await withTaskCancellationHandler(operation: {
                try await work.value
            }, onCancel: { work.cancel() })
            guard await stillCurrent(), allowed() else { throw PluginFailure.stale }
            if rule.kind == "store" && !preview {
                var v = initial; v.state = output
                try store.save(v, id: id, scope: ctx.scope)
            }
            if !preview { failures[id] = nil }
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
            let slot = binding.m.id + ":" + name + ":" + ctx.scope
            guard now - (last[slot] ?? -10) >= 1 else { return false }
            last[slot] = now; return true
        }
    }
}
