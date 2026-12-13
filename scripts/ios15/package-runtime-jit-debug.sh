#!/usr/bin/env bash
# Explicit opt-in, isolated TrollStore JIT-debug test IPA. Never installs or launches it.
set -euo pipefail
cd "$(dirname "$0")/../.."
ROOT="$PWD"
[[ "${MINIS_EXPERIMENTAL_RUNTIME_JIT-0}" == 1 ]] || {
  echo 'error: debug IPA requires the explicitly enabled experimental runtime-JIT build' >&2; exit 1;
}
case "${AOJIT_OFF-false}" in
  false|0) ;;
  *) echo 'error: debug IPA requires AOJIT enabled' >&2; exit 1 ;;
esac
ISH_PIN=0fd17a135e78b7a0cf08a4f5831217bbb76ed22f
EXPECTED_BUILD_ID="${ISH_COMMIT:-$ISH_PIN}/iphoneos/arm64/15.0/release/runtime-jit=1"
[[ "$(cat deps/libs/.minis-build-id 2>/dev/null || true)" == "$EXPECTED_BUILD_ID" ]] || {
  echo 'error: iSH library marker does not identify the requested experimental device build' >&2; exit 1;
}
[[ "$(cat deps/libs/.minis-runtime-jit-mode 2>/dev/null || true)" == 1 ]] || {
  echo 'error: experimental runtime-JIT mode marker missing' >&2; exit 1;
}
[[ -s deps/libs/libish_aot.a ]] || { echo 'error: AOJIT fallback archive missing' >&2; exit 1; }
AOT_MEMBERS="$(ar -t deps/libs/libish_aot.a)"
printf '%s\n' "$AOT_MEMBERS" | grep -Eq '^aot_.+\.o$' || {
  echo 'error: AOJIT archive lacks verified translation objects' >&2; exit 1;
}
if printf '%s\n' "$AOT_MEMBERS" | grep -qx 'aot_off_marker.o'; then
  echo 'error: AOJIT development-off marker found in debug IPA inputs' >&2; exit 1
fi
SOURCE=build/ios15/DerivedData/Build/Products/Release-iphoneos/Minis.app
STAGE=build/ios15/trollstore-runtime-jit-debug-stage
OUT=build/ios15/artifacts
[[ -d "$SOURCE" ]] || { echo 'error: built Minis.app missing' >&2; exit 1; }
[[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$SOURCE/Info.plist")" == com.openminis.app ]] || {
  echo 'error: unexpected app bundle identifier' >&2; exit 1;
}
# Refuse to delete anything except this script's dedicated generated stage.
[[ "$STAGE" == build/ios15/trollstore-runtime-jit-debug-stage ]] || exit 1
rm -rf "$STAGE"
mkdir -p "$STAGE/Payload" "$OUT" ci-logs
ditto "$SOURCE" "$STAGE/Payload/Minis.app"
APP="$STAGE/Payload/Minis.app"
python3 scripts/ios15/verify-bundled-clang-resource.py \
  build/ios15/embedded-toolchain/toolchain.json "$APP/clang-resource" \
  | tee ci-logs/embedded-packaged-clang-resource-jit-debug.txt
HELPER=build/ios15/privileged-helper/minis-privileged-helper
[[ -f "$HELPER" ]] || { echo 'error: system helper build product missing' >&2; exit 1; }
cp "$HELPER" "$APP/minis-privileged-helper"
chmod 0755 "$APP/minis-privileged-helper"
APP_ENT=ci-logs/trollstore-runtime-jit-debug.entitlements
python3 scripts/ios15/runtime-jit-debug-entitlements.py --output "$APP_ENT"
PLIST=/usr/libexec/PlistBuddy
minimum="$("$PLIST" -c 'Print :MinimumOSVersion' "$APP/Info.plist")"
[[ "$minimum" == 15.0 ]] || { echo "error: unexpected app minimum OS: $minimum" >&2; exit 1; }
# Match the production TrollStore package: never lower an extension's minimum OS.
if [[ -d "$APP/PlugIns" ]]; then
  while IFS= read -r -d '' ext; do
    ext_min="$("$PLIST" -c 'Print :MinimumOSVersion' "$ext/Info.plist")"
    major="${ext_min%%.*}"
    if (( major > 15 )); then
      echo "Removing incompatible extension: $(basename "$ext") (iOS $ext_min)"
      rm -rf "$ext"
    fi
  done < <(find "$APP/PlugIns" -maxdepth 1 -type d -name '*.appex' -print0)
