#!/usr/bin/env python3
"""Hermetic C/provenance tests. --ish-source adds real pinned-source fixtures.
--runtime is an explicit real-kernel acceptance probe, NOT a host unit test.
"""
import argparse
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import re
import shlex
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
FIXTURES = Path(__file__).with_name('fixtures')
SPEC = importlib.util.spec_from_file_location('ish_procfs', ROOT / 'deps/ish-patches/apply-procfs.py')
OVERLAY = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(OVERLAY)
SOURCE = None


def compile_run(text, *, defines=(), include=()):
    with tempfile.TemporaryDirectory(prefix='minis-procfs-c-') as directory:
        source, binary = Path(directory) / 'test.c', Path(directory) / 'test'
        source.write_text(text)
        command = shlex.split(os.environ.get('CC', 'clang')) + ['-std=gnu11', '-Wall', '-Wextra', '-Werror', '-O2', '-fsanitize=undefined', '-fsanitize-trap=undefined', *defines]
        command += ['-I' + str(p) for p in include] + [str(source), '-o', str(binary)]
        subprocess.run(command, check=True)
        subprocess.run([str(binary)], check=True)


class OverlayTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix='minis-procfs-git-')
        self.root = Path(self.temp.name)
        names = [*OVERLAY.GETCPU.CHANGES, 'fs/proc/pid.c', 'kernel/task.c']
        self.changes = {}
        for name in names:
            text = 'original ' + name + '\n'
            path = self.root / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(text)
            self.changes[name] = (hashlib.sha256(text.encode()).hexdigest(), text, text + 'reviewed\n')
        (self.root / 'unrelated').write_text('preserve\n')
        self.git('init', '-q')
        self.git('add', '.')
        self.git('-c', 'user.name=Minis fixture', '-c', 'user.email=fixture@invalid', 'commit', '-qm', 'fixture')
        self.pin = self.git('rev-parse', 'HEAD').strip()

    def tearDown(self):
        self.temp.cleanup()

    def git(self, *args):
        return subprocess.check_output(['git', '-C', str(self.root), *args], text=True, stderr=subprocess.PIPE)

    def apply(self, **kwargs):
        return OVERLAY.apply(self.root, pin=self.pin, changes=self.changes, **kwargs)

    def snapshot(self):
        return {n: (self.root / n).read_bytes() for n in self.changes}

    def test_stages_and_device_simulator_reentry(self):
        self.assertEqual(self.apply(stage='getcpu')['changed_files'], 3)
        self.assertNotIn('reviewed', (self.root / 'fs/proc/pid.c').read_text())
        self.assertEqual(self.apply(stage='procfs')['changed_files'], 2)
        self.assertEqual(self.apply(check=True)['changed_files'], 0)
        self.assertEqual(self.apply(stage='getcpu')['changed_files'], 0)
        self.assertEqual(self.apply(stage='procfs')['changed_files'], 0)

    def test_procfs_requires_getcpu_first(self):
        with self.assertRaisesRegex(ValueError, 'getcpu must be applied'):
            self.apply(stage='procfs')

    def test_check_is_read_only(self):
        before = self.snapshot()
        with self.assertRaises(ValueError):
            self.apply(check=True)
        self.assertEqual(before, self.snapshot())

    def test_wrong_pin(self):
        with self.assertRaisesRegex(ValueError, 'pin mismatch'):
            OVERLAY.apply(self.root, changes=self.changes)

    def test_unrelated_dirty_rejected(self):
        (self.root / 'unrelated').write_text('user change\n')
        before = self.snapshot()
        with self.assertRaisesRegex(ValueError, 'unrelated tracked'):
            self.apply()
        self.assertEqual(before, self.snapshot())

    def test_staged_rejected(self):
        (self.root / 'unrelated').write_text('staged user change\n')
        self.git('add', 'unrelated')
        with self.assertRaisesRegex(ValueError, 'staged'):
            self.apply()

    def test_drift_in_later_stage_prevents_all_writes(self):
        (self.root / 'kernel/task.c').write_text('unexpected\n')
        before = self.snapshot()
        with self.assertRaisesRegex(ValueError, 'unexpected iSH source bytes'):
            self.apply(stage='getcpu')
        self.assertEqual(before, self.snapshot())

    def test_partial_recovery(self):
        name = 'fs/proc/pid.c'
        (self.root / name).write_text(self.changes[name][2])
        self.assertEqual(self.apply()['changed_files'], 4)
        self.assertEqual(self.apply(check=True)['changed_files'], 0)

    def test_symlink_rejected(self):
        name = 'kernel/task.c'
        path = self.root / name
        path.unlink()
        path.symlink_to(self.root / 'unrelated')
        with self.assertRaisesRegex(ValueError, 'unsafe'):
            self.apply()

    def test_digest_rejected(self):
        name = next(iter(self.changes))
        _, old, new = self.changes[name]
        self.changes[name] = ('0' * 64, old, new)
        with self.assertRaisesRegex(ValueError, 'SHA-256 mismatch'):
            self.apply()


