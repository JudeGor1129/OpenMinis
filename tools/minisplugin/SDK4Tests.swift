import Foundation
import Combine
import SwiftUI
import CoreText
import CoreGraphics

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
        // Two readers of the same counter, a reader of another conversation,
        // and a writer with no reference to any chat view or status callback.
        func reader(_ p: PluginHandoffPlan) throws -> PluginHandoffMeter {
            guard let meter = try host.handoffCommand(p.binding, command: "handoffstatus").2 else { fatalError() }
            return meter
        }
        let meter = try reader(plan), mirror = try reader(plan), isolated = try reader(second)
        var lines = [String]()
        let observation = meter.$line.dropFirst().sink { line in
            let stored = try? host.disk.progress(plan)
            precondition(stored?.count == (lines.count + 1) % 96)
            lines.append(line)
        }
        defer { observation.cancel() }
        // The hosted Intel VM has no usable Metal device. Always compare CPU
        // pixels from the subscribed line. Opt into the additional SwiftUI
        // snapshot on a graphics-capable Mac: MINIS_SWIFTUI_METER_TEST=1.
        func cpuPixels(_ line: String) -> Data {
            let w = 432, h = 52
            guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8,
                bytesPerRow: w, space: CGColorSpaceCreateDeviceGray(),
                bitmapInfo: CGImageAlphaInfo.none.rawValue) else { fatalError("CPU meter context") }
            ctx.setFillColor(gray: 1, alpha: 1)
            ctx.fill(CGRect(x: 0, y: 0, width: CGFloat(w), height: CGFloat(h)))
            ctx.setFillColor(gray: 0, alpha: 1)
            let font = CTFontCreateWithName("Helvetica" as CFString, 18, nil)
            let attr = NSAttributedString(string: line, attributes: [NSAttributedString.Key(kCTFontAttributeName as String): font])
            ctx.textPosition = CGPoint(x: 6, y: 16)
            CTLineDraw(CTLineCreateWithAttributedString(attr as CFAttributedString), ctx)
            guard let image = ctx.makeImage(), let bytes = image.dataProvider?.data else { fatalError("CPU meter pixels") }
            return bytes as Data
        }
        let cpuZero = cpuPixels(meter.line)
        precondition(cpuZero == cpuPixels(mirror.line))
        if #available(macOS 13, *), ProcessInfo.processInfo.environment["MINIS_SWIFTUI_METER_TEST"] == "1" {
            let label = PluginMeterLabel(meter: meter).frame(width: 420, height: 52)
            let renderer = ImageRenderer(content: label)
            func pixels() -> Data {
                guard let cg = renderer.cgImage, let data = cg.dataProvider?.data else { fatalError("no rendered meter") }
                return data as Data
            }
            let zeroPixels = pixels()
            let due = try host.tickHandoff(plan, boundary: "b1", finalAnswer: false)
            try await Task.sleep(nanoseconds: 80_000_000)
            precondition(!due && meter.line == plan.status(1) && pixels() != zeroPixels)
            print("PASS: committed step changed the already-mounted SwiftUI meter image")
        } else { _ = try host.tickHandoff(plan, boundary: "b1", finalAnswer: false) }
        precondition(cpuPixels(meter.line) != cpuZero && cpuPixels(isolated.line) == cpuZero)
        print("PASS: CoreText CPU pixels changed on commit for the subscribed session only")
        for n in 2...95 {
            let due = try host.tickHandoff(plan, boundary: "b\(n)", finalAnswer: false)
            precondition(due == (n == 95) && meter.line == "本会话 · 模型轮次 \(n)/95")
            precondition(mirror.line == meter.line && isolated.line == second.status(0))
        }
        let duplicate = try host.tickHandoff(plan, boundary: "b95", finalAnswer: true)
        try host.reconcile(meter)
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
        precondition(before.count == 95 && meter.line == plan.status(95))
        let document = try await host.finishHandoff(plan, current: { true }, summarize: {
            calls += 1; return "Mock handoff"
        })
        let opened = try host.handoffCommand(plan.binding, command: "handoffopen")
        let after = try host.disk.progress(plan)
        let other = try host.disk.latest(second)
        precondition(calls == 1 && after.count == 0 && document.contains("Mock handoff") && opened.1 == document && other == nil)
        precondition(meter.line == plan.status(0) && mirror.line == meter.line && lines.count == 96 && opened.2 == nil)
        observation.cancel()
        precondition(cpuPixels(mirror.line) == cpuZero)
        let again = try host.tickHandoff(plan, boundary: "b95", finalAnswer: false)
        precondition(!again)
        try host.settings(id, scope: a.scope, fields: ["target":"1", "unit":"turn"])
        guard let turns = try host.handoffPlan(a) else { fatalError() }
        let turnMeter = try reader(turns)
        do { try host.reconcile(meter); fatalError("old grant") } catch is PluginFailure {}
        let intermediate = try host.tickHandoff(turns, boundary: "c1", finalAnswer: false)
        precondition(turnMeter.line == turns.status(0))
        let done = try host.tickHandoff(turns, boundary: "c2", finalAnswer: true)
        precondition(!intermediate && done && turnMeter.line == turns.status(1) && meter.line == plan.status(0))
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
        let fresh = try reader(active)
        let zero = try host.handoffCommand(active.binding, command: "handoffreset")
        precondition(zero.0 == active.status(0) && fresh.line == zero.0 && zero.2?.line == zero.0)
        precondition(turnMeter.line == turns.status(1))
        weak var closed: PluginHandoffMeter?
        do { let reader = try reader(active); closed = reader; precondition(closed != nil) }
        precondition(closed == nil)
        print("PASS: two meter readers, isolated session, reset, close, revocation and duplicate writes")
        let reset = try host.disk.progress(active)
        precondition(reset.count == 0)
        try host.clear(id)
        let erased = try host.disk.latest(active)
        precondition(erased == nil)
        try await testFlow(dir)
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
        let count = host.records.count
        let refreshed = try await host.invoke(a, trigger: .command("pulse"), stats: PluginStats(messageCount: 18), refreshing: true) { true }
        precondition(refreshed.1.contains("消息 18") && host.records.count == count)
        do {
            _ = try await host.invoke(a, trigger: .command("pulsemark"), refreshing: true) { true }
            fatalError("auto-refresh wrote state")
        } catch is PluginFailure {}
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


