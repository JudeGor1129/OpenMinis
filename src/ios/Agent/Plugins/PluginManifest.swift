import Foundation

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
    struct Setting: Codable { let key, label, value: String }
    struct Action: Codable { let kind, text: String; let script: String? }
    struct Command: Codable { let name, description: String; let input: Bool; let action: Action }
    struct Tool: Codable { let name, description: String; let action: Action }
    struct Event: Codable { let name, when: String; let action: Action }
    let api: Int
    let id, name, author, version: String
    let permissions: [String]
    let settings: [Setting]
    let commands: [Command]
    let tools: [Tool]
    let events: [Event]

    static func parse(_ data: Data) throws -> Self {
        guard data.count <= 65536,
              let value = try? JSONDecoder().decode(Self.self, from: data) else { throw PluginFailure.invalid }
        guard (1...2).contains(value.api) else { throw PluginFailure("E_API", "仅支持 API 1 和受限脚本 API 2。") }
        // The archive reader has already checked duplicate keys and nesting.
        // Reject unknown members everywhere, including inside a nested action.
        let original = try JSONSerialization.jsonObject(with: data) as? NSDictionary
        let known = try JSONSerialization.jsonObject(with: JSONEncoder().encode(value)) as? NSDictionary
        guard let known, let original, known.isEqual(original) else { throw PluginFailure.invalid }
        try value.validate()
        return value
    }

    static func validText(_ text: String, _ max: Int, multiline: Bool = false) -> Bool {
        text.utf8.count <= max && text.utf8.allSatisfy { $0 >= 32 && $0 != 127 || multiline && $0 == 10 }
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
              !commands.isEmpty || !tools.isEmpty || !events.isEmpty,
              aliases(settings.map(\.key)), aliases(commands.map(\.name)), aliases(tools.map(\.name)), events.count <= 1,
              settings.allSatisfy({ label($0.label) && Self.validText($0.value, 512) }) else { throw PluginFailure.invalid }
        let reserved = Set(["clear", "compact", "memory", "thinking", "remember", "forget"])
        guard reserved.isDisjoint(with: commands.map(\.name)) else {
            throw PluginFailure("E_CONFLICT", "命令与内置功能重名，请改名。")
        }
        var needed = Set<String>()
        func check(_ rule: Action, _ kinds: [String], _ origin: String, input: Bool) throws {
            guard kinds.contains(rule.kind), !rule.text.isEmpty, Self.validText(rule.text, 2048, multiline: true) else {
                throw PluginFailure.invalid
            }
            if let js = rule.script {
                guard api == 2, !js.isEmpty, Self.validText(js, 8192, multiline: true) else { throw PluginFailure.invalid }
                needed.insert("script")
            }
            needed.insert(origin)
            if rule.kind == "draft" { needed.insert("draft") }
            if rule.kind == "store" { needed.insert("storage") }
            _ = try rule.render { key in
                if key == "state" && origin != "model" { needed.insert("storage"); return "" }
                if key == "status" && origin == "event" || key == "input" && input { return "" }
                if settings.contains(where: { key == "setting." + $0.key }) { return "" }
                throw PluginFailure("E_MANIFEST", "不支持的模板变量或数据流。")
            }
        }
        for command in commands {
            guard label(command.description, 200) else { throw PluginFailure.invalid }
            try check(command.action, ["card", "draft", "store"], "command", input: command.input)
        }
        for tool in tools {
            guard label(tool.description, 200) else { throw PluginFailure.invalid }
            try check(tool.action, ["return"], "model", input: true)
        }
        for event in events {
            guard event.name == "turn.ended", ["always", "finished", "stopped"].contains(event.when) else { throw PluginFailure.invalid }
            try check(event.action, ["store", "card"], "event", input: false)
        }
        guard Set(permissions) == needed, needed.count == permissions.count else {
            throw PluginFailure("E_PERMISSION", "权限声明不匹配，应为：" + needed.sorted().joined(separator: ", "))
        }
    }
}

extension PluginManifest.Action {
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
}

struct PluginInvocation {
    let manifest: PluginManifest
    let action: PluginManifest.Action
    let values: PluginValues
    let input: String
    let status: String
    func evaluate() throws -> String {
        guard input.utf8.count <= 2048 else { throw PluginFailure.input }
        let started = ProcessInfo.processInfo.systemUptime
        let output = try action.render { key in
            switch key {
            case "input": return input
            case "status": return status
            case "state": return values.state
            default:
                guard let field = manifest.settings.first(where: { "setting." + $0.key == key }) else { throw PluginFailure.invalid }
                return values.fields[field.key] ?? field.value
            }
        }
        guard ProcessInfo.processInfo.systemUptime - started < 0.25 else { throw PluginFailure.limit }
        guard let js = action.script else { return output }
        var fields = [String:String]()
        for f in manifest.settings { fields[f.key] = values.fields[f.key] ?? f.value }
        return try PluginSDK.evaluate(js, payload: PluginSDK(input: input, status: status, text: output, settings: fields))
    }
}

/// Only immutable property values cross the engine boundary, never a Swift object.
struct PluginSDK: Encodable {
    let version = 2
    let input, status, text: String
    let settings: [String:String]
    // This gate also runs in release builds on first actual use on this device.
    static let ready: Bool = MPIsolateTest() == 1
    static func evaluate(_ js: String, payload: PluginSDK) throws -> String {
        guard ready else { throw PluginFailure("E_ISOLATION", "脚本自检失败，已禁止执行。") }
        let bytes = try JSONEncoder().encode(payload)
        let encoded = String(decoding: bytes, as: UTF8.self)
        var output = [CChar](repeating: 0, count: 4096)
        let n = js.withCString { code in encoded.withCString { data in MPIsolateRun(code, data, &output) } }
        switch n {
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
