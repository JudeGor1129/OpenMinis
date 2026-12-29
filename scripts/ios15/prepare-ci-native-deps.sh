#!/bin/bash
# CI host tools only. Never install/upgrade Homebrew formulae or replace Apple Clang.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"

fail() { echo "error: $*" >&2; return 1; }

verified_download() {
    local url="$1" bytes="$2" digest="$3" dest="$4" actual
    if [[ ! -f "$dest" ]]; then
        curl --proto '=https' --tlsv1.2 --fail --location --retry 2 \
            --retry-max-time 60 --connect-timeout 20 --max-time 180 \
            --output "$dest.partial" "$url"
        actual="$(wc -c < "$dest.partial" | tr -d '[:space:]')"
        [[ "$actual" == "$bytes" ]] || { fail 'download size mismatch'; return 1; }
        [[ "$(shasum -a 256 "$dest.partial" | awk '{print $1}')" == "$digest" ]] || { fail 'download digest mismatch'; return 1; }
        mv "$dest.partial" "$dest"
    fi
    [[ "$(wc -c < "$dest" | tr -d '[:space:]')" == "$bytes" ]] || { fail 'cached size mismatch'; return 1; }
    [[ "$(shasum -a 256 "$dest" | awk '{print $1}')" == "$digest" ]] || { fail 'cached digest mismatch'; return 1; }
}

safe_alias() {
    local source="$1" target="$2"
    [[ -d "$source" ]] || { fail 'alias source missing'; return 1; }
    if [[ -e "$target" || -L "$target" ]]; then
        [[ -L "$target" && "$target" -ef "$source" ]] || { fail "refusing existing tool path: $target"; return 1; }
    else
        mkdir -p "$(dirname "$target")"
        ln -s "$source" "$target"
    fi
}

require_llvm18() {
    local prefix="$1" tool
    for tool in clang ld.lld llvm-config; do
        [[ -x "$prefix/bin/$tool" ]] || { fail "preinstalled LLVM18 missing $tool"; return 1; }
    done
    [[ "$("$prefix/bin/llvm-config" --version)" == '18.1.8' ]] || { fail 'unexpected preinstalled LLVM version'; return 1; }
    "$prefix/bin/clang" --version | grep -F 'clang version 18.1.8' >/dev/null || { fail 'unexpected Clang version'; return 1; }
    "$prefix/bin/ld.lld" --version | grep -F 'LLD 18.1.8' >/dev/null || { fail 'unexpected LLD version'; return 1; }
}

verify_elf() {
    python3 - "$1" "$2" "$3" <<'PY'
import struct, sys
from pathlib import Path
h=Path(sys.argv[1]).read_bytes()[:64]
elf_class, machine = int(sys.argv[2]), int(sys.argv[3])
assert len(h)>=52 and h[:4]==b'\x7fELF' and h[4]==elf_class and h[5]==1, 'ELF class/endian mismatch'
assert struct.unpack_from('<HH',h,16)==(3,machine), 'ELF shared-object target mismatch'
print('PASS: real ELF shared object class=%d machine=%d' % (elf_class,machine))
PY
}

build_host_archive() {
    local source="$1" build="$2" prefix="$3" cc="$4" sdk="$5"
    mkdir -p "$build"
    local status=0
    (
        cd "$build"
        # fakefsify consumes gzip/tar only. SDK zlib supplies gzip; no Brew deps.
        # This is a HOST library, never linked or copied into the iOS App.
        # The standalone uid_t probe uses $CPP $CPPFLAGS, not CFLAGS. Without
        # the SDK it misses sys/types.h and defines bogus uid_t/gid_t macros.
        CC="$cc" CFLAGS="-O2 -isysroot $sdk" CPPFLAGS="-isysroot $sdk" LDFLAGS="-isysroot $sdk" \
        PKG_CONFIG_PATH="" PKG_CONFIG_LIBDIR="$build/no-pkgconfig" \
        "$source/configure" --prefix="$prefix" --enable-option-checking=fatal \
            --enable-shared --disable-static --disable-bsdtar --disable-bsdcpio \
            --disable-bsdcat --disable-bsdunzip \
            --without-bz2lib --without-libb2 --without-lz4 --without-zstd \
            --without-lzma --without-lzo2 --without-openssl --without-nettle \
            --without-mbedtls --without-xml2 --without-expat --without-bsdxml \
            --without-cng --without-xmllite --without-md --without-iconv || exit $?
        make -j2 || exit $?
        make install || exit $?
    ) || status=$?
    if [[ "$status" != 0 ]]; then
        if [[ -f "$build/config.log" ]]; then
            cp "$build/config.log" "$ROOT/ci-logs/libarchive-config.log"
            echo "Preserved failing Autoconf diagnostics at ci-logs/libarchive-config.log" >&2
            tail -n 80 "$build/config.log" >&2
        fi
        return "$status"
    fi
    [[ -f "$prefix/lib/libarchive.dylib" && -f "$prefix/include/archive.h" ]] || { fail 'host libarchive install incomplete'; return 1; }
}

