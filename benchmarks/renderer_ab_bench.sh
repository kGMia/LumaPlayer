#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Real-machine A/B comparison benchmark: vo=gpu-next (Metal/Vulkan metalwid) vs vo=libmpv (OpenGL + Metal EDR)
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORKDIR="/tmp/luma-renderer-ab"
BIN="$WORKDIR/renderer_ab_bench"
CACHE_SDR="$WORKDIR/cache-sdr"
CACHE_HDR="$WORKDIR/cache-hdr"
CUSTOM_INPUT=""
DURATION="3.5"
VF_SPEC=""
AI_SUITE="0"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --input) CUSTOM_INPUT="${2:-}"; shift 2 ;;
    --duration) DURATION="${2:-3.5}"; shift 2 ;;
    --vf) VF_SPEC="${2:-}"; shift 2 ;;
    --ai-suite) AI_SUITE="1"; shift ;;
    *) echo "Unknown arg: $1" >&2; exit 2 ;;
  esac
done

mkdir -p "$WORKDIR"
if [[ -z "${VK_DRIVER_FILES:-}" ]]; then
  for cand in \
    /opt/homebrew/etc/vulkan/icd.d/MoltenVK_icd.json \
    /usr/local/etc/vulkan/icd.d/MoltenVK_icd.json \
    /opt/homebrew/share/vulkan/icd.d/MoltenVK_icd.json; do
    if [[ -f "$cand" ]]; then
      export VK_DRIVER_FILES="$cand"
      break
    fi
  done
fi

echo "Compiling renderer_ab_bench against build/mpv/libmpv.2.dylib + native/Player/VideoView.m ..."
clang -fobjc-arc -O2 \
  -I"$ROOT/native/Player" -I"$ROOT/native/mpv-filter" -I"$ROOT/.research/mpv-native/include" \
  "$ROOT/benchmarks/renderer_ab_bench.m" "$ROOT/native/Player/VideoView.m" \
  -L"$ROOT/build/mpv" -lmpv -Wl,-rpath,"$ROOT/build/mpv" \
  -framework Cocoa -framework QuartzCore -framework Metal -framework OpenGL -framework CoreVideo -framework IOSurface -framework CoreGraphics \
  -o "$BIN"

SDR_CLIP="$WORKDIR/sdr_1080p60.mp4"
HDR_CLIP="$WORKDIR/hdr10_4k60.mp4"
HDR_1080P24_CLIP="$WORKDIR/hdr10_1080p24.mp4"

if [[ -z "$CUSTOM_INPUT" ]]; then
  if [[ ! -s "$SDR_CLIP" ]]; then
    echo "Generating 1080p60 SDR test clip..."
    ffmpeg -y -hide_banner -loglevel error \
      -f lavfi -i "testsrc2=size=1920x1080:rate=60:duration=5" \
      -c:v libx264 -preset veryfast -pix_fmt yuv420p \
      -color_primaries bt709 -color_trc bt709 -colorspace bt709 \
      "$SDR_CLIP"
  fi
  if [[ ! -s "$HDR_CLIP" ]]; then
    echo "Generating 4K60 10-bit HDR10 PQ test clip..."
    ffmpeg -y -hide_banner -loglevel error \
      -f lavfi -i "testsrc2=size=3840x2160:rate=60:duration=5" \
      -c:v libx265 -preset ultrafast -crf 24 -pix_fmt yuv420p10le \
      -x265-params "hdr-opt=1:repeat-headers=1:colorprim=bt2020:transfer=smpte2084:colormatrix=bt2020nc:master-display=G(13250,34500)B(7500,3000)R(34000,16000)WP(15635,16450)L(10000000,1):max-cll=1000,400" \
      -tag:v hvc1 \
      "$HDR_CLIP"
  fi
  if [[ "$AI_SUITE" == "1" && ! -s "$HDR_1080P24_CLIP" ]]; then
    echo "Generating 1080p24 10-bit HDR10 PQ test clip for AI FI/SR benchmark..."
    ffmpeg -y -hide_banner -loglevel error \
      -f lavfi -i "testsrc2=size=1920x1080:rate=24:duration=6" \
      -c:v libx265 -preset ultrafast -crf 24 -pix_fmt yuv420p10le \
      -x265-params "hdr-opt=1:repeat-headers=1:colorprim=bt2020:transfer=smpte2084:colormatrix=bt2020nc:master-display=G(13250,34500)B(7500,3000)R(34000,16000)WP(15635,16450)L(10000000,1):max-cll=1000,400" \
      -tag:v hvc1 \
      "$HDR_1080P24_CLIP"
  fi
fi

run_case() {
  local label="$1" renderer="$2" hwdec="$3" hdr="$4" clip="$5" cache="$6" stress="$7" extra_env="${8:-}" vf="${9:-$VF_SPEC}"
  local line
  if [[ -n "$extra_env" ]]; then
    line=$(env $extra_env "$BIN" "$renderer" "$hwdec" "$hdr" "$clip" "$cache" "$stress" "$DURATION" "$vf" | grep '^RESULT|' || echo "RESULT|FAILED")
  else
    line=$("$BIN" "$renderer" "$hwdec" "$hdr" "$clip" "$cache" "$stress" "$DURATION" "$vf" | grep '^RESULT|' || echo "RESULT|FAILED")
  fi
  python3 - "$label" "$line" << 'PY'
import sys
label, line = sys.argv[1], sys.argv[2]
if "FAILED" in line:
    print(f"| {label} | FAILED | - | - | - | - | - | - | - |")
    sys.exit(0)
kv = dict(p.split("=", 1) for p in line.split("|")[1:] if "=" in p)
print(f"| {label} | {kv.get('hwdec','-')} | {kv.get('init_ms','-')} ms | {kv.get('first_ms','-')} ms | {kv.get('vf_fps','-')} | {kv.get('disp_fps','-')} | {kv.get('drops','-')} | {kv.get('cpu_pct','-')}% | {kv.get('peak_mib','-')} MiB |")
PY
}

