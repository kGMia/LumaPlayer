#!/usr/bin/env python3
"""Prepare a dedicated mpv v0.42.0 checkout with Luma Player native filters and git patches."""
import pathlib
import shutil
import subprocess
import sys

EXPECTED_REV = "b0841e8c4d156b8403dc1876c4cbd9011eb583f3"  # mpv v0.42.0

COPIED_FILES = [
    ("native/mpv-filter/vf_iive_rife.c", "video/filter/vf_iive_rife.c"),
    ("native/mpv-filter/vf_iive_apple.c", "video/filter/vf_iive_apple.c"),
    ("native/mpv-filter/iive_queue_budget.h", "video/filter/iive_queue_budget.h"),
    ("native/mpv-filter/iive_preroll.h", "video/filter/iive_preroll.h"),
    ("native/mpv-filter/iive_surface.h", "video/filter/iive_surface.h"),
    ("native/mpv-filter/iive_surface.c", "video/filter/iive_surface.c"),
    ("native/mpv-filter/iive_temporal.h", "video/filter/iive_temporal.h"),
    ("native/mpv-filter/iive_latency.h", "video/filter/iive_latency.h"),
    ("native/mpv-filter/iive_profile.h", "video/filter/iive_profile.h"),
    ("native/mpv-filter/iive_latency.h", "video/decode/iive_latency.h"),
    ("native/mpv-filter/iive_profile.h", "video/decode/iive_profile.h"),
    ("native/mpv-filter/af_iive_captions.c", "audio/filter/af_iive_captions.c"),
    ("native/mpv-filter/iive_dovi.h", "video/out/gpu/iive_dovi.h"),
    ("native/RIFEBackend/include/IIVERIFE.h", "video/filter/IIVERIFE.h"),
    ("native/AppleBackend/IIVEApple.h", "video/filter/IIVEApple.h"),
    ("native/FSRCNNXMetal/include/IIVEFSR.h", "video/filter/IIVEFSR.h"),
]


def apply_patch_idempotent(src: pathlib.Path, patch: pathlib.Path) -> None:
    already = subprocess.run(
        ["git", "-C", str(src), "apply", "--reverse", "--check", str(patch)],
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    )
    if already.returncode == 0:
        return
    subprocess.run(["git", "-C", str(src), "apply", str(patch)], check=True)


def main() -> None:
    if len(sys.argv) < 2:
        raise SystemExit("Usage: prepare-mpv.py <mpv-checkout-dir>")
    root = pathlib.Path(__file__).resolve().parents[1]
    src = pathlib.Path(sys.argv[1]).resolve()
    head = subprocess.check_output(["git", "-C", str(src), "rev-parse", "HEAD"], text=True).strip()
    if head != EXPECTED_REV:
        raise SystemExit(f"Unsupported mpv revision {head}; expected v0.42.0 ({EXPECTED_REV})")

    for rel_src, rel_dst in COPIED_FILES:
        dst = src / rel_dst
        dst.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(root / rel_src, dst)

    patch_dir = root / "patches/mpv"
    patches = sorted(patch_dir.glob("*.patch"))
    if not patches:
        raise SystemExit(f"No patches found in {patch_dir}")
    for patch in patches:
        apply_patch_idempotent(src, patch)

    print(f"Prepared mpv v0.42.0 checkout ({len(patches)} patches): {src}")


if __name__ == "__main__":
    main()
