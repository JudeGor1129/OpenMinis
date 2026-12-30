import Foundation
import CoreFoundation

/// API 1 is data, never code. No general expression evaluator or host bridge.
struct PluginFailure: LocalizedError {
    let code: String
    let message: String
    init(_ code: String, _ message: String) { self.code = code; self.message = message }
    var errorDescription: String? { "\(code) · \(message)" }
    static let stale = PluginFailure("E_STALE", "授权、版本或会话已变化，请重新选择。")
    static let invalid = PluginFailure("E_MANIFEST", "清单字段、名称或长度无效，请用离线校验器检查。")
    static let limit = PluginFailure("E_LIMIT", "超出插件资源限制，请缩短输入或清理数据。")
    static let io = PluginFailure("E_IO", "无法读取或保存插件，请检查文件和剩余空间。")
    static let input = PluginFailure("E_INPUT", "请输入非空文本，最多 2048 字节。")
}

struct PluginManifest: Codable, Identifiable {
    struct Setting: Codable {
        let key, label, value: String
        let kind: String?
        let options: [String]?
        let min, max: Int?
        func accepts(_ raw: String) -> Bool {
            guard PluginManifest.validText(raw, 512) else { return false }
            switch kind ?? "text" {
            case "text": return options == nil && min == nil && max == nil
            case "toggle": return options == nil && min == nil && max == nil && ["true","false"].contains(raw)
            case "choice":
                guard let options, (2...12).contains(options.count), Set(options).count == options.count,
                      options.allSatisfy({ !$0.isEmpty && PluginManifest.validText($0, 64) }) else { return false }
                return min == nil && max == nil && options.contains(raw)
            case "integer":
                guard options == nil, let min, let max, min >= -1000000, max <= 1000000,
                      let n = Int(raw), String(n) == raw else { return false }
                return min <= n && n <= max
            default: return false
            }
        }
        func resolved(_ fields: [String:String]) -> String {
            if let raw = fields[key], accepts(raw) { return raw }
            return value
        }
    }
    struct Field: Codable {
        let name, description, type: String
        let required: Bool
    }
    struct Condition: Codable { let key, equals: String }
    struct Action: Codable {
        let kind, text: String
        let script, title, style: String?
        let condition: Condition?
        var context: Bool? = nil
        var scope: String? = nil
        var key: String? = nil
        var buttons: [String]? = nil
        var live: Bool? = nil
        var extended: Bool { context != nil || scope != nil || key != nil || buttons != nil || live != nil }
        var writesKV: Bool { ["set", "append", "increment", "remove", "patch"].contains(kind) }
    }
    struct Command: Codable { let name, description: String; let input: Bool; let action: Action; var file: Bool? = nil }
    struct Tool: Codable {
        let name, description: String
        let action: Action
        let parameters, output: [Field]?
    }
    static let extraEvents = ["step.ended":["tools","answer"], "usage.updated":["updated"],
        "handoff.started":["started"], "handoff.ended":["saved","failed"], "queue.changed":["queued","empty"]]
    static let eventStates = ["turn.ended":["finished","stopped"],"turn.started":["started"],
        "tool.started":["started"],"tool.ended":["finished","failed","stopped"],
        "session.opened":["opened"],"session.closed":["closed"]].merging(extraEvents) { old, _ in old }
    struct Event: Codable { let name, when: String; let action: Action }
    let api: Int
    let id, name, author, version: String
    let permissions: [String]
    let settings: [Setting]
    let commands: [Command]
    let tools: [Tool]
    let events: [Event]
    struct Handoff: Codable { let thresholdKey, unitKey: String }
    var handoff: Handoff? = nil
    static let handoffCommands: Set<String> = ["handoffStatus", "handoffReset", "handoffOpen"]

    static func parse(_ data: Data) throws -> Self {
        guard data.count <= 65536,
              let value = try? JSONDecoder().decode(Self.self, from: data) else { throw PluginFailure.invalid }
        guard (1...4).contains(value.api) else { throw PluginFailure("E_API", "此版本支持 API 1 至 4。") }
        // The archive reader has already checked duplicate keys and nesting.
        // Reject unknown members everywhere, including inside a nested action.
        let original = try JSONSerialization.jsonObject(with: data) as? NSDictionary
        let known = try JSONSerialization.jsonObject(with: JSONEncoder().encode(value)) as? NSDictionary
        guard let known, let original, known.isEqual(original) else { throw PluginFailure.invalid }
        try value.validate()
        return value
    }

