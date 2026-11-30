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
parser.add_argument('--mode', choices=['tap-actions', 'baseline', 'no-context', 'no-feedback', 'no-interactions'], default='baseline')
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
    modes = ('tap-actions', 'baseline', 'no-context', 'no-feedback', 'no-interactions')
    found_modes = {mode for mode in modes if ('MinisHomeScrollMode=' + mode).encode() + b'\0' in raw}
    expected_modes = {args.mode} if expected else set()
    if found_modes != expected_modes:
        raise SystemExit(f'Home interaction modes {found_modes}, expected {expected_modes}')
    print(f'PASS: linked manual scroll diagnostics markers present={present}/{home_present}, modes={sorted(found_modes)}')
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
assert 'homeScrollSamples' in source.read_text() and 'formatVersion = 4' in source.read_text()
assert 'homeInteractionMode = HomeScrollExperiment.mode' in source.read_text()
assert 'defaultFilename: "Minis-SlideTrace-" + HomeScrollExperiment.mode' in ui
assert 'Text(verbatim: HomeScrollExperiment.label)' in ui
legacy_home = (root / 'src/ios/Views/LegacyContentView.swift').read_text()
assert legacy_home.count('#if MINIS_MANUAL_SCROLL_DIAGNOSTICS && !MINIS_HOME_SCROLL_TAP_ACTIONS\n') == 2
assert legacy_home.count('.contextMenu {') == 2
assert legacy_home.count('#if !MINIS_HOME_SCROLL_NO_CONTEXT_MENU') == 2
assert legacy_home.count('MinisPressFeedbackStyle(homeScrollTarget: true)') == 4
chrome = (root / 'src/ios/Shared/MinisNavigationContainer.swift').read_text()
assert '#if MINIS_MANUAL_SCROLL_DIAGNOSTICS && MINIS_HOME_SCROLL_NO_PRESS_FEEDBACK' in chrome
assert 'if homeScrollTarget' in chrome
build = (root / 'scripts/ios15/build-diagnostics.sh').read_text()
assert '${MINIS_HOME_SCROLL_MODE:-tap-actions}' in build
assert "tap-actions) swift_conditions+=' MINIS_HOME_SCROLL_TAP_ACTIONS'" in build
assert 'home scroll experiments require manual scroll diagnostics' in build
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
    for mode, flags in (
        ('tap-actions', ['MINIS_HOME_SCROLL_TAP_ACTIONS']),
        ('baseline', []),
        ('no-context', ['MINIS_HOME_SCROLL_NO_CONTEXT_MENU']),
        ('no-feedback', ['MINIS_HOME_SCROLL_NO_PRESS_FEEDBACK']),
        ('no-interactions', ['MINIS_HOME_SCROLL_NO_CONTEXT_MENU', 'MINIS_HOME_SCROLL_NO_PRESS_FEEDBACK']),
    ):
        test_bin = Path(folder) / ('scroll-capture-' + mode)
        definitions = [item for name in [flag, *flags] for item in ['-D', name]]
        subprocess.run([swiftc, '-O', '-swift-version', '5', *definitions, str(source),
                        str(root / 'scripts/ios15/tests/ScrollCaptureBufferTests.swift'), '-o', str(test_bin)],
                       check=True, timeout=90)
        subprocess.run([str(test_bin)], check=True, timeout=10)
        print('PASS: diagnostic report configuration ' + mode)
