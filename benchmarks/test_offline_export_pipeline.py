#!/usr/bin/env python3
"""End-to-end offline export & audio/video enhancement regression test for LumaPlayer."""

import math
import os
import struct
import subprocess
import tempfile
import time
import wave
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
MPV = ROOT / "build" / "mpv" / "mpv"
DYLD = ":".join([
    str(ROOT / "build" / "mpv"),
    str(ROOT / "build" / "apple"),
    str(ROOT / "build" / "rife"),
])


def make_test_wav(path: Path, seconds: float = 1.0, rate: int = 48000) -> None:
    total = int(seconds * rate)
    with wave.open(str(path), "w") as w:
        w.setnchannels(2)
        w.setsampwidth(2)
        w.setframerate(rate)
        frames = bytearray()
        for i in range(total):
            t = i / rate
            l = int(9000 * math.sin(2 * math.pi * 440 * t))
            r = int(9000 * math.sin(2 * math.pi * 554.37 * t))
            frames.extend(struct.pack("<hh", l, r))
        w.writeframes(bytes(frames))


def run_mpv_export(args: list[str], out_path: Path) -> tuple[int, float, str]:
    env = dict(os.environ, DYLD_LIBRARY_PATH=DYLD, DYLD_FALLBACK_LIBRARY_PATH=DYLD)
    t0 = time.perf_counter()
    p = subprocess.run([str(MPV)] + args, env=env, capture_output=True, text=True)
    dt = time.perf_counter() - t0
    return p.returncode, dt, p.stdout + "\n" + p.stderr


def main() -> int:
    if not MPV.exists():
        print(f"ERROR: mpv binary not found at {MPV}")
        return 1

    with tempfile.TemporaryDirectory(prefix="luma_export_test_") as tmp:
        tmp_dir = Path(tmp)
        wav = tmp_dir / "stereo_48k.wav"
        make_test_wav(wav, seconds=1.0)

        # 1. Audio Enhancement Spatial Modes (Headphone Crossfeed + Speaker Stereowiden) + AAC_AT Export
        cases = [
            (
                "audio_headphone_cinema",
                tmp_dir / "out_headphone.m4a",
                [
                    "--no-config", "--no-video",
                    f"--o={tmp_dir / 'out_headphone.m4a'}",
                    "--oac=aac", "--oacopts=b=192k",
                    "--af=@iive-audio:lavfi=[highpass=f=85,equalizer=f=2400:t=q:w=1.2:g=1.75,equalizer=f=90:t=q:w=0.9:g=2.00,dynaudnorm=f=150:g=15:p=0.92:m=10,crossfeed=strength=0.45:range=0.5:slope=0.5:level_in=0.9:level_out=1.0,stereowiden=delay=12.7:feedback=0.17:crossfeed=0.20:drymix=0.86]",
                    str(wav),
                ],
            ),
            (
                "audio_speaker_night",
                tmp_dir / "out_night.m4a",
                [
                    "--no-config", "--no-video",
                    f"--o={tmp_dir / 'out_night.m4a'}",
                    "--oac=aac", "--oacopts=b=192k",
                    "--af=@iive-audio:lavfi=[highpass=f=85,equalizer=f=2400:t=q:w=1.2:g=2.50,equalizer=f=90:t=q:w=0.9:g=-3.00,acompressor=threshold=-20dB:ratio=4:attack=15:release=200:makeup=3,dynaudnorm=f=150:g=15:p=0.92:m=10]",
                    str(wav),
                ],
            ),
            (
                "audio_dialogue_denoise",
                tmp_dir / "out_dialogue.m4a",
                [
                    "--no-config", "--no-video",
                    f"--o={tmp_dir / 'out_dialogue.m4a'}",
                    "--oac=aac", "--oacopts=b=192k",
                    "--af=@iive-audio:lavfi=[afftdn=nf=-25,highpass=f=85,equalizer=f=2400:t=q:w=1.2:g=4.00,dynaudnorm=f=150:g=15:p=0.92:m=10]",
                    str(wav),
                ],
            ),
        ]

        for name, out_file, args in cases:
            rc, dt, log = run_mpv_export(args, out_file)
            size = out_file.stat().st_size if out_file.exists() else 0
            print(f"[{name}] rc={rc} elapsed={dt:.2f}s size={size}B")
            if rc != 0 or size < 1024:
                print(log[-800:])
                return 1

        # 2. Verify encoders availability
        rc, _, enc_log = run_mpv_export(["--no-config", "--ovc=help"], tmp_dir / "unused")
        for codec in ("hevc_videotoolbox", "h264_videotoolbox", "prores_videotoolbox"):
            if codec not in enc_log:
                print(f"ERROR: missing encoder {codec}")
                return 1
        print("[encoders] hevc_videotoolbox, h264_videotoolbox, prores_videotoolbox verified")

    print("ALL OFFLINE EXPORT REGRESSION CHECKS PASSED")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
