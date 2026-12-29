#!/usr/bin/env python3
"""Test actual CI bootstrap functions with synthetic tools/network, never macOS claims."""
import hashlib, os, re, shlex, shutil, struct, subprocess, tempfile
from pathlib import Path
ROOT=Path(__file__).resolve().parents[2]
SCRIPT=ROOT/'scripts/ios15/prepare-ci-native-deps.sh'
CHECKS=0

def main():
    global CHECKS
    text=SCRIPT.read_text()
    subprocess.run(['bash','-n',str(SCRIPT)],check=True)
    assert text.count('\nmain "$@"\n')==1
    prefix=text.rsplit('\nmain "$@"\n',1)[0]
    commands=[x.strip() for x in text.splitlines() if x.strip() and not x.lstrip().startswith('#')]
    assert not any(re.search(r'\bbrew\s+(install|upgrade|update|link)\b',x) for x in commands)
    assert 'brew --prefix llvm@18' in text
    assert '--no-index --no-deps --only-binary=:all:' in text
    assert '--enable-option-checking=fatal' in text and '--without-zlib' not in text
    assert 'case "$host_arch" in' in text and 'arm64)  brew_root=/opt/homebrew' in text
    assert 'x86_64) brew_root=/usr/local' in text
    assert 'safe_alias "$llvm" "$brew_root/opt/llvm"' in text
    assert 'safe_alias "$work/libarchive" "$brew_root/opt/libarchive"' in text
    assert 'host_lib_arch' in text and '== "$host_lib_arch"' in text
    assert '-std=c11 -Wall -Wextra -Werror -UNDEBUG' in text
    assert 'verify_elf "$ROOT/ci-logs/lld-probe.so" 2 183' in text
    assert 'verify_elf "$ROOT/ci-logs/lld-probe-i386.so" 1 3' in text
    assert text.index('"$work/archive-probe" "$work/probe.tar.gz"') < text.index('>> "$GITHUB_PATH"')
    assert 'export CC=' not in text and 'export CXX=' not in text and 'PATH="$llvm/bin' not in text
    workflow=(ROOT/'.github/workflows/ios15.yml').read_text()
    assert 'python3 -B scripts/ios15/check-ci-native-deps.py' in workflow
    assert 'diagnose_native_deps:' in workflow and 'inputs.diagnose_native_deps' in workflow
    assert 'ci-native-deps-diagnostic.txt' in workflow
    assert 'cp "$build/config.log" "$ROOT/ci-logs/libarchive-config.log"' in text
    assert 'bash scripts/ios15/prepare-ci-native-deps.sh' in workflow
    assert 'brew install ninja llvm lld libarchive pkg-config meson' not in workflow
    assert 'timeout-minutes: 180' in workflow and 'xcodebuild -downloadComponent MetalToolchain' in workflow
    with tempfile.TemporaryDirectory(prefix='minis-ci-deps-tests-') as tmp:
        d=Path(tmp); fun=d/'functions.sh'; fun.write_text(prefix)
        hash_compat=''
        if not shutil.which('shasum'):
            # Linux runs the same real SHA256 computation, not a mocked digest.
            assert shutil.which('sha256sum'), 'shasum or sha256sum required'
            hash_compat='shasum() { [ "$1" = -a ] && [ "$2" = 256 ] || return 2; shift 2; command sha256sum "$@"; }\n'
        def run(body,ok=True,env=None):
            global CHECKS
            CHECKS+=1
            p=subprocess.run(['bash','-c','set -euo pipefail\nsource '+shlex.quote(str(fun))+'\n'+hash_compat+body],
                cwd=d,env=dict(os.environ,**(env or {})),capture_output=True,text=True,timeout=30)
            assert (p.returncode==0)==ok,(body,p.returncode,p.stdout,p.stderr)
            return p
        # Real files/symlinks; no deletion or overwrite accepted by the helper.
        src=d/'source'; src.mkdir(); (src/'keep').write_text('original')
        alias=d/'alias'
        run('safe_alias "$SRC" "$ALIAS"',env={'SRC':str(src),'ALIAS':str(alias)})
        run('safe_alias "$SRC" "$ALIAS"',env={'SRC':str(src),'ALIAS':str(alias)})
        assert alias.is_symlink() and alias.resolve(strict=True)==src.resolve(strict=True)
        # macOS may expose TMPDIR via /var -> /private/var. Compare both
        # endpoints canonically, while retaining the actual-symlink assertion.
        linked_parent=d/'symlinked-parent'; linked_parent.symlink_to(d.resolve(strict=True))
        via_src=linked_parent/'source'; via_alias=linked_parent/'parent-alias'
        assert via_src != via_src.resolve(strict=True), 'fixture must exercise a symlinked parent'
        run('safe_alias "$SRC" "$ALIAS"',env={'SRC':str(via_src),'ALIAS':str(via_alias)})
        run('safe_alias "$SRC" "$ALIAS"',env={'SRC':str(via_src),'ALIAS':str(via_alias)})
        assert via_alias.is_symlink() and via_alias.resolve(strict=True)==via_src.resolve(strict=True)
        assert via_alias.resolve()!=via_src, 'old mixed canonical/lexical comparison must fail'
        wrong=d/'other-source'; wrong.mkdir(); (wrong/'keep').write_text('untouched')
        original_target=os.readlink(via_alias)
        run('safe_alias "$SRC" "$ALIAS"',False,{'SRC':str(wrong),'ALIAS':str(via_alias)})
        assert os.readlink(via_alias)==original_target and (wrong/'keep').read_text()=='untouched'
        assert (via_src/'keep').read_text()=='original'
        print('PASS: symlinked TMPDIR parent regression; old comparison rejects, strict endpoint identity retained')
        for kind in ('file','directory','foreign-link','dangling-link'):
            p=d/kind
            if kind=='file':p.write_text('user-data')
            elif kind=='directory':p.mkdir();(p/'keep').write_text('user-data')
            elif kind=='foreign-link':p.symlink_to(d)
            else:p.symlink_to(d/'absent')
            before=os.readlink(p) if p.is_symlink() else None
            run('safe_alias "$SRC" "$TARGET"',False,{'SRC':str(src),'TARGET':str(p)})
            if before is not None:assert os.readlink(p)==before
            elif kind=='file':assert p.read_text()=='user-data'
            else:assert (p/'keep').read_text()=='user-data'
        run('safe_alias "$SRC" "$TARGET"',False,{'SRC':str(d/'missing'),'TARGET':str(d/'no-create')})
        assert not (d/'no-create').exists()
        # Downloader runs unchanged; curl alone is a fake that copies fixed bytes.
        data=b'locked-source-fixture\n'; payload=d/'payload';payload.write_bytes(data)
        digest=hashlib.sha256(data).hexdigest()
        curl='''curl() {
  printf '%s\\n' "$*" >> "$TRACE"
  local output=''
  while [ "$#" -gt 0 ]; do
    if [ "$1" = --output ]; then output="$2"; shift 2; else shift; fi
  done
  cp "$PAYLOAD" "$output"
}
'''
        trace=d/'curl-trace'
        for name,b,h,ok in [('good',len(data),digest,True),('bad-size',len(data)+1,digest,False),('bad-hash',len(data),'0'*64,False)]:
            target=d/name
            run(curl+'verified_download https://fixture.invalid/a "$BYTES" "$SHA" "$DEST"',ok,
                {'PAYLOAD':str(payload),'TRACE':str(trace),'BYTES':str(b),'SHA':h,'DEST':str(target)})
            assert target.exists()==ok
        assert '--max-time 180' in trace.read_text() and '--proto =https' in trace.read_text()
        run('curl() { exit 91; }; verified_download https://fixture.invalid/a "$BYTES" "$SHA" "$DEST"',
            env={'BYTES':str(len(data)),'SHA':digest,'DEST':str(d/'good')})
        (d/'good').write_bytes(b'x'*len(data))
        run('curl() { exit 91; }; verified_download https://fixture.invalid/a "$BYTES" "$SHA" "$DEST"',False,
            {'BYTES':str(len(data)),'SHA':digest,'DEST':str(d/'good')})
        run('curl() { return 22; }; verified_download https://fixture.invalid/a 1 x failed-download',False)
        assert not (d/'failed-download').exists()
        # LLVM identity tools are fakes; version/missing/binary errors must fail closed.
        tools=d/'llvm/bin';tools.mkdir(parents=True)
        versions={'clang':'clang version 18.1.8','ld.lld':'LLD 18.1.8','llvm-config':'18.1.8'}
        def executable(p,content):p.write_text('#!/bin/sh\n'+content);p.chmod(0o755)
        def reset():
            for name,v in versions.items():executable(tools/name,'printf "%s\\n" '+shlex.quote(v)+'\n')
        reset();run('require_llvm18 "$LLVM"',env={'LLVM':str(tools.parent)})
        for tool in versions:
            reset();executable(tools/tool,'echo wrong-version\n')
            run('require_llvm18 "$LLVM"',False,{'LLVM':str(tools.parent)})
            reset();(tools/tool).unlink()
            run('require_llvm18 "$LLVM"',False,{'LLVM':str(tools.parent)})
            reset();executable(tools/tool,'exit 3\n')
            run('require_llvm18 "$LLVM"',False,{'LLVM':str(tools.parent)})
        # Real production ELF validator, fed positive synthetic headers and corruptions.
        def elf(cls,machine):
            h=bytearray(64);h[:6]=b'\x7fELF'+bytes([cls,1]);struct.pack_into('<HH',h,16,3,machine);return h
        for cls,machine in ((2,183),(1,3)):
            good=elf(cls,machine);f=d/('elf-'+str(cls));f.write_bytes(good)
            env={'ELF':str(f),'CLS':str(cls),'MACHINE':str(machine)}
            run('verify_elf "$ELF" "$CLS" "$MACHINE"',env=env)
            variants=[good[:20]]
            for index,value in ((0,0),(4,3-cls),(5,2),(16,1),(18,0)):
                bad=bytearray(good);bad[index]=value;variants.append(bad)
            for bad in variants:
                f.write_bytes(bad);run('verify_elf "$ELF" "$CLS" "$MACHINE"',False,env)
        # Execute the real host-build function with only configure/make mocked.
        mock_src=d/'archive-src';mock_src.mkdir()
        executable(mock_src/'configure','''set -eu
printf 'CC=%s\\nCFLAGS=%s\\nLDFLAGS=%s\\nPKG_CONFIG_PATH=%s\\nPKG_CONFIG_LIBDIR=%s\\n' "$CC" "$CFLAGS" "$LDFLAGS" "$PKG_CONFIG_PATH" "$PKG_CONFIG_LIBDIR" > "$BUILD_TRACE"
printf 'CPPFLAGS=%s\\n' "$CPPFLAGS" >> "$BUILD_TRACE"
printf '%s\\n' "$@" >> "$BUILD_TRACE"
printf 'captured fake configure diagnostic\\n' > config.log
exit "$CONFIG_EXIT"
''')
        mock_make='''ROOT="$ROOT_TMP"; mkdir -p "$ROOT/ci-logs"
make() {
  printf 'make %s\\n' "$*" >> "$BUILD_TRACE"
  if [ "$1" = -j2 ] && [ "$MAKE_EXIT" != 0 ]; then return "$MAKE_EXIT"; fi
  if [ "$1" = install ] && [ "$PRODUCTS" = yes ]; then
    mkdir -p "$PREFIX/lib" "$PREFIX/include"
    : > "$PREFIX/lib/libarchive.dylib"; : > "$PREFIX/include/archive.h"
  fi
}
build_host_archive "$SOURCE" "$BUILD" "$PREFIX" /fake/Apple/clang /fake/MacOSX.sdk
'''
        for n,cfg,mk,products,ok in [('good',0,0,'yes',True),('configure-fail',1,0,'yes',False),('make-fail',0,2,'yes',False),('missing-output',0,0,'no',False)]:
            trace=d/('host-trace-'+n);build=d/('host-build-'+n);installed=d/('host-install-'+n)
            run(mock_make,ok,{'SOURCE':str(mock_src),'BUILD':str(build),'PREFIX':str(installed),
                'BUILD_TRACE':str(trace),'CONFIG_EXIT':str(cfg),'MAKE_EXIT':str(mk),'PRODUCTS':products,
                'ROOT_TMP':str(d/('host-root-'+n))})
            recorded=trace.read_text()
            assert 'CC=/fake/Apple/clang' in recorded and '-isysroot /fake/MacOSX.sdk' in recorded
            # Autoconf's standalone uid_t probe runs $CPP $CPPFLAGS without CFLAGS.
            assert 'CPPFLAGS=-isysroot /fake/MacOSX.sdk' in recorded.splitlines()
            assert 'LDFLAGS=-isysroot /fake/MacOSX.sdk' in recorded.splitlines()
            assert 'PKG_CONFIG_PATH=\n' in recorded and '--enable-option-checking=fatal' in recorded
            assert '--without-zlib' not in recorded
            if cfg:assert 'make ' not in recorded
            if mk:assert 'make install' not in recorded
            diagnostic=Path(str(d/('host-root-'+n))+'/ci-logs/libarchive-config.log')
            if cfg or mk:
                assert diagnostic.read_text().strip()=='captured fake configure diagnostic'
            else:
                assert not diagnostic.exists()
        # A complete main call must reject a non-CI environment BEFORE any tools.
        run('unset GITHUB_ACTIONS; main',False)
    print('PASS: %d actual CI bootstrap function scenarios; fake network/tool identities, real hashes/symlinks/ELF validation; macOS build not executed' % CHECKS)

if __name__=='__main__':main()
