#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
export PATH="/opt/homebrew/bin:$PATH"
export MACOSX_DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET:-26.0}"
if [[ -z "${DEVELOPER_DIR:-}" || ! -d "${DEVELOPER_DIR}" ]]; then
  if [[ -d "/Applications/Xcode.app/Contents/Developer" ]]; then
    export DEVELOPER_DIR="/Applications/Xcode.app/Contents/Developer"
  elif [[ -d "/Library/Developer/CommandLineTools" ]]; then
    export DEVELOPER_DIR="/Library/Developer/CommandLineTools"
  fi
fi
export CLANG_MODULE_CACHE_PATH="$PWD/.cache/clang"
# Dependencies: meson ninja pkgconf ffmpeg libass libplacebo (>=7.387.0) libcurl lcms2.
# Optional (enabled automatically when installed): vulkan shaderc molten-vk (for vo=gpu-next Metal backend).
VK_REGISTRY="/opt/homebrew/share/vulkan/registry/vk.xml"
ENABLE_VULKAN=0
if pkg-config --exists vulkan shaderc 2>/dev/null && [[ -f "$VK_REGISTRY" ]]; then
  ENABLE_VULKAN=1
fi

if [[ -d "$PWD/build/deps/lib/pkgconfig" ]]; then
  export PKG_CONFIG_PATH="$PWD/build/deps/lib/pkgconfig${PKG_CONFIG_PATH:+:$PKG_CONFIG_PATH}"
fi
NEED_LP_BUILD=0
if ! pkg-config --atleast-version=7.387.0 libplacebo 2>/dev/null; then
  NEED_LP_BUILD=1
elif [[ "$ENABLE_VULKAN" -eq 1 ]] && ! grep -q '#define PL_HAVE_VULKAN 1' "$PWD/build/deps/include/libplacebo/config.h" 2>/dev/null; then
  NEED_LP_BUILD=1
fi

if [[ "$NEED_LP_BUILD" -eq 1 ]]; then
  lp_src="$PWD/.research/libplacebo"
  if [[ ! -d "$lp_src/.git" ]]; then
    git clone --depth=1 https://github.com/haasn/libplacebo.git "$lp_src"
    git -C "$lp_src" submodule update --init --depth=1 \
      3rdparty/fast_float 3rdparty/glad 3rdparty/jinja 3rdparty/markupsafe
  fi
  for lp_patch in "$PWD"/patches/libplacebo/*.patch; do
    [[ -f "$lp_patch" ]] || continue
    if ! git -C "$lp_src" apply --reverse --check "$lp_patch" 2>/dev/null; then
      git -C "$lp_src" apply "$lp_patch"
    fi
  done
  LP_VK_ARGS=(-Dvulkan=disabled -Dshaderc=disabled)
  if [[ "$ENABLE_VULKAN" -eq 1 ]]; then
    LP_VK_ARGS=(-Dvulkan=enabled -Dshaderc=enabled "-Dvulkan-registry=$VK_REGISTRY")
  fi
  LP_SETUP_ARGS=(setup)
  if [[ -d "$PWD/build/libplacebo-build/meson-private" ]]; then
    LP_SETUP_ARGS=(setup --wipe)
  fi
  meson "${LP_SETUP_ARGS[@]}" "$PWD/build/libplacebo-build" "$lp_src" \
    --prefix="$PWD/build/deps" --buildtype=release --default-library=static \
    "${LP_VK_ARGS[@]}" -Dd3d11=disabled -Dopengl=enabled \
    -Dlcms=enabled -Dglslang=disabled \
    -Ddemos=false -Dtests=false -Dbench=false -Dfuzz=false
  meson compile -C "$PWD/build/libplacebo-build"
  meson install -C "$PWD/build/libplacebo-build"
  export PKG_CONFIG_PATH="$PWD/build/deps/lib/pkgconfig${PKG_CONFIG_PATH:+:$PKG_CONFIG_PATH}"
fi

src="$PWD/.research/mpv-native"
if [[ ! -d "$src/.git" ]]; then
  git clone --branch v0.42.0 --depth=1 https://github.com/mpv-player/mpv.git "$src"
fi
scripts/build-native.sh
scripts/build-apple.sh
python3 scripts/prepare-mpv.py "$src"

MPV_VK_ARGS=()
if [[ "$ENABLE_VULKAN" -eq 1 ]]; then
  MPV_VK_ARGS=(-Dvulkan=enabled -Dvideotoolbox-pl=enabled)
fi
# Discard cached meson state when reconfiguring across mpv/Homebrew upgrades.
if [[ -d build/mpv/meson-private ]]; then
  meson setup --wipe build/mpv "$src" --buildtype=release \
    -Dauto_features=disabled -Dgpl=true -Dlibmpv=true -Dcplayer=true \
    -Dgl=enabled -Dplain-gl=enabled -Dcoreaudio=enabled -Davfoundation=enabled -Dswift-build=disabled \
    -Dlcms2=enabled -Dlibcurl=enabled -Dcocoa=disabled -Dgl-cocoa=disabled -Dvideotoolbox-gl=enabled \
    "${MPV_VK_ARGS[@]}" -Diive-root="$PWD"
else
  meson setup build/mpv "$src" --buildtype=release \
    -Dauto_features=disabled -Dgpl=true -Dlibmpv=true -Dcplayer=true \
    -Dgl=enabled -Dplain-gl=enabled -Dcoreaudio=enabled -Davfoundation=enabled -Dswift-build=disabled \
    -Dlcms2=enabled -Dlibcurl=enabled -Dcocoa=disabled -Dgl-cocoa=disabled -Dvideotoolbox-gl=enabled \
    "${MPV_VK_ARGS[@]}" -Diive-root="$PWD"
fi
meson compile -C build/mpv
clang -Wno-deprecated-declarations -I "$src/include" scripts/render-smoke.c \
  build/mpv/libmpv.2.dylib -Wl,-rpath,"$PWD/build/mpv" -framework OpenGL -o build/render-smoke
echo "Built $PWD/build/mpv/mpv ($(./build/mpv/mpv --version | head -n 1), vulkan=$ENABLE_VULKAN)"
