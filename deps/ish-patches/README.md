# iSH ARM64 getcpu overlay (Minis #418 baseline)

This overlay preserves iSH commit `0fd17a135e78b7a0cf08a4f5831217bbb76ed22f`, the existing AOJIT ABI/images, app UI, rootfs, JDK and all other syscall implementations. It updates only `kernel/resource.c`, `kernel/resource.h` and ARM64 syscall table entry 168 during dependency compilation.

## Contract

- Reports stable **virtual CPU 0 / NUMA node 0**. This is an emulated execution location, not the current Darwin hardware CPU. Existing processor count and affinity behavior is unchanged; no new affinity or NUMA capabilities are claimed.
- CPU and node outputs are independently optional, each writing exactly one guest 32-bit unsigned integer. Both writes are attempted; any failed output returns guest `-EFAULT`.
- NULL outputs succeed. The obsolete cache argument is ignored, even when invalid.
- Each output rejects address-range wrap before calling the pinned `user_write` helper. The existing helper's wrapping end-address addition otherwise permits a false success near `UINT64_MAX`.
- No `LD_PRELOAD`, JVM binary patch, fake version check, environment override, new iOS privilege or rootfs reset is used.

## Fail-closed provenance

`apply-getcpu.py` requires the exact Git HEAD and the original whole-file SHA-256 of all three source files. It accepts only original bytes or the exact derived overlay bytes, rejects other tracked or staged changes, validates all targets before writing, writes atomically per file, and reads every result back. Partial application is recoverable; repeated builds verify rather than duplicate the insertion. `--check` never modifies files.

The build script invokes application and verification before Meson. The workflow push source pin, build-script pin, overlay pin and AOJIT image lock must agree. A different manual-dispatch pin is intentionally rejected, not silently accepted.

## Tests and remaining acceptance

Run `python3 scripts/ios15/check-ish-getcpu.py` from the repository. Tests compile the production handler with Clang `-Wall -Wextra -Werror` and UBSan trap instrumentation, including 34 ABI/boundary cases and the real helper's wrap behavior; they also exercise provenance rejection and recovery in temporary Git fixtures. UBSan is not disabled when a shared runtime is missing.

Local Linux AArch64 compilation of the real patched `resource.c` and ARM64 syscall table is useful but is **not** an iOS app build or a running iSH-kernel test. Before claiming Ghidra works, build the full iOS15 app, install it only with user authorization, then verify real syscall 168 (including error paths), libc `sched_getcpu()`, JDK25 `java -version` / `javac`, and a real Ghidra headless import/analysis. Check both AOJIT-on and gadget-only paths, and retain the #418 UI regression checks. A running old Minis process cannot gain this host-kernel change from copying files into its rootfs.

Primary source references: the exact pinned iSH repository and Linux v6.12 `kernel/sys.c` `getcpu` implementation (optional unsigned outputs, independent writes, ignored third argument). CPU identity policy is specific to iSH's emulated host environment.

## Pinned procfs identity overlay

The dependency build now uses `apply-procfs.py --stage getcpu`, `--stage procfs`, then `--check`, against the same pinned repository and AOJIT image lock. The combined wrapper derives the unchanged getcpu bytes and validates *all* target bases and working-tree bytes before applying a stage. The standalone getcpu wrapper retains its original dirty-tree policy. Neither wrapper installs an app, modifies a live rootfs, or fabricates process identity for a consumer.

- `/proc/self` follows the calling task's TGID. Paths that traverse procfs bypass the shared path cache, including aliases, relative/symlink traversals and bind mounts; normal paths still cache.
- `/proc/PID/stat` uses a nonzero monotonic `USER_HZ=100` birth value, unchanged by exec and distinguished across reuse of that PID. Open entries keep their original PID generation. Successful clone publication is verified under the PID lock before returning to the parent; it cannot mark a replacement process ready.
- `status` shows the target's credentials and thread count. `environ` reads the successful guest exec's real initial environment; each read rechecks target generation, dumpability, credentials and memory. Native offloads do not expose an inherited guest environment as their own. No application check is weakened.

From a separate, clean checkout of the exact iSH pin, apply the three dependency-build stages in order, then run from Minis:

```sh
python3 scripts/ios15/check-ish-getcpu.py
python3 scripts/ios15/check-ish-procfs.py --ish-source /path/to/applied/ish
```

The host suite needs Clang and SQLite development headers; add `--source-include /path/to/sqlite/include` if SQLite headers aren't on the default include path. It compiles pinned ARM64-guest translation units on the host, compares AOJIT offsets, compiles the actual procfs handlers with bounded fixture data and tests the original path-cache counterexample. This is not an iOS build or live kernel test.

Only after installing and launching a build that includes the patched iSH, with the device owner's authorization, run `python3 scripts/ios15/check-ish-procfs.py --runtime` **inside that guest** with Clang and genuine procps available. This verifies the isolated synthetic child and repeated real `ps` scans without printing environment bytes. Then check REA's original process ownership/run-token checks and Ghidra `doctor` end to end. A JVM or headless smoke alone is not REA connectivity; a prior running app cannot gain the kernel fix through an Alpine update.
