#!/usr/bin/env python3
"""Pinned procfs identity overlay; apply getcpu first without relaxing drift checks."""
import argparse
import importlib.util
import json
import os
from pathlib import Path
import subprocess
import tempfile

SPEC = importlib.util.spec_from_file_location('minis_getcpu', Path(__file__).with_name('apply-getcpu.py'))
GETCPU = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(GETCPU)
PIN = GETCPU.PIN

STARTTIME = '''    // Guest CLOCK_MONOTONIC/BOOTTIME; Linux starttime is in USER_HZ=100.
    struct timespec born;
    if (clock_gettime(CLOCK_MONOTONIC, &born) != 0) {
        free(task);
        pid->id = 0;
        unlock(&pids_lock);
        return NULL;
    }
    uint64_t ticks = (uint64_t) born.tv_sec * 100 + born.tv_nsec / 10000000;
    // Only a reused PID needs a tick tie-break, never a global fork counter.
    static uint64_t last_start_ticks[MAX_PID + 1]; // protected by pids_lock
    if (ticks <= last_start_ticks[task->pid])
        ticks = last_start_ticks[task->pid] + 1;
    task->start_ticks = last_start_ticks[task->pid] = ticks;
    task->proc_ready = false;
    task->proc_native_exec = false;
'''

STATUS = '''static int proc_pid_status_show(struct proc_entry *entry, struct proc_data *buf) {
    struct task *task = proc_get_task(entry);
    if (task == NULL)
        return _ESRCH;
    lock(&task->general_lock);
    lock(&task->group->lock);
    // Target credentials, never the reader's. iSH access_check uses euid/egid;
    // setfsuid/setfsgid are stubs, so these are the real filesystem IDs too.
    proc_printf(buf, "Name:\\t%.16s\\n", task->comm);
    proc_printf(buf, "State:\\t%c\\n", task->zombie ? 'Z' : task->group->stopped ? 'T' : 'R');
    proc_printf(buf, "Tgid:\\t%d\\nPid:\\t%d\\nPPid:\\t%d\\n",
            task->tgid, task->pid, task->parent ? task->parent->tgid : 0);
    proc_printf(buf, "Uid:\\t%u\\t%u\\t%u\\t%u\\n", task->uid, task->euid, task->suid, task->euid);
    proc_printf(buf, "Gid:\\t%u\\t%u\\t%u\\t%u\\n", task->gid, task->egid, task->sgid, task->egid);
    proc_printf(buf, "Groups:\\t");
    for (unsigned i = 0; i < task->ngroups; i++)
        proc_printf(buf, "%u ", task->groups[i]);
    proc_printf(buf, "\\nThreads:\\t%lu\\n", (unsigned long) list_size(&task->group->threads));
    unlock(&task->group->lock);
    unlock(&task->general_lock);
    proc_put_task(task);
    return 0;
}

// iSH has euid==0 privilege, not Linux capability/user namespaces.
static bool proc_environ_allowed(struct task *task) {
    if (current == NULL)
        return false;
    if (current == task || superuser())
        return true;
    return !task->undumpable &&
        current->euid == task->uid && current->euid == task->euid && current->euid == task->suid &&
        current->egid == task->gid && current->egid == task->egid && current->egid == task->sgid;
}

static int proc_pid_environ_show(struct proc_entry *entry, struct proc_data *buf) {
    struct task *task = proc_get_task(entry);
    if (task == NULL)
        return _ESRCH;
    int err = 0;
    lock(&task->general_lock);
    // Revalidate every read, including an already opened fd after setuid or
    // PR_SET_DUMPABLE. Offloads have no guest environment: never expose the
    // parent's inherited mm as a native child's purported run token.
    if (!proc_environ_allowed(task) || task->proc_native_exec) {
        err = _EACCES;
        goto out;
    }
    struct mm *mm = task->mm;
    if (mm == NULL || !mm->proc_environ_ready)
        goto out;
    if (mm->env_end < mm->env_start || mm->env_end - mm->env_start > 32 * PAGE_SIZE) {
        err = _EIO;
        goto out;
    }
    size_t size = mm->env_end - mm->env_start;
    if (size == 0)
        goto out;
    char *data = malloc(size);
    if (data == NULL) {
        err = _ENOMEM;
        goto out;
    }
    if (user_read_task(task, mm->env_start, data, size))
        err = _EFAULT;
    else
        proc_buf_append(buf, data, size);
    free(data);
out:
    unlock(&task->general_lock);
    proc_put_task(task);
    return err;
}

'''