HANDLER_HARNESS = r'''
#include <assert.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <stdio.h>
#include <stdarg.h>
#define PAGE_SIZE 4096
#define _ESRCH -3
#define _EACCES -13
#define _EIO -5
#define _ENOMEM -12
#define _EFAULT -14
struct mm { uintptr_t env_start, env_end; bool proc_environ_ready; };
struct group { int lock; bool stopped; int threads; };
struct task {
    int general_lock, pid, tgid;
    unsigned uid, euid, suid, gid, egid, sgid, ngroups, groups[32];
    bool zombie, undumpable, proc_native_exec;
    char comm[16]; struct task *parent; struct group *group; struct mm *mm;
};
struct proc_entry { int unused; };
struct proc_data { char data[4096]; size_t size; };
static struct task target, reader, *current;
static struct group group;
static struct mm mm;
static bool vanished, fault, oom;
static int depth, copies;
static const char known[] = "MINIS_PROCFS_TEST=known\0REA_PROCESS_RUN_ID=fixture-only\0";
#define superuser() (current != NULL && current->euid == 0)
static void lock(int *p) { (void)p; depth++; }
static void unlock(int *p) { (void)p; assert(depth > 0); depth--; }
static unsigned long list_size(int *p) { return (unsigned long)*p; }
static struct task *proc_get_task(struct proc_entry *p) { (void)p; return vanished ? NULL : &target; }
static void proc_put_task(struct task *p) { (void)p; }
static void proc_buf_append(struct proc_data *buf, const void *data, size_t n) {
    assert(n <= sizeof(buf->data) - buf->size); memcpy(buf->data + buf->size, data, n); buf->size += n;
}
static void proc_printf(struct proc_data *buf, const char *fmt, ...) {
    va_list args; va_start(args, fmt); int n = vsnprintf(buf->data + buf->size, sizeof(buf->data) - buf->size, fmt, args); va_end(args); assert(n >= 0); buf->size += (size_t)n;
}
static int user_read_task(struct task *p, uintptr_t addr, void *out, size_t n) {
    assert(p == &target); copies++; if (fault) return 1;
    assert(addr == 16 && n == sizeof(known) - 1); memcpy(out, known, n); return 0;
}
static void *checked_malloc(size_t n) { return oom ? NULL : malloc(n); }
#define malloc checked_malloc
@@HANDLERS@@
#undef malloc
static void reset(void) {
    memset(&target, 0, sizeof(target)); memset(&reader, 0, sizeof(reader));
    mm = (struct mm){16, 16 + sizeof(known) - 1, true};
    group = (struct group){0, false, 3};
    target = (struct task){.pid=42, .tgid=42, .uid=1001, .euid=1001, .suid=1001, .gid=2001, .egid=2001, .sgid=2001, .group=&group, .mm=&mm};
    strcpy(target.comm, "known-child");
    reader = (struct task){.pid=7, .tgid=7, .uid=1001, .euid=1001, .gid=2001, .egid=2001};
    current=&reader; vanished=fault=oom=false; depth=copies=0;
}
static int observe(void) {
    struct proc_entry entry={0}; struct proc_data buf={0};
    int r=proc_pid_environ_show(&entry, &buf); assert(depth==0);
    if (r==0 && copies) assert(buf.size==sizeof(known)-1 && !memcmp(buf.data, known, buf.size));
    else assert(buf.size==0);
    return r;
}
int main(void) {
    reset(); assert(observe()==0 && copies==1);
    reset(); target.uid=1002; assert(observe()==_EACCES && copies==0);
    reset(); target.euid=1002; assert(observe()==_EACCES);
    reset(); target.suid=1002; assert(observe()==_EACCES);
    reset(); target.gid=2002; assert(observe()==_EACCES);
    reset(); target.egid=2002; assert(observe()==_EACCES);
    reset(); target.sgid=2002; assert(observe()==_EACCES);
    reset(); target.undumpable=true; assert(observe()==_EACCES);
    reset(); target.undumpable=true; reader.euid=0; assert(observe()==0);
    reset(); target.undumpable=true; reader.tgid=target.tgid; assert(observe()==_EACCES);
    reset(); reader.tgid=target.tgid; target.euid=1002; assert(observe()==_EACCES);
    reset(); reader.tgid=target.tgid; assert(observe()==0);
    reset(); target.proc_native_exec=true; assert(observe()==_EACCES);
    reset(); current=NULL; assert(observe()==_EACCES);
    reset(); vanished=true; assert(observe()==_ESRCH);
    reset(); target.mm=NULL; assert(observe()==0 && copies==0);
    reset(); mm.proc_environ_ready=false; assert(observe()==0 && copies==0);
    reset(); mm.env_end=mm.env_start; assert(observe()==0 && copies==0);
    reset(); mm.env_end=15; assert(observe()==_EIO);
    reset(); mm.env_end=UINTPTR_MAX; assert(observe()==_EIO);
    reset(); fault=true; assert(observe()==_EFAULT);
    reset(); oom=true; assert(observe()==_ENOMEM && copies==0);
    reset(); assert(observe()==0); target.undumpable=true; assert(observe()==_EACCES);
    reset(); target.uid=101; target.euid=102; target.suid=103;
    target.gid=201; target.egid=202; target.sgid=203;
    struct proc_entry entry={0}; struct proc_data buf={0};
    assert(proc_pid_status_show(&entry, &buf)==0 && depth==0);
    assert(strstr(buf.data,"Uid:\t101\t102\t103\t102\n"));
    assert(strstr(buf.data,"Gid:\t201\t202\t203\t202\n"));
    assert(strstr(buf.data,"Pid:\t42\n") && strstr(buf.data,"Threads:\t3\n"));
    vanished=true; assert(proc_pid_status_show(&entry,&buf)==_ESRCH);
    puts("PASS: production status/environ, 23 security/boundary scenarios (mock guest memory)");
}
'''