main() {
    local host_arch brew_root host_lib_arch
    host_arch="$(uname -m)"
    case "$host_arch" in
        x86_64) brew_root=/usr/local; host_lib_arch=x86_64 ;;
        arm64)  brew_root=/opt/homebrew; host_lib_arch=arm64 ;;
        *) fail "unsupported macOS host architecture: $host_arch"; return 1 ;;
    esac
    [[ "${GITHUB_ACTIONS:-}" == true && "$(uname -s)" == Darwin ]] || { fail 'requires the reviewed macOS GitHub runner'; return 1; }
    : "${RUNNER_TEMP:?}" "${GITHUB_PATH:?}" "${GITHUB_ENV:?}"
    [[ -d "$RUNNER_TEMP" && -f "$GITHUB_PATH" && -f "$GITHUB_ENV" ]] || { fail 'missing CI command files'; return 1; }
    local work llvm apple_clang initial_clang sdk tool
    export HOMEBREW_NO_AUTO_UPDATE=1 HOMEBREW_NO_INSTALL_UPGRADE=1
    for tool in brew ninja pkg-config python3 curl shasum make tar xcrun; do
        command -v "$tool" >/dev/null || { fail "preinstalled tool missing: $tool"; return 1; }
    done
    llvm="$(brew --prefix llvm@18)"
    [[ "$llvm" == "$brew_root/opt/llvm@18" ]] || { fail "unexpected LLVM18 prefix for $host_arch: $llvm"; return 1; }
    require_llvm18 "$llvm"
    apple_clang="$(xcrun --sdk macosx --find clang)"
    "$apple_clang" --version | grep -F 'Apple clang version' >/dev/null
    initial_clang="$(command -v clang)"
    clang --version | grep -F 'Apple clang version' >/dev/null
    sdk="$(xcrun --sdk macosx --show-sdk-path)"
    [[ -d "$sdk" && -f "$sdk/usr/include/zlib.h" ]] || { fail 'macOS SDK zlib missing'; return 1; }
    work="$(mktemp -d "$RUNNER_TEMP/minis-ci-native.XXXXXX")"
    mkdir -p "$work/bin" "$work/src" "$ROOT/ci-logs"
    echo "CI native workspace: $work (host=$host_arch)"
    # The immutable iSH Meson file explicitly checks this unversioned path.
    # Do not brew link LLVM: that would shadow Apple Clang for iOS compilation.
    safe_alias "$llvm" "$brew_root/opt/llvm"
    ln -s "$llvm/bin/ld.lld" "$work/bin/ld.lld"

    verified_download \
        https://files.pythonhosted.org/packages/d7/ab/115470e7c6dcce024e43e2e00986864c56e48c59554bb19f4b02ed72814c/meson-1.9.2-py3-none-any.whl \
        1033657 1a284dc1912929098a6462401af58dc49ae3f324e94814a38a8f1020cee07cba \
        "$work/meson-1.9.2-py3-none-any.whl"
    python3 -m venv "$work/venv"
    "$work/venv/bin/python3" -m pip --isolated --disable-pip-version-check install \
        --no-index --no-deps --only-binary=:all: "$work/meson-1.9.2-py3-none-any.whl"
    export PATH="$work/bin:$work/venv/bin:$PATH"
    [[ "$(meson --version)" == 1.9.2 && "$(command -v clang)" == "$initial_clang" ]] || { fail 'Meson version or Apple Clang path changed'; return 1; }
    ninja --version
    pkg-config --version

    # Preserve the original real AArch64 ELF compiler/linker probe.
    "$llvm/bin/clang" --version
    command -v ld.lld
    ld.lld --version
    printf 'int probe(void) { return 0; }\n' | \
        "$llvm/bin/clang" -target aarch64-linux-gnu -fuse-ld=lld \
        -nostdlib -shared -fPIC -ffreestanding -x c - \
        -o "$ROOT/ci-logs/lld-probe.so"
    file "$ROOT/ci-logs/lld-probe.so"
    verify_elf "$ROOT/ci-logs/lld-probe.so" 2 183
    # Native fakefsify config also probes the fixed i386 guest VDSO compiler.
    printf 'int probe(void) { return 0; }\n' | \
        "$llvm/bin/clang" -target i386-linux-gnu -fuse-ld=lld \
        -nostdlib -shared -fPIC -ffreestanding -x c - \
        -o "$ROOT/ci-logs/lld-probe-i386.so"
    verify_elf "$ROOT/ci-logs/lld-probe-i386.so" 1 3

    verified_download https://www.libarchive.org/downloads/libarchive-3.8.11.tar.xz \
        6754236 a3dc0872b1b39da34dc18ef1b944f0f11ffd37425d70ae04be679279f1cf43d2 \
        "$work/libarchive-3.8.11.tar.xz"
    tar -xf "$work/libarchive-3.8.11.tar.xz" -C "$work/src"
    build_host_archive "$work/src/libarchive-3.8.11" "$work/archive-build" \
        "$work/libarchive" "$apple_clang" "$sdk"
    safe_alias "$work/libarchive" "$brew_root/opt/libarchive"
    "$apple_clang" -std=c11 -Wall -Wextra -Werror -UNDEBUG -isysroot "$sdk" \
        -I"$work/libarchive/include" "$ROOT/scripts/ios15/tests/ci_native_archive.c" \
        -L"$work/libarchive/lib" -larchive -o "$work/archive-probe"
    "$work/archive-probe" "$work/probe.tar.gz"
    otool -L "$work/archive-probe"
    xcrun lipo -archs "$work/libarchive/lib/libarchive.dylib"
    [[ "$(xcrun lipo -archs "$work/libarchive/lib/libarchive.dylib")" == "$host_lib_arch" ]] || { fail "host libarchive is not $host_lib_arch"; return 1; }
    # Only after all gates pass, publish paths for later steps in this CI job.
    printf '%s\n' "$work/bin" "$work/venv/bin" >> "$GITHUB_PATH"
    printf 'PKG_CONFIG_PATH=%s\n' "$work/libarchive/lib/pkgconfig" >> "$GITHUB_ENV"
    shasum -a 256 "$llvm/bin/clang" "$llvm/bin/ld.lld" \
        "$work/libarchive/lib/libarchive.dylib" | tee "$ROOT/ci-logs/ci-host-tool-sha256.txt"
    echo "PASS: CI native dependencies ready on $host_arch; no Brew installs/upgrades; Apple Clang unchanged"
}

main "$@"
