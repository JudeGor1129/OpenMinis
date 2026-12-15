#!/usr/bin/env python3
"""Compose byte-locked getcpu/procfs/runtime overlays without relaxing drift checks."""
import argparse
import importlib.util
import json
import os
from pathlib import Path
import subprocess
import tempfile

HERE = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location('minis_procfs', HERE / 'apply-procfs.py')
PROC = importlib.util.module_from_spec(spec)
spec.loader.exec_module(PROC)
GET = PROC.GETCPU
PIN = PROC.PIN
JIT = 'asbestos/guest-arm64/jit.c'
JIT_SHA = 'be2c737e4ecdc9e1e1548af30a93a63296d88972c930bacad50e0430c6fea4e5'
# Gate ABI and implementation are unchanged by this upstream upgrade. Refuse a
# locally edited helper before writing any source, not just mismatched copies.
ASSET_SHA = {
    'minis_runtime_jit.h': 'd0743965f665a0339a4f8c34d76dce00d27f50fe1c9dc5385ebad06afea422e6',
    'minis_runtime_jit.inc': '3c2a1371a13e2ae68e4b507eb39844257002111cb465e175954cb461d0bd30f0',
}
ALLOCATOR = '''static uint8_t *region_alloc(size_t bytes) {
    if (!region)
        return NULL;
    if (bytes > SIZE_MAX - 15) {
        atomic_store_explicit(&region_full, true, memory_order_relaxed);
        return NULL;
    }
    size_t rounded = (bytes + 15) & ~(size_t) 15;
    size_t off = atomic_load_explicit(&region_used, memory_order_relaxed);
    do {
        if (off > REGION_SIZE || rounded > REGION_SIZE - off) {
            atomic_store_explicit(&region_full, true, memory_order_relaxed);
            return NULL;
        }
    } while (!atomic_compare_exchange_weak_explicit(&region_used, &off, off + rounded,
                                                   memory_order_relaxed, memory_order_relaxed));
    return region + off;
}'''
OLD_ALLOCATOR = '''static uint8_t *region_alloc(size_t bytes) {
    size_t off = atomic_fetch_add(&region_used, (bytes + 15) & ~(size_t) 15);
    if (off + bytes > REGION_SIZE) {
        region_full = true;
        return NULL;
    }
    return region + off;
}'''
OLD_INIT = '''    if (env_off("ISH_JIT"))
        return;
    // Without a code region (-Djit_emit=false, or no executable memory at
    // run time) only AOT images run: PIC conventions, nothing translated.
    bool have_region = false;
    bool dual = !TARGET_OS_OSX || getenv("ISH_JIT_DUALMAP") != NULL;
#ifndef ISH_JIT_NO_EMIT
    have_region = dual ? map_dual() : map_jit();
#endif'''
NEW_INIT = '''    // Freeze user intent and read-only host eligibility BEFORE executable mapping.
    // Missing capability retains the pinned AOT/gadget initialization below.
    bool dual = !TARGET_OS_OSX || getenv("ISH_JIT_DUALMAP") != NULL;
#ifndef ISH_JIT_NO_EMIT
    bool have_region = minis_jit_start_region(dual ? map_dual : map_jit);
#else
    bool have_region = minis_jit_start_region(NULL);
#endif
    if (minis_jit_ish_disabled)
        return;'''

def derive_jit(base):
    if GET.sha(base) != JIT_SHA:
        raise ValueError('JIT base SHA mismatch')
    text = base.decode()
    if text.count('#define JIT_CODE_VERSION 10') != 1:
        raise ValueError('JIT code version must remain upstream 10')
    for old, new in [
        ('static _Atomic size_t region_used;', 'static _Atomic size_t region_used;\n#include "minis_runtime_jit.inc"'),
        (OLD_ALLOCATOR, ALLOCATOR), (OLD_INIT, NEW_INIT),
        ('    jit_on = true;\n}', '    jit_on = true;\n    minis_jit_finish_region(have_region);\n}')]:
        if text.count(old) != 1:
            raise ValueError('ambiguous JIT overlay anchor')
        text = text.replace(old, new, 1)
    return text.encode()


