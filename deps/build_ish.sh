#!/bin/bash
set -e

# ============================================================================
# iSH-ARM64 Build Script for iOS Static Library
# ============================================================================
# This script builds libish, libish_emu, and libfakefs as static libraries
# for iOS (arm64) integration, using the ish-arm64 fork which emulates an
# ARM64 Linux guest on iOS.
#
# Repository: https://github.com/OpenMinis/ish-arm64 (branch: feature-arm64)
#
# Prerequisites:
#   - Xcode with iOS SDK
#   - Python 3 with meson (pip3 install meson)
#   - Ninja (brew install ninja)
#   - LLVM/Clang (brew install llvm) - required for VDSO compilation
#   - libarchive (brew install libarchive)
#
# Usage:
#   ./build_ish.sh [clean|debug|release] [--simulator|--all]
#
#   (no flag)     iOS device, arm64            -> deps/libs/
#   --simulator   iOS Simulator, arm64 only    -> deps/libs/iphonesimulator/
#   --all         both of the above
#
# The Xcode target picks the right directory per SDK through ISH_LIBS_DIR
# (deps/libs for iphoneos, deps/libs/iphonesimulator for iphonesimulator), so
# a Simulator build links the simulator copies without any manual switch.
# There is no x86_64 simulator slice: Intel simulators are excluded in Xcode.
#
# Output:
#   deps/libs/      - Static libraries (.a files), device
#   deps/libs/iphonesimulator/ - the same libraries for the Simulator
#   deps/include/   - Header files
#   deps/resources/ - VDSO and other resources
# ============================================================================

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ISH_DIR="$SCRIPT_DIR/ish"
OUTPUT_LIBS="$SCRIPT_DIR/libs"
OUTPUT_INCLUDE="$SCRIPT_DIR/include"
OUTPUT_RESOURCES="$SCRIPT_DIR/resources"

# Build configuration
BUILD_TYPE="release"
# Platforms to build, in order: iphoneos (device) and/or iphonesimulator.
PLATFORMS="iphoneos"
for arg in "$@"; do
    case "$arg" in
        clean|debug|release) BUILD_TYPE="$arg" ;;
        --simulator) PLATFORMS="iphonesimulator" ;;
        --all) PLATFORMS="iphoneos iphonesimulator" ;;
        *) echo "Unknown argument: $arg (expected clean|debug|release, --simulator, --all)" >&2; exit 1 ;;
    esac
done
ARCHS="arm64"
IOS_DEPLOYMENT_TARGET="${IOS_DEPLOYMENT_TARGET:-15.0}"
ISH_PIN="8a61cd5d3a6e226d6a56cfd556123b8658225f69"
# Overlay changes must invalidate Meson and published library identities too.
ISH_OVERLAY_REV="runtime-procfs-v3-recycle-code10"
ISH_CACHE_SUFFIX="-${ISH_PIN:0:12}-$ISH_OVERLAY_REV"
ISH_BUILD_JOBS="${ISH_BUILD_JOBS:-2}"
[[ "$ISH_BUILD_JOBS" =~ ^[1-9][0-9]*$ ]] || { echo 'Invalid ISH_BUILD_JOBS' >&2; exit 1; }
# Unset means production AOJIT; even an explicitly empty value is invalid.
MINIS_EXPERIMENTAL_RUNTIME_JIT="${MINIS_EXPERIMENTAL_RUNTIME_JIT-0}"
case "$MINIS_EXPERIMENTAL_RUNTIME_JIT" in
    0|1) ;;
    *) echo 'Invalid MINIS_EXPERIMENTAL_RUNTIME_JIT (expected 0 or 1)' >&2; exit 1 ;;
esac
RUNTIME_JIT_SUFFIX=""
if [ "$MINIS_EXPERIMENTAL_RUNTIME_JIT" == "1" ]; then
    RUNTIME_JIT_SUFFIX="-runtime-jit"
fi

# Colors for output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m' # No Color

log_info() {
    echo -e "${BLUE}ℹ️  $1${NC}"
}

log_success() {
    echo -e "${GREEN}✅ $1${NC}"
}

log_warning() {
    echo -e "${YELLOW}⚠️  $1${NC}"
}

log_error() {
    echo -e "${RED}❌ $1${NC}"
    exit 1
}

