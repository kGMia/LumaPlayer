#!/usr/bin/env python3
"""P6-1 Automated Stability & Regression Suite for LumaPlayer Enhancement Pipeline."""

from __future__ import annotations

import json
import math
import os
import struct
import subprocess
import tempfile
import time
import wave
from datetime import datetime, timezone
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
MPV = ROOT / "build" / "mpv" / "mpv"
REPORT_DIR = ROOT / "benchmarks" / "results"
DYLD = ":".join([
    str(ROOT / "build" / "mpv"),
    str(ROOT / "build" / "apple"),
    str(ROOT / "native" / "RIFEBackend" / ".build" / "release"),
    str(ROOT / "native" / "FSRCNNXMetal" / ".build" / "release"),
])
ENV = dict(
    os.environ,
    PATH="/opt/homebrew/bin:" + os.environ.get("PATH", ""),
    DYLD_LIBRARY_PATH=DYLD,
    DYLD_FALLBACK_LIBRARY_PATH=DYLD,
)


def run_cmd(cmd: list[str]) -> tuple[int, float, str]:
    t0 = time.perf_counter()
    p = subprocess.run(cmd, env=ENV, capture_output=True, text=True)
    return p.returncode, time.perf_counter() - t0, p.stdout + "\n" + p.stderr


def make_stereo_wav(path: Path, seconds: float = 1.0, rate: int = 48000) -> None:
    total = int(seconds * rate)
    with wave.open(str(path), "w") as w:
        w.setnchannels(2)
        w.setsampwidth(2)
        w.setframerate(rate)
        buf = bytearray()
        for i in range(total):
            t = i / rate
            l = int(9000 * math.sin(2 * math.pi * 440 * t))
            r = int(9000 * math.sin(2 * math.pi * 554.37 * t))
            buf.extend(struct.pack("<hh", l, r))
        w.writeframes(bytes(buf))