def safe_target(root, relative):
    path = root / relative
    if path.is_symlink() or not path.parent.is_dir() or not path.resolve().is_relative_to(root):
        raise ValueError('unsafe target: ' + relative)
    if any(p.is_symlink() for p in path.parents if p != root and root in p.parents):
        raise ValueError('symlink ancestor: ' + relative)
    if path.exists() and not path.is_file():
        raise ValueError('non-file target: ' + relative)
    return path


def apply(root, *, check=False, preflight=False, pin=PIN, changes=None):
    if check and preflight:
        raise ValueError('check and preflight are mutually exclusive')
    # Test-only injection permits hermetic git fixtures; CLI cannot change locks.
    root = Path(root).resolve(strict=True)
    if GET.git(root, 'rev-parse', '--show-toplevel').decode().strip() != str(root):
        raise ValueError('iSH must be its own worktree root')
    actual = GET.git(root, 'rev-parse', 'HEAD').decode().strip()
    if actual != pin:
        raise ValueError('iSH pin mismatch')
    if GET.git(root, 'diff', '--cached', '--name-only', '-z'):
        raise ValueError('staged iSH changes refused')
    if changes is None:
        changes = PROC.changes_for(root)
        base = GET.git(root, 'show', 'HEAD:' + JIT)
        changes[JIT] = (JIT_SHA, base.decode(), derive_jit(base).decode())
    dirty = set(filter(None, GET.git(root, 'diff', 'HEAD', '--name-only', '-z').decode().split('\0')))
    if dirty - changes.keys():
        raise ValueError('unrelated tracked iSH changes: ' + repr(sorted(dirty - changes.keys())))
    pending, records = [], []
    for rel, (digest, old, new) in changes.items():
        path = safe_target(root, rel)
        base = GET.git(root, 'show', 'HEAD:' + rel)
        if GET.sha(base) != digest or base.count(old.encode()) != 1:
            raise ValueError('base SHA/anchor mismatch: ' + rel)
        after = base.replace(old.encode(), new.encode(), 1)
        current = path.read_bytes()
        if current not in (base, after):
            raise ValueError('unexpected source bytes: ' + rel)
        if current != after:
            if check: raise ValueError('overlay missing: ' + rel)
            pending.append((path, after))
        records.append({'path': rel, 'sha256': GET.sha(after)})
    # Support assets are new, untracked files in the pinned upstream worktree.
    # Validate them too before writing ANY old or new target.
    for name in ('minis_runtime_jit.h', 'minis_runtime_jit.inc'):
        rel = 'asbestos/guest-arm64/' + name
        path = safe_target(root, rel)
        asset = (HERE / 'runtime-jit' / name).read_bytes()
        if path.exists() and path.read_bytes() != asset:
            raise ValueError('unexpected support bytes: ' + rel)
        if not path.exists():
            if check: raise ValueError('support asset missing: ' + rel)
            pending.append((path, asset))
        records.append({'path': rel, 'sha256': GET.sha(asset)})
    if preflight:
        return {'pin': actual, 'preflight': True, 'changed_files': 0,
                'pending_files': len(pending), 'verified_files': records}
    for path, data in pending:
        fd, tmp = tempfile.mkstemp(prefix='.minis-runtime-jit-', dir=path.parent)
        try:
            with os.fdopen(fd, 'wb') as f:
                f.write(data); f.flush(); os.fsync(f.fileno())
            os.chmod(tmp, (path.stat().st_mode & 0o777) if path.exists() else 0o644)
            os.replace(tmp, path)
        finally:
            if os.path.exists(tmp): os.unlink(tmp)
    for record in records:
        if GET.sha((root / record['path']).read_bytes()) != record['sha256']:
            raise ValueError('overlay read-back failed')
    return {'pin': actual, 'changed_files': len(pending), 'verified_files': records}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('ish_dir', type=Path)
    parser.add_argument('--check', action='store_true')
    parser.add_argument('--preflight', action='store_true', help='validate base/patched/missing-support state without writes')
    args = parser.parse_args()
    try:
        print(json.dumps(apply(args.ish_dir, check=args.check, preflight=args.preflight), indent=2))
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        parser.exit(1, 'error: ' + str(error) + '\n')

if __name__ == '__main__': main()
