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
        for n in 1...95 {
            let due = try host.tickHandoff(plan, boundary: "b\(n)", finalAnswer: false)
            precondition(due == (n == 95))
        }
        let duplicate = try host.tickHandoff(plan, boundary: "b95", finalAnswer: true)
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
        _ = try host.handoffCommand(active.binding, command: "handoffreset")
        let reset = try host.disk.progress(active)
        precondition(reset.count == 0)
        try host.clear(id)
        let erased = try host.disk.latest(active)
        precondition(erased == nil)
        print("PASS: API 4 grants, session isolation, step 95, turn, stale result, failure retention, save then reset")
    }
}