# ============================================================================
# Check Prerequisites
# ============================================================================
check_prerequisites() {
    log_info "Checking prerequisites..."

    # Check for Python 3
    if ! command -v python3 &> /dev/null; then
        log_error "Python 3 is required. Install with: brew install python3"
    fi

    # Check for meson
    if ! command -v meson &> /dev/null; then
        log_error "Meson is required. Install with: pip3 install meson"
    fi

    # Check for ninja
    if ! command -v ninja &> /dev/null; then
        log_error "Ninja is required. Install with: brew install ninja"
    fi

    # Check for Xcode
    if ! xcode-select -p &> /dev/null; then
        log_error "Xcode command line tools are required. Install with: xcode-select --install"
    fi

    # Check for LLVM (needed for VDSO)
    LLVM_CLANG=""
    for clang_path in "/opt/homebrew/opt/llvm/bin/clang" "/usr/local/opt/llvm/bin/clang" "/opt/local/bin/clang"; do
        if [ -x "$clang_path" ]; then
            LLVM_CLANG="$clang_path"
            break
        fi
    done

    if [ -z "$LLVM_CLANG" ]; then
        log_warning "LLVM Clang not found. VDSO may not build correctly."
        log_warning "Install with: brew install llvm"
    else
        log_info "Found LLVM Clang: $LLVM_CLANG"
    fi

    log_success "Prerequisites check passed"
}

# ============================================================================
# Initialize Submodules
# ============================================================================
init_submodules() {
    log_info "Initializing iSH submodules..."

    cd "$ISH_DIR"

    if [ ! -d "deps/libapps/.git" ] && [ ! -f "deps/libapps/.git" ]; then
        git submodule update --init --recursive
        log_success "Submodules initialized"
    else
        log_info "Submodules already initialized"
    fi

    cd "$SCRIPT_DIR"
}

# ============================================================================
# Clean Build
# ============================================================================
clean_build() {
    log_info "Cleaning build artifacts..."

    # Only the legacy and current exact-pin build directories, both SDKs/modes.
    # Do not glob other source revisions or remove quarantined user artifacts.
    local stem mode
    for stem in build-ios build-ios-sim; do
        for mode in "" "-runtime-jit"; do
            rm -rf "$ISH_DIR/$stem$mode"
            rm -rf "$ISH_DIR/$stem$ISH_CACHE_SUFFIX$mode"
        done
    done
    rm -rf "$OUTPUT_LIBS"
    rm -rf "$OUTPUT_INCLUDE"
    rm -rf "$OUTPUT_RESOURCES"

    log_success "Clean completed"
}

# ============================================================================
# Select Platform / Output Mode
# ============================================================================
# Meson caches are isolated by source/overlay, SDK AND emitter mode. Common
# Xcode outputs are republished; quarantine both SDK slices on source or mode
# changes so a device-only rebuild cannot leave an old simulator ABI visible.
prepare_output_mode() {
    local previous_mode=0 previous_source="" saved slice name
    local source_id="$ISH_PIN/$ISH_OVERLAY_REV/code-version=10"
    if [ -f "$OUTPUT_LIBS/.minis-ish-source-id" ]; then
        previous_source="$(cat "$OUTPUT_LIBS/.minis-ish-source-id")"
    fi
    if [ -f "$OUTPUT_LIBS/.minis-runtime-jit-mode" ]; then
        previous_mode="$(cat "$OUTPUT_LIBS/.minis-runtime-jit-mode")"
        case "$previous_mode" in
            0|1) ;;
            *) log_error "Invalid iSH output mode marker; refusing stale libraries" ;;
        esac
    fi
    if [ -d "$OUTPUT_LIBS" ] && { [ "$previous_mode" != "$MINIS_EXPERIMENTAL_RUNTIME_JIT" ] || [ "$previous_source" != "$source_id" ]; }; then
        saved="$(mktemp -d "$SCRIPT_DIR/.ish-libs-mode-${previous_mode}.XXXXXX")"
        # deps/libs may also contain unrelated native libraries: preserve them
        # in place. Quarantine only the four iSH archives and their identities.
        for slice in "" "/iphonesimulator"; do
            mkdir -p "$saved/libs$slice"
            for name in libish.a libish_emu.a libfakefs.a libish_aot.a .minis-build-id; do
                if [ -e "$OUTPUT_LIBS$slice/$name" ]; then
                    mv "$OUTPUT_LIBS$slice/$name" "$saved/libs$slice/$name"
                fi
            done
        done
        log_info "Previous iSH outputs preserved at $saved/libs"
    fi
    mkdir -p "$OUTPUT_LIBS"
    printf '%s\n' "$MINIS_EXPERIMENTAL_RUNTIME_JIT" > "$OUTPUT_LIBS/.minis-runtime-jit-mode"
    printf '%s\n' "$source_id" > "$OUTPUT_LIBS/.minis-ish-source-id"
}

