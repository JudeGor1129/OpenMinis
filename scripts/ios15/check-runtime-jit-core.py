#!/usr/bin/env python3
"""Compile real core gate/allocator with fake maps; verify exact pinned overlay separately."""
import argparse, hashlib, importlib.util, os, shutil, subprocess, tempfile
from pathlib import Path
ROOT = Path(__file__).resolve().parents[2]
ASSETS = ROOT / 'deps/ish-patches/runtime-jit'
spec = importlib.util.spec_from_file_location('runtime_overlay', ROOT / 'deps/ish-patches/apply-runtime-jit.py')
OV = importlib.util.module_from_spec(spec); spec.loader.exec_module(OV)

def run(args, **kw):
    return subprocess.run(list(map(str,args)), check=True, timeout=90, **kw)

def recycle_tests():
    body = (ROOT/'scripts/ios15/tests/runtime_jit_recycle.c.in').read_text()
    with tempfile.TemporaryDirectory(prefix='minis-recycle-') as tmp:
        source = Path(tmp)/'recycle.c'
        source.write_text(body.replace('@@SIZE@@', OV.SIZE_DEFINITION).replace('@@ALLOCATOR@@', OV.ALLOCATOR))
        for cc in ('gcc', 'clang'):
            binary = Path(tmp)/cc
            run([cc,'-std=c11','-Wall','-Wextra','-Werror','-O2','-pthread','-I'+str(ASSETS),source,'-o',binary])
            run([binary])

def host_tests():
    compilers = [shutil.which(c) for c in ('gcc','clang')]
    assert all(compilers), 'GCC/Clang required for core fixtures'
    gate = ROOT / 'scripts/ios15/tests/runtime_jit_gate.c'
    with tempfile.TemporaryDirectory(prefix='minis-jit-core-') as tmp:
        tmp = Path(tmp)
        for ci,cc in enumerate(compilers):
            for compiled in (0,1):
                out = tmp / ('gate-%d-%d' % (ci,compiled))
                args = [cc,'-std=c11','-Wall','-Wextra','-Werror','-O2','-pthread','-I'+str(ASSETS)]
                if not compiled: args += ['-DISH_JIT_NO_EMIT=1']
                run(args+[gate,'-o',out])
                for mode in ('default','denied','env-off','env-zero','aot','failed','ready','race'):
                    run([out,mode])
        # Compile deliberate gate violations; each must be rejected by a live assertion.
        support=(ASSETS/'minis_runtime_jit.inc').read_text()
        mutants=[('    if (minis_jit_status.initialized) {\n        result = -2;',
                  '    if (0) {\n        result = -2;','ready'),
                 ('    if (minis_jit_status.initialized) {\n        pthread_mutex_unlock(&minis_jit_lock);',
                  '    if (0) {\n        pthread_mutex_unlock(&minis_jit_lock);','ready'),
                 ('!minis_jit_status.requested)','0)','default'),
                 ('!minis_jit_status.permitted)','0)','denied'),
                 ('state == MINIS_JIT_STARTING) {','state != MINIS_JIT_READY) {','default')]
        for i,(old,new,scenario) in enumerate(mutants):
            assert support.count(old)==1, 'non-unique mutation anchor '+str(i)
            altered=tmp/('mutant'+str(i)); altered.mkdir()
            shutil.copyfile(ASSETS/'minis_runtime_jit.h',altered/'minis_runtime_jit.h')
            (altered/'minis_runtime_jit.inc').write_text(support.replace(old,new,1))
            out=altered/'test'
            run([compilers[0],'-std=c11','-O2','-Wall','-Wextra','-Werror','-pthread','-I'+str(altered),gate,'-o',out])
            bad=subprocess.run([out,scenario],capture_output=True,timeout=15)
            assert bad.returncode!=0 and b'Assertion' in bad.stderr+b' '+bad.stdout, 'survived mutation '+str(i)
        print('PASS: '+str(len(mutants))+' compiled gate mutations rejected by runtime assertions')
        alloc = tmp/'allocator.c'
        alloc.write_text('''#include <stdint.h>
#include <stddef.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <assert.h>
#include <pthread.h>
#define REGION_SIZE 4096u
static uint8_t storage[REGION_SIZE];
static uint8_t *region;
static _Atomic size_t region_used;
static _Atomic bool region_full;
''' + OV.ALLOCATOR + '''
static void *worker(void *unused) { (void)unused; for (int i=0;i<1000;i++) region_alloc(17); return NULL; }
int main(void) {
 assert(region_alloc(1)==NULL); assert(!atomic_load(&region_full)); region=storage;
 assert(region_alloc(SIZE_MAX)==NULL); assert(atomic_load(&region_full));
 atomic_store(&region_full,false);
 assert(region_alloc(SIZE_MAX-15)==NULL); assert(atomic_load(&region_full));
 assert(atomic_load(&region_used)==0);
 assert(region_alloc(1)==storage); assert(atomic_load(&region_used)==16);
 assert(region_alloc(REGION_SIZE)==NULL); assert(atomic_load(&region_used)==16);
 pthread_t threads[4]; for(int i=0;i<4;i++) assert(pthread_create(&threads[i],0,worker,0)==0);
 for(int i=0;i<4;i++) assert(pthread_join(threads[i],0)==0);
 size_t used=atomic_load(&region_used); assert(used<=REGION_SIZE && used>REGION_SIZE-32);
 for(int i=0;i<100000;i++) assert(region_alloc(REGION_SIZE)==NULL);
 assert(atomic_load(&region_used)==used); assert(region_alloc(SIZE_MAX)==NULL);
 assert(atomic_load(&region_used)==used); return 0;
}
''')
        for cc in compilers:
            out=tmp/'allocator'; run([cc,'-std=c11','-O2','-Wall','-Wextra','-Werror','-pthread',alloc,'-o',out]); run([out])
    print('PASS: 32 exact production gate scenarios + GCC/Clang bounded allocator; native maps/execution mocked')