BASE_SHA = {
    'kernel/task.h': '124a1deaef54843c6911a39af879abe0bb7beaf37a14b37e1dfc2d6d15dd0584',
    'kernel/task.c': 'e90c95674cc801012e38bfee8b58d5b4ee7eb36620acf5012a116ef69b61ecaf',
    'kernel/mm.h': 'edf3407efabbad28347e0875331593b3c83e9868053f50fe73c9f4c2bd9856ce',
    'kernel/mmap.c': '2fd62fcb9e00c6a35dc2094ac3e61444688465b431e3b50646d00641490788e9',
    'kernel/init.c': '45cd218702f40f3013fc7c5cae27aa659fd801dcee233062af059cc2562d2cd8',
    'kernel/fork.c': '846b22f0950f0770f2f12db74accf80be5062503641097327de094e808be201c',
    'kernel/exec.c': '01223d4d79725eff976062bfe112eab7cae68a6ffb29930fedb1170d66c87b13',
    'kernel/getset.c': '5b8d77f4c9ecd8b272e2d10501eeaeeefd7b10d56758a1ee2c44f4fd4c34ed33',
    'kernel/misc.c': '690d1f675a6cea1bdf64d28d22abc5c2064a379cebb5133875f1523044e6974b',
    'kernel/native_offload.c': 'e115c7655df47087c783980de0e31f6c8a68f1792a542d343b48481c236c0045',
    'fs/path.c': 'c5b3cc86bf2d5ab4c0c7c8154a162d8f72e3cacf1f76fe258201362fdb9b12cd',
    'fs/proc.h': '425a6e1c0320ee9f66555fac2d20e7f423679b26ecaa3b372c5aaedd00df5d5a',
    'fs/proc/pid.c': 'b2c85dfd0b699180aa5dc9f76bfc12a6b9b3c57f7e747ce216f2d352b4d6e71c',
    'fs/proc/root.c': 'ffcdb20d44982fe3fc6dc0186fad20b91ce796a51abfd5cd9a094e42c96316c5',
    'fs/proc/entry.c': '458e0d70dadbbb341ed80a013611f2f2900ac67f17e1a398a8bd4c442dc5f4e9',
}

