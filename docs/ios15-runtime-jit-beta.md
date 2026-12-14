# iOS 15 runtime-JIT beta build

This branch carries a guarded, opt-in runtime-JIT experiment for its iOS 15 TrollStore validation IPA. It is not a complete reproduction of the public 1.17 beta release package matrix.

## Provenance boundary

The public iOS beta release is [`ios-v1.17-beta-build16`](https://github.com/OpenMinis/OpenMinis/releases/tag/ios-v1.17-beta-build16). Its release notes describe JIT-enabled IPAs, but the tag resolves to `91901db77349579890c2449d607a19e93caf5274`, the same source commit as the public `1.16` tag. That source tree advertises `MARKETING_VERSION = 1.16` and builds iSH with AOJIT (`-Djit=true -Djit_emit=false`). Therefore this branch does not claim to have copied an upstream 1.17 runtime-JIT implementation from that tag.

The runtime emitter and host/UI gates already present in this fork come from local commit `5e4a4a04c5d43ffbddb9482ac85b907c7d72dee9` (“Add opt-in runtime JIT experiment with fail-closed startup gates”), based on a hash-locked overlay for iSH commit `0fd17a135e78b7a0cf08a4f5831217bbb76ed22f`. Do not apply that overlay to another iSH revision without updating and revalidating its source hashes.

## Safety and behavior

- Emitter support is a build-time opt-in; normal builds keep `jit_emit=false`. The workflow dispatch input `experimental_runtime_jit` defaults to `false`.
- The in-app request defaults off and takes effect only on the next app launch. It does not restart the app or an active Shell task.
- Before executable mapping, the app performs a read-only `CS_DEBUGGED` preflight. It does not grant signing/debug privileges, infer permission from TrollStore or UID, or ship StikDebug launch integration.
- Permission denial, unsupported build or initialization failure keeps AOJIT/interpreter fallback. A “ready” state and generated-code counters are not proof that generated machine code executed.
- Host fixtures mock native mapping and execution. They cannot establish that a specific device/signing route can obtain JIT permission or execute the generated code.

## Build

The repository workflow `.github/workflows/ios15.yml` is the supported iOS 15 build path. Dispatch it on the feature branch with:

- `full_build = true`
- `experimental_runtime_jit = true`
- `aojit_off = false`
- `ish_commit = 0fd17a135e78b7a0cf08a4f5831217bbb76ed22f`

The package step names this output `Minis-iOS15-TrollStore-runtime-jit-test.ipa` and records the selected build mode in `build/ios15/artifacts/INSTALL-NOTES.txt`; a non-JIT build keeps the old artifact name. The artifact uses ad-hoc signatures and is a test package, not an installation or JIT-runtime verification. Do not distribute it as an official release or claim that TrollStore/another launcher automatically granted JIT permission.

## Checks

Run the host-side source/build gates before dispatch:

```sh
python3 scripts/ios15/check-runtime-jit-core.py
python3 scripts/ios15/check-runtime-jit-build.py
python3 scripts/ios15/check-runtime-jit-app.py
```

The pinned-overlay check requires the exact iSH source checkout and must be reported separately. A successful CI compile/package is not device validation. Only an explicitly authorized, separately observed test on a matching install can establish runtime behavior.