BIRTH_HARNESS = r'''
#include <assert.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <stdio.h>
#include <time.h>
#define MAX_PID 16
struct task { int pid; uint64_t start_ticks; bool proc_ready, proc_native_exec; };
struct pid { int id; };
static int pids_lock;
static struct timespec now;
static bool fail;
static void unlock(int *p) { assert(p == &pids_lock); }
static int fixture_clock(int id, struct timespec *out) { assert(id == CLOCK_MONOTONIC); *out=now; return fail ? -1 : 0; }
#define clock_gettime fixture_clock
static struct task *create(int id, struct task *parent) {
    struct pid slot={id}, *pid=&slot;
    struct task *task=calloc(1,sizeof(*task)); assert(task);
    if (parent) *task=*parent;
    task->pid=id;
@@STARTTIME@@
    return task;
}
#undef clock_gettime
int main(void) {
    now=(struct timespec){100,123456789};
    struct task *parent=create(1,NULL); assert(parent->start_ticks==10012);
    struct task *child=create(2,parent); assert(child->start_ticks==10012);
    assert(!child->proc_ready && !child->proc_native_exec);
    uint64_t born=child->start_ticks; child->proc_ready=true; // exec never touches birth
    assert(child->start_ticks==born);
    free(child); child=create(2,parent); assert(child->start_ticks==born+1);
    now=(struct timespec){101,0}; struct task *later=create(3,parent); assert(later->start_ticks==10100);
    now=(struct timespec){0,0}; struct task *early=create(4,NULL); assert(early->start_ticks==1);
    fail=true; assert(create(5,parent)==NULL);
    free(parent); free(child); free(later); free(early);
    puts("PASS: production birth clock, clone override, same-PID tie, nonzero and clock-failure paths");
}
'''