    static func validText(_ text: String, _ max: Int, multiline: Bool = false) -> Bool {
        text.utf8.count <= max && !text.unicodeScalars.contains(where: { [0x85,0x2028,0x2029].contains($0.value) }) && text.utf8.allSatisfy { $0 >= 32 && $0 != 127 || multiline && $0 == 10 }
    }
    private func validate() throws {
        func matches(_ text: String, _ pattern: String) -> Bool {
            text.range(of: "\\A(?:" + pattern + ")\\z", options: .regularExpression) != nil
        }
        func aliases(_ names: [String]) -> Bool {
            names.count <= 8 && Set(names).count == names.count && names.allSatisfy { matches($0, "[a-z][a-z0-9_]{0,15}") }
        }
        func label(_ value: String, _ length: Int = 64) -> Bool {
            !value.isEmpty && Self.validText(value, length)
        }
        let digit = "(0|[1-9][0-9]{0,3})"
        guard matches(id, "[a-z][a-z0-9]{1,11}[.][a-z][a-z0-9]{1,11}"),
              matches(version, "\(digit)[.]\(digit)[.]\(digit)"), label(name), label(author),
              handoff != nil || !commands.isEmpty || !tools.isEmpty || !events.isEmpty,
              aliases(settings.map(\.key)), aliases(commands.map(\.name)), aliases(tools.map(\.name)), events.count <= (api == 4 ? 11 : (api >= 3 ? 6 : 1)),
              Set(events.map(\.name)).count == events.count,
              settings.allSatisfy({ label($0.label) && $0.accepts($0.value) && (api >= 3 || $0.kind == nil) }) else { throw PluginFailure.invalid }
        let reserved = Set(["clear", "compact", "memory", "thinking", "remember", "forget"])
        guard reserved.isDisjoint(with: commands.map(\.name)) else {
            throw PluginFailure("E_CONFLICT", "命令与内置功能重名，请改名。")
        }
        var needed = Set<String>()
        if let spec = handoff {
            guard api == 4,
                  let n = settings.first(where: { $0.key == spec.thresholdKey }), n.kind == "integer",
                  let low = n.min, let high = n.max, low >= 1, high <= 1000,
                  let unit = settings.first(where: { $0.key == spec.unitKey }), unit.kind == "choice",
                  unit.options?.sorted() == ["step", "turn"] else { throw PluginFailure.invalid }
            needed.insert("handoff")
        }
        func validateFields(_ fields: [Field]?) throws {
            guard let fields else { return }
            guard api >= 3, aliases(fields.map(\.name)), fields.contains(where: { $0.required }),
                  fields.allSatisfy({ label($0.description, 200) && ["string","integer","number","boolean"].contains($0.type) }) else {
                throw PluginFailure("E_SCHEMA", "工具字段必须唯一并指定类型，每组至少有一个必填字段。")
            }
        }
        func check(_ rule: Action, _ kinds: [String], _ origin: String, input: Bool, args: [Field]? = nil) throws {
            if let c = rule.condition {
                guard api >= 3, settings.first(where: { $0.key == c.key })?.accepts(c.equals) == true else { throw PluginFailure.invalid }
            }
            if rule.style != nil || rule.title != nil {
                guard api >= 3, rule.kind == "card", ["info","success","warning"].contains(rule.style ?? "info"),
                      label(rule.title ?? name) else { throw PluginFailure.invalid }
            }
            if rule.extended || rule.writesKV {
                guard api == 4, origin != "model" else { throw PluginFailure.invalid }
                if let context = rule.context {
                    guard context else { throw PluginFailure.invalid }; needed.insert("context")
                }
                if let scope = rule.scope {
                    guard ["session", "group"].contains(scope), rule.kind != "store" else { throw PluginFailure.invalid }
                    needed.insert("storage")
                }
                if rule.writesKV {
                    guard rule.scope != nil else { throw PluginFailure.invalid }
                    if rule.kind == "patch" {
                        guard rule.key == nil, rule.script != nil else { throw PluginFailure.invalid }
                    } else {
                        guard let key = rule.key, aliases([key]) else { throw PluginFailure.invalid }
                        if rule.kind == "remove" && (rule.text != "-" || rule.script != nil) { throw PluginFailure.invalid }
                    }
                } else if rule.key != nil { throw PluginFailure.invalid }
                if let buttons = rule.buttons {
                    guard origin == "command", rule.kind == "card", (1...4).contains(buttons.count),
                          Set(buttons).count == buttons.count else { throw PluginFailure.invalid }
                    for button in buttons {
                        switch button {
                        case "copy", "share": needed.insert("export")
                        case "draft", "newDraft": needed.insert("draft")
                        default: throw PluginFailure.invalid
                        }
                    }
                }
                if let live = rule.live {
                    guard live, origin == "command", rule.kind == "card", !input else { throw PluginFailure.invalid }
                    needed.insert("event")
                }
            }
            guard kinds.contains(rule.kind) || rule.writesKV, !rule.text.isEmpty, Self.validText(rule.text, 2048, multiline: true) else {
                throw PluginFailure.invalid
            }
            if let js = rule.script {
                guard api >= 2, !js.isEmpty, Self.validText(js, 8192, multiline: true) else { throw PluginFailure.invalid }
                needed.insert("script")
            }
            needed.insert(origin)
            if rule.kind == "draft" { needed.insert("draft") }
            if rule.kind == "store" { needed.insert("storage") }
            _ = try rule.render { key in
                if api == 4 && ["host.now", "host.unix", "host.name", "host.version"].contains(key) { return "" }
                if rule.context == true, key.hasPrefix("context."), PluginStats().fields[String(key.dropFirst(8))] != nil { return "" }
                if rule.scope != nil, key.hasPrefix("kv."), aliases([String(key.dropFirst(3))]) { return "" }
                if key == "event" && origin == "event" && api >= 3 { return "" }
                if args?.contains(where: { key == "arg." + $0.name }) == true { return "" }
                if key == "state" && origin != "model" { needed.insert("storage"); return "" }
                if key == "status" && origin == "event" || key == "input" && input { return "" }
                if settings.contains(where: { key == "setting." + $0.key }) { return "" }
                throw PluginFailure("E_MANIFEST", "不支持的模板变量或数据流。")
            }
        }
        for command in commands {
            guard label(command.description, 200) else { throw PluginFailure.invalid }
            let action = command.action
            if Self.handoffCommands.contains(action.kind) {
                guard handoff != nil, !action.extended, !command.input, command.file == nil,
                      action.text == "-", action.script == nil, action.title == nil,
                      action.style == nil, action.condition == nil else { throw PluginFailure.invalid }
                needed.insert("command")
                continue
            }
            if let file = command.file {
                guard api >= 3, file, !action.extended, command.input, command.action.kind == "card" else { throw PluginFailure.invalid }
                needed.insert("file")
            }
            try check(command.action, ["card", "draft", "store"], "command", input: command.input)
        }
        for tool in tools {
            guard label(tool.description, 200) else { throw PluginFailure.invalid }
            try validateFields(tool.parameters); try validateFields(tool.output)
            try check(tool.action, ["return"], "model", input: true, args: tool.parameters)
        }
        for event in events {
            guard api >= 3 || event.name == "turn.ended", api == 4 || Self.extraEvents[event.name] == nil,
                  let states = Self.eventStates[event.name],
                  event.when == "always" || states.contains(event.when) else { throw PluginFailure.invalid }
            try check(event.action, ["store", "card"], "event", input: false)
        }
        guard Set(permissions) == needed, needed.count == permissions.count else {
            throw PluginFailure("E_PERMISSION", "权限声明不匹配，应为：" + needed.sorted().joined(separator: ", "))
        }
    }
}

