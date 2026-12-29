import Foundation
// Only the app container locator is substituted; use actual production stores.
enum ContainerLocator { static let applicationSupportDirectory = URL(fileURLWithPath: CommandLine.arguments[1]) }
@main struct RuntimeTests {
    @MainActor static func main() async throws {
        let dir = ContainerLocator.applicationSupportDirectory
        let host = PluginCenter(root: dir.appendingPathComponent("test-store"))
        let a = PluginContext(session: "A", group: "a")
        let b = PluginContext(session: "B", group: "b")
        for id in ["demo.format", "demo.turn", "demo.count"] {
            let p = try PluginPreview.read(dir.appendingPathComponent(id + "-1.0.0.minisplugin"))
            try host.install(p)
            var e = p.entry
            e.enabled = true; e.groups = ["a", "b"]; e.grants = Set(p.manifest.permissions)
            try host.configure(e)
        }
        try host.settings("demo.format", scope: a.scope, fields: ["label":"A"])
        let av = try host.disk.values("demo.format", a.scope)
        let bv = try host.disk.values("demo.format", b.scope)
        precondition(av.fields["label"] == "A" && bv.fields.isEmpty)
        let bindings = host.registrations(a)
        precondition(bindings.count == 3)
        let script = bindings.first { $0.m.id == "demo.count" }!
        let result = try await host.invoke(script, trigger: .command("countchars"), input: "abc") { true }
        precondition(result.1 == "3 characters")
        host.pause("A", true)
        precondition(host.registrations(a).isEmpty && host.registrations(b).count == 3)
        host.pause("A", false)
        do {
            _ = try await host.invoke(script, trigger: .command("countchars"), input: "z") { true }
            fatalError("stale binding accepted")
        } catch let failure as PluginFailure { precondition(failure.code == "E_STALE") }
        try await SDK3Tests.run(dir)
        try await SDK4Tests.run(dir)
        try await PluginStressTests.run(dir)
        try host.suspend(true)
        precondition(!host.active)
        print("PASS: host imports, script, group isolation, stale handles, suspension")
    }
}