def fixture_platform_tests():
    # Compile the actual fixture preamble, including system headers, even when
    # --ish-source is absent (the navigation job must catch this regression).
    template=(ROOT/'scripts/ios15/tests/runtime_jit_init.c.in').read_text()
    boundary='static _Atomic uint64_t st_segments;'
    assert template.count(boundary)==1, 'fixture preamble boundary drift'
    preamble=template.split(boundary,1)[0]
    guard='#ifdef TARGET_OS_OSX\n#undef TARGET_OS_OSX\n#endif\n'
    assert preamble.count(guard)==1 and preamble.count('#define TARGET_OS_OSX 0')==1
    suffix='\n_Static_assert(TARGET_OS_OSX == 0, "fixture must exercise iOS");\nint main(void) { return 0; }\n'
    cases=(('native',[]),('undefined',['-UTARGET_OS_OSX']),
           ('ios',['-UTARGET_OS_OSX','-DTARGET_OS_OSX=0']),
           ('macos',['-UTARGET_OS_OSX','-DTARGET_OS_OSX=1']))
    with tempfile.TemporaryDirectory(prefix='minis-jit-platform-') as tmp:
        c=Path(tmp)/'platform.c'
        for cc in ('gcc','clang'):
            cmd=[cc,'-std=c11','-Wall','-Wextra','-Werror','-fsyntax-only']
            c.write_text(preamble+suffix)
            for name,flags in cases:
                run(cmd+flags+[c])
            for name,altered in (
                ('missing-undef',preamble.replace(guard,'',1)),
                ('wrong-target',preamble.replace('#define TARGET_OS_OSX 0','#define TARGET_OS_OSX 1',1))):
                c.write_text(altered+suffix)
                bad=subprocess.run(cmd+cases[-1][1]+[str(c)],capture_output=True,timeout=90)
                assert bad.returncode!=0 and b'TARGET_OS_OSX' in bad.stderr, 'survived platform mutation '+cc+' '+name
    print('PASS: 8 fixture platform compilations and 4 rejected mutations; GCC/Clang -Werror retained')