extension PluginManifest.Action {
    var usesHostClock: Bool {
        guard live == true, kind == "card" else { return false }
        return text.contains("{{host.now}}") || text.contains("{{host.unix}}") ||
            (script?.contains("host") == true)
    }

    /// One pass over UTF-8. Substitutions are literal data, never reparsed.
    func render(_ value: (String) throws -> String) throws -> String {
        let bytes = Array(text.utf8)
        var out = [UInt8]()
        var i = 0
        while i < bytes.count {
            if bytes[i] == 123 {
                guard i + 1 < bytes.count, bytes[i + 1] == 123,
                      let end = bytes[(i + 2)...].firstIndex(of: 125),
                      end + 1 < bytes.count, bytes[end + 1] == 125 else { throw PluginFailure.invalid }
                let key = String(decoding: bytes[(i + 2)..<end], as: UTF8.self)
                let part = try value(key)
                guard part.utf8.count <= 4096 - out.count else { throw PluginFailure.limit }
                out.append(contentsOf: part.utf8)
                i = end + 2
            } else {
                guard bytes[i] != 125 else { throw PluginFailure.invalid }
                guard out.count < 4096 else { throw PluginFailure.limit }
                out.append(bytes[i]); i += 1
            }
        }
        return String(decoding: out, as: UTF8.self)
    }
}

struct PluginContext: Equatable {
    let session: String
    let group: String?
    var scope: String { group.map { "group:" + $0 } ?? "ungrouped" }
}

