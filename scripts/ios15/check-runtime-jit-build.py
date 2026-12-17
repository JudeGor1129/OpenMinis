#!/usr/bin/env python3
"""Exercise actual Bash build functions with mocked compiler commands, never Xcode."""
import os, re, subprocess, tempfile
from pathlib import Path
ROOT=Path(__file__).resolve().parents[2]
BUILD=ROOT/'deps/build_ish.sh'
WORKFLOW=ROOT/'.github/workflows/ios15.yml'

def main():
    text=BUILD.read_text(); workflow=WORKFLOW.read_text()
    assert text.count('main "$@"')==1
    prefix=text.rsplit('main "$@"',1)[0]
    subprocess.run(['bash','-n',str(BUILD)],check=True)
    package=(ROOT/'scripts/ios15/package-trollstore.sh').read_text()
    assert 'RUNTIME_JIT="${MINIS_EXPERIMENTAL_RUNTIME_JIT:-0}"' in package
    assert 'MINIS_EXPERIMENTAL_RUNTIME_JIT must be 0 or 1' in package
    assert 'Minis-iOS15-TrollStore${JIT_SUFFIX}-test.ipa' in package
    assert 'No StikDebug' in package and 'does not grant JIT permission' in package
    assert 'AOJIT/interpreter fallback' in package
    assert "MINIS_EXPERIMENTAL_RUNTIME_JIT: ${{ github.event_name == 'workflow_dispatch' && inputs.experimental_runtime_jit && '1' || '0' }}" in workflow
    assert "experimental_runtime_jit:\n        description:" in workflow
    group=workflow.split('      experimental_runtime_jit:',1)[1].split('      aojit_off:',1)[0]
    assert 'type: boolean' in group and 'default: false' in group
    checkout=workflow.split('  navigation-check:',1)[1].split('      - name: Type-check navigation fallback for iOS 15',1)[0]
    assert 'uses: actions/checkout@v4' in checkout and '          fetch-depth: 0' in checkout
    assert '          persist-credentials: false' in checkout
    assert text.index('    prepare_output_mode\n') < text.index('    for platform in $PLATFORMS; do')
    env=dict(os.environ)
    with tempfile.TemporaryDirectory(prefix='minis-jit-build-') as directory:
        tmp=Path(directory); functions=tmp/'functions.sh'; functions.write_text(prefix)
        for bad in ('','true','false','2','01','-1','yes'):
            e=dict(env,MINIS_EXPERIMENTAL_RUNTIME_JIT=bad)
            p=subprocess.run(['bash',str(functions)],env=e,capture_output=True,timeout=15)
            assert p.returncode!=0 and b'Invalid MINIS_EXPERIMENTAL_RUNTIME_JIT' in p.stderr, bad
        for mode in ('unset','0','1'):
            for platform in ('iphoneos','iphonesimulator'):
                for configured in (0,1):
                    case=tmp/(mode+'-'+platform+'-'+str(configured)); case.mkdir()
                    script=case/'test.sh'
                    script.write_text('''set -euo pipefail
source "$FUNCS"
SCRIPT_DIR="$CASE/deps"
ISH_DIR="$CASE/ish"
OUTPUT_LIBS="$CASE/libs"
OUTPUT_INCLUDE="$CASE/include"
mkdir -p "$SCRIPT_DIR" "$ISH_DIR/asbestos/guest-arm64"
log_info() { :; }
log_success() { :; }
git() { printf '%s\\n' "$ISH_PIN"; }
python3() { printf 'overlay %s\\n' "$*" >> "$CASE/trace"; }
meson() { printf 'meson %s\\n' "$*" >> "$CASE/trace"; }
ninja() { printf 'ninja %s\\n' "$*" >> "$CASE/trace"; }
prepare_output_mode
select_platform "$TEST_PLATFORM"
mkdir -p "$BUILD_DIR"
printf '%s\\n' "$BUILD_DIR" > "$CASE/selected"
if [ "$CONFIGURED" = 1 ]; then touch "$BUILD_DIR/build.ninja"; fi
printf 'base jit\\n' > "$ISH_DIR/asbestos/guest-arm64/jit.c"
build_ish
printf 'new-header\\n' > "$ISH_DIR/asbestos/guest-arm64/minis_runtime_jit.h"
for name in libish.a libish_emu.a libfakefs.a; do printf 'new-output\\n' > "$BUILD_DIR/$name"; done
copy_libs
cmp "$ISH_DIR/asbestos/guest-arm64/minis_runtime_jit.h" "$OUTPUT_INCLUDE/ish/asbestos/guest-arm64/minis_runtime_jit.h"
printf '#include "minis_runtime_jit.inc"\\n' > "$ISH_DIR/asbestos/guest-arm64/jit.c"
printf 'REENTRY\\n' >> "$CASE/trace"
build_ish
''')
                    e=dict(env,FUNCS=str(functions),CASE=str(case),TEST_PLATFORM=platform,CONFIGURED=str(configured))
                    e.pop('MINIS_EXPERIMENTAL_RUNTIME_JIT',None)
                    if mode!='unset': e['MINIS_EXPERIMENTAL_RUNTIME_JIT']=mode
                    subprocess.run(['bash',str(script)],env=e,check=True,capture_output=True,timeout=20)
                    trace=(case/'trace').read_text(); first,again=trace.split('REENTRY\n')
                    emitting=mode=='1'; flag='-Djit_emit='+('true' if emitting else 'false')
                    for part in (first,again):
                        lines=[x for x in part.splitlines() if x.startswith('meson ')]
                        assert len(lines)==1 and flag in lines[0]
                        assert ('meson configure' if configured else 'meson setup') in lines[0]
                        assert 'apply-runtime-jit.py' in part and '--preflight' in part and '--check' in part
                    assert '--stage getcpu' in first and '--stage procfs' in first
                    assert 'apply-procfs.py' not in again
                    selected=(case/'selected').read_text().strip()
                    stem='build-ios' if platform=='iphoneos' else 'build-ios-sim'
                    assert selected.endswith(stem+'-8a61cd5d3a6e-runtime-procfs-v3-recycle-code10'+('-runtime-jit' if emitting else ''))
                    output=case/'libs'/('iphonesimulator' if platform=='iphonesimulator' else '')
                    identity=(output/'.minis-build-id').read_text().strip()
                    assert identity.startswith('8a61cd5d3a6e226d6a56cfd556123b8658225f69/runtime-procfs-v3-recycle-code10/code-version=10/')
                    assert identity.endswith('runtime-jit='+str(int(emitting)))
        # Mode transitions preserve old archives outside common link paths, both directions.
        case=tmp/'transitions'; case.mkdir()
        s=case/'test.sh'; s.write_text('''set -euo pipefail
source "$FUNCS"
SCRIPT_DIR="$CASE/deps"; OUTPUT_LIBS="$CASE/libs"; mkdir -p "$SCRIPT_DIR" "$OUTPUT_LIBS/iphonesimulator"
printf old > "$OUTPUT_LIBS/libish.a"; printf oldsim > "$OUTPUT_LIBS/iphonesimulator/libish.a"
printf other > "$OUTPUT_LIBS/libother.a"; printf othersim > "$OUTPUT_LIBS/iphonesimulator/libother.a"
MINIS_EXPERIMENTAL_RUNTIME_JIT=1; prepare_output_mode
[ "$(cat "$OUTPUT_LIBS/libother.a")" = other ] && [ "$(cat "$OUTPUT_LIBS/iphonesimulator/libother.a")" = othersim ]
[ ! -e "$OUTPUT_LIBS/libish.a" ] && [ ! -e "$OUTPUT_LIBS/iphonesimulator/libish.a" ]
printf experiment > "$OUTPUT_LIBS/libish.a"
MINIS_EXPERIMENTAL_RUNTIME_JIT=0; prepare_output_mode
[ ! -e "$OUTPUT_LIBS/libish.a" ]
[ "$(find "$SCRIPT_DIR" -name libish.a | wc -l | tr -d ' ')" = 3 ]
# Source upgrade with unchanged emitter mode also quarantines BOTH SDKs.
printf stale > "$OUTPUT_LIBS/libish.a"; printf stalesim > "$OUTPUT_LIBS/iphonesimulator/libish.a"
printf old-pin > "$OUTPUT_LIBS/.minis-ish-source-id"
prepare_output_mode
[ ! -e "$OUTPUT_LIBS/libish.a" ] && [ ! -e "$OUTPUT_LIBS/iphonesimulator/libish.a" ]
[ "$(find "$SCRIPT_DIR" -name libish.a | wc -l | tr -d ' ')" = 5 ]
[ "$(cat "$OUTPUT_LIBS/libother.a")" = other ]
[ "$(cat "$OUTPUT_LIBS/.minis-ish-source-id")" = "$ISH_PIN/$ISH_OVERLAY_REV/code-version=10" ]
printf current > "$OUTPUT_LIBS/libish.a"
prepare_output_mode
[ "$(cat "$OUTPUT_LIBS/libish.a")" = current ]
# An unmarked legacy output is never trusted even if its mode is still zero.
rm "$OUTPUT_LIBS/.minis-ish-source-id"
prepare_output_mode
[ ! -e "$OUTPUT_LIBS/libish.a" ]
[ "$(find "$SCRIPT_DIR" -name libish.a | wc -l | tr -d ' ')" = 6 ]
printf invalid > "$OUTPUT_LIBS/.minis-runtime-jit-mode"
prepare_output_mode
''')
        p=subprocess.run(['bash',str(s)],env=dict(env,FUNCS=str(functions),CASE=str(case),MINIS_EXPERIMENTAL_RUNTIME_JIT='0'),capture_output=True,timeout=20)
        assert p.returncode!=0 and b'Invalid iSH output mode marker' in p.stdout+p.stderr
        # Exercise clean only in this disposable fixture, never in the worktree.
        case=tmp/'clean'; case.mkdir()
        s=case/'test.sh'; s.write_text('''set -euo pipefail
source "$FUNCS"
SCRIPT_DIR="$CASE/deps"; ISH_DIR="$CASE/ish"
OUTPUT_LIBS="$CASE/libs"; OUTPUT_INCLUDE="$CASE/include"; OUTPUT_RESOURCES="$CASE/resources"
log_info() { :; }; log_success() { :; }
mkdir -p "$OUTPUT_LIBS" "$OUTPUT_INCLUDE" "$OUTPUT_RESOURCES"
mkdir -p "$ISH_DIR/build-ios-other-revision" "$SCRIPT_DIR/.ish-libs-mode-preserve"
for stem in build-ios build-ios-sim; do
    for mode in "" "-runtime-jit"; do
        mkdir -p "$ISH_DIR/$stem$mode" "$ISH_DIR/$stem$ISH_CACHE_SUFFIX$mode"
    done
 done
clean_build
for stem in build-ios build-ios-sim; do
    for mode in "" "-runtime-jit"; do
        [ ! -e "$ISH_DIR/$stem$mode" ] && [ ! -e "$ISH_DIR/$stem$ISH_CACHE_SUFFIX$mode" ]
    done
 done
[ ! -e "$OUTPUT_LIBS" ] && [ ! -e "$OUTPUT_INCLUDE" ] && [ ! -e "$OUTPUT_RESOURCES" ]
[ -d "$ISH_DIR/build-ios-other-revision" ] && [ -d "$SCRIPT_DIR/.ish-libs-mode-preserve" ]
''')
        subprocess.run(['bash',str(s)],env=dict(env,FUNCS=str(functions),CASE=str(case),MINIS_EXPERIMENTAL_RUNTIME_JIT='0'),check=True,capture_output=True,timeout=20)
    print('PASS: actual build Bash functions, 12 SDK/mode/setup cases x2 passes, 7 invalid inputs, source/mode quarantine, bounded clean and workflow opt-in')

if __name__=='__main__': main()