def overlay_tests(source):
    source = source.resolve(strict=True)
    assert OV.GET.git(source,'rev-parse','HEAD').decode().strip()==OV.PIN
    # Use a detached temporary clone; never write the research/stable source.
    with tempfile.TemporaryDirectory(prefix='minis-jit-overlay-') as tmp:
        root=Path(tmp)/'ish'
        run(['git','clone','-q','--shared','--no-checkout',source,root])
        run(['git','-C',root,'checkout','-q','--detach',OV.PIN])
        before=(root/OV.JIT).read_bytes(); assert OV.GET.sha(before)==OV.JIT_SHA
        patched=OV.derive_jit(before)
        assert 'minis_jit_start_region' in patched.decode()
        assert patched.count(b'#define JIT_CODE_VERSION 10')==1
        # Prove all changes reversible and ABI/emitter byte-identical.
        for rel, digest, edits in [(OV.JIT, OV.JIT_SHA, OV.JIT_EDITS), (OV.DISPATCH, OV.DISPATCH_SHA, OV.DISPATCH_EDITS), (OV.TLB, OV.TLB_SHA, OV.TLB_EDITS)]:
            original = (root/rel).read_bytes()
            reconstructed = OV.derive_source(original, digest, edits).decode()
            if rel == OV.JIT:
                for first, last in [('static uint32_t jit_abi(void)', '\n}'), ('static void make_exit_stub(void)', 'static void jit_init(void)')]:
                    part = original.decode().split(first,1)[1].split(last,1)[0]
                    if 'jit_init' in last: part = part.split('// /proc/ish/jit:',1)[0]
                    assert part in reconstructed
            for old,new in reversed(edits):
                assert reconstructed.count(new)==1
                reconstructed=reconstructed.replace(new,old,1)
            assert reconstructed.encode()==original
        # Verify the real initializer, with only platform mapping/stub emission mocked.
        body=patched.decode().split('static void jit_init(void) {',1)[1].split('\n}\n',1)[0]
        initializer='static void jit_init(void) {'+body+'\n}\n'
        template=(ROOT/'scripts/ios15/tests/runtime_jit_init.c.in').read_text()
        template=template.replace('@@INIT@@', 'static void minis_set_region_size(void) {}\nstatic void minis_remember_stubs(void) {}\n@@INIT@@')
        # The shared fixture predates CODE_VERSION 10. Add only mock hosts for
        # upstream's new PIC helper stubs; never strip calls from real jit_init.
        def adapt(old,new):
            nonlocal template
            assert template.count(old)==1, 'v10 fixture anchor drift'
            template=template.replace(old,new,1)
        adapt('static void pin_init(bool pinned) { (void)pinned; }',
              'static int n_pinned, helper_stubs;\n'
              'static void pin_init(bool pinned) { n_pinned=pinned ? 1 : 0; }\n'
              'static void make_stubs(void) { assert(maps==1); helper_stubs++; }')
        adapt(' int requested=strcmp(mode,"default")!=0, permitted=strcmp(mode,"denied")!=0;',
              ' unsetenv("ISH_JIT_STUBS"); unsetenv("ISH_JIT_PIN");\n'
              ' if(!strcmp(mode,"ready-no-stubs")) setenv("ISH_JIT_STUBS","off",1);\n'
              ' if(!strcmp(mode,"ready-no-pin")) setenv("ISH_JIT_PIN","off",1);\n'
              ' if(!strcmp(mode,"ready-nonpic")) setenv("ISH_JIT_PIC","0",1);\n'
              ' int requested=strcmp(mode,"default")!=0, permitted=strcmp(mode,"denied")!=0;')
        adapt(' assert(maps==(int)wants && stubs==(int)have);',
              ' assert(maps==(int)wants && stubs==(int)have);\n'
              ' bool helpers=have && strcmp(mode,"ready-no-stubs") && strcmp(mode,"ready-no-pin") && strcmp(mode,"ready-nonpic");\n'
              ' assert(helper_stubs==(int)helpers);')
        c=Path(tmp)/'init.c'; c.write_text(template.replace('@@INIT@@',initializer))
        for cc in ('gcc','clang'):
            for compiled in (0,1):
                out=Path(tmp)/('init-'+cc+str(compiled))
                cmd=[cc,'-std=c11','-Wall','-Wextra','-Werror','-O2','-pthread','-I'+str(ASSETS)]
                if not compiled: cmd+=['-DISH_JIT_NO_EMIT=1']
                run(cmd+[c,'-o',out])
                for mode in ('default','denied','environment','aot-only','fail','no-images-fail','ready','ready-no-stubs','ready-no-pin','ready-nonpic'):
                    run([out,mode])
        pre=OV.apply(root,preflight=True); assert pre['changed_files']==0 and pre['pending_files']>0
        assert (root/OV.JIT).read_bytes()==before
        # Preserve the real legacy staged call chain on the first application.
        OV.PROC.apply(root,stage='getcpu'); OV.PROC.apply(root,stage='procfs'); OV.PROC.apply(root,check=True)
        first=OV.apply(root); assert first['changed_files']==7
        assert OV.apply(root)['changed_files']==0
        assert OV.apply(root,check=True)['changed_files']==0
        assert (root/OV.JIT).read_bytes()==patched
        records={r['path']:r['sha256'] for r in first['verified_files']}
        for rel, digest in records.items(): assert OV.GET.sha((root/rel).read_bytes())==digest
        # A single byte of drift in each target must reject before ANY write.
        for rel in records:
            p=root/rel; data=p.read_bytes(); p.write_bytes(data+b'\n/* drift */\n')
            snapshot={r:(root/r).read_bytes() for r in records}
            try: OV.apply(root)
            except ValueError: pass
            else: raise AssertionError('drift accepted: '+rel)
            assert all((root/r).read_bytes()==v for r,v in snapshot.items())
            p.write_bytes(data)
        # Interrupted application: missing support asset can be completed without losing patches.
        h=root/'asbestos/guest-arm64/minis_runtime_jit.h'; data=h.read_bytes(); h.unlink()
        try: OV.apply(root,check=True)
        except ValueError: pass
        else: raise AssertionError('missing support accepted')
        assert OV.apply(root)['changed_files']==1 and h.read_bytes()==data
        h.unlink(); h.symlink_to(root/'asbestos/guest-arm64/jit.h')
        try: OV.apply(root)
        except ValueError: pass
        else: raise AssertionError('symlink accepted')
        h.unlink(); h.write_bytes(data)
        # Unrelated dirty source, staged edits and mismatched HEAD all fail.
        other=root/'README.md'; saved=other.read_bytes(); other.write_bytes(saved+b'\n')
        try: OV.apply(root)
        except ValueError: pass
        else: raise AssertionError('unrelated drift accepted')
        other.write_bytes(saved)
        run(['git','-C',root,'add',OV.JIT])
        try: OV.apply(root)
        except ValueError: pass
        else: raise AssertionError('staged edit accepted')
        run(['git','-C',root,'reset','-q','HEAD',OV.JIT])
        try: OV.apply(root,pin='0'*40)
        except ValueError: pass
        else: raise AssertionError('wrong pin accepted')
        # Initial preflight refuses a bad support file before changing the base JIT.
        (root/OV.JIT).write_bytes(before); h.write_bytes(b'wrong')
        try: OV.apply(root)
        except ValueError: pass
        else: raise AssertionError('foreign support accepted')
        assert (root/OV.JIT).read_bytes()==before
        print('PASS: exact pinned overlay, re-entry, interrupted apply, '+str(len(records))+' drift targets, symlink/staged/unrelated/pin negatives')

if __name__=='__main__':
    p=argparse.ArgumentParser(description=__doc__); p.add_argument('--ish-source',type=Path); args=p.parse_args()
    recycle_tests()
    fixture_platform_tests()
    host_tests()
    if args.ish_source: overlay_tests(args.ish_source)
    else: print('NOT RUN: exact upstream overlay test (pass --ish-source)')
