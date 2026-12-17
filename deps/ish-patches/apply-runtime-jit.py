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
    'minis_jit_dispatch.inc': '52f2449ef860887c91ea29b0f38576675baaad721cb8f1f81b8ebe03da243171',
    'minis_jit_recycle.inc': '37358562849eb4ad53c90cecbb6da4529eb970f605bf99411daaabcce937773e',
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

DISPATCH = 'asbestos/asbestos.c'
TLB = 'emu/tlb.h'
DISPATCH_SHA = 'bda075e4752109b58c558d0a4ecda93c3a5f65e96443966ca5a3399cc773198d'
TLB_SHA = '2108c00c3da5afa31d2e4680f11bc2e7e9b82b30829ed46ed08b37d864386ce0'
ENABLE = '#if defined(ISH_JIT) && !defined(ISH_JIT_NO_EMIT)'
# Private tail only. No codegen, image, or ASM offset changes.
TLB_EDITS = [('    struct list tlbs_link;\n', '''    struct list tlbs_link;
    uint64_t minis_arena_epoch; // C dispatch only; outside all emitted offsets
''')]
DISPATCH_EDITS = [
    ('    struct asbestos *asbestos = calloc(1, sizeof(struct asbestos));', '''#ifdef MINIS_JIT_SWEEP
    struct minis_jit_space *space = calloc(1, sizeof(*space));
    if (!space) return NULL;
    struct asbestos *asbestos = &space->base;
#else
    struct asbestos *asbestos = calloc(1, sizeof(struct asbestos));
#endif'''),
    ('struct asbestos *asbestos_new(struct mmu *mmu) {', ENABLE + '''
#define MINIS_JIT_SWEEP 1
#include "guest-arm64/minis_jit_dispatch.inc"
#endif

struct asbestos *asbestos_new(struct mmu *mmu) {'''),
    ('    atomic_init(&asbestos->jetsam_gen, 0);', '''    atomic_init(&asbestos->jetsam_gen, 0);
#ifdef MINIS_JIT_SWEEP
    minis_space_register(space);
#endif'''),
    ('void asbestos_free(struct asbestos *asbestos) {', 'static void minis_drop_blocks(struct asbestos *asbestos) {'),
    ('    free(asbestos->page_hash);', '''}

void asbestos_free(struct asbestos *asbestos) {
#ifdef MINIS_JIT_SWEEP
    minis_space_destroy(asbestos);
#else
    minis_drop_blocks(asbestos);
#endif
    free(asbestos->page_hash);'''),
    ('int cpu_run_to_interrupt(struct cpu_state *cpu, struct tlb *tlb) {', '''static int minis_run_pass(struct cpu_state *cpu, struct tlb *tlb) {'''),
    ('void cpu_poke(struct cpu_state *cpu) {', '''int cpu_run_to_interrupt(struct cpu_state *cpu, struct tlb *tlb) {
#ifdef MINIS_JIT_SWEEP
    int interrupt;
    minis_dispatch_enter(tlb);
    pthread_cleanup_push(minis_dispatch_leave, NULL);
    interrupt = minis_run_pass(cpu, tlb);
    pthread_cleanup_pop(1);
    return interrupt;
#else
    return minis_run_pass(cpu, tlb);
#endif
}

void cpu_poke(struct cpu_state *cpu) {''')]

SIZE_DEFINITION = '''static unsigned minis_arena_bytes = 120u << 20;
#define REGION_SIZE minis_arena_bytes
static void minis_set_region_size(void) {
    const char *s = getenv("ISH_JIT_REGION_MB");
    if (!s || !*s) return;
    unsigned mb = 0;
    while (*s) {
        if (*s < '0' || *s > '9') return;
        mb = mb * 10 + (unsigned) (*s++ - '0');
        if (mb > 120) return;  // arm64 B displacement
    }
    if (mb >= 1) minis_arena_bytes = mb << 20;
}'''
JIT_EDITS = [
    ('#define REGION_SIZE (120u << 20)', SIZE_DEFINITION),
    ('static _Atomic size_t region_used;', 'static _Atomic size_t region_used;\n#include "minis_runtime_jit.inc"'),
    (OLD_ALLOCATOR, ALLOCATOR), (OLD_INIT, '    minis_set_region_size();\n' + NEW_INIT),
    ('// /proc/ish/jit: what runs and whether the AOT images are being used.',
     '#include "minis_jit_recycle.inc"\n\n// /proc/ish/jit: what runs and whether the AOT images are being used.'),
    ('    jit_on = true;\n}', '    minis_remember_stubs();\n    jit_on = true;\n    minis_jit_finish_region(have_region);\n}'),
    ('            region_full ? " (full: blocks compiled since run as gadgets)" : "");',
     '''            region_full ? (rec_file ? " (recording full)" : " (awaiting safe point)") : "");
    if (jit_on && !aot_only)
        OUT("started over: %llu\\n", (unsigned long long) atomic_load(&minis_restarts));''')]


def derive_source(base, digest, edits):
    if GET.sha(base) != digest:
        raise ValueError('JIT base SHA mismatch')
    text = base.decode()
    for old, new in edits:
        if text.count(old) != 1:
            raise ValueError('ambiguous JIT overlay anchor: ' + old[:60])
        text = text.replace(old, new, 1)
    return text.encode()


def derive_jit(base):
    if base.count(b'#define JIT_CODE_VERSION 10') != 1:
        raise ValueError('JIT code version must remain upstream 10')
    return derive_source(base, JIT_SHA, JIT_EDITS)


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
        for rel, digest, edits in [(DISPATCH, DISPATCH_SHA, DISPATCH_EDITS), (TLB, TLB_SHA, TLB_EDITS)]:
            base = GET.git(root, 'show', 'HEAD:' + rel)
            changes[rel] = (digest, base.decode(), derive_source(base, digest, edits).decode())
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
    for name, expected in ASSET_SHA.items():
        rel = 'asbestos/guest-arm64/' + name
        path = safe_target(root, rel)
        asset = (HERE / 'runtime-jit' / name).read_bytes()
        if GET.sha(asset) != expected:
            raise ValueError('support asset SHA mismatch: ' + name)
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