select_platform() {
    PLATFORM="$1"
    case "$PLATFORM" in
        iphoneos)
            BUILD_DIR="$ISH_DIR/build-ios$ISH_CACHE_SUFFIX$RUNTIME_JIT_SUFFIX"
            PLATFORM_LIBS="$OUTPUT_LIBS"
            MIN_VERSION_FLAG="-miphoneos-version-min=$IOS_DEPLOYMENT_TARGET"
            ;;
        iphonesimulator)
            BUILD_DIR="$ISH_DIR/build-ios-sim$ISH_CACHE_SUFFIX$RUNTIME_JIT_SUFFIX"
            PLATFORM_LIBS="$OUTPUT_LIBS/iphonesimulator"
            MIN_VERSION_FLAG="-mios-simulator-version-min=$IOS_DEPLOYMENT_TARGET"
            ;;
        *) log_error "Unknown platform: $PLATFORM" ;;
    esac
    ISH_BUILD_ID="$ISH_PIN/$ISH_OVERLAY_REV/code-version=10/$PLATFORM/$ARCHS/$IOS_DEPLOYMENT_TARGET/$BUILD_TYPE/runtime-jit=$MINIS_EXPERIMENTAL_RUNTIME_JIT"
    CROSS_FILE="$BUILD_DIR/ios-cross.txt"
}

# ============================================================================
# Setup Cross Compilation
# ============================================================================
setup_cross_compile() {
    log_info "Setting up cross-compilation for $PLATFORM..."

    mkdir -p "$BUILD_DIR"

    # Get the SDK path for this platform
    IOS_SDK=$(xcrun --sdk "$PLATFORM" --show-sdk-path)

    # Create cross-compilation file for meson
    cat > "$CROSS_FILE" << EOF
[binaries]
c = ['clang', '-arch', 'arm64', '-isysroot', '$IOS_SDK', '$MIN_VERSION_FLAG']
ar = 'ar'
strip = 'strip'
pkg-config = 'false'

[host_machine]
system = 'darwin'
cpu_family = 'aarch64'
cpu = 'aarch64'
endian = 'little'

[built-in options]
c_args = []
c_link_args = ['-L$IOS_SDK/usr/lib']

[properties]
needs_exe_wrapper = true
sys_root = '$IOS_SDK'
library_dirs = ['$IOS_SDK/usr/lib']
EOF

    log_success "Cross-compilation file created"
}