REPLACEMENTS = {
    'kernel/task.h': [('    lock_t waiting_cond_lock;\n};', '    lock_t waiting_cond_lock;\n\n    // Append-only: preserve all existing task/CPU/AOJIT field offsets.\n    uint64_t start_ticks; // immutable birth, survives exec\n    bool proc_ready; // pids_lock: hide incomplete clone/init\n    bool proc_native_exec; // general_lock: no guest env for native exec\n};')],
    'kernel/task.c': [('    pid->task = task;\n', STARTTIME + '    pid->task = task;\n'), ('    current = vtask;\n    update_thread_name();', '    current = vtask;\n    lock(&pids_lock);\n    current->proc_ready = true;\n    unlock(&pids_lock);\n    update_thread_name();')],
    'kernel/mm.h': [('    addr_t exe_entry;\n};', '    addr_t exe_entry;\n    bool proc_environ_ready; // general_lock: successful exec only\n};')],
    'kernel/mmap.c': [('    mm->exefile = NULL;', '    mm->exefile = NULL;\n    mm->proc_environ_ready = false;\n    mm->env_start = mm->env_end = 0;')],
    'kernel/init.c': [('    current = old_current;\n\n    return task;', '    current = old_current;\n    lock(&pids_lock);\n    task->proc_ready = true;\n    unlock(&pids_lock);\n\n    return task;')],
    'fs/proc.h': [('    sdword_t fd; // typedef might not have been read yet\n', '    sdword_t fd; // typedef might not have been read yet\n    uint64_t start_ticks; // opened proc entries bind to one PID generation\n')],
}
REPLACEMENTS.update({
    'fs/path.c': [
        ('int flags, int levels) {', 'int flags, int levels, bool *cacheable) {'),
        ('            int res = _EINVAL;', '            // procfs magic links are caller/lifetime dependent, including\n            // aliases, relative paths, .. and bind mounts. Never cache them.\n            if (mount->fs == &procfs)\n                *cacheable = false;\n            int res = _EINVAL;'),
        ('out, flags, levels + 1);', 'out, flags, levels + 1, cacheable);'),
        ('    int result = __path_normalize(at != NULL ? at_path : NULL, path, out, flags, 0);', '    bool cacheable = true;\n    int result = __path_normalize(at != NULL ? at_path : NULL, path, out, flags, 0, &cacheable);'),
        ('    if (result == 0)\n        path_cache_set', '    if (result == 0 && cacheable)\n        path_cache_set'),
    ],
    'fs/proc/pid.c': [
        ('task->exiting || task->sighand == NULL || task->group == NULL', '!task->proc_ready || task->start_ticks != entry->start_ticks ||\n            task->exiting || task->sighand == NULL || task->group == NULL'),
        ('static int proc_pid_stat_show(', STATUS + 'static int proc_pid_stat_show('),
        ('    proc_printf(buf, "%lld ", 0ll); // jiffies on process start', '    proc_printf(buf, "%llu ", (unsigned long long) task->start_ticks); // USER_HZ=100 birth'),
        ('.pid = entry->pid, .fd = f};', '.pid = entry->pid, .fd = f, .start_ticks = entry->start_ticks};'),
        ('{&proc_pid_task, .pid = entry->pid};', '{&proc_pid_task, .pid = entry->pid, .start_ticks = entry->start_ticks};'),
        ('    {"cwd", S_IFLNK, .readlink = proc_pid_cwd_readlink},', '    {"cwd", S_IFLNK, .readlink = proc_pid_cwd_readlink},\n    {"environ", S_IFREG | 0400, .show = proc_pid_environ_show},'),
        ('    {"statm", .show = proc_pid_statm_show},', '    {"statm", .show = proc_pid_statm_show},\n    {"status", .show = proc_pid_status_show},'),
    ],
    'fs/proc/root.c': [
        ('sprintf(buf, "%d/", current->pid);', 'sprintf(buf, "%d/", current->tgid);'),
        ('    struct uptime_info uptime = get_uptime();\n    struct timespec uptime_ts = {.tv_sec = uptime.uptime_ticks / 100, .tv_nsec = uptime.uptime_ticks % 100};', '    // Match starttime and the guest monotonic/boottime clock.\n    struct timespec uptime_ts = timespec_now(CLOCK_MONOTONIC);'),
        ('    struct uptime_info uptime_info = get_uptime();\n    unsigned long uptime = uptime_info.uptime_ticks;', '    struct timespec ts = timespec_now(CLOCK_MONOTONIC);\n    unsigned long uptime = (unsigned long) ts.tv_sec * 100 + ts.tv_nsec / 10000000;'),
        ('"%lu.%lu %lu.%lu\\n"', '"%lu.%02lu %lu.%02lu\\n"'),
        ('        unlock(&pids_lock);\n        if (pid > MAX_PID)\n            return false;\n        *next_entry = (struct proc_entry) {&proc_pid, .pid = pid};', '        if (pid > MAX_PID) {\n            unlock(&pids_lock);\n            return false;\n        }\n        *next_entry = (struct proc_entry) {&proc_pid, .pid = pid,\n            .start_ticks = pid_get_task(pid)->start_ticks};\n        unlock(&pids_lock);'),
        ('pid_get_task(pid) == NULL', '(pid_get_task(pid) == NULL || !pid_get_task(pid)->proc_ready)'),
    ],
    'fs/proc/entry.c': [
        ('#include "kernel/task.h"', '#include "kernel/task.h"\n#include "kernel/errno.h"'),
        ('    if (task != NULL) {\n        stat->uid = task->uid;\n        stat->gid = task->gid;\n    }', '    if (entry->pid != 0 && (task == NULL || !task->proc_ready ||\n                task->start_ticks != entry->start_ticks)) {\n        unlock(&pids_lock);\n        return _ESRCH;\n    }\n    if (task != NULL) {\n        lock(&task->general_lock);\n        stat->uid = task->undumpable ? 0 : task->euid;\n        stat->gid = task->undumpable ? 0 : task->egid;\n        unlock(&task->general_lock);\n    }'),
        ('        next_entry->pid = entry->pid;', '        next_entry->pid = entry->pid;\n        next_entry->start_ticks = entry->start_ticks;'),
    ],
    'kernel/exec.c': [
        ('    addr_t envp_addr = sp = args_copy(sp, envp);', '    addr_t env_end = sp;\n    addr_t envp_addr = sp = args_copy(sp, envp);'),
        ('    current->mm->argv_end = sp;', '    lock(&current->general_lock);\n    current->mm->env_start = envp_addr;\n    current->mm->env_end = env_end - 1; // omit args_copy sentinel\n    unlock(&current->general_lock);\n    current->mm->argv_end = sp;'),
        ('    // setuid/setgid\n', '    lock(&current->general_lock);\n    // setuid/setgid\n'),
        ('    // save current->comm\n    lock(&current->general_lock);', '    // Publish only after final exec credentials; set-id exec is not dumpable.\n    current->undumpable = (stat.mode & (S_ISUID | S_ISGID)) != 0;\n    current->proc_native_exec = false;\n    current->mm->proc_environ_ready = true;\n\n    // save current->comm'),
        ('    current->undumpable = false;\n', ''),
    ],
    'kernel/native_offload.c': [
        ('static void apply_exec_semantics(const char *guest_file) {\n    lock(&current->general_lock);', 'static void apply_exec_semantics(const char *guest_file) {\n    lock(&current->general_lock);\n    current->proc_native_exec = true;'),
    ],
    'kernel/misc.c': [
        ('            current->undumpable = arg2 == 0;', '            lock(&current->general_lock);\n            current->undumpable = arg2 == 0;\n            unlock(&current->general_lock);'),
    ],
    'kernel/fork.c': [
        ('dword_t sys_clone(dword_t flags, addr_t stack, addr_t ptid, addr_t tls, addr_t ctid) {', "// A successful clone must be visible before its parent receives the PID,\n// even if the new thread hasn't yet been scheduled. It may already have\n// exited; only touch the still-live original PID generation.\nstatic void proc_publish_started_clone(pid_t_ pid, uint64_t start_ticks) {\n    lock(&pids_lock);\n    struct task *started = pid_get_task(pid);\n    if (started != NULL && started->start_ticks == start_ticks)\n        started->proc_ready = true;\n    unlock(&pids_lock);\n}\n\ndword_t sys_clone(dword_t flags, addr_t stack, addr_t ptid, addr_t tls, addr_t ctid) {"),
        ('    pid_t pid = task->pid;\n', '    pid_t pid = task->pid;\n    uint64_t proc_birth = task->start_ticks;\n'),
        ('        return start_err;\n    }\n\n    if (flags & CLONE_VFORK_) {', '        return start_err;\n    }\n    proc_publish_started_clone(pid, proc_birth);\n\n    if (flags & CLONE_VFORK_) {'),
    ],
})

