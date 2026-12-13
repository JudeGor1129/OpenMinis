# CI host dependencies (Intel macOS)

## Why this path exists

Run #471 (`084694cb`) exhausted the 180-minute job limit while Homebrew built
LLVM 23 and its transitive dependencies from source. The runner warning confirms
that this Intel configuration no longer receives current Homebrew bottles.

`prepare-ci-native-deps.sh` is restricted to GitHub Actions / Darwin / x86_64.
It never runs `brew install`, `upgrade`, `update` or `link`, and never modifies an
existing tool path. A missing/incompatible preinstalled tool fails explicitly;
there is no source-LLVM or weaker-validation fallback.

## Inputs and provenance

- Runner image `macos-15/20261207.0896`, image version `20261207.0896.2`,
  actions/runner-images commit `db02e46481895f6c34604448a2792b826e363536`.
  Its README lists LLVM18 **18.1.8**, Ninja **1.13.2**, pkgconf **3.0.6**.
  The runner build unlinks llvm@18 deliberately. The Homebrew formula at
  `747163e296832fc38040a3027293f2877f894ecd` includes `lld`.
- Meson **1.9.2**, pure-Python wheel, **1,033,657 bytes**.
  SHA-256 `1a284dc1912929098a6462401af58dc49ae3f324e94814a38a8f1020cee07cba`.
  Source: PyPI version JSON and files.pythonhosted.org immutable wheel URL.
  Installed offline from the verified wheel in a job-local venv, no extras/deps.
- libarchive **3.8.11**, release `.tar.xz`, **6,754,236 bytes**.
  SHA-256 `a3dc0872b1b39da34dc18ef1b944f0f11ffd37425d70ae04be679279f1cf43d2`.
  Source: libarchive.org release, cross-checked with GitHub libarchive/libarchive
  release v3.8.11 asset digest and Homebrew formula API source checksum.
  This is an explicit new HOST library dependency, not a replacement for the
  iSH git submodule or any library bundled into the iOS application.

Both downloaded archives are size/hash-checked before use. curl has bounded
connection/request time and retry count. The preparation step has a 20-minute
cap; the App job remains capped at 180 minutes.

## Compiler / ABI separation

- `llvm@18/bin/clang` plus its `ld.lld` builds **Linux ELF** VDSO inputs. A guarded
  `/usr/local/opt/llvm` symlink satisfies the immutable iSH Meson absolute path.
  Existing unrelated directories, symlinks and dangling links are rejected.
- The PATH shim contains only `ld.lld`, never a replacement `clang`, `ar`, `ld`
  or `strip`. Naked `clang` remains Apple Clang; iOS SDK selection stays unchanged.
- The small libarchive build uses **Apple Clang + macosx SDK** and SDK zlib.
  gzip/tar are exercised by a live C round-trip (including metadata/symlink).
  Unneeded command-line tools and optional compression/crypto libraries are
  disabled; no CMake/Python/LLVM source dependency tree is created.
- Native libarchive has a guarded compatibility prefix and pkg-config path for
  fakefsify. The existing iOS cross file keeps `pkg-config = 'false'`; host library
  search flags are NOT exported into the iOS compile environment.
- Real AArch64 ELF64 and i386 ELF32 probes check class, endianness, type and machine.
  i386 is needed during the native fakefsify Meson configuration.
- The C probe keeps `-Werror`, active assertions and explicit `-UNDEBUG`.

## Validation boundary

`check-ci-native-deps.py` runs real helper functions with temporary files and
fake tool identities/network, including deliberate failures. It does NOT claim
that the runner/SDK or libarchive compiled. Actual macOS probes run in the full
CI preparation step. Compilation, IPA packaging and iPhone runtime remain
separate acceptance stages. No JIT production changes or device actions occur.

The original embedded iOS kit lock, preparation script and verifiers remain
unchanged. Artifact 15135440340 expired, but the user recovered its exact original
ZIP (172,029,696 bytes; SHA-256
`f1ec8d55535601bd6b71fa563b5c46743cb7efddd7bf0310d179eed48e660dc6`).
It was neither rebuilt nor repackaged. The separately approved public dependency
release is `embedded-toolchain-run101-recovery-20261213` (release 480031650,
asset 872804495), tagged at the original source commit `341aa741761a6520adc02a1ec47dd6fb5a272a31`.

`toolchain-build/embedded-toolchain-recovery.json` binds this transport to the
existing immutable lock. The credential-free downloader checks exact release,
asset and lightweight-tag identity, size, SHA-256 and allowed HTTPS redirects.
The workflow passes the verified ZIP through the original supported
`OM_EMBEDDED_TOOLCHAIN_ARCHIVE` input. All original ZIP/manifest/library/header,
LLD definition and Xcode architecture checks still execute; there is no fallback
to a different kit, no expired metadata represented as current, and no
`OM_TOOLCHAIN_VERIFIED` runtime claim. The source gate includes offline downloader
negative tests, in addition to all inherited checks.
