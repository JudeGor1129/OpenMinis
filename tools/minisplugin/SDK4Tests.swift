import Foundation

/// Integration tests use the production parser, grants and on-disk store, but
/// substitute a deterministic summary so the test never calls a real model.
@MainActor enum SDK4Tests {
    static func run(_ dir: URL) async throws {
        let root = dir.appendingPathComponent("api4-store")
        let host = PluginCenter(root: root)
        let preview = try PluginPreview.read(dir.appendingPathComponent("handoff95.turns-2.0.0.minisplugin"))
        let id = preview.id
        let a = PluginContext(session: "A", group: "qa")
        let b = PluginContext(session: "B", group: "qa")
        let c = PluginContext(session: "A", group: "other")
        try host.install(preview)
        var e = preview.entry
        e.enabled = true; e.groups = ["qa"]; e.grants = ["draft", "command"]
        do { try host.configure(e); fatalError("missing handoff grant") } catch is PluginFailure {}
        e.grants.insert("handoff")
        try host.configure(e)
        let disabled = try host.handoffPlan(c)
        precondition(disabled == nil)
        guard let plan = try host.handoffPlan(a), let second = try host.handoffPlan(b) else { fatalError("not registered") }
        precondition(plan.threshold == 95 && plan.unit == "step" && plan.document != second.document)
        var lines = [String]()
        for n in 1...95 {
            let due = try host.tickHandoff(plan, boundary: "b\(n)", finalAnswer: false) { line in
                let stored = try? host.disk.progress(plan)
                precondition(stored?.count == n && line == "本会话 · 模型轮次 \(n)/95")
                lines.append(line)
            }
            precondition(due == (n == 95))
        }
        let duplicate = try host.tickHandoff(plan, boundary: "b95", finalAnswer: true) { _ in fatalError("duplicate notification") }
        precondition(lines.count == 95)
        let empty = try host.disk.progress(second)
        let restored = try PluginCenter(root: root).disk.progress(plan)
        precondition(!duplicate && empty.count == 0 && restored.count == 95)
        var calls = 0
        do {
            _ = try await host.finishHandoff(plan, current: { true }, summarize: { "  " })
            fatalError("empty summary was stored")
        } catch is PluginFailure {}
        let before = try host.disk.progress(plan)
        precondition(before.count == 95)
        let document = try await host.finishHandoff(plan, current: { true }, summarize: {
            calls += 1; return "Mock handoff"
        })
        let opened = try host.handoffCommand(plan.binding, command: "handoffopen")
        let after = try host.disk.progress(plan)
        let other = try host.disk.latest(second)
        precondition(calls == 1 && after.count == 0 && document.contains("Mock handoff") && opened.1 == document && other == nil)
        let again = try host.tickHandoff(plan, boundary: "b95", finalAnswer: false)
        precondition(!again)
        try host.settings(id, scope: a.scope, fields: ["target":"1", "unit":"turn"])
        guard let turns = try host.handoffPlan(a) else { fatalError() }
        let intermediate = try host.tickHandoff(turns, boundary: "c1", finalAnswer: false)
        let done = try host.tickHandoff(turns, boundary: "c2", finalAnswer: true)
        precondition(!intermediate && done)
        do {
            _ = try await host.finishHandoff(turns, current: { true }, summarize: {
                host.pause(a.session, true); return "must not commit"
            })
            fatalError("stale summary committed")
        } catch {}
        let still = try host.disk.latest(turns)
        let kept = try host.disk.progress(turns)
        precondition(still == document && kept.count == 1)
        host.pause(a.session, false)
        guard let active = try host.handoffPlan(a) else { fatalError() }
        let zero = try host.handoffCommand(active.binding, command: "handoffreset")
        precondition(zero.0 == active.status(0))
        let reset = try host.disk.progress(active)
        precondition(reset.count == 0)
        try host.clear(id)
        let erased = try host.disk.latest(active)
        precondition(erased == nil)
        try await pulse(dir)
        print("PASS: API 4 grants, session isolation, step 95, turn, stale result, failure retention, save then reset")
    }
}

@MainActor extension SDK4Tests {
    static func pulse(_ dir: URL) async throws {
        let host = PluginCenter(root: dir.appendingPathComponent("pulse"))
        let p = try PluginPreview.read(dir.appendingPathComponent("demo.pulse-1.0.0.minisplugin"))
        try host.install(p)
        var e = p.entry
        e.enabled = true; e.groups = ["qa"]; e.grants = Set(p.manifest.permissions)
        e.grants.remove("context")
        do { try host.configure(e); fatalError("missing context grant") } catch is PluginFailure {}
        e.grants.insert("context"); try host.configure(e)
        let ctx = PluginContext(session: "A", group: "qa")
        guard let a = host.registrations(ctx).first,
              let b = host.registrations(PluginContext(session: "B", group: "qa")).first else { fatalError() }
        let url = try host.disk.mapURL(p.id, ctx, "session")
        let stats = PluginStats(messageCount: 17, queued: 2, inputTokens: 32, outputTokens: 9)
        _ = try await host.invoke(a, trigger: .command("pulsemark"), preview: true) { true }
        do {
            _ = try await host.invoke(a, trigger: .command("pulsemark")) { false }
            fatalError("stale write")
        } catch is PluginFailure {}
        precondition(!FileManager.default.fileExists(atPath: url.path))
        for (command, input) in [("pulsenote", "a"), ("pulseappend", "b"), ("pulsemark", ""),
                                  ("pulsestamp", ""), ("pulsepin", "team")] {
            _ = try await host.invoke(a, trigger: .command(command), input: input) { true }
        }
        _ = try await host.invoke(a, trigger: .event("tools", name: "step.ended")) { true }
        let map = try host.disk.map(url)
        precondition(map.items["atmark"] == "1" && map.items["time"] != nil)
        let mine = try await host.invoke(a, trigger: .command("pulse"), stats: stats) { true }
        let other = try await host.invoke(b, trigger: .command("pulse"), stats: stats) { true }
        let team = try await host.invoke(b, trigger: .command("pulsegroup")) { true }
        precondition(mine.1.contains("消息 17") && mine.1.contains("tools") && mine.1.hasSuffix("a\nb"))
        precondition(!other.1.contains("tools") && !other.1.contains("a\nb") && team.1.hasSuffix("team"))
        _ = try await host.invoke(a, trigger: .command("pulseclear")) { true }
        var cleared = try host.disk.map(url)
        precondition(cleared.items["note"] == nil)
        let before = cleared.items
        guard let patch = p.manifest.commands.first(where: { $0.name == "pulsestamp" }) else { fatalError() }
        for bad in [#"{"ok":"v","not.valid":"x"}"#, #"{"a":"b","a":"c"}"#, #"{"key":true}"#] {
            do { try cleared.apply(patch.action, bad); fatalError("invalid patch") } catch {}
            precondition(cleared.items == before)
        }
        try host.clear(p.id)
        precondition(!FileManager.default.fileExists(atPath: url.path))
        print("PASS: API 4 live callback after write, stats, KV operations, stale/preview, scope and atomic rejection")
    }
}