@MainActor extension SDK4Tests {
    static func testFlow(_ dir: URL) async throws {
        let host = PluginCenter(root: dir.appendingPathComponent("skill95"))
        let preview = try PluginPreview.read(dir.appendingPathComponent("handoff95.turns-2.1.0.minisplugin"))
        try host.install(preview)
        var e = preview.entry
        e.enabled = true; e.groups = ["qa", "elsewhere"]; e.grants = Set(preview.manifest.permissions)
        try host.configure(e)
        let a = PluginContext(session: "A", group: "qa")
        let b = PluginContext(session: "A", group: "elsewhere")
        var flow = PluginHandoffFlow()
        flow.message = "继续\n只核对进度。"; flow.modelID = "isolated/model"
        let fields = ["unit":"turn", "target":"95"]
        func save(_ value: PluginHandoffFlow) throws {
            try host.settings(e.id, scope: a.scope, fields: fields, flow: value, digest: e.digest)
        }
        for text in [" ", "\n", String(repeating: "a", count: 4097)] {
            var bad = flow; bad.message = text
            do { try save(bad); fatalError("bad message") } catch is PluginFailure {}
        }
        do { try flow.validate(unit: "step"); fatalError("step accepted") } catch is PluginFailure {}
        try save(flow)
        guard let plan = try host.handoffPlan(a), let other = try host.handoffPlan(b) else { fatalError() }
        precondition(plan.flow == flow && other.flow == nil && plan.threshold == 95)
        for i in 1...95 {
            let tool = try host.tickHandoff(plan, boundary: "t\(i)", finalAnswer: false)
            let due = try host.tickHandoff(plan, boundary: "a\(i)", finalAnswer: true, questionID: "q\(i)")
            let retry = try host.tickHandoff(plan, boundary: "retry\(i)", finalAnswer: true, questionID: "q\(i)")
            precondition(!tool && !retry && due == (i == 95))
        }
        do {
            _ = try await host.finishHandoff(plan, current: { true }, summarize: { "report" }, compact: { _ in throw PluginFailure.io })
            fatalError("failed compact accepted")
        } catch is PluginFailure {}
        let kept = try host.disk.progress(plan)
        precondition(kept.count == 95 && kept.automaticUserID == nil)
        // If authorization is lost between the Skill and compaction, no
        // compact callback may run. A stop during compaction cannot reset.
        var authorized = true
        do {
            _ = try await host.finishHandoff(plan, current: { authorized }, summarize: {
                authorized = false; return "stale report"
            }, compact: { _ in fatalError("revoked handoff compacted") })
            fatalError("revoked handoff accepted")
        } catch is PluginFailure {}
        do {
            _ = try await host.finishHandoff(plan, current: { true }, summarize: { "report" },
                                             compact: { _ in throw CancellationError() })
            fatalError("cancelled handoff accepted")
        } catch is CancellationError {}
        let cancelled = try host.disk.progress(plan)
        let failedDoc = try host.disk.latest(plan)
        precondition(cancelled.count == 95 && cancelled.automaticUserID == nil && failedDoc == nil)
        var events = [String]()
        _ = try await host.finishHandoff(plan, current: { true }, summarize: {
            events.append("skill"); return "report"
        }, compact: { report in
            precondition(report == "report"); events.append("compact")
        })
        let after = try host.disk.progress(plan)
        let again = try host.tickHandoff(plan, boundary: "a95", finalAnswer: true, questionID: "q95")
        guard let autoID = after.automaticUserID else { fatalError("missing continuation ID") }
        let resumed = try host.tickHandoff(plan, boundary: "resumed", finalAnswer: true, questionID: autoID)
        let otherSession = PluginContext(session: "B", group: "qa")
        guard let separate = try host.handoffPlan(otherSession) else { fatalError() }
        let isolated = try host.disk.progress(separate)
        precondition(!again && !resumed && after.count == 0 && events == ["skill", "compact"])
        precondition(isolated.count == 0 && isolated.automaticUserID == nil && separate.flow == flow)
        let next = try host.tickHandoff(plan, boundary: "next", finalAnswer: true, questionID: "q96")
        let restarted = try host.disk.progress(plan)
        precondition(!next && restarted.count == 1)
        try host.install(preview); try host.configure(e)
        let fresh = try host.handoffPlan(a)
        precondition(fresh != nil && fresh?.flow == nil)
        print("PASS: turn 95, automatic handoff opt-in, ordered compaction, failure retention and reinstall")
    }
}
