#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."

bash scripts/ios15/check-build70-chat-style.sh
python3 scripts/ios15/check-separator-free-chrome.py
python3 scripts/ios15/check-scroll-capture.py --require-swift
python3 scripts/ios15/check-home-lifecycle.py --require-swift
python3 scripts/ios15/check-user-question.py --require-swift
python3 scripts/ios15/check-message-pagination.py

SDK="$(xcrun --sdk iphoneos --show-sdk-path)"

# Compilation only: verify the shared compatibility Module and representative
# callers for an iOS 15 deployment target. No native dependencies or signing.
xcrun --sdk iphoneos swiftc -typecheck \
  -target arm64-apple-ios15.0 \
  -sdk "$SDK" \
  src/ios/Shared/MinisNavigationContainer.swift \
  scripts/ios15/CompatibilityCallers.swift

printf 'PASS: shared compatibility implementation and sample callers type-check for arm64 iOS 15.0.\n'

# Type-check the real diagnostic UI and recorder with their compile gate on.
xcrun --sdk iphoneos swiftc -typecheck \
  -target arm64-apple-ios15.0 -sdk "$SDK" \
  -D MINIS_MANUAL_SCROLL_DIAGNOSTICS \
  src/ios/Shared/MinisNavigationContainer.swift \
  src/ios/Diagnostics/ScrollCaptureBuffer.swift \
  src/ios/Diagnostics/ManualScrollDiagnostics.swift
printf 'PASS: diagnostic recorder and export panel type-check for arm64 iOS 15.0.\n'
xcrun --sdk iphoneos swiftc -typecheck \
  -target arm64-apple-ios15.0 -sdk "$SDK" \
  -D MINIS_MANUAL_SCROLL_DIAGNOSTICS -D MINIS_HOME_SCROLL_TAP_ACTIONS \
  src/ios/Shared/MinisNavigationContainer.swift \
  src/ios/Diagnostics/ScrollCaptureBuffer.swift \
  src/ios/Diagnostics/ManualScrollDiagnostics.swift
printf 'PASS: tap-actions diagnostic UI type-checks for arm64 iOS 15.0.\n'
xcrun --sdk iphoneos swiftc -typecheck \
  -target arm64-apple-ios15.0 -sdk "$SDK" \
  -D MINIS_MANUAL_SCROLL_DIAGNOSTICS \
  -D MINIS_HOME_SCROLL_NO_CONTEXT_MENU -D MINIS_HOME_SCROLL_NO_PRESS_FEEDBACK \
  src/ios/Shared/MinisNavigationContainer.swift \
  src/ios/Diagnostics/ScrollCaptureBuffer.swift \
  src/ios/Diagnostics/ManualScrollDiagnostics.swift
printf 'PASS: diagnostic home-interaction bypass type-checks for arm64 iOS 15.0.\n'
printf 'NOTE: full app callers, presentation semantics, and runtime behavior are not validated here.\n'
