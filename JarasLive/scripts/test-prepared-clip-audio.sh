#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
export MACOSX_DEPLOYMENT_TARGET=12.0
prepared_test_dir="$(mktemp -d "${TMPDIR:-/tmp}/catlive-prepared-clip.XXXXXX")"
trap 'rm -rf "$prepared_test_dir"' EXIT
storage_test=0
if [[ "${JARAS_PREPARED_TEST_SOURCE:-}" == Tests/Apple/PreparedStorageLatencyTests.swift ]]; then
  storage_test=1
fi
clang++ -DCATLIVE_STORAGE_LATENCY_TEST="$storage_test" -std=c++17 -O2 -fobjc-arc -c Apple/Bridge/JarasEffects.mm -o "$prepared_test_dir/effects.o"
swiftc -target "$(uname -m)-apple-macos12.0" -swift-version 5 -import-objc-header Apple/Bridge/JarasEffects.h \
  "${JARAS_PREPARED_TEST_SOURCE:-Tests/Apple/PreparedClipAudioTests.swift}" "$prepared_test_dir/effects.o" \
  -framework AVFoundation -framework AudioToolbox -framework Accelerate -framework Foundation -lc++ \
  -o "$prepared_test_dir/test"
"$prepared_test_dir/test"
