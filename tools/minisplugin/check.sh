#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
p=src/ios/Agent/Plugins
t=tools/minisplugin
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
cc -O0 -I"$p" "$p"/MP*.c "$t/isolate-tests.c" -lm -lpthread -o "$scratch/test"
"$scratch/test"
python3 -B "$t/plugin.py" test "$scratch"
if [[ $(uname -s) == Darwin ]]; then
  for c in "$p"/MP*.c; do cc -O0 -c "$c" -o "$scratch/$(basename "$c").o"; done
  sed '/^@MainActor$/,$d' "$p/PluginMarket.swift" > "$scratch/Market.swift"
  swiftc -swift-version 5 -import-objc-header "$p/MPIsolate.h" "$scratch"/*.o "$p"/Plugin{Archive,Manifest,Center}.swift "$scratch/Market.swift" "$t/RuntimeTests.swift" -lz -o "$scratch/runtime"
  "$scratch/runtime" "$scratch"
fi
