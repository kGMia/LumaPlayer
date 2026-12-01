#!/usr/bin/env python3
"""Automated real-device FI comparison runner for LumaPlayer (Apple FRC vs RIFE Metal).

Usage (outside sandbox, e.g. macOS Terminal):
  python3 benchmarks/run_real_device_fi_bench.py --clips-dir /tmp/iive_bench_clips --out benchmarks/results/fi-real-device.md

Drives the built Luma Player.app with --input and --metrics <jsonl> for each scenario
and summarizes real GPU processing_ms, p95_processing_ms, gpu_span_ms, frame drops,
and synthesis ratios without modifying user preferences.
"""
import argparse
import json
import subprocess
import sys
import tempfile
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
DEFAULT_APP = ROOT / "build/Luma Player.app/Contents/MacOS/Luma Player"

SCENARIOS = [
    ("Clip E (1080p24+字幕条)", "clip_e_1080p_pan.mp4"),
    ("Clip F (HDR10 PQ P010)", "clip_f_hdr10_pq.mp4"),
    ("Clip G (BT.601+sRGB)", "clip_g_bt601_srgb.mp4"),
    ("Clip H (多切场+黑场静止)", "clip_h_cuts_static.mp4"),
    ("Clip I (闪白+淡入淡出)", "clip_i_flash_fade.mp4"),
]

MODES = [
    ("Apple FRC Normal 4×", ["--fi", "apple", "--apple-fi-factor", "4", "--apple-fi-quality", "normal", "--sr", "off"]),
    ("Apple FRC Quality 4×", ["--fi", "apple", "--apple-fi-factor", "4", "--apple-fi-quality", "quality", "--sr", "off"]),
    ("RIFE Fast 4×", ["--fi", "rife", "--fps", "4x", "--tier", "fast", "--sr", "off"]),
    ("RIFE Balanced 4×", ["--fi", "rife", "--fps", "4x", "--tier", "balanced", "--sr", "off"]),
]


def summarize_jsonl(path: Path, stage: str) -> dict:
    records = [json.loads(line) for line in path.read_text().splitlines() if line.strip()]
    active = [r for r in records if isinstance(r.get(stage), dict) and r[stage].get("state") in ("active", "finished", "duplicate-hold", "scene-cut-hold")]
    if not active:
        last = records[-1].get(stage) if records and isinstance(records[-1].get(stage), dict) else {}
        return {"state": last.get("state", "no-data"), "p50_ms": None, "p95_ms": None, "gpu_ms": None, "drops": None, "synth": 0, "emitted": 0}
    last = active[-1][stage]
    drops = [r.get("frame-drop-count") for r in active if isinstance(r.get("frame-drop-count"), (int, float))]
    drop_delta = int(drops[-1] - drops[0]) if len(drops) >= 2 else 0
    return {
        "state": last.get("state"),
        "backend": last.get("backend") or last.get("input_path"),
        "p50_ms": last.get("p50_processing_ms"),
        "p95_ms": last.get("p95_processing_ms"),
        "gpu_ms": last.get("gpu_span_ms"),
        "drops": drop_delta,
        "synth": int(last.get("generated", 0) or 0),
        "emitted": int(last.get("emitted", 0) or 0),
    }


def run_case(app_bin: Path, clip: Path, extra_args: list[str], stage: str, duration: float) -> dict:
    with tempfile.TemporaryDirectory(prefix="luma-fi-bench-") as tmp:
        metrics = Path(tmp) / "metrics.jsonl"
        cmd = [str(app_bin), "--input", str(clip), "--mute", "--metrics", str(metrics), *extra_args]
        proc = subprocess.Popen(cmd, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        try:
            time.sleep(duration)
        finally:
            proc.terminate()
            try:
                proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                proc.kill()
                proc.wait()
        if not metrics.exists():
            return {"state": "no-metrics", "p50_ms": None, "p95_ms": None, "gpu_ms": None, "drops": None, "synth": 0, "emitted": 0}
        return summarize_jsonl(metrics, stage)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", type=Path, default=DEFAULT_APP)
    parser.add_argument("--clips-dir", type=Path, default=Path("/tmp/iive_bench_clips"))
    parser.add_argument("--duration", type=float, default=6.0)
    parser.add_argument("--out", type=Path, default=None)
    args = parser.parse_args()
    if not args.app.exists():
        sys.exit(f"App binary not found: {args.app}")
    lines = [
        "# LumaPlayer 真机 GPU 4× 插帧实测汇总",
        "",
        "| 场景 | 模式 | 状态 | P50 (ms) | P95 (ms) | GPU Span (ms) | 掉帧 | 合成/总帧 |",
        "| --- | --- | --- | ---: | ---: | ---: | ---: | ---: |",
    ]
    for label, fname in SCENARIOS:
        clip = args.clips_dir / fname
        if not clip.exists():
            continue
        for mode_name, extra in MODES:
            stage = "iive-rife" if "--fi" in extra and extra[extra.index("--fi") + 1] == "rife" else "iive-fi"
            res = run_case(args.app, clip, extra, stage, args.duration)
            lines.append(
                f"| {label} | {mode_name} | {res['state']} | {res['p50_ms'] or '-'} | {res['p95_ms'] or '-'} | {res['gpu_ms'] or '-'} | {res['drops'] if res['drops'] is not None else '-'} | {res['synth']}/{res['emitted']} |"
            )
    report = "\n".join(lines) + "\n"
    if args.out:
        args.out.parent.mkdir(parents=True, exist_ok=True)
        args.out.write_text(report)
        print(f"Wrote {args.out}")
    else:
        print(report)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