# ============================================================================
# Build iSH Libraries
# ============================================================================
build_ish() {
    log_info "Building iSH libraries for $PLATFORM ($BUILD_TYPE)..."

    cd "$ISH_DIR"
    actual_pin="$(git rev-parse HEAD)"
    [[ "$actual_pin" == "$ISH_PIN" ]] || log_error "iSH source mismatch: expected $ISH_PIN, found $actual_pin"
    # Validate ALL old/new target bytes before any stage writes.
    python3 "$SCRIPT_DIR/ish-patches/apply-runtime-jit.py" "$ISH_DIR" --preflight
    if ! grep -Fq '#include "minis_runtime_jit.inc"' "$ISH_DIR/asbestos/guest-arm64/jit.c"; then
        # Native getcpu is hardened in place; native procfs exit/netfs support is retained.
        # First application preserves the staged getcpu/procfs contract.
        # Re-entry with jit.c already patched is validated by the composer below.
        python3 "$SCRIPT_DIR/ish-patches/apply-procfs.py" "$ISH_DIR" --stage getcpu
        python3 "$SCRIPT_DIR/ish-patches/apply-procfs.py" "$ISH_DIR" --stage procfs
        python3 "$SCRIPT_DIR/ish-patches/apply-procfs.py" "$ISH_DIR" --check
    fi
    python3 "$SCRIPT_DIR/ish-patches/apply-runtime-jit.py" "$ISH_DIR"
    python3 "$SCRIPT_DIR/ish-patches/apply-runtime-jit.py" "$ISH_DIR" --check

    # Configure meson build
    MESON_BUILDTYPE="release"
    # meson's `release` buildtype only implies -O3; it does NOT define NDEBUG
    # (that is a separate `b_ndebug` option). Without it every assert() in the
    # kernel stays live in a shipping build, so a failed assertion calls
    # abort() on a user's device instead of being a development-only check.
    # That is how the mem_ptr() CoW assert reached TestFlight as a SIGABRT in
    # sys_execve/args_copy. Keep asserts in debug builds, compile them out of
    # release ones.
    MESON_NDEBUG="true"
    if [ "$BUILD_TYPE" == "debug" ]; then
        MESON_BUILDTYPE="debug"
        MESON_NDEBUG="false"
    fi

    # Check if already configured
    if [ ! -f "$BUILD_DIR/build.ninja" ]; then
        log_info "Configuring meson build..."

        if [ "$MINIS_EXPERIMENTAL_RUNTIME_JIT" == "1" ]; then
            # Compile capability only; the runtime still needs request AND permission.
            meson setup "$BUILD_DIR" \
                --cross-file "$CROSS_FILE" \
                --buildtype="$MESON_BUILDTYPE" \
                -Db_ndebug="$MESON_NDEBUG" \
                -Dlog="" \
                -Dlog_handler=nslog \
                -Dkernel=ish \
                -Dengine=asbestos \
                -Dguest_arch=arm64 \
                -Djit=true \
                -Djit_emit=true
        else
            # [T-ios-aojit] Keep the production AOJIT/gadget path non-emitting.
            meson setup "$BUILD_DIR" \
                --cross-file "$CROSS_FILE" \
                --buildtype="$MESON_BUILDTYPE" \
                -Db_ndebug="$MESON_NDEBUG" \
                -Dlog="" \
                -Dlog_handler=nslog \
                -Dkernel=ish \
                -Dengine=asbestos \
                -Dguest_arch=arm64 \
                -Djit=true \
                -Djit_emit=false
        fi
    else
        # Reassert the emitter mode even when reusing a configured directory.
        log_info "Meson already configured, reconfiguring..."
        if [ "$MINIS_EXPERIMENTAL_RUNTIME_JIT" == "1" ]; then
            meson configure "$BUILD_DIR" \
                --buildtype="$MESON_BUILDTYPE" \
                -Db_ndebug="$MESON_NDEBUG" \
                -Djit=true \
                -Djit_emit=true
        else
            meson configure "$BUILD_DIR" \
                --buildtype="$MESON_BUILDTYPE" \
                -Db_ndebug="$MESON_NDEBUG" \
                -Djit=true \
                -Djit_emit=false
        fi
    fi
    printf '%s\n' "$ISH_BUILD_ID" > "$BUILD_DIR/.minis-build-id"

    # Build libraries
    log_info "Building with ninja..."
    ninja -C "$BUILD_DIR" libish.a libish_emu.a libfakefs.a

    # Also build VDSO (arm64 guest VDSO is at vdso/arm64/libvdso.so.elf)
    log_info "Building VDSO..."
    ninja -C "$BUILD_DIR" vdso/arm64/libvdso.so.elf || log_warning "VDSO build failed (may need LLVM)"

    cd "$SCRIPT_DIR"
    log_success "iSH libraries built successfully"
}

# ============================================================================
# Copy Output Files
# ============================================================================
# Libraries are per platform; everything else (headers, VDSO, RootfsPatch) is
# the same for device and Simulator and is copied once, by copy_outputs.
copy_libs() {
    log_info "Copying $PLATFORM libraries to $PLATFORM_LIBS..."
    mkdir -p "$PLATFORM_LIBS"
    # Required even on Simulator re-entry when the umbrella already exists.
    mkdir -p "$OUTPUT_INCLUDE/ish/asbestos/guest-arm64"
    cp "$ISH_DIR/asbestos/guest-arm64/minis_runtime_jit.h" \
        "$OUTPUT_INCLUDE/ish/asbestos/guest-arm64/"
    cp "$BUILD_DIR/libish.a" "$PLATFORM_LIBS/"
    cp "$BUILD_DIR/libish_emu.a" "$PLATFORM_LIBS/"
    cp "$BUILD_DIR/libfakefs.a" "$PLATFORM_LIBS/"
    cp "$BUILD_DIR/.minis-build-id" "$PLATFORM_LIBS/.minis-build-id"
}

