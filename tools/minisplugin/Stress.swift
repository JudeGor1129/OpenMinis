import Foundation

// Add to the existing CLI target; call try await PluginStressTests.run(dir) from its main.
@MainActor enum PluginStressTests {
    private static let a = PluginContext(session: "stress-A", group: "a")
    private static let b = PluginContext(session: "stress-B", group: "b")

    static func run(_ dir: URL) async throws {
        let url = dir.appendingPathComponent("demo.format-1.0.0.minisplugin")
        let sample = try PluginPreview.read(url)
        precondition(sample.id == "demo.format" && sample.manifest.version == "1.0.0")
        let root = dir.appendingPathComponent("stress-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        try await policy(sample, PluginCenter(root: root.appendingPathComponent("policy")))
        try await versions(sample, url, root.appendingPathComponent("versions"))
        try await scale(sample, PluginCenter(root: root.appendingPathComponent("scale")))
        print("PASS: plugin permissions, conflicts, presets, update/rollback and registration stress")
    }

    // Only demo.format has to be packaged. Re-parse each derivative with the real validator.
    private static func variant(_ p: PluginPreview, id: String, version: String = "1.0.0",
                                command: String = "formatnote", tool: String = "wraptext") throws -> PluginPreview {
        let m = p.manifest
        let copy = PluginManifest(api: m.api, id: id, name: id == m.id ? m.name : id,
            author: m.author, version: version, permissions: m.permissions, settings: m.settings,
            commands: m.commands.map { .init(name: command, description: $0.description, input: $0.input, action: $0.action) },
            tools: m.tools.map { .init(name: tool, description: $0.description, action: $0.action, parameters: $0.parameters, output: $0.output) }, events: m.events)
        let data = try JSONEncoder().encode(copy)
        let parsed = try PluginManifest.parse(data)
        return PluginPreview(manifest: parsed, data: data)
    }

    private static func approval(_ host: PluginCenter, _ id: String, group: String = "a") throws -> PluginEntry {
        guard var e = host.index.entries[id] else { preconditionFailure("Missing \(id)") }
        let m = try host.disk.manifest(e)
        e.enabled = true; e.groups = [group]; e.global = false; e.grants = Set(m.permissions)
        return e
    }

    private static func reject(_ code: String, line: UInt = #line,
                               _ operation: @MainActor () async throws -> Void) async throws {
        do {
            try await operation()
            preconditionFailure("Expected \(code)", line: line)
        } catch let error as PluginFailure {
            precondition(error.code == code, "Expected \(code), got \(error.code)", line: line)
        }
    }

    // The sample and its variants each declare one command and one tool. A manifest
    // declaring a tool is not proof of model authorization; exercise invoke separately.
    @discardableResult
    private static func check(_ host: PluginCenter, _ ctx: PluginContext, _ ids: Set<String>,
                              line: UInt = #line) -> [String: PluginBinding] {
        let bindings = host.registrations(ctx)
        let actual = bindings.map { $0.m.id }
        precondition(actual.count == ids.count && Set(actual) == ids, "Unexpected bindings: \(actual)", line: line)
        let commands = bindings.flatMap { $0.m.commands.map(\.name) }
        let tools = bindings.flatMap { $0.m.tools.map(\.name) }
        for names in [commands, tools] {
            precondition(names.count == ids.count && Set(names).count == ids.count, "Duplicate/missing alias", line: line)
        }
        return Dictionary(uniqueKeysWithValues: bindings.map { ($0.m.id, $0) })
    }

    private static func draft(_ host: PluginCenter, _ binding: PluginBinding, _ input: String,
                              command: String = "formatnote") async throws {
        let result = try await host.invoke(binding, trigger: .command(command), input: input) { true }
        precondition(result.0 == "draft" && result.1 == "备注：" + input, "Bad draft: \(input)")
    }

    private static func policy(_ p: PluginPreview, _ host: PluginCenter) async throws {
        try host.install(p)
        let allowed = try approval(host, p.id)
        var missing = allowed
        missing.grants.remove("draft")
        try await reject("E_PERMISSION") { try host.configure(missing) }
        var extra = allowed
        extra.grants.insert("storage")
        try await reject("E_PERMISSION") { try host.configure(extra) }
        check(host, a, [])
        try host.configure(allowed)
        try host.preset("solo", save: true)
        let original = check(host, a, [p.id])[p.id]!
        let key = original.toolID("wraptext")
        let output = try await host.invoke(original, trigger: .tool(key), input: "ok") { true }
        precondition(output.0 == "return" && output.1 == "备注：ok")

        // Separate command-only and tool-only collisions, and a disjoint-group control.
        let sameCommand = try variant(p, id: "qa.command", tool: "otherwrap")
        let sameTool = try variant(p, id: "qa.tool", command: "othernote")
        try host.install(sameCommand)
        try host.install(sameTool)
        let overlap = try approval(host, sameCommand.id)
        try await reject("E_CONFLICT") { try host.configure(overlap) }
        let other = try approval(host, sameCommand.id, group: "b")
        try host.configure(other)
        var global = try approval(host, sameTool.id, group: "b")
        global.global = true
        try await reject("E_CONFLICT") { try host.configure(global) }
        check(host, a, [p.id]); check(host, b, [other.id])
        check(host, PluginContext(session: "none", group: nil), [])

        var limited = allowed
        limited.enabled = false; limited.grants.remove("model")
        try host.configure(limited)
        try host.preset("solo")
        check(host, b, [])
        let live = check(host, a, [p.id])[p.id]!
        precondition(host.index.entries[p.id]?.grants == limited.grants)
        try await draft(host, live, "local")
        // Use a current tool ID, not one invalidated by reconfiguration.
        try await reject("E_STALE") {
            _ = try await host.invoke(live, trigger: .tool(live.toolID("wraptext")), input: "deny") { true }
        }
        try host.configure(other)
        for revoked in [missing.grants, Set<String>()] {
            limited.grants = revoked
            try host.configure(limited)
            try await reject("E_STALE") { try host.preset("solo") }
            let saved = try host.disk.load()
            precondition(saved.entries[p.id]?.grants == revoked && saved.entries[p.id]?.enabled == false)
            precondition(saved.entries[other.id]?.enabled == true)
            check(host, a, []); check(host, b, [other.id])
        }
    }

    private static func locked(_ host: PluginCenter, _ preview: PluginPreview) throws {
        let stored = try host.disk.load()
        for index in [host.index, stored] {
            guard let e = index.entries[preview.id] else { preconditionFailure("Package missing") }
            precondition(e.digest == preview.entry.digest && e.version == preview.manifest.version)
            precondition(!e.enabled && !e.global && e.groups.isEmpty && e.grants.isEmpty)
        }
        check(host, a, [])
    }

    private static func versions(_ p: PluginPreview, _ url: URL, _ root: URL) async throws {
        let host = PluginCenter(root: root)
        let id = p.id
        try host.install(p)
        let first = try approval(host, id)
        try host.configure(first)
        try host.preset("v1", save: true)
        let old = check(host, a, [id])[id]!
        let v2 = try variant(p, id: id, version: "2.0.0", command: "formatnext")
        let before = try PluginDisk.read(host.disk.index, limit: 524288)

        // Reject both a broken ZIP at preview and damaged bytes at install's disk revalidation.
        let zip = try PluginDisk.read(url, limit: 262144)
        let badURL = root.appendingPathComponent("broken.minisplugin")
        try Data(zip.prefix(16)).write(to: badURL)
        try await reject("E_ARCHIVE") { _ = try PluginPreview.read(badURL) }
        let broken = PluginPreview(manifest: v2.manifest, data: Data(v2.data.dropLast()))
        try await reject("E_MANIFEST") { try host.install(broken) }
        let after = try PluginDisk.read(host.disk.index, limit: 524288)
        let kept = try PluginDisk.read(host.disk.package(first), limit: 65536)
        precondition(before == after && kept == p.data)
        precondition(!FileManager.default.fileExists(atPath: host.disk.package(broken.entry).path))
        precondition(host.index.entries[id]?.digest == first.digest && host.index.history?[id] == nil)
        try await draft(host, old, "intact")
        let cold = PluginCenter(root: root)
        let reloaded = check(cold, a, [id])[id]!
        try await draft(cold, reloaded, "restart")

        try host.install(v2)
        try locked(host, v2)
        try await reject("E_STALE") { try host.configure(first) }
        try host.configure(approval(host, id))
        let next = check(host, a, [id])[id]!
        precondition(next.m.version == "2.0.0")
        // V2 is fully approved: only the digest mismatch can invalidate this preset.
        try await reject("E_STALE") { try host.preset("v1") }
        try await reject("E_STALE") { try await draft(host, old, "stale") }
        try await draft(host, next, "upgrade", command: "formatnext")

        let history = host.index.history?[id] ?? []
        guard let prior = history.first(where: { $0.digest == first.digest }) else {
            preconditionFailure("V1 not in history")
        }
        let restored = try host.rollbackPreview(prior)
        precondition(restored.data == p.data)
        try host.install(restored)
        try locked(host, p)
        try await reject("E_STALE") { try host.preset("v1") }
        let back = host.index.history?[id] ?? []
        precondition(back.count == 1 && back.contains { $0.digest == v2.entry.digest })
        try host.configure(approval(host, id))
        try await reject("E_STALE") { try await draft(host, next, "stale", command: "formatnext") }
        try await reject("E_STALE") { try await draft(host, old, "stale") }
        let current = check(host, a, [id])[id]!
        precondition(current.m.version == first.version)
        try await draft(host, current, "rollback")
    }

    private static func scale(_ p: PluginPreview, _ host: PluginCenter) async throws {
        let clock = ProcessInfo.processInfo
        let start = clock.systemUptime
        for n in 0..<50 {
            try autoreleasepool {
                let item = try variant(p, id: "load.p\(n)", command: "note\(n)", tool: "wrap\(n)")
                try host.install(item)
            }
        }
        precondition(host.index.entries.count == 50 && !host.active)
        precondition(host.index.entries.values.allSatisfy { !$0.enabled && $0.grants.isEmpty })
        check(host, a, [])
        let installed = clock.systemUptime
        let ids = Set((0..<10).map { "load.p\($0)" })
        for id in ids {
            try autoreleasepool { try host.configure(approval(host, id)) }
        }
        check(host, a, ids)
        let activated = clock.systemUptime
        // Cover both 10 of 50 and a steady state of 50 off alongside 10 on.
        for n in 50..<60 {
            try autoreleasepool {
                let item = try variant(p, id: "load.p\(n)", command: "note\(n)", tool: "wrap\(n)")
                try host.install(item)
            }
        }
        let snapshot = try host.disk.load()
        precondition(snapshot.entries.count == 60 && snapshot.entries.values.filter { !$0.enabled }.count == 50)
        check(host, b, [])
        let target = "load.p0"
        let peers = ids.subtracting([target])
        let original = check(host, a, ids)[target]!
        let on = try approval(host, target)
        var off = on
        off.enabled = false
        let cycling = clock.systemUptime
        // Keep just one invocation in flight. Drain temporary Foundation objects on each pass.
        for n in 1...100 {
            let live = try autoreleasepool { () throws -> PluginBinding in
                try host.configure(off)
                check(host, a, peers)
                try host.configure(on)
                let current = check(host, a, ids)[target]!
                check(host, a, ids)
                return current
            }
            try await draft(host, live, "cycle-\(n)", command: "note0")
            precondition(host.records.count == n, "Unexpected invocation count at \(n)")
        }
        let end = clock.systemUptime
        try await reject("E_STALE") { try await draft(host, original, "stale", command: "note0") }
        precondition(host.records.allSatisfy { $0.plugin == target && $0.reason == "/note0" && $0.result == "完成" })
        host.trim()
        precondition(host.records.count == 10)
        check(host, a, ids); check(host, b, [])
        let cold = PluginCenter(root: host.disk.root)
        check(cold, a, ids); check(cold, b, [])
        print("CI only (ms): install50=\(Int((installed - start) * 1000)) " +
              "enable10=\(Int((activated - installed) * 1000)) cycles100=\(Int((end - cycling) * 1000))")
    }
}
