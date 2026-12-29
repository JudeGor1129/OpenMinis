#!/usr/bin/env python3
"""Check iSH device output against the requested runtime JIT variant, not the IPA name."""
import argparse
import filecmp
import json
from pathlib import Path


def verify(deps, mode):
    libs = deps / 'libs'
    identity = (libs / '.minis-build-id').read_text().strip()
    if (libs / '.minis-runtime-jit-mode').read_text().strip() != mode:
        raise ValueError('iSH export mode differs from requested runtime JIT mode')
    if '/iphoneos/' not in identity or not identity.endswith('/runtime-jit=' + mode):
        raise ValueError('wrong target or runtime JIT build id: ' + identity)
    matches = [p.parent for p in (deps / 'ish').glob('build-ios-*/.minis-build-id')
               if p.read_text().strip() == identity]
    if len(matches) != 1:
        raise ValueError('expected one matching Meson device build')
    directory = matches[0]
    options = json.loads((directory / 'meson-info/intro-buildoptions.json').read_text())
    for name, expected in (('jit', True), ('jit_emit', mode == '1')):
        values = [opt['value'] for opt in options if opt['name'] == name]
        if len(values) != 1 or values[0] is not expected:
            raise ValueError(f'{name}={values}, expected {expected}')
    for name in ('libish.a', 'libish_emu.a'):
        if not (libs / name).stat().st_size or not filecmp.cmp(directory / name, libs / name, shallow=False):
            raise ValueError('mismatched iSH device library: ' + name)
    print(f'PASS: iSH device libraries match Meson jit_emit={mode == "1"}; {identity}')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('mode', choices=('0', '1'))
    verify(Path(__file__).resolve().parents[2] / 'deps', parser.parse_args().mode)