copy_outputs() {
    log_info "Copying output files..."

    # Create output directories
    mkdir -p "$OUTPUT_INCLUDE/ish"
    mkdir -p "$OUTPUT_INCLUDE/ish/emu"
    mkdir -p "$OUTPUT_INCLUDE/ish/kernel"
    mkdir -p "$OUTPUT_INCLUDE/ish/fs"
    mkdir -p "$OUTPUT_INCLUDE/ish/fs/proc"
    mkdir -p "$OUTPUT_INCLUDE/ish/util"
    mkdir -p "$OUTPUT_INCLUDE/ish/platform"
    mkdir -p "$OUTPUT_INCLUDE/ish/asbestos"
    mkdir -p "$OUTPUT_RESOURCES"

    # Copy VDSO if built (arm64 guest VDSO path)
    if [ -f "$BUILD_DIR/vdso/arm64/libvdso.so.elf" ]; then
        cp "$BUILD_DIR/vdso/arm64/libvdso.so.elf" "$OUTPUT_RESOURCES/"
        log_success "VDSO copied"
    elif [ -f "$BUILD_DIR/vdso/libvdso.so.elf" ]; then
        cp "$BUILD_DIR/vdso/libvdso.so.elf" "$OUTPUT_RESOURCES/"
        log_success "VDSO copied"
    fi

    # Copy header files
    log_info "Copying header files..."

    # Root headers
    cp "$ISH_DIR/debug.h" "$OUTPUT_INCLUDE/ish/"
    cp "$ISH_DIR/misc.h" "$OUTPUT_INCLUDE/ish/"
    cp "$ISH_DIR/xX_main_Xx.h" "$OUTPUT_INCLUDE/ish/"

    # EMU headers
    cp "$ISH_DIR"/emu/*.h "$OUTPUT_INCLUDE/ish/emu/"

    # Kernel headers
    cp "$ISH_DIR"/kernel/*.h "$OUTPUT_INCLUDE/ish/kernel/"

    # FS headers
    cp "$ISH_DIR"/fs/*.h "$OUTPUT_INCLUDE/ish/fs/"
    if [ -d "$ISH_DIR/fs/proc" ]; then
        cp "$ISH_DIR"/fs/proc/*.h "$OUTPUT_INCLUDE/ish/fs/proc/" 2>/dev/null || true
    fi

    # Util headers
    cp "$ISH_DIR"/util/*.h "$OUTPUT_INCLUDE/ish/util/" 2>/dev/null || true

    # Platform headers
    cp "$ISH_DIR"/platform/*.h "$OUTPUT_INCLUDE/ish/platform/"

    # Asbestos headers
    cp "$ISH_DIR"/asbestos/*.h "$OUTPUT_INCLUDE/ish/asbestos/"
    # ARM64 guest gadgets
    mkdir -p "$OUTPUT_INCLUDE/ish/asbestos/guest-arm64/gadgets-aarch64"
    cp "$ISH_DIR"/asbestos/guest-arm64/gadgets-aarch64/*.h "$OUTPUT_INCLUDE/ish/asbestos/guest-arm64/gadgets-aarch64/" 2>/dev/null || true
    cp "$ISH_DIR"/asbestos/gadgets-generic.h "$OUTPUT_INCLUDE/ish/asbestos/" 2>/dev/null || true

    # ARM64 emu headers
    mkdir -p "$OUTPUT_INCLUDE/ish/emu/arch/arm64"
    cp "$ISH_DIR"/emu/arch/arm64/*.h "$OUTPUT_INCLUDE/ish/emu/arch/arm64/" 2>/dev/null || true

    # ARM64 kernel arch headers
    mkdir -p "$OUTPUT_INCLUDE/ish/kernel/arch/arm64"
    cp "$ISH_DIR"/kernel/arch/arm64/*.h "$OUTPUT_INCLUDE/ish/kernel/arch/arm64/" 2>/dev/null || true

    # Copy generated headers if exist
    if [ -f "$BUILD_DIR/cpu-offsets.h" ]; then
        cp "$BUILD_DIR/cpu-offsets.h" "$OUTPUT_INCLUDE/ish/"
    fi

    # Deps config
    if [ -f "$ISH_DIR/deps/config.h" ]; then
        mkdir -p "$OUTPUT_INCLUDE/ish/deps"
        cp "$ISH_DIR/deps/config.h" "$OUTPUT_INCLUDE/ish/deps/"
    fi

    # Copy RootfsPatch bundle (rootfs overlay patches applied on boot)
    if [ -d "$ISH_DIR/app/RootfsPatch.bundle" ]; then
        cp -r "$ISH_DIR/app/RootfsPatch.bundle" "$OUTPUT_RESOURCES/"
        log_success "RootfsPatch.bundle copied"
    fi

    log_success "Output files copied"
}

# ============================================================================
# Create Umbrella Header
# ============================================================================
create_umbrella_header() {
    log_info "Creating umbrella header..."

    cat > "$OUTPUT_INCLUDE/ish/ish.h" << 'EOF'
/*
 * iSH-ARM64 - Linux shell for iOS (ARM64 guest emulation)
 * Umbrella header for static library integration
 *
 * https://github.com/OpenMinis/ish-arm64
 */

#ifndef ISH_H
#define ISH_H

#include "misc.h"
#include "debug.h"
#include "util/verbosetrace.h"

// Kernel
#include "kernel/init.h"
#include "kernel/task.h"
#include "kernel/calls.h"
#include "kernel/fs.h"
#include "kernel/memory.h"
#include "kernel/signal.h"
#include "kernel/errno.h"

// File System
#include "fs/fd.h"
#include "fs/stat.h"
#include "fs/tty.h"
#include "fs/fake.h"
#include "fs/real.h"
#include "fs/poll.h"
#include "fs/dev.h"

// EMU
#include "emu/cpu.h"
#include "emu/tlb.h"
#include "emu/mmu.h"
#if defined(GUEST_X86)
#include "emu/float80.h"
#endif

// Platform
#include "platform/platform.h"

#endif /* ISH_H */
EOF

    log_success "Umbrella header created"
}

