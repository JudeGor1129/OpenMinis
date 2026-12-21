import Foundation
import Darwin

private func require(_ ok: Bool, _ description: String) {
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
        let sameStamp = nested.appendingPathComponent("same-stamp.txt")
        let stamp = Date(timeIntervalSince1970: 1_700_000_000)
        func write(_ url: URL, time: Date) throws {
            try Data([0x61]).write(to: url)
            try fm.setAttributes([.modificationDate: time], ofItemAtPath: url.path)
        }
        for file in [old, updated, deleted, outside, hidden, sameStamp] { try write(file, time: stamp) }
        try fm.createSymbolicLink(at: nested.appendingPathComponent("external-link"), withDestinationURL: outside)
        try fm.createSymbolicLink(at: nested.appendingPathComponent("broken-link"), withDestinationURL: root.appendingPathComponent("missing"))
        let viewModel = AIChatViewModel(fixture: bucket)
        require(AIChatViewModel.canSkipShellFileScan(command: "true"), "exact pure builtin may skip scans")
        require(AIChatViewModel.canSkipShellFileScan(command: " :  \n"), "whitespace around exact builtin is harmless")
        for unsafe in ["true; touch x", "true > x", "echo $(touch x)", "sh script.sh", "true arg"] {
            require(!AIChatViewModel.canSkipShellFileScan(command: unsafe), "side effects and shell syntax must scan: \(unsafe)")
        }
        let before = await viewModel.snapshotMinisFiles()
        let detailedBefore = await viewModel.snapshotMinisFileScan()
        require(before.count == 4, "expected 4 visible files, not hidden, broken, or external targets: \(before.keys)")
        require(detailedBefore.complete && detailedBefore.files.count == 4, "metadata baseline must be complete")
        try write(updated, time: stamp.addingTimeInterval(30))
        try write(fresh, time: stamp)
        try Data([0x62]).write(to: sameStamp)
        try fm.setAttributes([.modificationDate: stamp], ofItemAtPath: sameStamp.path)
        try fm.removeItem(at: deleted)
        let changes = await viewModel.changedMinisFiles(since: before)
        require(changes == ["/var/minis/workspace/updated.txt", "/var/minis/workspace/中文 file.txt"], "only modified and new files: \(changes)")
        let fingerprintDelta = await viewModel.changedMinisFiles(since: detailedBefore)
        require(fingerprintDelta.complete, "post delta scan must be complete")
        require(fingerprintDelta.paths == ["/var/minis/workspace/same-stamp.txt", "/var/minis/workspace/updated.txt", "/var/minis/workspace/中文 file.txt"], "size catches same-mtime writes: \(fingerprintDelta.paths)")
        let alias = root.appendingPathComponent("minis alias")
        try fm.createSymbolicLink(at: alias, withDestinationURL: bucket)
        let aliased = await AIChatViewModel(fixture: alias).snapshotMinisFiles()
        require(aliased.count == 4 && aliased.keys.contains("/var/minis/workspace/same.txt"), "top-level alias resolves into the same guest paths")
        print("PASS: production file enumeration, delta fingerprints, safe fast path and symlink scope")
    }
}
