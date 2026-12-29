import Foundation

@MainActor enum SDK3Tests {
    static func run(_ dir: URL) async throws {
        let root = dir.appendingPathComponent("v3-store")
        let host = PluginCenter(root: root)
        let ctx = PluginContext(session: "session-a", group: "a")
        for id in ["demo.structured", "demo.forms"] {
            let p = try PluginPreview.read(dir.appendingPathComponent(id + "-1.0.0.minisplugin"))
            try host.install(p)
            var e = p.entry
            e.enabled = true; e.groups = ["a"]; e.grants = Set(p.manifest.permissions)
            try host.configure(e)
        }
        let safe = PluginCenter(root: root, safeLaunch: true)
        precondition(!safe.active && safe.registrations(ctx).isEmpty)
        do { try safe.suspend(false); fatalError("bypassed safe launch") }
        catch let e as PluginFailure { precondition(e.code == "E_SAFE") }
        let bindings = host.registrations(ctx)
        guard let demo = bindings.first(where: { $0.m.id == "demo.structured" }),
              let spec = demo.m.tools.first, let schema = spec.output else { fatalError("missing sumints") }
        let key = demo.toolID("sumints")
        let sum = try await host.invoke(demo, trigger: .tool(key), input: #"{"a":2,"b":3}"#) { true }
        precondition(sum.1 == #"{"total":5}"#)
        for invalid in [#"{"a":true,"b":3}"#, #"{"a":1}"#, #"{"a":1,"b":2,"z":4}"#] {
            do {
                _ = try await host.invoke(demo, trigger: .tool(key), input: invalid) { true }
                fatalError("accepted bad arguments")
            } catch let e as PluginFailure { precondition(e.code == "E_INPUT") }
        }
        for invalid in [#"{"total":false}"#, #"{"total":1,"total":2}"#, #"{"total":1.2}"#] {
            do { _ = try PluginScalar.parse(invalid, schema: schema, output: true); fatalError("bad result") }
            catch let e as PluginFailure { precondition(e.code == "E_OUTPUT") }
        }
        let token = UUID()
        let initial = host.events(ctx, turn: token, status: "failed", name: "tool.ended")
        precondition(initial.count == 2)
        precondition(host.events(ctx, turn: token, status: "failed", name: "tool.ended").isEmpty)
        guard let forms = initial.first(where: { $0.m.id == "demo.forms" }) else { fatalError("forms missing") }
        let trigger = PluginCenter.Trigger.event("failed", name: "tool.ended")
        _ = try await host.invoke(forms, trigger: trigger, preview: true) { true }
        let before = try host.disk.values(forms.m.id, ctx.scope)
        precondition(before.state.isEmpty)
        _ = try await host.invoke(forms, trigger: trigger) { true }
        let after = try host.disk.values(forms.m.id, ctx.scope)
        precondition(after.state == "tool.ended:failed")
        try host.settings(demo.m.id, scope: ctx.scope, fields: ["notify":"false"])
        let fresh = host.registrations(ctx).first { $0.m.id == demo.m.id }!
        do { _ = try await host.invoke(fresh, trigger: trigger) { true }; fatalError("condition ignored") }
        catch let e as PluginFailure { precondition(e.code == "E_CONDITION") }
        do { try host.settings(forms.m.id, scope: ctx.scope, fields: ["count":"21"]); fatalError("bad range") }
        catch let e as PluginFailure { precondition(e.code == "E_MANIFEST") }
        let prefix = try PluginPreview.read(dir.appendingPathComponent("demo.prefix-1.0.0.minisplugin"))
        try host.install(prefix)
        var entry = prefix.entry
        entry.enabled = true; entry.groups = ["a"]; entry.grants = Set(prefix.manifest.permissions)
        try host.configure(entry)
        let fileBinding = host.registrations(ctx).first { $0.m.id == prefix.id }!
        let fileURL = dir.appendingPathComponent("fixture.txt")
        try Data(repeating: 65, count: 16384).write(to: fileURL)
        let lease = PluginFileLease(url: fileURL, binding: fileBinding, command: "fileprefix")
        let prefixResult = try await host.invoke(fileBinding, trigger: .command("fileprefix"), lease: lease) { true }
        precondition(prefixResult.1 == "16384 bytes; 1024 chars in prefix")
        do { _ = try lease.consume(fileBinding, "fileprefix"); fatalError("lease reused") }
        catch let e as PluginFailure { precondition(e.code == "E_STALE") }
        do {
            _ = try await host.invoke(fileBinding, trigger: .command("fileprefix"), input: "must not be a path") { true }
            fatalError("picker bypassed")
        } catch let e as PluginFailure { precondition(e.code == "E_STALE") }
        host.underPressure()
        host.enqueue { fatalError("accepted event under pressure") }
        precondition(host.skippedEvents == 1)
        print("PASS: API 3 typed tools, external scripts, event conditions, preview, pressure, safe mode")
    }
}
