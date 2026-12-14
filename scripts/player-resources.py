#!/usr/bin/env python3
"""Bundle shader models, license notices and app icon resources."""
from pathlib import Path
import sys, shutil, os, subprocess

root = Path(__file__).resolve().parents[1]
app_resources = Path(sys.argv[1])

# 1. Shaders
shaders_dir = app_resources / 'Shaders'
shaders_dir.mkdir(parents=True, exist_ok=True)
for channels in (8, 16):
    name = f'FSRCNNX_x2_{channels}-0-4-1.glsl'
    shader_path = root / 'plugin/shaders' / name
    if shader_path.exists():
        shader = shader_path.read_text()
        shader = shader.replace('//!DESC ', f'//!DESC IIVE FSRCNNX {channels} / ')
        (shaders_dir / name).write_text(shader)
for shader_name in ('IIVE_Anime_LineArt_x2.glsl', 'IIVE_Anime_Fidelity_x2.glsl', 'IIVE_Anime_Deblock.glsl', 'IIVE_CfL_Chroma.glsl', 'IIVE_Anime_Color_Restore.glsl', 'IIVE_EDR_Highlight_Boost.glsl'):
    shader_src = root / 'plugin/shaders' / shader_name
    if shader_src.exists():
        shutil.copy2(shader_src, shaders_dir / shader_src.name)

# 2. Core ML models (Vintage Anime Neural 2x ANE + Bilateral Grid Color/HDR ANE)
models_dir = app_resources / 'Models'
models_dir.mkdir(parents=True, exist_ok=True)
for name in ('fsrcnnx8_fp16.bin', 'fsrcnnx16_fp16.bin', 'weights_manifest.json'):
    (models_dir / name).unlink(missing_ok=True)

for model_stem in ('animesr-span-x2', 'bilateral-color-ane'):
    model_src = root / f'build/models/{model_stem}.mlpackage'
    if not model_src.is_dir():
        continue
    dst_mlmodelc = models_dir / f'{model_stem}.mlmodelc'
    dst_mlpackage = models_dir / f'{model_stem}.mlpackage'
    compiled_ok = False
    try:
        if dst_mlmodelc.exists():
            shutil.rmtree(dst_mlmodelc)
        res = subprocess.run(
            ['xcrun', 'coremlcompiler', 'compile', str(model_src), str(models_dir)],
            capture_output=True, text=True, check=False
        )
        compiled_ok = (res.returncode == 0 and dst_mlmodelc.is_dir())
    except Exception:
        compiled_ok = False
    if compiled_ok:
        if dst_mlpackage.exists():
            shutil.rmtree(dst_mlpackage)
    else:
        if dst_mlpackage.exists():
            shutil.rmtree(dst_mlpackage)
        shutil.copytree(model_src, dst_mlpackage)

# 3. Licenses
for name in ('LICENSE', 'THIRD-PARTY.md', 'LittleCMS-LICENSE', 'MSAL-LICENSE'):
    license_path = root / name
    if license_path.exists():
        shutil.copy2(license_path, app_resources / name)

# 4. AppIcon (AppIcon.icns & AppIcon.icon)
app_icon_icns = root / 'AppIcon.icns'
if app_icon_icns.exists():
    shutil.copy2(app_icon_icns, app_resources / 'AppIcon.icns')

app_icon_bundle = root / 'AppIcon.icon'
if app_icon_bundle.exists():
    dst_bundle = app_resources / 'AppIcon.icon'
    if dst_bundle.exists():
        shutil.rmtree(dst_bundle)
    shutil.copytree(app_icon_bundle, dst_bundle)

# 4b. Ensure MSAL.framework and SwiftPM resource bundles are embedded for direct Xcode (⌘R) runs
app_contents = app_resources.parent
frameworks_dir = app_contents / 'Frameworks'
frameworks_dir.mkdir(parents=True, exist_ok=True)
build_products_dir = app_contents.parent.parent
msal_candidates = [
    build_products_dir / 'MSAL.framework',
    build_products_dir / 'PackageFrameworks/MSAL.framework',
    root / 'build/Xcode/SourcePackages/artifacts/microsoft-authentication-library-for-objc/MSAL/MSAL.xcframework/macos-arm64_x86_64/MSAL.framework',
]
dst_msal = frameworks_dir / 'MSAL.framework'
for candidate in msal_candidates:
    if candidate.exists():
        if not dst_msal.exists():
            shutil.copytree(candidate, dst_msal, symlinks=True)
        identity = os.environ.get('EXPANDED_CODE_SIGN_IDENTITY') or '-'
        subprocess.run(['codesign', '--force', '--sign', identity, '--timestamp=none', str(dst_msal)], check=False)
        break

for bundle_rel in (
    'native/RIFEBackend/.build/release/RifeMetal_RifeMetal.bundle',
    'native/RIFEBackend/.build/release/RifeMetal_RifeMetalCore.bundle',
    'native/FSRCNNXMetal/.build/release/FSRCNNXMetal_FSRCNNXMetal.bundle',
):
    src_bundle = root / bundle_rel
    if src_bundle.is_dir():
        shutil.copytree(src_bundle, app_resources / src_bundle.name, dirs_exist_ok=True)

# 5. Patch generated Info.plist if present
info_plist = app_resources.parent / 'Info.plist'
if info_plist.exists():
    import plistlib
    try:
        with open(info_plist, 'rb') as f:
            data = plistlib.load(f)
        data['CFBundleIconFile'] = 'AppIcon'
        data['CFBundleIconName'] = 'AppIcon'
        with open(info_plist, 'wb') as f:
            plistlib.dump(data, f)
    except Exception:
        pass