struct PluginValues: Codable {
    var fields = [String: String]()
    var state = ""
    // Host-only settings. Never included in PluginSDK, templates or manifests.
    var handoffFlow: PluginHandoffFlow?
    var flowGrant: String?
}

/// Numeric and boolean snapshots only. Never encode a PluginContext or a message.
struct PluginStats {
    var messageCount = 0, queued = 0, inputTokens = 0, outputTokens = 0, cacheRead = 0, cacheWrite = 0
    var running = false, canResume = false, grouped = false
    var fields: [String:PluginScalar] {
        ["messageCount": .integer(messageCount), "queued": .integer(queued),
         "inputTokens": .integer(inputTokens), "outputTokens": .integer(outputTokens),
         "cacheRead": .integer(cacheRead), "cacheWrite": .integer(cacheWrite),
         "running": .boolean(running), "canResume": .boolean(canResume), "grouped": .boolean(grouped)]
    }
}

struct PluginInvocation {
    let manifest: PluginManifest
    let action: PluginManifest.Action
    let values: PluginValues
    let input: String
    let status: String
    var file: PluginFileInfo? = nil
    var event = ""
    var args: [String:PluginScalar] = [:]
    var stats: PluginStats? = nil
    var entries: [String:String]? = nil
    func evaluate() throws -> String {
        guard input.utf8.count <= 2048 else { throw PluginFailure.input }
        let started = ProcessInfo.processInfo.systemUptime
        let snapshot = action.context == true ? stats?.fields : nil
        let kv = action.scope == nil ? nil : entries
        var host: [String:PluginScalar]?
        if manifest.api == 4 {
            let now = Date()
            let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown"
            host = ["name": .string("Minis"), "version": .string(version),
                    "unix": .integer(Int(now.timeIntervalSince1970)), "now": .string(ISO8601DateFormatter().string(from: now))]
        }
        let output = try action.render { key in
            if key.hasPrefix("host."), let value = host?[String(key.dropFirst(5))] { return value.text }
            if key.hasPrefix("context."), let value = snapshot?[String(key.dropFirst(8))] { return value.text }
            if key.hasPrefix("kv."), let kv { return kv[String(key.dropFirst(3))] ?? "" }
            switch key {
            case "input": return input
            case "status": return status
            case "event": return event
            case let k where k.hasPrefix("arg."): return args[String(k.dropFirst(4))]?.text ?? ""
            case "state": return values.state
            default:
                guard let field = manifest.settings.first(where: { "setting." + $0.key == key }) else { throw PluginFailure.invalid }
                return field.resolved(values.fields)
            }
        }
        guard ProcessInfo.processInfo.systemUptime - started < 0.25 else { throw PluginFailure.limit }
        guard let js = action.script else { return output }
        var fields = [String:String]()
        for f in manifest.settings { fields[f.key] = f.resolved(values.fields) }
        return try PluginSDK.evaluate(js, payload: PluginSDK(version: manifest.api, input: input, status: status, text: output, settings: fields, event: event, args: args, file: file,
            host: host, context: snapshot, kv: kv))
    }
}

/// Only immutable property values cross the engine boundary, never a Swift object.
struct PluginSDK: Encodable {
    let version: Int
    let input, status, text: String
    let settings: [String:String]
    let event: String
    let args: [String:PluginScalar]
    let file: PluginFileInfo?
    var host: [String:PluginScalar]? = nil
    var context: [String:PluginScalar]? = nil
    var kv: [String:String]? = nil
    // This gate also runs in release builds on first actual use on this device.
    static let ready: Bool = MPIsolateTest() == 1
    static func evaluate(_ js: String, payload: PluginSDK) throws -> String {
        guard ready else { throw PluginFailure("E_ISOLATION", "脚本自检失败，已禁止执行。") }
        let bytes = try JSONEncoder().encode(payload)
        let encoded = String(decoding: bytes, as: UTF8.self)
        var output = [CChar](repeating: 0, count: 4096)
        var line: Int32 = 0
        let n = js.withCString { code in encoded.withCString { data in MPIsolateRunDetailed(code, data, &output, &line) } }
        let location = line > 0 ? "第 \(line) 行：" : ""
        switch n {
        case -5: throw PluginFailure("E_SYNTAX", location + "检查语法和表达式。")
        case -6: throw PluginFailure("E_SCRIPT", location + "脚本抛出异常或超出内存限制。")
        case -7: throw PluginFailure("E_RETURN", "必须返回字符串，结构化输出请使用 JSON.stringify。")
        case -2: throw PluginFailure("E_TIMEOUT", "脚本运行超时，已终止。")
        case -3: throw PluginFailure.limit
        case -4: throw PluginFailure("E_BUSY", "脚本引擎忙，请稍后重试。")
        case 0...4096:
            guard let text = String(bytes: output.prefix(Int(n)).map({ UInt8(bitPattern: $0) }), encoding: .utf8),
                  !text.utf8.contains(0) else { throw PluginFailure.invalid }
            return text
        default: throw PluginFailure("E_SCRIPT", "脚本执行失败：检查语法、内存限制和字符串返回值。")
        }
    }
}