# ============================================================================
# Print Summary
# ============================================================================
print_summary() {
    echo ""
    echo "============================================================"
    echo -e "${GREEN}🎉 iSH-ARM64 Build Complete!${NC}"
    echo "============================================================"
    echo ""
    echo "Libraries:"
    ls -lh "$OUTPUT_LIBS"/*.a 2>/dev/null || echo "  (none)"
    if [ -d "$OUTPUT_LIBS/iphonesimulator" ]; then
        echo "Simulator libraries:"
        ls -lh "$OUTPUT_LIBS/iphonesimulator"/*.a 2>/dev/null || echo "  (none)"
    fi
    echo ""
    echo "Headers:   $OUTPUT_INCLUDE/ish/"
    echo "Resources: $OUTPUT_RESOURCES/"
    echo ""
    echo "To integrate with Xcode:"
    echo "  1. Add libs/*.a to 'Link Binary With Libraries'"
    echo "  2. Add include/ to 'Header Search Paths'"
    echo "  3. Add resources/ to 'Copy Bundle Resources'"
    echo "  4. Link with: libsqlite3.tbd"
    echo ""
    echo "============================================================"
}

# ============================================================================
# Main
# ============================================================================
main() {
    echo ""
    echo "============================================================"
    echo "  iSH-ARM64 Static Library Builder for iOS"
    echo "  Guest arch: arm64 (aarch64 Linux emulation)"
    echo "============================================================"
    echo ""

    if [ "$BUILD_TYPE" == "clean" ]; then
        clean_build
        exit 0
    fi

    # Check if ish directory exists
    if [ ! -d "$ISH_DIR" ]; then
        log_error "iSH directory not found at $ISH_DIR"
    fi

    check_prerequisites
    init_submodules
    prepare_output_mode
    for platform in $PLATFORMS; do
        select_platform "$platform"
        setup_cross_compile
        build_ish
        copy_libs
        # Headers and resources are platform-independent. They come from the
        # device build, so a --simulator run never swaps the headers out from
        # under device libraries built from an older deps/ish; it only fills
        # them in when nothing has been built yet.
        if [ "$PLATFORM" == "iphoneos" ] || [ ! -f "$OUTPUT_INCLUDE/ish/ish.h" ]; then
            copy_outputs
            create_umbrella_header
        fi
        # [T-ios-aojit] AOT images (deps/aot/aot_*.S) -> <platform libs>/libish_aot.a.
        # Always produced (a stub when there are no images), because the app
        # force-loads it: an image registers itself from a constructor, and a
        # plain -l would drop objects nothing references.
        IOS_DEPLOYMENT_TARGET="$IOS_DEPLOYMENT_TARGET" PLATFORM="$PLATFORM" \
            bash "$SCRIPT_DIR/build_aot.sh"
    done
    print_summary
}

main "$@"
