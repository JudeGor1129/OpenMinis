#!/usr/bin/env python3
"""Compile/test the production snapshot archive, schema and actor adapter.
Only unrelated database/log dependencies are stubbed, never tested logic.
"""
import argparse
from pathlib import Path
import shutil
import subprocess
import tempfile
ROOT = Path(__file__).resolve().parents[2]
IOS = ROOT / 'src/ios'
p = argparse.ArgumentParser()
p.add_argument('--require-swift', action='store_true')
p.add_argument('--source-only', action='store_true')
a = p.parse_args()
store = (IOS/'Agent/Chat/ChatStore.swift').read_text()
def section(start, end):
    assert store.count(start) == 1, start
    part = store.split(start, 1)[1]
    assert end in part, end
    return part.split(end, 1)[0]
models = 'import Foundation\n'
models += 'struct MediaRef' + section('struct MediaRef', '/// A tool call requested')
models += 'struct ToolSnapshot' + section('struct ToolSnapshot', '/// Result of executing')
adapter = '    func boundedTextSnapshot' + section('    func boundedTextSnapshot', '    /// Resolve the on-disk URL')
models += '''
struct FixtureLogger { func warning(_ message: String) {} }
actor ChatStore {
    let minisBaseURL: URL
    let logger = FixtureLogger()
    private var records: [String] = []
    init(root: URL) { minisBaseURL = root }
    func markDirty(recordType: String, recordId: String) { records.append(recordType + ":" + recordId) }
    func dirtyRecords() -> [String] { records }
''' + adapter + '\n}\n'
archive = IOS/'Shared/ToolSnapshotTextStorage.swift'
concurrent = (IOS/'Agent/Chat/AIChatViewModel+ConcurrentTools.swift').read_text()
persistence = (IOS/'Agent/Chat/AIChatViewModel+Persistence.swift').read_text()
ui = (IOS/'Views/Chat/ToolLiveSheet.swift').read_text()
pbx = (IOS/'Minis.xcodeproj/project.pbxproj').read_text()
checks = {
    'dedicated optional archive field': 'let textArchiveRef: MediaRef?' in models,
    'source compatible initializer': 'textArchiveRef: MediaRef? = nil' in models,
    'production adapter forwards cancellation': 'onCancel: { worker.cancel() }' in adapter,
    'failed archive keeps original': 'catch {' in adapter and 'return snapshot' in adapter.split('catch {', 1)[1],
    'live snapshots archived before history retention': concurrent.index('boundedTextSnapshot(snapshot,') < concurrent.index('let snapshotItem = ToolSnapshotItem(', concurrent.index('// Create snapshot')),
    'file snapshots no longer read whole files': 'String(contentsOf: hostURL' not in concurrent and 'BoundedTextFileReader.readPreview' in concurrent,
    'restored snapshots use same adapter': 'finalSnap = await ChatStore.shared.boundedTextSnapshot(' in persistence,
    'remote previews bounded without upload': 'syncArchive: remoteDeviceId == nil' in persistence and 'if syncArchive, let ref = bounded.textArchiveRef' in adapter,
    'original captured before display compaction': concurrent.index('let persistentSnapshot = snapshot') < concurrent.index('snapshot = await ChatStore.shared.boundedTextSnapshot'),
    'full original used by message persistence': 'snapshotEntry: (toolName: tu.name, snapshot: persistentSnapshot)' in concurrent,
    'bounded display used by long-lived history': 'id: tu.id, toolName: tu.name, snapshot: snapshot, mediaResolver: snapshotResolver' in concurrent,
    'archived previews cannot fall back to unbounded input': 'if item.snapshot.textArchiveRef != nil {' in ui and 'Preview unavailable; open the full snapshot.' in ui,
    'missing archive is disclosed': 'isReadableFile(atPath: url.path)' in ui and 'snapshotArchiveUnavailable = true' in ui,
    'existing snapshot persistence retained': 'snapshot: snap, pageURL:' in persistence,
    'full text UI uses dedicated reference': 'if let ref = item.snapshot.textArchiveRef {' in ui,
    'no eager archived text read in UI': 'String(contentsOf:' not in ui[ui.index('private func snapshotContent'):ui.index('private func browserResultContent')],
    'archive helper registered': pbx.count('ToolSnapshotTextStorage.swift') == 6,
    'reader helper registered': pbx.count('BoundedTextFileReader.swift') == 6,
}
for name, ok in checks.items():
    print(('PASS' if ok else 'FAIL') + ': ' + name, flush=True)
assert all(checks.values()), 'snapshot integration source guard failed'
if a.source_only:
    print(f'PASS: {len(checks)} source guards only; no Swift execution claimed.')
    raise SystemExit(0)
if not shutil.which('swiftc') or not shutil.which('xcrun'):
    print('UNAVAILABLE: macOS Swift/Xcode needed for production XCTest and iOS 15 type-check.')
    raise SystemExit(2 if a.require_swift else 0)
def run(command):
    print('+', ' '.join(map(str, command)), flush=True)
    subprocess.run(command, cwd=ROOT, check=True)
with tempfile.TemporaryDirectory(prefix='minis-snapshot-tests-') as tmp:
    package = Path(tmp)
    sources = package/'Sources/Minis'
    tests = package/'Tests/MinisTests'
    sources.mkdir(parents=True)
    tests.mkdir(parents=True)
    (package/'Package.swift').write_text('''// swift-tools-version: 5.9
import PackageDescription
let package = Package(name: "SnapshotFixtures", platforms: [.macOS(.v12)],
    targets: [.target(name: "Minis"), .testTarget(name: "MinisTests", dependencies: ["Minis"])])
''')
    (sources/'ProductionModelsAndAdapter.swift').write_text(models)
    shutil.copyfile(archive, sources/archive.name)
    test_source = ROOT/'scripts/ios15/tests/ToolSnapshotTextStorageTests.swift'
    shutil.copyfile(test_source, tests/test_source.name)
    run(['xcrun', 'swift', 'test', '--package-path', str(package), '-j', '2'])
    sdk = subprocess.check_output(['xcrun', '--sdk', 'iphoneos', '--show-sdk-path'], text=True).strip()
    run(['xcrun', '--sdk', 'iphoneos', 'swiftc', '-swift-version', '5', '-typecheck',
         '-target', 'arm64-apple-ios15.0', '-sdk', sdk, '-module-name', 'SnapshotCompileFixture',
         str(sources/'ProductionModelsAndAdapter.swift'), str(archive)])
print('PASS: production snapshot XCTest and archive/actor/schema iOS 15 type-check. Full app/device validation is separate.')
