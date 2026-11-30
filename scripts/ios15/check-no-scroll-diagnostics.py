#!/usr/bin/env python3
"""Check that the retired scroll sampler is absent from sources or the linked app."""
import argparse
import mmap
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
APP = ROOT / 'src/ios'
BINARY_MARKERS = (
    'receiveScrollCaptureFrame:', 'receiveHomeScrollProbePan:',
    'ManualScrollDiagnostics', 'ManualScrollCapture', 'ScrollCaptureBuffer',
    'LegacyHomeScrollProbe', 'LegacyScrollTrace', 'MinisHomeScrollMode=', 'Minis-SlideTrace-',
)
SOURCE_MARKERS = BINARY_MARKERS + (
    'MINIS_MANUAL_SCROLL_DIAGNOSTICS', 'MINIS_HOME_SCROLL_', 'home_scroll_mode',
    'homeScrollTarget', 'legacyTraceChatVisibility', 'HomeScrollProbeCoordinator', '滑动诊断',
)

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument('--binary', type=Path, help='Check the linked app executable instead of sources.')
args = parser.parse_args()
if args.binary:
    with args.binary.open('rb') as fp:
        if not fp.read(1):
            raise SystemExit('error: cannot verify an empty executable')
        with mmap.mmap(fp.fileno(), 0, access=mmap.ACCESS_READ) as data:
            found = [marker for marker in BINARY_MARKERS if data.find(marker.encode()) >= 0]
    if found:
        raise SystemExit('error: retired scroll diagnostics in executable: ' + ', '.join(found))
    print('PASS: no manual scroll diagnostics markers in linked Minis executable.')
else:
    paths = list(APP.rglob('*.swift')) + [
        APP / 'Minis.xcodeproj/project.pbxproj',
        ROOT / '.github/workflows/ios15.yml',
        ROOT / 'scripts/ios15/build-diagnostics.sh',
        ROOT / 'scripts/ios15/check-navigation.sh',
    ]
    errors = []
    for path in paths:
        text = path.read_bytes()
        errors.extend(f'{path.relative_to(ROOT)}: {marker}'
                      for marker in SOURCE_MARKERS if marker.encode() in text)
    if errors:
        raise SystemExit('error: retired scroll diagnostics references:\n' + '\n'.join(errors))
    print('PASS: no manual scroll diagnostics in app sources, project or build configuration.')
