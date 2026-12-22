#!/usr/bin/env bash
# Independent contract gate: compile the ACTUAL adapter, not a behavioural copy.
# The stub only replaces OMToolchain/LLVM; this is not native runtime evidence.
# [ios15-full-build] Re-run native toolchain and full-app checks for classic fixups.
set -euo pipefail
cd "$(dirname "$0")/../.."

require_swift=0
case "${1:-}" in
  '') ;;
  --require-swift) require_swift=1; shift ;;
  -h|--help) echo "usage: $0 [--require-swift]"; exit 0 ;;
  *) echo "FAIL: unknown argument: $1" >&2; exit 2 ;;
esac
[[ $# -eq 0 ]] || { echo 'FAIL: unexpected arguments' >&2; exit 2; }

ADAPTER=src/ios/Agent/Build/EmbeddedToolchainExecutionAdapter.swift
SNAPSHOT=src/ios/Agent/Build/EmbeddedToolchainProjectSnapshot.swift
MATERIALIZER=src/ios/Agent/Build/EmbeddedToolchainProjectMaterializer.swift
REQUEST=src/ios/Agent/Build/EmbeddedToolchainRestrictedRequest.swift
RESTRICTED_EXECUTION=src/ios/Agent/Build/EmbeddedToolchainRestrictedExecution.swift
PUBLISHER=src/ios/Agent/Build/EmbeddedToolchainProjectPublisher.swift
PROVIDER=src/ios/Agent/Build/EmbeddedToolchainBuildProvider.swift
HARNESS=toolchain-build/scripts/test-embedded-adapter.swift
EXECUTION_HARNESS=toolchain-build/scripts/test-embedded-restricted-execution.swift
PUBLISHER_HARNESS=toolchain-build/scripts/test-embedded-project-publisher.swift
UNIVERSAL=src/ios/Agent/Build/EmbeddedToolchainUniversalArtifact.swift
DEB_PACKAGE=src/ios/Agent/Build/EmbeddedToolchainDebPackage.swift
PACKAGE_HARNESS=toolchain-build/scripts/test-embedded-package.swift
for file in "$ADAPTER" "$SNAPSHOT" "$MATERIALIZER" "$REQUEST" "$RESTRICTED_EXECUTION" "$PUBLISHER" "$UNIVERSAL" "$DEB_PACKAGE" "$PROVIDER" "$HARNESS" "$EXECUTION_HARNESS" "$PUBLISHER_HARNESS" "$UNIVERSAL" "$DEB_PACKAGE" "$PACKAGE_HARNESS"; do
  [[ -s "$file" ]] || { echo "FAIL: missing or empty $file" >&2; exit 1; }
done
command -v python3 >/dev/null 2>&1 || { echo 'FAIL: source policy requires python3' >&2; exit 1; }
TMP="$(mktemp -d "${TMPDIR:-/tmp}/om-embedded-adapter.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT

python3 - "$ADAPTER" "$PROVIDER" "$HARNESS" "$TMP/Models.swift" <<'PY'
from pathlib import Path
import re, sys
adapter, provider, harness = [Path(p).read_text(encoding='utf-8') for p in sys.argv[1:4]]
def require(ok, message):
    if not ok:
        raise SystemExit('FAIL: embedded-adapter source policy: ' + message)

# Slice the real enums AND their validation helpers; do not reproduce models.
start = provider.index('enum EmbeddedToolchainArchitecture:')
end = provider.index('@MainActor', start)
models = provider[start:end]
build_models = Path('src/ios/Agent/Build/BuildModels.swift').read_text(encoding='utf-8')
scheme_start = build_models.index('enum EmbeddedTheosPackageScheme:')
models += '\n' + build_models[scheme_start:build_models.index('enum EmbeddedTheosTargetKind:', scheme_start)]
require('enum EmbeddedToolchainOperation:' in models, 'operation enum missing')
require('struct EmbeddedToolchainBuildProvider:' not in models, 'provider leaked into standalone compilation')
Path(sys.argv[4]).write_text('import Foundation\n\n' + models, encoding='utf-8')

# Native embedded provider is structured and shell-free. Generic command
# providers remain separate; the embedded path consumes only a session URL.
provider_body = provider[end:]
require('EmbeddedToolchainTweakManifest' in provider and 'executeUniversal' in provider,
        'native provider must consume the fixed manifest and universal adapter')
require('completedWithArtifacts' in provider and 'publishRootlessDeb' in provider,
        'native provider must return verified DEB artifact evidence')
require('context.executor' not in provider_body and 'Process(' not in provider_body,
        'native provider must not invoke shell or subprocess')
snapshot=Path('src/ios/Agent/Build/EmbeddedToolchainProjectSnapshot.swift').read_text()
materializer=Path('src/ios/Agent/Build/EmbeddedToolchainProjectMaterializer.swift').read_text()
request=Path('src/ios/Agent/Build/EmbeddedToolchainRestrictedRequest.swift').read_text()
restricted=Path('src/ios/Agent/Build/EmbeddedToolchainRestrictedExecution.swift').read_text()
publisher=Path('src/ios/Agent/Build/EmbeddedToolchainProjectPublisher.swift').read_text()
view=Path('src/ios/Views/Rootfs/EmbeddedProjectBuildView.swift').read_text()
settings=Path('src/ios/Views/Rootfs/RootfsBuildSettingsView.swift').read_text()
for token, body in [('static func loadProject(root: URL)', snapshot), ('openat(', snapshot), ('O_NOFOLLOW', snapshot),
                    ('static func plan(snapshot:', materializer), ('operations.append(.link', materializer),
                    ('struct EmbeddedToolchainRestrictedRequest', request), ('sourceFingerprints', request),
                    ('targetArchitectures', request), ('captureDylib: captureVerifiedDylib', restricted),
                    ('executeUniversal(_ request:', restricted), ('EmbeddedToolchainDebPackage.build', restricted),
                    ('verifiedArtifact:', restricted), ('publishVerifiedDylib', publisher),
                    ('publishRootlessDeb', publisher), ('renameat(', publisher),
                    ('targetArchitectures: architectures', view), ('publishRootlessDeb(', view),
                    ('universalDylibSHA256', view), ('EmbeddedProjectBuildView()', settings),
                    ('loadProject(root: url)', view)]:
    require(token in body, 'deliverable project-build phase wiring missing: ' + token)
require('request.targetArchitectures == [.arm64, .arm64e]' in restricted and
        'request.targetArchitectures == [.arm64]' in restricted,
        'single and universal executors must reject mismatched request architecture metadata')
require('universalData == nil && secondFailure.debData == nil' in Path('toolchain-build/scripts/test-embedded-restricted-execution.swift').read_text(),
        'dual execution failure must not expose partial FAT or DEB bytes')
require('publishVerifiedUniversalDylib' in Path('toolchain-build/scripts/test-embedded-project-publisher.swift').read_text() and
        'publishRootlessDeb' in Path('toolchain-build/scripts/test-embedded-project-publisher.swift').read_text(),
        'atomic publisher contracts must cover FAT and rootless DEB artifacts')
require('publishRootlessDeb' in provider and 'EmbeddedToolchainRestrictedExecutor' in provider,
        'native Provider must use the reviewed restricted executor and DEB publisher')
require('context.executor' not in provider and 'completedWithArtifacts' in provider,
        'generic build/test Provider must remain unavailable and shell-free')
require('EmbeddedAdapterBridge' in adapter and 'EmbeddedAdapterCall' in adapter,
        'injectable bridge seam missing')
require(re.search(r'func\s+execute\s*\(\s*sources\s*:\s*\[String\s*:\s*String\]', adapter),
        'execute must accept the structured sources dictionary')
require('operations:' in adapter and 'cancellation:' in adapter, 'structured execution/cancellation API missing')
for pattern in (r'\bProcess\s*\(', r'\b(?:system|popen|posix_spawn|execve|dlopen)\s*\(',
                r'\b(?:ShellExecutor|ISHCommandExecutor)\b', r'context\.executor'):
    require(not re.search(pattern, adapter), 'adapter must not invoke a shell, subprocess or generated code: ' + pattern)
require(not re.search(r'func\s+execute\s*\([^)]*(?:argv|command|shell)\s*:', adapter),
        'raw argv/shell execution must not be a public adapter entry point')
require('class EmbeddedToolchainExecutionAdapter' not in harness and
        'actor EmbeddedToolchainExecutionAdapter' not in harness and
        'enum EmbeddedToolchainOperation:' not in harness,
        'harness must not contain a copy of the adapter or enum models')
require('@main' in harness and 'EmbeddedAdapterBridge' in harness,
        'a real executable Swift fake-bridge test is required')
# Never bypass the native pinned-content check just to make the fake work.
require('EmbeddedAdapterArtifact.digest(data) == expectedHash' in adapter and
        'expectedHash: Self.libSystemSHA256' in adapter and 'expectedHash: Self.objcRuntimeSHA256' in adapter,
        'native libSystem SHA-256 comparison must remain enforced')
require('"1ab02266a39491a8bd5a91ba36d5c8c8c6ac6efb92099e1091a1fd2370fc53e3"' in adapter,
        'native libSystem content pin must not be replaced with a fake-fixture hash')
require('0x2c' in adapter and 'cryptid=0' in adapter and
        'command == 0x2c' in adapter and 'word(cursor + 16) == 0' in adapter and
        'word(cursor + 20) == 0' in adapter and '0x21]' not in adapter,
        'pinned iOS dylib must admit only bounded LC_ENCRYPTION_INFO_64 with cryptid=0')
require('fixupPolicy' in adapter and 'xcodeCompatible' in adapter and
        'hasClassicDyldInfo' in adapter and 'hasChainedFixups' in adapter and
        'arm64e_chained_fixups_required' in adapter and 'arm64_classic_dyld_info_required' in adapter,
        'generated dylibs must follow the Xcode arm64-classic/arm64e-chained split')
for rule in ('encrypted_output_cryptid_nonzero', 'encryption_reserved_padding_nonzero',
             'encryption_range_outside_payload', 'encryption_range_outside_text_segment',
             'encryption_command_size_or_duplicate'):
    require(rule in adapter, 'unsafe LC_ENCRYPTION_INFO_64 rejection missing: ' + rule)
require('MachOFixture.image(filetype: 6' in harness and 'try await encryptionPolicy()' in harness,
        'zero-cryptid positive and unsafe encryption metadata mutation tests are required')
require('occupiedObjectRanges' in adapter and 'optimization_hint_overlaps_object_data' in adapter and
        'objectWithOptimizationHint' in harness and 'objectHintOutsideSection' in harness and
        'imageWithOptimizationHint' in harness and 'duplicateHint' in harness,
        'LC_LINKER_OPTIMIZATION_HINT needs __LINKEDIT containment and mutation contracts')
require('f7858c08290826dd443b3981e85bb7d908a2318f53a9c61530de12b9fbc33d4a' in harness,
        'actual-linker parser fixture hash binding is missing')
require('O_NOFOLLOW' in adapter, 'native/generated input must reject symlinks')
header = Path('src/ios/Vendor/OMToolchain/OMToolchain.h').read_text(encoding='utf-8')
require('swift_name("runCC1(_:stdout:stderr:)")' in header and
        'swift_name("runLinker(_:stdout:stderr:)")' in header,
        'bridge needs literal Swift names immune to nested Darwin stdio macro expansion')
project = Path('src/ios/Minis.xcodeproj/project.pbxproj').read_text(encoding='utf-8')
settings = Path('src/ios/Views/Rootfs/RootfsBuildSettingsView.swift').read_text(encoding='utf-8')
workflow = Path('.github/workflows/ios15.yml').read_text(encoding='utf-8')
for filename in ('EmbeddedToolchainExecutionAdapter.swift',
                 'EmbeddedToolchainUniversalArtifact.swift', 'EmbeddedToolchainDebPackage.swift'):
    require(project.count(filename + ' in Sources') == 2, filename + ' must be compiled by the main App')
require('executeUniversal' in adapter and 'links <= 1' in adapter and 'architecture.accepts(subtype:' in adapter,
        'per-target validation and two-link transaction admission are required')
package_harness = Path('toolchain-build/scripts/test-embedded-package.swift').read_text()
require('PackageContracts.run(' in harness and '.downgraded' in package_harness and 'second target failure' in package_harness,
        'actual dual-target and downgrade/failure contracts must execute')
for module in ('EmbeddedToolchainUniversalArtifact.swift', 'EmbeddedToolchainDebPackage.swift'):
    body = Path('src/ios/Agent/Build/' + module).read_text()
    for pattern in (r'\b(?:Process|system|popen|posix_spawn|execve|dlopen)\s*\(', r'context\.executor'):
        require(not re.search(pattern, body), 'packaging module must stay pure memory: ' + module)
require('EmbeddedAdapterDiagnosticsView' not in settings,
        'bring-up diagnostics UI must be gone; builds are driven from the chat console')
require(workflow.count('check-embedded-adapter.sh --require-swift') == 2,
        'both quick CI and full App build must require actual Swift contracts')
require('EmbeddedAdapterProcessState' in adapter and 'bridge is EmbeddedNativeAdapterBridge ? .native' in adapter,
        'native adapters must share all process-lifetime state')
print('PASS: source policy; real enum extraction; generic provider remains unavailable.')
print('PASS: validation-only UI wiring and process-lifetime native state are bound.')
PY

# A real Clang/LLD-linked Mach-O exercises load commands absent from early
# synthetic fakes. It is bytes for inspection only, never executed or loaded.
python3 - "$TMP/real-linker.dylib" <<'PY'
from pathlib import Path
import base64, hashlib, json, sys, zlib
fixture = json.loads(Path('toolchain-build/fixtures/adapter-ios15-lld-dylib.json').read_text())
assert fixture['bytes'] == 49336 and fixture['sha256'] == 'f7858c08290826dd443b3981e85bb7d908a2318f53a9c61530de12b9fbc33d4a'
compressed = base64.b64decode(fixture['data'], validate=True)
assert len(compressed) <= 4096
inflater = zlib.decompressobj()
data = inflater.decompress(compressed, fixture['bytes'] + 1)
assert inflater.eof and not inflater.unused_data and not inflater.unconsumed_tail
assert len(data) == fixture['bytes'] and hashlib.sha256(data).hexdigest() == fixture['sha256']
Path(sys.argv[1]).write_bytes(data)
print('PASS: nonexecuted real Clang/LLD fixture hash and decompression (not pinned native ld64 evidence).')
PY
# Signed fixture is bounded and hash-pinned independently before Swift reads it.
# Its bytes are inspected only; no generated device code is executed or loaded.
python3 - "$TMP/signed-fat-fixture.dylib" <<'PY'
from pathlib import Path
import base64, hashlib, json, sys, zlib
fixture = json.loads(Path('toolchain-build/fixtures/adapter-ios15-adhoc-fat.json').read_text())
expected = '2aabd3e54daaaf74d8c5fd2b9c3b19581ff0639bd0738fcc89b1b8610c03d11c'
assert fixture['bytes'] == 148432 and fixture['sha256'] == expected
compressed = base64.b64decode(fixture['data'], validate=True)
assert len(compressed) <= 4096
inflater = zlib.decompressobj()
data = inflater.decompress(compressed, fixture['bytes'] + 1)
assert inflater.eof and not inflater.unused_data and not inflater.unconsumed_tail
assert len(data) == fixture['bytes'] and hashlib.sha256(data).hexdigest() == expected
Path(sys.argv[1]).write_bytes(data)
print('PASS: nonexecuted signed dual-slice fixture hash and decompression.')
PY
if ! command -v swiftc >/dev/null 2>&1; then
  echo 'SKIP: Swift fake-bridge execution (swiftc not found); source policy alone is NOT a behaviour test.'
  if [[ "$require_swift" -eq 1 ]]; then
    echo 'FAIL: --require-swift requires an actual swiftc compile and test run.' >&2
    exit 1
  fi
  exit 0
fi

swiftc --version
# Real Objective-C importer: fake Swift stubs cannot establish NSString** or
# NS_ENUM import contracts. Typecheck actual production code without LLVM link.
swiftc -swift-version 6 -strict-concurrency=complete -typecheck \
  -import-objc-header src/ios/Vendor/OMToolchain/OMToolchain.h \
  "$TMP/Models.swift" "$SNAPSHOT" "$MATERIALIZER" "$ADAPTER" "$REQUEST" "$RESTRICTED_EXECUTION" "$PUBLISHER" "$UNIVERSAL" "$DEB_PACKAGE"
echo 'PASS: actual OMToolchain.h importer and project integration sources typecheck.'
# The product screen must also typecheck against the real iOS 15 SwiftUI/UIKit
# SDK before a costly full App build. No view stubs or source rewriting.
IOS_SDK="$(xcrun --sdk iphoneos --show-sdk-path)"
swiftc -swift-version 6 -strict-concurrency=complete -typecheck \
  -sdk "$IOS_SDK" -target arm64-apple-ios15.0 \
  -import-objc-header src/ios/Vendor/OMToolchain/OMToolchain.h \
  "$TMP/Models.swift" "$SNAPSHOT" "$MATERIALIZER" "$ADAPTER" "$REQUEST" "$RESTRICTED_EXECUTION" "$PUBLISHER" "$UNIVERSAL" "$DEB_PACKAGE" \
  src/ios/Views/Rootfs/EmbeddedProjectBuildView.swift
echo 'PASS: actual restricted project screen typechecked with iOS 15 SwiftUI/UIKit SDK.'
# Strict Swift 6 checks compile the actual snapshot/materializer/request,
# executor, publisher, adapter and fake-bridge integration contracts.
swiftc -swift-version 6 -strict-concurrency=complete -parse-as-library \
  "$TMP/Models.swift" "$SNAPSHOT" "$MATERIALIZER" "$ADAPTER" "$REQUEST" "$RESTRICTED_EXECUTION" "$PUBLISHER" "$UNIVERSAL" "$DEB_PACKAGE" "$HARNESS" "$EXECUTION_HARNESS" "$PUBLISHER_HARNESS" "$PACKAGE_HARNESS" -o "$TMP/embedded-adapter-contract"
"$TMP/embedded-adapter-contract" "$TMP/real-linker.dylib" "$TMP"
python3 scripts/ios15/verify-embedded-package-contract.py "$TMP"
ar -t "$TMP/contract.deb"
xcrun lipo "$TMP/contract-fat.dylib" -verify_arch arm64 arm64e
xcrun lipo "$TMP/contract-fat.dylib" -archs
echo 'PASS: independent ar/ustar/plist readers and real lipo verified Swift-generated containers.'
# arm64e must really be arm64e. Upstream clang leaves pointer authentication
# off for an arm64e triple, which yields arm64 code labelled arm64e; on device
# dyld loads it under the arm64e ABI and every function pointer handed to
# system code fails authentication (observed as SIGSEGV in pthread/block/objc
# paths in an arm64e jailbreak package). Both compile paths must pass the flags.
grep -q '\-fptrauth-returns' src/ios/Vendor/OMToolchain/OMToolchain.mm \
  || { echo 'FAIL: OMToolchain cc1Arguments must pass -fptrauth-returns for arm64e'; exit 1; }
grep -q '\-fptrauth-calls' src/ios/Vendor/OMToolchain/OMToolchain.mm \
  || { echo 'FAIL: OMToolchain cc1Arguments must pass -fptrauth-calls for arm64e'; exit 1; }
grep -q '\-fptrauth-calls' src/ios/Agent/Build/EmbeddedToolchainExecutionAdapter.swift \
  || { echo 'FAIL: toolchain adapter must pass -fptrauth-calls for arm64e'; exit 1; }
grep -q '"-no_fixup_chains"' src/ios/Agent/Build/EmbeddedTheosExecutor.swift \
  || { echo 'FAIL: Theos linker must disable chained fixups'; exit 1; }
grep -q '"-no_fixup_chains"' src/ios/Agent/Build/EmbeddedToolchainExecutionAdapter.swift \
  || { echo 'FAIL: structured adapter linker must disable chained fixups'; exit 1; }
# The Theos executor links executable (TOOL) targets with -execute -e _main, so
# the in-process LLD argument allowlist has to accept both tokens. Without them
# every daemon build is rejected as an "unsupported LLD option/job" while tweak
# (dylib) targets keep building, which hides the regression.
grep -q '"-execute", "-e", "_main"' src/ios/Agent/Build/EmbeddedTheosExecutor.swift \
  || { echo 'FAIL: Theos linker must emit -execute/-e for tool targets'; exit 1; }
grep -q '@"-execute"' src/ios/Vendor/OMToolchain/OMToolchain.mm \
  || { echo 'FAIL: OMToolchain LLD allowlist must accept -execute'; exit 1; }
grep -q '@"-e"' src/ios/Vendor/OMToolchain/OMToolchain.mm \
  || { echo 'FAIL: OMToolchain LLD allowlist must accept -e'; exit 1; }
echo 'PASS: tool-target entry flags stay accepted by the LLD allowlist.'
echo 'PASS: arm64e pointer-authentication flags and classic fixup policy are wired.'
echo 'PASS: actual Swift adapter compiled and fake-bridge contracts executed.'
echo 'NOTE: native SHA-256/evidence checks were not changed; real LLVM, signing, loading and device RSS remain separate gates.'
