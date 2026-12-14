#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="$ROOT/build/apple/pixel-regression-test"
RIFE_LIB="$ROOT/native/RIFEBackend/.build/release"
FSR_LIB="$ROOT/native/FSRCNNXMetal/.build/release"
APPLE_LIB="$ROOT/build/apple"

mkdir -p "$(dirname "$OUT")"
if [[ ! -f "$APPLE_LIB/libIIVEApple.dylib" \
   || "$ROOT/native/AppleBackend/AppleBackend.m" -nt "$APPLE_LIB/libIIVEApple.dylib" \
   || "$ROOT/native/AppleBackend/AnimeSRCoreML.m" -nt "$APPLE_LIB/libIIVEApple.dylib" \
   || "$ROOT/native/AppleBackend/BilateralColorCoreML.m" -nt "$APPLE_LIB/libIIVEApple.dylib" \
   || "$ROOT/native/AppleBackend/NV12Normalizer.m" -nt "$APPLE_LIB/libIIVEApple.dylib" \
   || "$ROOT/native/AppleBackend/NV12Normalize.metal" -nt "$APPLE_LIB/libIIVEApple.dylib" ]]; then
    bash "$ROOT/scripts/build-apple.sh"
fi
xcrun clang -fobjc-arc -O2 -arch arm64 -mmacosx-version-min=26.0 \
    -I"$ROOT/native/RIFEBackend/include" \
    -I"$ROOT/native/AppleBackend" \
    -I"$ROOT/native/FSRCNNXMetal/include" \
    "$ROOT/scripts/test-pixel-regression.m" \
    -L"$RIFE_LIB" -lIIVERIFE \
    -L"$FSR_LIB" -lIIVEFSR \
    -L"$APPLE_LIB" -lIIVEApple \
    -Wl,-rpath,"$RIFE_LIB" -Wl,-rpath,"$FSR_LIB" -Wl,-rpath,"$APPLE_LIB" \
    -framework Foundation -framework CoreVideo \
    -o "$OUT"

bash "$ROOT/scripts/run-temporal-tests.sh"
echo ""
bash "$ROOT/scripts/run-swift-tests.sh"
echo ""
exec "$OUT"
