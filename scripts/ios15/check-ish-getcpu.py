#!/usr/bin/env python3
"""Hermetic overlay and compiled getcpu ABI tests; not an iOS runtime test."""
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import shlex
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
SPEC = importlib.util.spec_from_file_location("ish_getcpu", ROOT / "deps/ish-patches/apply-getcpu.py")
OVERLAY = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(OVERLAY)


class OverlayTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="minis-getcpu-test-")
        self.root = Path(self.temp.name)
        self.files = {"kernel/resource.c": "before IMPLEMENT after\n", "kernel/resource.h": "PROTOTYPE\n", "kernel/arch/arm64/calls.c": "TABLE\n"}
        self.changes = {}
        for name, text in self.files.items():
            path = self.root / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(text)
            self.changes[name] = (hashlib.sha256(text.encode()).hexdigest(), text, text + "overlay\n")
        (self.root / "unrelated.c").write_text("preserve\n")
        self.git("init", "-q")
        self.git("add", ".")
        self.git("-c", "user.name=Minis fixture", "-c", "user.email=fixture@invalid", "commit", "-qm", "fixture")
        self.pin = self.git("rev-parse", "HEAD").strip()

    def tearDown(self):
        self.temp.cleanup()

    def git(self, *args):
        return subprocess.check_output(["git", "-C", str(self.root), *args], text=True, stderr=subprocess.PIPE)

    def apply(self, **kwargs):
        return OVERLAY.apply(self.root, pin=self.pin, changes=self.changes, **kwargs)

    def snapshot(self):
        return {name: (self.root / name).read_bytes() for name in self.files}

    def test_apply_readback_and_idempotence(self):
        self.assertEqual(self.apply()["changed_files"], 3)
        self.assertEqual(self.apply()["changed_files"], 0)
        self.assertEqual(self.apply(check=True)["changed_files"], 0)

    def test_check_never_applies(self):
        before = self.snapshot()
        with self.assertRaisesRegex(ValueError, "overlay is missing"):
            self.apply(check=True)
        self.assertEqual(before, self.snapshot())

    def test_wrong_pin(self):
        with self.assertRaisesRegex(ValueError, "pin mismatch"):
            OVERLAY.apply(self.root, pin="0" * 40, changes=self.changes)

    def test_wrong_base_digest(self):
        name = next(iter(self.changes))
        _, old, new = self.changes[name]
        self.changes[name] = ("0" * 64, old, new)
        with self.assertRaisesRegex(ValueError, "base source SHA-256 mismatch"):
            self.apply()

    def test_unrelated_modification(self):
        (self.root / "unrelated.c").write_text("changed\n")
        with self.assertRaisesRegex(ValueError, "unrelated tracked"):
            self.apply()

    def test_altered_target_never_partially_writes(self):
        last = self.root / list(self.files)[-1]
        last.write_text("unexpected\n")
        before = self.snapshot()
        with self.assertRaisesRegex(ValueError, "unexpected iSH source bytes"):
            self.apply()
        self.assertEqual(before, self.snapshot())

    def test_staged_change(self):
        self.apply()
        self.git("add", ".")
        with self.assertRaisesRegex(ValueError, "staged iSH"):
            self.apply()

    def test_partial_overlay_recovers(self):
        name = next(iter(self.files))
        (self.root / name).write_text(self.changes[name][2])
        self.assertEqual(self.apply()["changed_files"], 2)
        self.apply(check=True)

    def test_symlink_rejected(self):
        path = self.root / next(iter(self.files))
        path.unlink()
        path.symlink_to(self.root / "unrelated.c")
        with self.assertRaisesRegex(ValueError, "unsafe or missing"):
            self.apply()


