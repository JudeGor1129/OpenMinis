#!/usr/bin/env python3
"""Fail-closed, idempotent overlay for Minis #418's exact iSH source pin."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import subprocess
import tempfile

PIN = "8a61cd5d3a6e226d6a56cfd556123b8658225f69"
GETCPU = """int_t sys_getcpu(addr_t cpu_addr, addr_t node_addr, addr_t UNUSED(cache_addr)) {
    // iSH does not expose Darwin CPU migration or NUMA topology to the guest.
    // Report the stable virtual execution location (CPU 0, node 0), not a
    // hardware CPU ID. Keep the existing affinity/processor-count policy.
    dword_t cpu = 0;
    dword_t node = 0;
    int_t error = 0;
    // Guard each range: the pinned user_write helper's end-address addition
    // can wrap near ADDR_MAX. A fault must not prevent the other output.
    if (cpu_addr && (cpu_addr > (addr_t) -1 - sizeof(cpu) || user_put(cpu_addr, cpu)))
        error = _EFAULT;
    if (node_addr && (node_addr > (addr_t) -1 - sizeof(node) || user_put(node_addr, node)))
        error = _EFAULT;
    // Like Linux, attempt both optional writes even when the first faults.
    // The obsolete third argument is ignored, including invalid pointers.
    return error;
}

"""
# Upstream already implements getcpu and wires syscall 168. Harden that single
# native handler; the prototype/table are identity recipes (verification only),
# never a second declaration, syscall registration or replacement table.
CHANGES = {
    "kernel/resource.c": (
        '54bf635914940135547f20f3d8e95f5533b85d5284d6b923127fa148e764b59b',
        'int_t sys_getcpu(addr_t cpu_addr, addr_t node_addr, addr_t UNUSED(tcache)) {\n    STRACE("getcpu(%#x, %#x)", cpu_addr, node_addr);\n    // The host doesn\'t say which core a thread is on; one node, CPU 0 is a valid answer.\n    dword_t zero = 0;\n    if (cpu_addr && user_put(cpu_addr, zero))\n        return _EFAULT;\n    if (node_addr && user_put(node_addr, zero))\n        return _EFAULT;\n    return 0;\n}\n\n',
        GETCPU,
    ),
    "kernel/resource.h": (
        '302af84d53b6e6bba301c0e47383c62cbc5d84f2b06cb8a11b33f69362f4d13f',
        "int_t sys_getcpu(addr_t cpu_addr, addr_t node_addr, addr_t tcache);",
        "int_t sys_getcpu(addr_t cpu_addr, addr_t node_addr, addr_t tcache);",
    ),
    "kernel/arch/arm64/calls.c": (
        '593b0d0efce749c69284adc69f85ad747d8b14d8d43deb09e8ae24870ffd806b',
        "    [168] = (syscall_t) sys_getcpu,",
        "    [168] = (syscall_t) sys_getcpu,",
    ),
}


def git(root, *args):
    return subprocess.check_output(["git", "-C", str(root), *args], stderr=subprocess.PIPE)


def sha(data):
    return hashlib.sha256(data).hexdigest()


def apply(root, *, check=False, pin=PIN, changes=None):
    # Keyword injection is used only by hermetic unit fixtures; the CLI always
    # uses the production PIN and the three SHA-256-locked source files above.
    changes = CHANGES if changes is None else changes
    root = Path(root).resolve(strict=True)
    if git(root, "rev-parse", "--show-toplevel").decode().strip() != str(root):
        raise ValueError("iSH directory must be its own Git worktree root")
    actual = git(root, "rev-parse", "HEAD").decode().strip()
    if actual != pin:
        raise ValueError(f"iSH pin mismatch: expected {pin}, found {actual}")
    if git(root, "diff", "--cached", "--name-only", "-z"):
        raise ValueError("staged iSH source changes are not allowed")
    dirty = set(filter(None, git(root, "diff", "HEAD", "--name-only", "-z").decode().split("\0")))
    if dirty - changes.keys():
        raise ValueError("unrelated tracked iSH changes: " + repr(sorted(dirty - changes.keys())))
    pending = []
    records = []
    for relative, (digest, old, new) in changes.items():
        path = root / relative
        if (path.is_symlink() or not path.is_file() or not path.resolve().is_relative_to(root)
                or any(p.is_symlink() for p in path.parents if p != root and root in p.parents)):
            raise ValueError(f"unsafe or missing source file: {relative}")
        before = git(root, "show", "HEAD:" + relative)
        if sha(before) != digest:
            raise ValueError(f"base source SHA-256 mismatch: {relative}")
        old, new = old.encode(), new.encode()
        if before.count(old) != 1:
            raise ValueError(f"ambiguous overlay anchor: {relative}")
        after = before.replace(old, new, 1)
        current = path.read_bytes()
        if current not in (before, after):
            raise ValueError(f"unexpected iSH source bytes: {relative}")
        if current != after:
            if check:
                raise ValueError(f"getcpu overlay is missing: {relative}")
            pending.append((path, after))
        records.append({"path": relative, "base_sha256": digest, "patched_sha256": sha(after)})
    # Validate every target before any write; atomic per-file writes are
    # recoverable/idempotent if the process stops between individual files.
    for path, data in pending:
        fd, temporary = tempfile.mkstemp(prefix=".minis-getcpu-", dir=path.parent)
        try:
            with os.fdopen(fd, "wb") as output:
                output.write(data)
                output.flush()
                os.fsync(output.fileno())
            os.chmod(temporary, path.stat().st_mode & 0o777)
            os.replace(temporary, path)
        finally:
            if os.path.exists(temporary):
                os.unlink(temporary)
    for record in records:
        if sha((root / record["path"]).read_bytes()) != record["patched_sha256"]:
            raise ValueError("overlay read-back failed: " + record["path"])
    return {"pin": actual, "changed_files": len(pending), "verified_files": records}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("ish_dir", type=Path)
    parser.add_argument("--check", action="store_true", help="verify an already applied overlay, without writing")
    args = parser.parse_args()
    try:
        print(json.dumps(apply(args.ish_dir, check=args.check), indent=2))
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        parser.exit(1, f"error: {error}\n")


if __name__ == "__main__":
    main()
