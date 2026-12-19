import Foundation

private func require(_ ok: @autoclosure () -> Bool, _ description: String) {
    if !ok { fatalError(description) }
}

@main
struct ShellFileScanTests {
    @MainActor static func main() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("minis-scan-" + UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let bucket = root.appendingPathComponent("minis", isDirectory: true)
        let nested = bucket.appendingPathComponent("workspace", isDirectory: true)
        try fm.createDirectory(at: nested, withIntermediateDirectories: true)
        let old = nested.appendingPathComponent("same.txt")
        let updated = nested.appendingPathComponent("updated.txt")
        let deleted = nested.appendingPathComponent("deleted.txt")
        let fresh = nested.appendingPathComponent("中文 file.txt")
        let outside = root.appendingPathComponent("outside.txt")
        let hidden = nested.appendingPathComponent(".private.txt")
        let stamp = Date(timeIntervalSince1970: 1_700_000_000)
        func write(_ url: URL, time: Date) throws {
            try Data([0x61]).write(to: url)
            try fm.setAttributes([.modificationDate: time], ofItemAtPath: url.path)
        }
        for file in [old, updated, deleted, outside, hidden] { try write(file, time: stamp) }
        try fm.createSymbolicLink(at: nested.appendingPathComponent("external-link"), withDestinationURL: outside)
        try fm.createSymbolicLink(at: nested.appendingPathComponent("broken-link"), withDestinationURL: root.appendingPathComponent("missing"))
        let viewModel = AIChatViewModel(fixture: bucket)
        let before = await viewModel.snapshotMinisFiles()
        require(before.count == 3, "expected 3 visible files, not hidden, broken, or external targets: \(before.keys)")
        try write(updated, time: stamp.addingTimeInterval(30))
        try write(fresh, time: stamp)
        try fm.removeItem(at: deleted)
        let changes = await viewModel.changedMinisFiles(since: before)
        require(changes == ["/var/minis/workspace/updated.txt", "/var/minis/workspace/中文 file.txt"], "only modified and new files: \(changes)")
        let alias = root.appendingPathComponent("minis alias")
        try fm.createSymbolicLink(at: alias, withDestinationURL: bucket)
        let aliased = await AIChatViewModel(fixture: alias).snapshotMinisFiles()
        require(aliased.count == 3 && aliased.keys.contains("/var/minis/workspace/same.txt"), "top-level alias resolves into the same guest paths")
        print("PASS: production file enumeration, timestamps, Unicode and symlink scope")
    }
}