class CompiledTests(unittest.TestCase):
    def test_production_status_environ(self):
        compile_run(HANDLER_HARNESS.replace('@@HANDLERS@@', OVERLAY.STATUS))

    def test_production_birth(self):
        compile_run(BIRTH_HARNESS.replace('@@STARTTIME@@', OVERLAY.STARTTIME))

    def test_locked_procfs_paths_all_have_derivation(self):
        self.assertEqual(set(OVERLAY.BASE_SHA), set(OVERLAY.REPLACEMENTS) | {'kernel/getset.c'})

    def test_build_composition_contract(self):
        build = (ROOT / 'deps/build_ish.sh').read_text()
        self.assertLess(build.index('--stage getcpu'), build.index('--stage procfs'))
        self.assertIn('apply-procfs.py" "$ISH_DIR" --check', build)
        self.assertEqual(OVERLAY.PIN, '8a61cd5d3a6e226d6a56cfd556123b8658225f69')
        self.assertIn('ISH_PIN=\"' + OVERLAY.PIN + '\"', build)
        self.assertIn('-Djit=true', build)
        self.assertIn('-Djit_emit=false', build)
        self.assertEqual(json.loads((ROOT / 'deps/aot/images.lock.json').read_text())['ish_commit'], OVERLAY.PIN)


