#!/usr/bin/env python3
"""Source and deterministic buffer tests, plus a linked selector gate at packaging."""
import argparse
from pathlib import Path
import shutil
import subprocess
import tempfile

root = Path(__file__).resolve().parents[2]
parser = argparse.ArgumentParser()
parser.add_argument('--require-swift', action='store_true')
parser.add_argument('--binary', type=Path)
parser.add_argument('--enabled', choices=['0', '1'])
args = parser.parse_args()
if (args.binary is None) != (args.enabled is None):
    parser.error('--binary and --enabled must be supplied together')
if args.binary is not None:
    raw = args.binary.read_bytes()
    present = b'receiveScrollCaptureFrame:\0' in raw
    home_present = b'receiveHomeScrollProbePan:\0' in raw
    expected = args.enabled == '1'
    if present != expected or home_present != expected:
        raise SystemExit(f'Manual scroll markers present={present}/{home_present}, expected={expected}')
    print(f'PASS: linked manual scroll diagnostics markers present={present}/{home_present}')
    raise SystemExit(0)

flag = 'MINIS_MANUAL_SCROLL_DIAGNOSTICS'
source = root / 'src/ios/Diagnostics/ScrollCaptureBuffer.swift'
ui_path = root / 'src/ios/Diagnostics/ManualScrollDiagnostics.swift'
ui = ui_path.read_text()
assert ui.startswith('#if ' + flag) and source.read_text().startswith('#if ' + flag)
assert 'link.add(to: .main, forMode: .common)' in ui and 'displayLink?.invalidate()' in ui
assert 'UIApplication.willResignActiveNotification' in ui and 'buffer?.hasExpired(at:' in ui
assert 'preferredFrameRateRange =' not in ui and 'preferredFramesPerSecond =' not in ui
assert 'capture.start()' in ui and 'capture.stop()' in ui and '.fileExporter(' in ui
assert 'JSONEncoder().encode(report)' in ui and 'Task.detached(priority: .utility)' in ui
assert 'os_signpost' not in ui and 'Thread.isMainThread' in ui
assert 'LegacyHomeScrollProbe' in ui and 'HomeScrollProbeCoordinator' in ui
assert 'isDragging' in ui and 'isDecelerating' in ui and 'contentOffset' in ui
assert 'receiveScrollCaptureFrame:' in ui and 'receiveHomeScrollProbePan:' in ui
assert 'homeScrollSamples' in source.read_text() and 'formatVersion = 3' in source.read_text()
assert 'homeProbeBound' in source.read_text() and 'homeProbeBound' in ui
assert 'public var frame' not in ui
for path in ('LegacyContentView.swift', 'ContentView.swift'):
    home = (root / 'src/ios/Views' / path).read_text()
    assert 'ManualScrollDiagnosticsView()' in home and 'title: "滑动诊断"' in home
    assert '#if ' + flag in home
project = (root / 'src/ios/Minis.xcodeproj/project.pbxproj').read_text()
for path in (source, ui_path):
    assert project.count(f'{path.name} in Sources */') == 2, path
workflow = (root / '.github/workflows/ios15.yml').read_text()
assert "github.event_name == 'workflow_dispatch' && github.ref == 'refs/heads/test/ios15-ui-scroll-diagnostics' && '1' || '0'" in workflow
assert 'Minis-iOS15-TrollStore-ManualScrollDiagnostics' in workflow
print('PASS source: opt-in compiler flag, manual controls, bounded main run loop sampling, asynchronous export, separated CI artifact')

swiftc = shutil.which('swiftc')
if swiftc is None:
    if args.require_swift:
        raise SystemExit('Swift compiler required for deterministic buffer tests')
    print('UNAVAILABLE: swiftc; deterministic Swift behavior tests not executed locally')
    raise SystemExit(0)
with tempfile.TemporaryDirectory(prefix='minis-scroll-capture-') as folder:
    test_bin = Path(folder) / 'scroll-capture-tests'
    subprocess.run([swiftc, '-O', '-swift-version', '5', '-D', flag, str(source),
                    str(root / 'scripts/ios15/tests/ScrollCaptureBufferTests.swift'), '-o', str(test_bin)],
                   check=True, timeout=90)
    subprocess.run([str(test_bin)], check=True, timeout=10)