CREDENTIAL_SETTERS = ('sys_setuid', 'sys_setresuid', 'sys_setgid', 'sys_setresgid')


def patch_credentials(text):
    for name in CREDENTIAL_SETTERS:
        start = text.index(' ' + name + '(')
        body = text.index('{', start)
        end = text.index('\n}', body)
        new = text[body:end]
        # Preserve every setter's admission; lock only after validation.
        if name in ('sys_setuid', 'sys_setgid'):
            ident = 'uid' if name == 'sys_setuid' else 'gid'
            old = f'    if (superuser()) {{\n        current->{ident} = current->s{ident} = {ident};\n    }} else {{\n        if ({ident} != current->{ident} && {ident} != current->s{ident})\n            return _EPERM;\n    }}'
            replacement = f'    if (!superuser() && {ident} != current->{ident} && {ident} != current->s{ident})\n        return _EPERM;\n    lock(&current->general_lock);\n    bool changed = current->e{ident} != {ident} ||\n        (superuser() && (current->{ident} != {ident} || current->s{ident} != {ident}));\n    if (superuser())\n        current->{ident} = current->s{ident} = {ident};'
            if new.count(old) != 1:
                raise ValueError('credential admission drift: ' + name)
            new = new.replace(old, replacement)
        else:
            ident = 'uid' if name == 'sys_setresuid' else 'gid'
            anchor = f'    if (r{ident} != (uid_t) -1)\n'
            insert = '    lock(&current->general_lock);\n    bool changed = ' + ' ||\n        '.join(f'({p}{ident} != (uid_t) -1 && {p}{ident} != current->{field}{ident})' for p, field in (('r', ''), ('e', 'e'), ('s', 's'))) + ';\n'
            if new.count(anchor) != 1:
                raise ValueError('credential mutation drift: ' + name)
            new = new.replace(anchor, insert + anchor)
        new = new.replace('    return 0;', '    if (changed)\n        current->undumpable = true;\n    unlock(&current->general_lock);\n    return 0;')
        text = text[:body] + new + text[end:]
    return text