C_HARNESS = r'''
#include <assert.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
typedef uint64_t addr_t;
typedef uint32_t dword_t;
typedef int32_t int_t;
#define UNUSED(x) x __attribute__((unused))
#define _EFAULT (-14)
static unsigned char guest[80];
static int writes;
static int user_write(addr_t address, const void *source, size_t count) {
    writes++;
    // Match the pinned helper's while (p < address + count): on wrap it
    // incorrectly performs no copy and returns success. The handler must
    // reject these ranges itself, rather than relying on a safer mock.
    if (address + count < address)
        return 0;
    if (address < 8 || address > sizeof guest || count > sizeof guest - address)
        return 1;
    memcpy(guest + address, source, count);
    return 0;
}
#define user_put(address, value) user_write(address, &(value), sizeof(value))
@@GETCPU@@
static void reset(void) { memset(guest, 0xa5, sizeof guest); writes = 0; }
static void zero32(unsigned at) {
    for (unsigned i = 0; i < sizeof guest; i++)
        assert(guest[i] == ((i >= at && i < at + 4) ? 0 : 0xa5));
}
int main(void) {
    _Static_assert(sizeof(dword_t) == 4, "guest unsigned must be 32-bit");
    _Static_assert(sizeof(addr_t) == 8, "ARM64 guest pointers must be 64-bit");
    reset(); assert(sys_getcpu(0, 0, UINT64_MAX) == 0); assert(writes == 0);
    reset(); assert(sys_getcpu(8, 0, 1) == 0); assert(writes == 1); zero32(8);
    reset(); assert(sys_getcpu(0, 16, 1) == 0); assert(writes == 1); zero32(16);
    reset(); assert(sys_getcpu(8, 16, 0) == 0); assert(writes == 2);
    for (unsigned i = 0; i < sizeof guest; i++)
        assert(guest[i] == (((i >= 8 && i < 12) || (i >= 16 && i < 20)) ? 0 : 0xa5));
    reset(); assert(sys_getcpu(1, 16, 0) == _EFAULT); assert(writes == 2); zero32(16);
    reset(); assert(sys_getcpu(8, UINT64_MAX, 0) == _EFAULT); assert(writes == 1); zero32(8);
    reset(); assert(sys_getcpu(1, UINT64_MAX, 0) == _EFAULT); assert(writes == 1);
    reset(); assert(sys_getcpu(8, 8, UINT64_MAX) == 0); assert(writes == 2); zero32(8);
    reset(); assert(sys_getcpu(9, 0, 0) == 0); zero32(9);
    reset(); assert(sys_getcpu(76, 0, 0) == 0); zero32(76);
    reset(); assert(sys_getcpu(77, 0, 0) == _EFAULT); assert(writes == 1);
    for (unsigned i = 0; i < sizeof guest; i++) assert(guest[i] == 0xa5);
    reset(); assert(sys_getcpu(0, 1, 0) == _EFAULT); assert(writes == 1);
    for (unsigned offset = 0; offset < 4; offset++) {
        addr_t bad = UINT64_MAX - offset;
        reset(); assert(sys_getcpu(bad, 0, 0) == _EFAULT); assert(writes == 0);
        reset(); assert(sys_getcpu(0, bad, 0) == _EFAULT); assert(writes == 0);
        reset(); assert(sys_getcpu(bad, 16, 0) == _EFAULT); assert(writes == 1); zero32(16);
        reset(); assert(sys_getcpu(8, bad, 0) == _EFAULT); assert(writes == 1); zero32(8);
        reset(); assert(sys_getcpu(bad, bad, 0) == _EFAULT); assert(writes == 0);
    }
    reset(); assert(sys_getcpu(UINT64_MAX - 4, 0, 0) == _EFAULT); assert(writes == 1);
    reset(); assert(sys_getcpu(0, UINT64_MAX - 4, 0) == _EFAULT); assert(writes == 1);
    puts("PASS: 34 compiled getcpu ABI/boundary cases (mock guest memory; not iOS runtime)");
    return 0;
}
'''


class CompiledABITests(unittest.TestCase):
    def test_compiled_production_handler(self):
        with tempfile.TemporaryDirectory(prefix="minis-getcpu-c-") as directory:
            directory = Path(directory)
            source, binary = directory / "test.c", directory / "test"
            source.write_text(C_HARNESS.replace("@@GETCPU@@", OVERLAY.GETCPU))
            # Trap on every detected UB, without depending on a separately
            # installed libubsan in Alpine. The sanitizer is never disabled.
            command = shlex.split(os.environ.get("CC", "clang")) + ["-std=c11", "-Wall", "-Wextra", "-Werror", "-O2", "-fsanitize=undefined", "-fsanitize-trap=undefined", str(source), "-o", str(binary)]
            subprocess.run(command, check=True)
            subprocess.run([str(binary)], check=True)

    def test_source_contract(self):
        build = (ROOT / "deps/build_ish.sh").read_text()
        self.assertIn(OVERLAY.PIN, build)
        workflow = (ROOT / ".github/workflows/ios15.yml").read_text()
        self.assertIn("ISH_COMMIT: ${{ github.event_name == 'push' && '" + OVERLAY.PIN + "' || inputs.ish_commit }}", workflow)
        self.assertEqual(json.loads((ROOT / "deps/aot/images.lock.json").read_text())["ish_commit"], OVERLAY.PIN)
        command = 'python3 "$SCRIPT_DIR/ish-patches/apply-procfs.py" "$ISH_DIR" '
        active = [line.strip() for line in build.splitlines() if not line.lstrip().startswith("#")]
        actual = [line for line in active if line.startswith(command)]
        self.assertEqual(actual, [command + stage for stage in ("--stage getcpu", "--stage procfs", "--check")])
        self.assertLess(active.index(actual[-1]), active.index('MESON_BUILDTYPE="release"'))
        self.assertIn("-Djit=true", build)
        self.assertIn("-Djit_emit=false", build)
        self.assertIn("dword_t cpu = 0;", OVERLAY.GETCPU)
        self.assertIn("dword_t node = 0;", OVERLAY.GETCPU)
        self.assertIn("[168] = (syscall_t) sys_getcpu,", OVERLAY.CHANGES["kernel/arch/arm64/calls.c"][2])


if __name__ == "__main__":
    unittest.main(verbosity=2)
