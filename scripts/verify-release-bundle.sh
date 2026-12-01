#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_PATH="${1:-}"

echo "=== 1. Checking Native Binaries & Architectures (arm64) ==="
REQUIRED_BINS=(
  "$ROOT/build/mpv/libmpv.2.dylib"
  "$ROOT/build/mpv/mpv"
  "$ROOT/build/apple/libIIVEApple.dylib"
  "$ROOT/native/RIFEBackend/.build/release/libIIVERIFE.dylib"
)
for bin in "${REQUIRED_BINS[@]}"; do
  if [[ ! -f "$bin" ]]; then
    echo "FAIL: Missing required binary: $bin"
    exit 1
  fi
  archs="$(lipo -archs "$bin")"
  if [[ "$archs" != *"arm64"* ]]; then
    echo "FAIL: $bin missing arm64 slice ($archs)"
    exit 1
  fi
  echo "OK: $(basename "$bin") [$archs] ($(du -h "$bin" | awk '{print $1}'))"
done

echo "=== 2. Auditing Dynamic Library Dependencies (otool -L) ==="
for bin in "${REQUIRED_BINS[@]}"; do
  bad_deps="$(otool -L "$bin" | tail -n +2 | awk '{print $1}' | grep -E '^/Users/' || true)"
  if [[ -n "$bad_deps" ]]; then
    echo "WARN: $(basename "$bin") has workspace-absolute dep (will be relocated by bundle-player-runtime.py):"
    echo "$bad_deps"
  else
    echo "OK: $(basename "$bin") has no hardcoded /Users/ dependencies"
  fi
done

echo "=== 3. Running P6-1 Stability & Export Regression Suite ==="
python3 "$ROOT/benchmarks/run_p6_stability_suite.py"

if [[ -n "$APP_PATH" && -d "$APP_PATH" ]]; then
  echo "=== 4. Validating Standalone App Bundle & Code Signature ==="
  python3 "$ROOT/scripts/check-app-linkage.py" "$APP_PATH" --standalone
  codesign --verify --deep --strict --verbose=2 "$APP_PATH"
  echo "OK: Standalone app bundle linkage and signature verified"
else
  echo "=== 4. Standalone .app path not provided (skipped codesign/check-app-linkage) ==="
  echo "Tip: run 'bash scripts/verify-release-bundle.sh /path/to/LumaPlayer.app' after Xcode Archive/Release build."
fi

echo "ALL P6-3 RELEASE VERIFICATION CHECKS PASSED"
