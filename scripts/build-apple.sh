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
export CLANG_MODULE_CACHE_PATH="$PWD/.cache/clang"
mkdir -p build/apple
shader_rebuilt=0
MIN_MACOS="${MACOSX_DEPLOYMENT_TARGET:-26.0}"
if xcrun --find metal >/dev/null 2>&1 && xcrun --find metallib >/dev/null 2>&1; then
  xcrun metal -c -mmacos-version-min="$MIN_MACOS" -fmodules-cache-path="$CLANG_MODULE_CACHE_PATH" \
   native/AppleBackend/NV12Normalize.metal -o build/apple/NV12Normalize.air
  xcrun metallib build/apple/NV12Normalize.air -o build/apple/NV12Normalize.metallib
  shader_rebuilt=1
elif [[ ! -f build/apple/NV12Normalize.metallib ]]; then
  echo "error: metallib tool not found and build/apple/NV12Normalize.metallib is missing" >&2
  exit 1
fi
# Embed the compiled library, so loading it never depends on a resource path.
python3 - "$shader_rebuilt" <<'PY'
from pathlib import Path
import hashlib, json, sys
source_path = Path("native/AppleBackend/NV12Normalize.metal")
expected = hashlib.sha256(source_path.read_bytes()).hexdigest()
stamp = Path("build/apple/NV12Normalize.source-sha256")
if sys.argv[1] == "1":
    stamp.write_text(expected)
elif not stamp.exists() or stamp.read_text() != expected:
    print("warning: cached metallib predates shader source; embedding updated Metal source for runtime compilation", file=sys.stderr)
source = Path("native/AppleBackend/NV12Normalize.metal").read_text()
Path("build/apple/NV12NormalizeSource.h").write_text("static const char iive_nv12_source[] = " + json.dumps(source) + ";\n")
data = Path('build/apple/NV12Normalize.metallib').read_bytes()
lines = [','.join(str(b) for b in data[i:i+24]) for i in range(0, len(data), 24)]
Path('build/apple/NV12NormalizeLibrary.h').write_text('static const unsigned char iive_nv12_library[] = {\n' + ',\n'.join(lines) + '\n};\n')
PY
xcrun clang -fobjc-arc -fmodules -Werror=unguarded-availability -mmacosx-version-min="$MIN_MACOS" -arch arm64 -dynamiclib \
 native/AppleBackend/AppleBackend.m native/AppleBackend/NV12Normalizer.m native/AppleBackend/AnimeSRCoreML.m native/AppleBackend/BilateralColorCoreML.m -I build/apple \
 -framework Metal -framework MetalFX -framework CoreML -framework VideoToolbox -framework CoreMedia \
 -framework CoreVideo -framework Foundation -install_name @rpath/libIIVEApple.dylib \
 -o build/apple/libIIVEApple.dylib