echo ""
echo "| Scenario | Active HWDec | Init | First Frame | Avg VF FPS | Display FPS | Drops | CPU | Peak Mem |"
echo "| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |"

if [[ "$AI_SUITE" == "1" ]]; then
  rm -rf "$CACHE_HDR" && mkdir -p "$CACHE_HDR"
  TARGET="${CUSTOM_INPUT:-$HDR_1080P24_CLIP}"
  run_case "HDR10 AI · gpu-next + Apple FI 2x"      gpu-next auto 1 "$TARGET" "$CACHE_HDR" 0 "" "@iive-fi:iive-apple=mode=fi:factor=2x:quality=normal"
  run_case "HDR10 AI · OpenGL EDR + Apple FI 2x"    opengl   auto 1 "$TARGET" ""           0 "" "@iive-fi:iive-apple=mode=fi:factor=2x:quality=normal"
  run_case "HDR10 AI · gpu-next + MetalFX 2x SR"    gpu-next auto 1 "$TARGET" "$CACHE_HDR" 0 "" "@iive-sr:iive-apple=mode=metalfx:scale=2.0"
  run_case "HDR10 AI · OpenGL EDR + MetalFX 2x SR"  opengl   auto 1 "$TARGET" ""           0 "" "@iive-sr:iive-apple=mode=metalfx:scale=2.0"
  run_case "HDR10 AI · gpu-next + FSRCNNX Fast 2x"  gpu-next auto 1 "$TARGET" "$CACHE_HDR" 0 "" "@iive-sr:iive-fsrcnnx=tier=fast"
  run_case "HDR10 AI · OpenGL EDR + FSRCNNX Fast 2x" opengl  auto 1 "$TARGET" ""           0 "" "@iive-sr:iive-fsrcnnx=tier=fast"
  run_case "HDR10 AI · gpu-next + Fused Apple FI 2x + MetalFX 2x" gpu-next auto 1 "$TARGET" "$CACHE_HDR" 0 "" "@iive-fi:iive-apple=mode=fi:factor=2x:quality=normal:sr=metalfx:scale=2.0"
  run_case "HDR10 AI · gpu-next + Fused Apple FI 2x + FSRCNNX Fast 2x" gpu-next auto 1 "$TARGET" "$CACHE_HDR" 0 "" "@iive-fi:iive-apple=mode=fi:factor=2x:quality=normal:sr=fsrcnnx8:scale=2.0"
elif [[ -n "$CUSTOM_INPUT" ]]; then
  rm -rf "$CACHE_HDR" && mkdir -p "$CACHE_HDR"
  run_case "Custom · gpu-next (cold, hwdec=auto)" gpu-next auto 1 "$CUSTOM_INPUT" "$CACHE_HDR" 0
  run_case "Custom · gpu-next (warm, hwdec=auto)" gpu-next auto 1 "$CUSTOM_INPUT" "$CACHE_HDR" 0
  run_case "Custom · OpenGL EDR (hwdec=auto)"     opengl   auto 1 "$CUSTOM_INPUT" ""           0
  run_case "Custom · gpu-next Resize Stress (MTL_DEBUG)" gpu-next auto 1 "$CUSTOM_INPUT" "$CACHE_HDR" 1 "MTL_DEBUG_LAYER=1"
else
  rm -rf "$CACHE_SDR" "$CACHE_HDR" && mkdir -p "$CACHE_SDR" "$CACHE_HDR"
  run_case "1080p60 SDR · gpu-next (cold, SW)"    gpu-next no   0 "$SDR_CLIP" "$CACHE_SDR" 0
  run_case "1080p60 SDR · gpu-next (warm, SW)"    gpu-next no   0 "$SDR_CLIP" "$CACHE_SDR" 0
  run_case "1080p60 SDR · OpenGL (SW)"            opengl   no   0 "$SDR_CLIP" ""           0
  run_case "1080p60 SDR · gpu-next (warm, HW)"    gpu-next auto 0 "$SDR_CLIP" "$CACHE_SDR" 0
  run_case "1080p60 SDR · OpenGL (HW)"            opengl   auto 0 "$SDR_CLIP" ""           0
  run_case "4K60 HDR10 · gpu-next (cold, SW)"     gpu-next no   1 "$HDR_CLIP" "$CACHE_HDR" 0
  run_case "4K60 HDR10 · gpu-next (warm, SW)"     gpu-next no   1 "$HDR_CLIP" "$CACHE_HDR" 0
  run_case "4K60 HDR10 · OpenGL EDR (SW)"         opengl   no   1 "$HDR_CLIP" ""           0
  run_case "4K60 HDR10 · gpu-next (warm, HW)"     gpu-next auto 1 "$HDR_CLIP" "$CACHE_HDR" 0
  run_case "4K60 HDR10 · OpenGL EDR (HW)"         opengl   auto 1 "$HDR_CLIP" ""           0
  run_case "4K60 HDR10 · gpu-next Resize (MTL_DEBUG)" gpu-next auto 1 "$HDR_CLIP" "$CACHE_HDR" 1 "MTL_DEBUG_LAYER=1"
  run_case "4K60 HDR10 · OpenGL EDR Resize (MTL_DEBUG)" opengl auto 1 "$HDR_CLIP" ""           1 "MTL_DEBUG_LAYER=1"
fi
