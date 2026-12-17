#!/usr/bin/env bash
set -euo pipefail

ARGS=(--disable-xctest --enable-swift-testing)

CLT_MACRO="/Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing/libTestingMacros.dylib"
if [[ -f "$CLT_MACRO" ]]; then
  DEV_DIR="$(xcode-select -p 2>/dev/null || true)"
  if [[ "$DEV_DIR" == "/Library/Developer/CommandLineTools" ]]; then
    ARGS+=(-Xswiftc -load-plugin-library -Xswiftc "$CLT_MACRO")
  fi
fi

exec swift test "${ARGS[@]}" "$@"
