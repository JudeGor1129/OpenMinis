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
cc -O0 -I"$p" "$p"/MP*.c "$t/handoff95-js-runner.c" -lm -lpthread -o "$scratch/handoff95-js"
python3 -B "$t/test-handoff95.py" "$scratch/handoff95-js" "$t/examples/handoff95/manifest.json"
python3 -B "$t/plugin.py" pack "$t/examples/handoff-auto/manifest.json" "$scratch"
python3 -B "$t/plugin.py" pack "$t/examples/handoff-skill/manifest.json" "$scratch"
python3 -B "$t/test-handoff-flow.py"
python3 -B "$t/plugin.py" pack "$t/examples/demo.pulse/manifest.json" "$scratch"
python3 -B "$t/test-pulse.py" "$scratch/handoff95-js"
python3 -B "$t/plugin.py" pack "$t/examples/handoff95/manifest.json" "$scratch"
python3 -B "$t/plugin.py" pack "$t/examples/demo.structured/manifest.json" "$scratch"
python3 -B "$t/plugin.py" pack "$t/examples/demo.forms/manifest.json" "$scratch"
python3 -B "$t/plugin.py" pack "$t/examples/demo.prefix/manifest.json" "$scratch"
python3 -B "$t/plugin.py" schema | cmp - "$t/manifest.schema.json"
python3 -B "$t/plugin.py" schema rules | cmp - "$t/rules.schema.json"
if [[ $(uname -s) == Linux ]]; then python3 -IB "$t/catalog.py" test; fi
if [[ $(uname -s) == Darwin ]]; then
  plutil -lint src/ios/Settings.bundle/Root.plist
  xcrun swiftc -frontend -parse "$p"/*.swift
  for c in "$p"/MP*.c; do cc -O0 -c "$c" -o "$scratch/$(basename "$c").o"; done
  sed '/^@MainActor$/,$d' "$p/PluginMarket.swift" > "$scratch/Market.swift"
  { echo 'import SwiftUI'; sed -n '/^.. BEGIN standalone meter label/,/^.. END standalone meter label/p' "$p/PluginChat.swift"; } > "$scratch/MeterLabel.swift"
  swiftc -swift-version 5 -import-objc-header "$p/MPIsolate.h" "$scratch"/*.o "$p"/Plugin{Archive,Manifest,Center}.swift "$scratch/Market.swift" "$scratch/MeterLabel.swift" "$t/RuntimeTests.swift" "$t/Stress.swift" "$t/SDK3Tests.swift" "$t/SDK4Tests.swift" -lz -o "$scratch/runtime"
  "$scratch/runtime" "$scratch"
fi