fi
find "$APP" -name embedded.mobileprovision -delete
# Sign nested Mach-O code first; preserve the production extension/helper entitlements.
while IFS= read -r -d '' binary; do
  if file -b "$binary" | grep -q 'Mach-O'; then
    codesign --force --sign - --timestamp=none "$binary"
  fi
done < <(find "$APP" -type f -print0)
while IFS= read -r -d '' framework; do
  codesign --force --sign - --timestamp=none "$framework"
done < <(find "$APP" -depth -type d -name '*.framework' -print0)
if [[ -d "$APP/PlugIns" ]]; then
  while IFS= read -r -d '' ext; do
    case "$(basename "$ext")" in
      MinisShare.appex) ent=src/ios/ShareExtension/ShareExtension.entitlements ;;
      MinisFileProvider.appex) ent=src/ios/FileProvider/FileProvider.entitlements ;;
      *) echo "error: no reviewed entitlements for $ext" >&2; exit 1 ;;
    esac
    codesign --force --sign - --timestamp=none --entitlements "$ent" "$ext"
    codesign --verify --strict "$ext"
  done < <(find "$APP/PlugIns" -maxdepth 1 -type d -name '*.appex' -print0)
fi
# Keep the privileged helper byte-for-byte policy-equivalent to the production package.
codesign --force --sign - --timestamp=none --identifier com.openminis.app.system-helper \
  --entitlements tools/privileged-helper/Helper.entitlements "$APP/minis-privileged-helper"
codesign --verify --strict "$APP/minis-privileged-helper"
codesign -d --entitlements :- "$APP/minis-privileged-helper" > ci-logs/runtime-jit-debug-helper-entitlements.plist 2> ci-logs/runtime-jit-debug-helper-signature.txt
codesign --force --sign - --timestamp=none --entitlements "$APP_ENT" "$APP"
codesign --verify --deep --strict "$APP"
codesign -d --entitlements :- "$APP" > ci-logs/runtime-jit-debug-signed-app-entitlements.plist 2> ci-logs/runtime-jit-debug-app-signature.txt
python3 scripts/ios15/runtime-jit-debug-entitlements.py --verify \
  ci-logs/runtime-jit-debug-signed-app-entitlements.plist
python3 scripts/ios15/check-runtime-jit-debug-package.py \
  --verify-signed-entitlements \
  ci-logs/runtime-jit-debug-signed-app-entitlements.plist \
  ci-logs/runtime-jit-debug-helper-entitlements.plist
IPA="$ROOT/$OUT/Minis-iOS15-TrollStore-runtime-jit-debug-test.ipa"
rm -f "$IPA"
(cd "$STAGE" && /usr/bin/zip -qry -y "$IPA" Payload)
unzip -t "$IPA" | tail -1
shasum -a 256 "$IPA" | tee "$OUT/SHA256SUMS-runtime-jit-debug.txt"
cat > "$OUT/RUNTIME-JIT-DEBUG-INSTALL-NOTES.txt" <<'NOTES'
Minis iOS 15 TrollStore runtime-JIT DEBUG TEST artifact; not a production build.
Only the main app adds get-task-allow=true. This permits debugging and makes the
TrollStore 2.1 Open with JIT action available; the JIT action still requires a
separate deliberate launch from TrollStore and does not bypass Minis' runtime
CS_DEBUGGED/JIT permission checks. No device was installed, launched, or changed
by CI. The bundle identifier is com.openminis.app: installing it can replace
or upgrade the existing Minis app. Do not install without an explicit decision.
AOJIT remains included and selected as the existing safe fallback. This package
uses ad-hoc signatures; CI packaging success is not an install or device test.
NOTES
printf 'Isolated debug IPA ready: %s\n' "$IPA"