def derive(relative, before):
    text = before.decode()
    if relative == 'kernel/getset.c':
        text = patch_credentials(text)
    else:
        for old, new in REPLACEMENTS[relative]:
            if text.count(old) != 1:
                raise ValueError('ambiguous procfs anchor: ' + relative + ': ' + old[:65])
            text = text.replace(old, new, 1)
    return text.encode()


def changes_for(root):
    # Validate the base before deriving anything; getcpu.apply then performs
    # the combined HEAD/staged/dirty/byte/symlink checks BEFORE any writes.
    changes = dict(GETCPU.CHANGES)  # insertion order: getcpu before procfs
    for relative, digest in BASE_SHA.items():
        before = GETCPU.git(root, 'show', 'HEAD:' + relative)
        if GETCPU.sha(before) != digest:
            raise ValueError('base source SHA-256 mismatch: ' + relative)
        after = derive(relative, before)
        changes[relative] = (digest, before.decode(), after.decode())
    return changes


def apply(root, *, check=False, stage='all', pin=PIN, changes=None):
    root = Path(root).resolve(strict=True)
    changes = changes_for(root) if changes is None else dict(changes)
    if stage not in ('all', 'getcpu', 'procfs'):
        raise ValueError('unknown overlay stage')
    if GETCPU.git(root, 'rev-parse', '--show-toplevel').decode().strip() != str(root):
        raise ValueError('iSH directory must be its own Git worktree root')
    actual = GETCPU.git(root, 'rev-parse', 'HEAD').decode().strip()
    if actual != pin:
        raise ValueError(f'iSH pin mismatch: expected {pin}, found {actual}')
    if GETCPU.git(root, 'diff', '--cached', '--name-only', '-z'):
        raise ValueError('staged iSH source changes are not allowed')
    dirty = set(filter(None, GETCPU.git(root, 'diff', 'HEAD', '--name-only', '-z').decode().split('\0')))
    if dirty - changes.keys():
        raise ValueError('unrelated tracked iSH changes: ' + repr(sorted(dirty - changes.keys())))
    # Validate ALL targets before writing ANY, including the other stage.
    # Reuse getcpu's exact recipe/lock, not a weaker dirty-tree exception.
    pending, records = [], []
    for relative, (digest, old, new) in changes.items():
        path = root / relative
        if (path.is_symlink() or not path.is_file() or not path.resolve().is_relative_to(root)
                or any(p.is_symlink() for p in path.parents if p != root and root in p.parents)):
            raise ValueError('unsafe or missing source file: ' + relative)
        base = GETCPU.git(root, 'show', 'HEAD:' + relative)
        if GETCPU.sha(base) != digest or base.count(old.encode()) != 1:
            raise ValueError('base source SHA-256 mismatch: ' + relative)
        patched = base.replace(old.encode(), new.encode(), 1)
        current = path.read_bytes()
        if current not in (base, patched):
            raise ValueError('unexpected iSH source bytes: ' + relative)
        is_getcpu = relative in GETCPU.CHANGES
        if stage == 'procfs' and is_getcpu and current != patched:
            raise ValueError('getcpu must be applied before procfs: ' + relative)
        wanted = current if stage == 'getcpu' and not is_getcpu else patched
        if current != wanted:
            if check:
                raise ValueError('procfs/getcpu overlay is missing: ' + relative)
            pending.append((path, wanted))
        records.append({'path': relative, 'base_sha256': digest, 'patched_sha256': GETCPU.sha(wanted)})
    for path, data in pending:
        fd, temporary = tempfile.mkstemp(prefix='.minis-procfs-', dir=path.parent)
        try:
            with os.fdopen(fd, 'wb') as output:
                output.write(data)
                output.flush()
                os.fsync(output.fileno())
            os.chmod(temporary, path.stat().st_mode & 0o777)
            os.replace(temporary, path)
        finally:
            if os.path.exists(temporary):
                os.unlink(temporary)
    for record in records:
        if GETCPU.sha((root / record['path']).read_bytes()) != record['patched_sha256']:
            raise ValueError('overlay read-back failed: ' + record['path'])
    return {'pin': actual, 'stage': stage, 'changed_files': len(pending), 'verified_files': records}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('ish_dir', type=Path)
    parser.add_argument('--check', action='store_true')
    parser.add_argument('--stage', choices=('all', 'getcpu', 'procfs'), default='all')
    args = parser.parse_args()
    try:
        print(json.dumps(apply(args.ish_dir, check=args.check, stage=args.stage), indent=2))
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        parser.exit(1, f'error: {error}\n')


if __name__ == '__main__':
    main()