@unittest.skipUnless(SOURCE, 'pass --ish-source for real pinned production-source tests')
class RealSourceTests(unittest.TestCase):
    def original(self, name):
        self.assertEqual(OVERLAY.GETCPU.git(SOURCE,'rev-parse','HEAD').decode().strip(), OVERLAY.PIN)
        data = OVERLAY.GETCPU.git(SOURCE, 'show', 'HEAD:' + name)
        digest = OVERLAY.BASE_SHA[name] if name in OVERLAY.BASE_SHA else OVERLAY.GETCPU.CHANGES[name][0]
        self.assertEqual(OVERLAY.GETCPU.sha(data), digest)
        return data

    def test_exact_overlay_and_reentry(self):
        # The full runtime composer permits only exact procfs/JIT bytes together;
        # standalone procfs never relaxes its unrelated-dirty-source policy.
        spec=importlib.util.spec_from_file_location('combined_runtime', ROOT/'deps/ish-patches/apply-runtime-jit.py')
        combined=importlib.util.module_from_spec(spec); spec.loader.exec_module(combined)
        if b'#include \"minis_runtime_jit.inc\"' in (SOURCE/combined.JIT).read_bytes():
            self.assertEqual(combined.apply(SOURCE,check=True)['changed_files'],0)
        else:
            self.assertEqual(OVERLAY.apply(SOURCE,check=True)['changed_files'],0)
        with tempfile.TemporaryDirectory(prefix='minis-procfs-reentry-') as tmp:
            root=Path(tmp)/'ish'
            subprocess.run(['git','clone','-q','--shared','--no-checkout',str(SOURCE),str(root)],check=True)
            subprocess.run(['git','-C',str(root),'checkout','-q','--detach',OVERLAY.PIN],check=True)
            self.assertEqual(OVERLAY.apply(root,stage='getcpu')['changed_files'],1)
            self.assertEqual(OVERLAY.apply(root,stage='procfs')['changed_files'],15)
            self.assertEqual(OVERLAY.apply(root,check=True)['changed_files'],0)
            self.assertEqual(OVERLAY.apply(root,stage='getcpu')['changed_files'],0)
            self.assertEqual(OVERLAY.apply(root,stage='procfs')['changed_files'],0)

    def test_native_getcpu_hardened_without_duplicate_registration(self):
        native=self.original('kernel/resource.c').decode()
        digest,old,new=OVERLAY.GETCPU.CHANGES['kernel/resource.c']
        self.assertEqual(native.count('int_t sys_getcpu('),1)
        self.assertEqual(native.count(old),1)
        hardened=native.replace(old,new,1)
        self.assertEqual(hardened.count('int_t sys_getcpu('),1)
        self.assertIn('cpu_addr > (addr_t) -1 - sizeof(cpu)',hardened)
        for name in ('kernel/resource.h','kernel/arch/arm64/calls.c'):
            digest,old,new=OVERLAY.GETCPU.CHANGES[name]
            self.assertEqual(old,new)
            self.assertEqual(self.original(name).decode().count(old),1)

    def test_real_path_cache_and_original_counterexample(self):
        original = self.original('fs/path.c')
        after = OVERLAY.derive('fs/path.c', original).decode()
        fixture = (FIXTURES / 'ish-procfs-path.c').read_text()
        strip = lambda s: re.sub(r'^#include[^\n]*\n', '', s, flags=re.MULTILINE)
        compile_run(fixture.replace('@@PRODUCTION@@', strip(after)))
        compile_run(fixture.replace('@@PRODUCTION@@', strip(original.decode())), defines=['-DEXPECT_SHARED_CACHE_BUG=1'])

    def test_real_credential_setter_admission_and_revocation(self):
        text = OVERLAY.derive('kernel/getset.c', self.original('kernel/getset.c')).decode()
        functions = ''
        for name in OVERLAY.CREDENTIAL_SETTERS:
            match = re.search(r'(?m)^(?:int_t|dword_t) ' + name + r'\(', text)
            self.assertIsNotNone(match)
            functions += text[match.start():text.index('\n}', match.start()) + 2] + '\n'
        harness = r'''
#include <assert.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <sys/types.h>
typedef uint32_t uid_t_,dword_t;
typedef int32_t int_t;
#define _EPERM -1
#define STRACE(...) ((void)0)
struct task { unsigned uid,euid,suid,gid,egid,sgid; bool undumpable; int general_lock; };
static struct task target,*current=&target;
static int depth;
#define superuser() (current != NULL && current->euid == 0)
static void lock(int *p) { (void)p; depth++; }
static void unlock(int *p) { (void)p; assert(depth>0); depth--; }
@@FUNCTIONS@@
int main(void) {
    target=(struct task){0}; assert(sys_setuid(42)==0);
    assert(target.uid==42&&target.euid==42&&target.suid==42&&target.undumpable&&depth==0);
    target.undumpable=false; assert(sys_setuid(42)==0&&!target.undumpable&&depth==0);
    assert(sys_setuid(43)==_EPERM&&target.euid==42&&!target.undumpable&&depth==0);
    target.suid=43; assert(sys_setuid(43)==0&&target.uid==42&&target.suid==43&&target.euid==43&&target.undumpable);
    target.undumpable=false; assert(sys_setresuid(-1,-1,-1)==0&&!target.undumpable&&depth==0);
    assert(sys_setresuid(99,99,99)==(dword_t)_EPERM&&!target.undumpable&&depth==0);
    target.euid=0; assert(sys_setresuid(10,11,12)==0);
    assert(target.uid==10&&target.euid==11&&target.suid==12&&target.undumpable&&depth==0);
    target=(struct task){0}; assert(sys_setgid(50)==0);
    assert(target.gid==50&&target.egid==50&&target.sgid==50&&target.undumpable&&depth==0);
    target.euid=42; target.undumpable=false; assert(sys_setgid(50)==0&&!target.undumpable);
    assert(sys_setgid(51)==_EPERM&&!target.undumpable&&depth==0);
    target.sgid=51; assert(sys_setgid(51)==0&&target.gid==50&&target.egid==51&&target.undumpable);
    target.undumpable=false; assert(sys_setresgid(-1,-1,-1)==0&&!target.undumpable&&depth==0);
    assert(sys_setresgid(99,99,99)==(dword_t)_EPERM&&!target.undumpable&&depth==0);
    target.euid=0; assert(sys_setresgid(20,21,22)==0);
    assert(target.gid==20&&target.egid==21&&target.sgid==22&&target.undumpable&&depth==0);
    puts("PASS: real UID/GID setters preserve admission/no-op semantics and revoke dumpability on credential changes");
}
'''
        compile_run(harness.replace('@@FUNCTIONS@@', functions))

    def test_proc_self_uses_thread_group_identity(self):
        text = OVERLAY.derive('fs/proc/root.c', self.original('fs/proc/root.c')).decode()
        start = text.index('static int proc_readlink_self(')
        function = text[start:text.index('\n}', start) + 2]
        compile_run('''#include <assert.h>\n#include <stdio.h>\n#include <string.h>\n#define UNUSED(p) p __attribute__((unused))\nstruct proc_entry { int unused; };\nstruct task { int pid,tgid; };\nstatic struct task task={77,42},*current=&task;\n''' + function + '''\nint main(void) { char out[32]; assert(proc_readlink_self(NULL,out)==0); assert(!strcmp(out,"42/")); puts("PASS: production /proc/self uses TGID, not the worker TID"); }\n''')

    def test_real_parent_publishes_only_started_generation(self):
        patched = (SOURCE / 'kernel/fork.c').read_text()
        parent = patched.split('dword_t sys_clone(', 1)[1].split('struct clone_args_ {', 1)[0]
        order = ('uint64_t proc_birth = task->start_ticks;', 'int start_err = task_start(task);',
                 'if (start_err < 0)', 'return start_err;', 'proc_publish_started_clone(pid, proc_birth);', 'return pid;')
        self.assertEqual(sorted(order, key=parent.index), list(order))
        start = patched.index('static void proc_publish_started_clone(')
        end = patched.index('dword_t sys_clone(', start)
        harness = r"""
#include <assert.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
typedef int pid_t_;
struct task { uint64_t start_ticks; bool proc_ready; };
static struct task child;
static int pids_lock, depth;
static bool alive;
static void lock(int *which) { assert(which == &pids_lock && depth == 0); depth++; }
static void unlock(int *which) { assert(which == &pids_lock && depth == 1); depth--; }
static struct task *pid_get_task(pid_t_ pid) { assert(depth == 1); return pid == 42 && alive ? &child : NULL; }
@@PUBLISH@@
int main(void) {
    child.start_ticks = 12345;
    proc_publish_started_clone(42, 12345);
    assert(!child.proc_ready && depth == 0);
    alive = true;
    proc_publish_started_clone(7, 12345);
    proc_publish_started_clone(42, 12344);
    assert(!child.proc_ready && depth == 0);
    proc_publish_started_clone(42, 12345);
    assert(child.proc_ready && depth == 0);
    puts("PASS: parent publishes live child before returning PID, not an exited/reused generation");
}
"""
        compile_run(harness.replace('@@PUBLISH@@', patched[start:end]))

    def test_real_generation_binding_and_owner(self):
        pid = OVERLAY.derive('fs/proc/pid.c', self.original('fs/proc/pid.c')).decode()
        functions = pid[pid.index('static struct task *proc_get_task'):pid.index('static int proc_pid_status_show')]
        entry = OVERLAY.derive('fs/proc/entry.c', self.original('fs/proc/entry.c')).decode()
        functions += entry[entry.index('int proc_entry_stat('):entry.index('\nvoid proc_entry_getname')]
        harness = r'''
#include <assert.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#define _ESRCH -3
#define UNUSED(p) p __attribute__((unused))
struct task { int pid; bool proc_ready,exiting,undumpable; uint64_t start_ticks; void *sighand,*group; int general_lock; unsigned euid,egid; };
struct proc_dir_entry { uint64_t inode; };
struct proc_entry { struct proc_dir_entry *meta; int pid,fd; uint64_t start_ticks; };
struct statbuf { unsigned mode,uid,gid; uint64_t inode; };
static struct task target;
static bool present=true;
static int pids_lock,depth;
static void lock(int *p) { (void)p; depth++; }
static void unlock(int *p) { (void)p; assert(depth>0); depth--; }
static struct task *pid_get_task(int pid) { return present&&pid==target.pid ? &target : NULL; }
static unsigned proc_entry_mode(struct proc_entry *p) { (void)p; return 0100400; }
@@FUNCTIONS@@
int main(void) {
    target=(struct task){.pid=42,.proc_ready=true,.start_ticks=12345,.sighand=&target,.group=&target,.euid=1001,.egid=2001};
    struct proc_dir_entry meta={7}; struct proc_entry entry={&meta,42,0,12345}; struct statbuf stat;
    assert(proc_get_task(&entry)==&target&&depth==1); proc_put_task(&target); assert(depth==0);
    assert(proc_entry_stat(&entry,&stat)==0&&stat.uid==1001&&stat.gid==2001&&depth==0);
    target.undumpable=true; assert(proc_entry_stat(&entry,&stat)==0&&stat.uid==0&&stat.gid==0);
    target.undumpable=false;
    // Old opened fd must never turn into an unrelated reused PID's identity.
    target.start_ticks++; assert(proc_get_task(&entry)==NULL&&depth==0);
    assert(proc_entry_stat(&entry,&stat)==_ESRCH&&depth==0);
    entry.start_ticks++; assert(proc_get_task(&entry)==&target); proc_put_task(&target);
    target.proc_ready=false; assert(proc_get_task(&entry)==NULL&&depth==0);
    assert(proc_entry_stat(&entry,&stat)==_ESRCH&&depth==0);
    target.proc_ready=true; target.exiting=true; assert(proc_get_task(&entry)==NULL&&depth==0);
    target.exiting=false; present=false; assert(proc_get_task(&entry)==NULL&&depth==0);
    assert(proc_entry_stat(&entry,&stat)==_ESRCH&&depth==0);
    puts("PASS: real proc task/stat functions reject stale PID generations and incomplete tasks; exact dumpability ownership");
}
'''
        compile_run(harness.replace('@@FUNCTIONS@@', functions))

    def test_preexisting_task_mm_and_aojit_offsets_unchanged(self):
        with tempfile.TemporaryDirectory(prefix='minis-procfs-abi-') as directory:
            temp = Path(directory)
            (temp / 'kernel').mkdir()
            for name in ('kernel/task.h', 'kernel/mm.h'):
                (temp / name).write_bytes(self.original(name))
            fields = {'task': ['cpu', 'mm', 'mem', 'pid', 'uid', 'general_lock', 'waiting_cond_lock', 'exit_started', 'netfs_call'], 'mm': ['mem', 'seq', 'argv_start', 'env_start', 'auxv_start', 'exefile', 'exe_entry']}
            lines = ['#include <stdio.h>', '#include <stddef.h>', '#include "kernel/task.h"', 'int main(void) {']
            for struct, members in fields.items():
                lines += [f'printf("%zu\\n", offsetof(struct {struct}, {member}));' for member in members]
            lines += ['}']
            source, binary = temp / 'driver/abi.c', temp / 'abi'
            source.parent.mkdir()
            source.write_text('\n'.join(lines))
            outputs = []
            for includes in ([temp, SOURCE, *SOURCE_INCLUDES], [SOURCE, *SOURCE_INCLUDES]):
                subprocess.run(shlex.split(os.environ.get('CC', 'clang')) + ['-DGUEST_ARM64=1', *['-I' + str(p) for p in includes], str(source), '-o', str(binary)], check=True)
                outputs.append(subprocess.check_output([str(binary)]))
            self.assertEqual(outputs[0], outputs[1])
            assemblies = []
            for includes in ([temp, SOURCE, *SOURCE_INCLUDES], [SOURCE, *SOURCE_INCLUDES]):
                output = temp / 'offsets.s'
                subprocess.run(shlex.split(os.environ.get('CC', 'clang')) + ['-DGUEST_ARM64=1', *['-I' + str(p) for p in includes], '-include', str(SOURCE / 'tools/staticdefine.h'), '-S', str(SOURCE / 'asbestos/offsets.c'), '-o', str(output)], check=True)
                assemblies.append(output.read_bytes())
            self.assertEqual(assemblies[0], assemblies[1])
            print('PASS: 16 pre-existing task/mm offsets (including exit_started/netfs_call) and generated AOJIT CPU offsets unchanged')

    def test_real_translation_units(self):
        with tempfile.TemporaryDirectory(prefix='minis-procfs-objects-') as directory:
            for name in [*OVERLAY.BASE_SHA, *OVERLAY.GETCPU.CHANGES]:
                if not name.endswith('.c'):
                    continue
                command = shlex.split(os.environ.get('CC', 'clang')) + ['-std=gnu11', '-DGUEST_ARM64=1', '-Werror=implicit-function-declaration', '-I' + str(SOURCE)]
                command += ['-I' + str(p) for p in SOURCE_INCLUDES]
                command += ['-c', str(SOURCE / name), '-o', str(Path(directory) / name.replace('/', '_').replace('.c', '.o'))]
                subprocess.run(command, check=True)
            print('PASS: real pinned patched ARM64-guest translation units compiled to host objects')


def runtime():
    # This opt-in probe must run INSIDE a newly built/patched iSH. It does not
    # print any environment bytes or modify REA, rootfs configuration or iOS.
    compile_run((FIXTURES / 'ish-procfs-runtime.c').read_text())
    for _ in range(50):
        result = subprocess.run(['ps', '-eo', 'pid,ppid,pgid,sid,stat,comm'], stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
        if result.returncode:
            raise RuntimeError(f'real ps failed exit={result.returncode}: {result.stderr.decode(errors="replace")[:300]}')
    print('PASS: 50 real procps scans (no wrapper, no synthesized output)')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--ish-source', type=Path)
    parser.add_argument('--source-include', type=Path, action='append', default=[])
    parser.add_argument('--runtime', action='store_true')
    args, remaining = parser.parse_known_args()
    SOURCE = args.ish_source.resolve() if args.ish_source else None
    SOURCE_INCLUDES = args.source_include
    # unittest decorators run at import time, before argument parsing.
    RealSourceTests.__unittest_skip__ = SOURCE is None
    if args.runtime:
        runtime()
    else:
        unittest.main(argv=[sys.argv[0], *remaining], verbosity=2)