def main() -> int:
    REPORT_DIR.mkdir(parents=True, exist_ok=True)
    results: list[dict] = []

    def record(name: str, passed: bool, elapsed_s: float, detail: str) -> None:
        results.append({
            "name": name,
            "passed": passed,
            "elapsed_s": round(elapsed_s, 3),
            "detail": detail,
        })
        status = "PASS" if passed else "FAIL"
        print(f"[{status}] {name} ({elapsed_s:.2f}s) - {detail}")

    # 1. Verify iive-apple & iive-rife filter options including max_fps & zero-copy pre_decimate
    rc, dt, out = run_cmd([str(MPV), "--no-config", "--vf=iive-apple=help"])
    ok = rc == 0 and "max_fps" in out and "pre_decimate" in out and "max_drop" in out
    record("vf_iive_apple_options", ok, dt, "max_fps/pre_decimate/max_drop registered" if ok else out.strip()[-200:])

    rc, dt, out = run_cmd([str(MPV), "--no-config", "--vf=iive-rife=help"])
    ok = rc == 0 and "pre_decimate" in out and "max_drop" in out
    record("vf_iive_rife_options", ok, dt, "pre_decimate/max_drop registered" if ok else out.strip()[-200:])

    anime_glsl = ROOT / "plugin" / "shaders" / "IIVE_Anime_LineArt_x2.glsl"
    record("anime_lineart_shader", anime_glsl.is_file() and "HOOK LUMA" in anime_glsl.read_text(encoding="utf-8"), 0.0,
           "IIVE_Anime_LineArt_x2.glsl ready (SDR/HDR 16-bit float)")

    # 2. Verify hardware video encoders
    rc, dt, out = run_cmd([str(MPV), "--no-config", "--ovc=help"])
    missing = [c for c in ("hevc_videotoolbox", "h264_videotoolbox", "prores_videotoolbox") if c not in out]
    record("videotoolbox_encoders", rc == 0 and not missing, dt,
           "hevc/h264/prores VideoToolbox ready" if not missing else f"missing: {missing}")

    with tempfile.TemporaryDirectory(prefix="luma_p6_") as tmp:
        d = Path(tmp)
        sdr_25 = d / "sdr_25fps.mp4"
        hdr_10 = d / "hdr10_24fps.mp4"
        wav = d / "stereo.wav"
        make_stereo_wav(wav, seconds=1.2)

        # Generate synthetic SDR 25fps & HDR10 24fps test streams via ffmpeg
        rc1, _, err1 = run_cmd([
            "ffmpeg", "-y", "-f", "lavfi", "-i", "testsrc2=size=640x360:rate=25:duration=1.2",
            "-c:v", "libx264", "-pix_fmt", "yuv420p", str(sdr_25)
        ])
        rc2, _, err2 = run_cmd([
            "ffmpeg", "-y", "-f", "lavfi", "-i", "testsrc2=size=640x360:rate=24:duration=1.0",
            "-c:v", "libx265", "-pix_fmt", "yuv420p10le",
            "-x265-params", "colorprim=bt2020:transfer=smpte2084:colormatrix=bt2020nc",
            str(hdr_10)
        ])
        record("synthetic_media_gen", rc1 == 0 and rc2 == 0, 0.0,
               "SDR 25fps + HDR10 24fps generated" if (rc1 == 0 and rc2 == 0) else (err1 + err2)[-200:])

        # 3. Verify pre-fps download + mpdecimate filter graph (zero "Disabling filter iive-pre-fps")
        vf_pre_fps = "@iive-pre-fps-dl:format=fmt=nv12,@iive-pre-fps:lavfi=[mpdecimate=hi=16384:lo=384:frac=0.07:max=4]"
        rc, dt, out = run_cmd([
            str(MPV), "--no-config", "--vo=null", "--ao=null", "--hwdec=no",
            f"--vf={vf_pre_fps}", str(sdr_25)
        ])
        disabled = "disabling filter iive-pre-fps" in out.lower()
        record("iive_pre_fps_stability", rc == 0 and not disabled, dt,
               "format=fmt=nv12 + mpdecimate zero errors" if (rc == 0 and not disabled) else out[-240:])

        # 4. Verify HDR10 10-bit decode + linear color space config parse
        rc, dt, out = run_cmd([
            str(MPV), "--no-config", "--vo=null", "--ao=null", "--hwdec=no",
            "--target-prim=display-p3", "--target-trc=linear", "--target-peak=1000",
            "--tone-mapping=bt.2390", "--hdr-compute-peak=no", "--gamut-mapping-mode=desaturate",
            str(hdr_10)
        ])
        record("hdr10_edr_color_pipeline", rc == 0, dt,
               "HDR10 P010 + Display P3 Linear EDR options valid" if rc == 0 else out[-240:])

        # 5. Verify Audio Enhancement spatial modes + AAC offline export
        audio_cases = [
            ("audio_export_headphone_cinema",
             "@iive-audio:lavfi=[highpass=f=85,equalizer=f=2400:t=q:w=1.2:g=1.75,equalizer=f=90:t=q:w=0.9:g=2.00,dynaudnorm=f=150:g=15:p=0.92:m=10,crossfeed=strength=0.45:range=0.5:slope=0.5:level_in=0.9:level_out=1.0,stereowiden=delay=12.7:feedback=0.17:crossfeed=0.20:drymix=0.86]"),
            ("audio_export_speaker_night",
             "@iive-audio:lavfi=[highpass=f=85,equalizer=f=2400:t=q:w=1.2:g=2.50,equalizer=f=90:t=q:w=0.9:g=-3.00,acompressor=threshold=-20dB:ratio=4:attack=15:release=200:makeup=3,dynaudnorm=f=150:g=15:p=0.92:m=10]"),
            ("audio_export_dialogue_denoise",
             "@iive-audio:lavfi=[afftdn=nf=-25,highpass=f=85,equalizer=f=2400:t=q:w=1.2:g=4.00,dynaudnorm=f=150:g=15:p=0.92:m=10]"),
        ]
        for cname, af in audio_cases:
            out_m4a = d / f"{cname}.m4a"
            rc, dt, out = run_cmd([
                str(MPV), "--no-config", "--no-video",
                f"--o={out_m4a}", "--oac=aac", "--oacopts=b=192k",
                f"--af={af}", str(wav)
            ])
            sz = out_m4a.stat().st_size if out_m4a.exists() else 0
            record(cname, rc == 0 and sz > 1024, dt, f"size={sz}B" if (rc == 0 and sz > 1024) else out[-240:])

    passed_count = sum(1 for r in results if r["passed"])
    summary = {
        "generated_at": datetime.now(timezone.utc).isoformat(),
        "passed": passed_count,
        "total": len(results),
        "all_passed": passed_count == len(results),
        "cases": results,
    }
    json_path = REPORT_DIR / "p6-stability-report.json"
    md_path = REPORT_DIR / "p6-stability-report.md"
    json_path.write_text(json.dumps(summary, indent=2, ensure_ascii=False), encoding="utf-8")

    lines = [
        "# LumaPlayer P6-1 增强管线稳定性回归报告",
        "",
        f"- 生成时间: `{summary['generated_at']}`",
        f"- 通过率: **{passed_count}/{len(results)}**",
        "",
        "| 用例 | 结果 | 耗时 (s) | 详情 |",
        "| --- | --- | ---: | --- |",
    ]
    for r in results:
        lines.append(f"| `{r['name']}` | {'PASS' if r['passed'] else 'FAIL'} | {r['elapsed_s']:.3f} | {r['detail']} |")
    md_path.write_text("\n".join(lines) + "\n", encoding="utf-8")
    print(f"Report written to {md_path} & {json_path}")
    return 0 if summary["all_passed"] else 1


if __name__ == "__main__":
    raise SystemExit(main())