/// A single strict conversion for model inputs, preview inputs and typed outputs.
/// Never let NSNumber bridge true to 1 or stringify complex JSON silently.
enum PluginScalar: Encodable {
    case string(String), integer(Int), boolean(Bool), number(Double)
    var text: String {
        switch self {
        case .string(let s): return s
        case .integer(let i): return String(i)
        case .boolean(let b): return String(b)
        case .number(let d): return String(d)
        }
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .string(let v): try c.encode(v)
        case .integer(let v): try c.encode(v)
        case .boolean(let v): try c.encode(v)
        case .number(let v): try c.encode(v)
        }
    }
    static func valid(_ raw: Any, type: String) -> PluginScalar? {
        if type == "string", let s = raw as? String, !s.utf8.contains(0) { return .string(s) }
        guard let n = raw as? NSNumber else { return nil }
        if CFGetTypeID(n) == CFBooleanGetTypeID() { return type == "boolean" ? .boolean(n.boolValue) : nil }
        let v = n.doubleValue
        guard v.isFinite else { return nil }
        if type == "number" { return .number(v) }
        if type == "integer", abs(v) <= 9007199254740991, let i = Int(exactly: v),
           n.compare(NSNumber(value: i)) == .orderedSame { return .integer(i) }
        return nil
    }
    static func parse(_ raw: String, schema: [PluginManifest.Field], output: Bool = false) throws -> [String:PluginScalar] {
        let bad = PluginFailure(output ? "E_OUTPUT" : "E_INPUT", output ? "返回的 JSON 不符合工具输出定义。" : "请按工具定义传入 JSON 对象，检查类型和必填字段。")
        let bytes = Data(raw.utf8)
        guard bytes.count <= (output ? 4096 : 2048), (try? PluginArchive.checkKeys(Array(bytes))) != nil,
              let obj = (try? JSONSerialization.jsonObject(with: bytes)) as? [String:Any],
              Set(obj.keys).isSubset(of: Set(schema.map(\.name))) else { throw bad }
        var dict = [String:PluginScalar]()
        for f in schema {
            guard let v = obj[f.name] else { if f.required { throw bad }; continue }
            guard let checked = valid(v, type: f.type) else { throw bad }
            dict[f.name] = checked
        }
        return dict
    }
}

struct PluginFileInfo: Encodable {
    let size: Int
    let truncated: Bool
}

/// Created by a file picker, never from a manifest, model or stored string.
/// Keep the security-scoped URL on the native side, consume once, read one prefix.
final class PluginFileLease: @unchecked Sendable {
    private let lock = NSLock()
    private var selected: URL?
    private let deadline = ProcessInfo.processInfo.systemUptime + 60
    private let token, id, command: String
    init(url: URL, binding: PluginBinding, command: String) {
        selected = url; token = binding.token; id = binding.m.id; self.command = command
    }
    func consume(_ binding: PluginBinding, _ name: String) throws -> (String, PluginFileInfo) {
        lock.lock(); let once = selected; selected = nil; lock.unlock()
        guard let url = once, url.isFileURL, token == binding.token, id == binding.m.id,
              command == name, ProcessInfo.processInfo.systemUptime < deadline else { throw PluginFailure.stale }
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        let attrs = try url.resourceValues(forKeys: [.isRegularFileKey,.isSymbolicLinkKey,.fileSizeKey])
        guard attrs.isRegularFile == true, attrs.isSymbolicLink != true,
              let size = attrs.fileSize, size >= 0 else { throw PluginFailure.io }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let prefix = try handle.read(upToCount: 1024) ?? Data()
        guard prefix.count == min(1024,size), ProcessInfo.processInfo.systemUptime < deadline else { throw PluginFailure.stale }
        if prefix.contains(0) { throw PluginFailure("E_FILE", "请选择 UTF-8 文本文件。") }
        for n in 0...(size > prefix.count ? 3 : 0) {
            if let text = String(data: prefix.dropLast(n), encoding: .utf8) {
                return (text, PluginFileInfo(size: size, truncated: size > prefix.count - n))
            }
        }
        throw PluginFailure("E_FILE", "无法读取 UTF-8 文本前缀。")
    }
}
