#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ -z "${DEVELOPER_DIR:-}" || ! -d "${DEVELOPER_DIR}" ]]; then
  if [[ -d "/Applications/Xcode.app/Contents/Developer" ]]; then
    export DEVELOPER_DIR="/Applications/Xcode.app/Contents/Developer"
  elif [[ -d "/Library/Developer/CommandLineTools" ]]; then
    export DEVELOPER_DIR="/Library/Developer/CommandLineTools"
  fi
fi
export MACOSX_DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET:-26.0}"
export CLANG_MODULE_CACHE_PATH="$PWD/.cache/clang"
export SWIFTPM_MODULECACHE_OVERRIDE="$PWD/.cache/clang"
if xcrun --find metal >/dev/null 2>&1 && xcrun --find metallib >/dev/null 2>&1; then
  mkdir -p build/rife-shaders
  for shader in BackwardWarp NV12Input NV12Output; do
    xcrun metal -c -mmacos-version-min="$MACOSX_DEPLOYMENT_TARGET" -fmodules-cache-path="$CLANG_MODULE_CACHE_PATH" \
      "vendor/rife-metal/Sources/RifeMetalCore/Shaders/${shader}.metal" -o "build/rife-shaders/${shader}.air"
  done
  xcrun metallib build/rife-shaders/BackwardWarp.air build/rife-shaders/NV12Input.air build/rife-shaders/NV12Output.air \
    -o vendor/rife-metal/Sources/RifeMetalCore/Shaders/default.metallib.prebuilt
  mkdir -p build/fsrcnnx-shaders
  xcrun metal -c -mmacos-version-min="$MACOSX_DEPLOYMENT_TARGET" -fmodules-cache-path="$CLANG_MODULE_CACHE_PATH" \
    "native/FSRCNNXMetal/Sources/FSRCNNXMetal/Shaders/FSRCNNX.metal" -o "build/fsrcnnx-shaders/FSRCNNX.air"
  xcrun metallib build/fsrcnnx-shaders/FSRCNNX.air \
    -o native/FSRCNNXMetal/Sources/FSRCNNXMetal/Shaders/default.metallib.prebuilt
fi
xcrun swift build --package-path native/RIFEBackend -c release --disable-sandbox --cache-path "$PWD/.cache/swift"
python3 scripts/export-fsrcnnx.py
xcrun swift build --package-path native/FSRCNNXMetal -c release --disable-sandbox --cache-path "$PWD/.cache/swift"
bash scripts/build-apple.sh
