# iSH runtime/procfs overlay — 8a61cd5

## Source and ABI boundary

- Required upstream: `8a61cd5d3a6e226d6a56cfd556123b8658225f69` (`OpenMinis/ish-arm64`).
- `JIT_CODE_VERSION` remains upstream **10**. Old version-8 images / ABI `1f3bb5a0` are not compatible and must not be relabelled.
- This overlay does not change `struct cpu_state`, TLB, `jit_block`, gadgets, emitter encoding or the ABI hash algorithm. New procfs task fields append **after** upstream `netfs_call`; upstream `exit_started` and all existing offsets remain intact.
- AOJIT recording, image lock and workflow pin integration are separate release gates. Old-image lock failures must remain visible until genuine new images are recorded and verified.

## Runtime JIT

The emitter is compile-time opt-in. Normal builds retain `jit=true` and `jit_emit=false`; launch request and permission default to zero. The existing App-side read-only OS permission gate and the C configure/freeze gate must both permit mapping. Missing request, denied permission, build-disabled and environment-disabled cases never call the executable-region mapper. AOJIT/gadget fallback, launch-only configuration, side-effect-free status and generation/reserved-byte counters are retained.

The v10 initializer keeps upstream PIC helper-stub creation. The bounded CAS allocator prevents arithmetic wrap and capacity-counter overflow, and preserves upstream `region_full` reporting. Four exact JIT rewrites only: support include, allocator, pre-map gate, status publication. A reverse-reconstruction test proves the rest of `jit.c` is byte-for-byte upstream.

## Native support reconciliation and privacy

Upstream already has one `sys_getcpu` and syscall 168. The overlay hardens that existing body: optional independent 32-bit CPU/node writes, stable virtual CPU/node zero, ignored obsolete cache pointer, wrap rejection and `-EFAULT`. The declaration and syscall table are locked **identity** recipes: verified, never inserted or duplicated.

Upstream procfs task-exit protections and `/proc/fs/netfs` support are retained. Its PID status/environment identity additions are still needed:

- `/proc/self` resolves TGID, and dynamic procfs paths bypass shared normalization cache including aliases, relative paths, symlinks and bind mounts.
- Nonzero monotonic `USER_HZ=100` birth values distinguish reused PIDs; open entries bind to a generation; clone publication checks that same generation.
- `status` reports target credentials/thread count. `environ` revalidates generation, dumpability, credentials and memory on every read, returns only a successful guest exec's bounded initial environment, and rejects native-offload inherited environments.
- Set-id exec/credential changes revoke dumpability; failed/no-op setters preserve admission semantics. No consumer ownership checks are weakened.

## Provenance and application

All 19 upstream target files have exact whole-file SHA-256 locks. Two support files must match exact shipped bytes. Only original or exactly derived bytes are accepted. Wrong HEAD, staged changes, unrelated tracked changes, ambiguous anchors, target/ancestor symlinks, changed source/support bytes and missing assets in `--check` fail closed. Every target is validated before any write; atomic per-file replacement and read-back permit interrupted-application recovery.

Production CLI requires a real Git checkout at the exact pin, not a fabricated archive HEAD. `--preflight` and `--check` never write. Build flow runs composed preflight, getcpu/procfs stages when needed, composed apply and composed check before Meson. Standalone wrappers intentionally reject another overlay's unrelated tracked changes.

```sh
python3 deps/ish-patches/apply-runtime-jit.py /path/to/exact/ish --preflight
python3 deps/ish-patches/apply-runtime-jit.py /path/to/exact/ish
python3 deps/ish-patches/apply-runtime-jit.py /path/to/exact/ish --check
python3 scripts/ios15/check-runtime-jit-core.py --ish-source /path/to/exact/ish
python3 scripts/ios15/check-runtime-jit-build.py
python3 scripts/ios15/check-runtime-jit-app.py --ish-source /path/to/exact/ish
python3 scripts/ios15/check-ish-getcpu.py
python3 scripts/ios15/check-ish-procfs.py --ish-source /path/to/exact/ish
```

`deps/build_ish.sh` pins this source and isolates Meson directories by pin, overlay revision (`runtime-procfs-v3-recycle-code10`), SDK and emitter mode. Published library identities contain the pin/revision/code version. A changed or absent source marker quarantines both SDKs' iSH archives, without deleting unrelated libraries, even when emitter mode is unchanged.

## Validation scope

Tests execute real Python patchers and real Bash functions (compiler/build commands mocked), compile C gate/allocator/permission fixtures with GCC/Clang, and compile actual patched procfs translation units on the host. Exact upstream tests cover 21 drift targets and unchanged task/mm/generated CPU offsets. App preservation permits only explicitly hashed reviewed overlay changes; all other inherited test/privilege comparisons remain active.

These checks are not an iOS app build, real executable mapping, runtime-JIT execution, live procfs acceptance, REA/Ghidra end-to-end validation or successful AOJIT rerecording. After authorized installation of a new build, `check-ish-procfs.py --runtime` can probe the actual new guest; an already-running old App cannot acquire kernel changes through rootfs file copies.
