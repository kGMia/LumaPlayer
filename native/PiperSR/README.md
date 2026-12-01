# PiperSR continuous-video prototype

Independent Swift package; not integrated into Luma Player. Uses the pinned model from `scripts/prepare-pipersr.py` (CC BY 4.0; see `vendor/pipersr`). No upstream Python inference code is incorporated.

```sh
python3 scripts/prepare-pipersr.py
bash scripts/build-pipersr.sh
native/PiperSR/.build/release/luma-piper-stream \
  .research/pipersr-video/PiperSR_2x_video_720p.mlpackage \
  INPUT.mp4 NEW_OUTPUT.mov NEW_REPORT.json
```

Optional final `--fsrcnnx` selects FSRCNNX8 for a same-source comparison; `--cpu-output` instead selects the vImage reference conversion. Outputs must not exist. The prototype processes at most 48 frames, accepts unrotated tagged BT.709 SDR 640×360 or 1280×720 for PiperSR, preserves PTS, and produces a **video-only** H.264 MOV. AVFoundation container support applies. No original file is changed. Open `Package.swift` in Xcode to inspect/build.

PiperSR uses GPU Core ML, reusable Float32 RGB tensors, explicit BT.709↔sRGB Core Image transforms, Metal output conversion (one explicit copy into a reusable shared buffer; not zero-copy Core ML access) and a six-buffer output pool. FSRCNNX uses NV12 directly and a 12-buffer pool; when the encoder retains buffers, the prototype clears idle caches and retries with a ten-second deadline, without increasing the pool. Retries are recorded. Low-delay encoding disables frame reordering.

Measurements exclude model setup from stream wall time and the first three frames from stage statistics. Whole-stream throughput includes warmup and encoder drain. Neither measurement proves display frame rate or audio synchronization. See `docs/pipersr-evaluation-20261117.md` for results and limitations.

Targeted converter checks: `swift test --package-path native/PiperSR -c release --filter MetalTensorOutputTests`. CPU and Metal retain the same Core Image color transforms. Results: `benchmarks/measurements/pipersr-metal-20261119.json`.

## Visual review

Generate a local review page, a looping three-column crop video, and PNGs from
existing **same-source** outputs (left: Lanczos source; middle: FSRCNNX8; right:
PiperSR):

```sh
python3 benchmarks/compare_pipersr_video.py SOURCE.mp4 FSRCNNX.mov PIPER.mov NEW_REVIEW_DIR
```

The tool requires FFmpeg, checks BT.709 tags, 2× dimensions and matching PTS,
records input hashes, and refuses to overwrite an existing directory. Use
`--crop 640 --x 960 --y 400` to choose detail in enhanced-image coordinates.
Default is a centered 640-pixel square, 48 frames; maximum 120. Each crop retains
its output pixel resolution. The review movie adds H.264 CRF12 encoding; PNGs
avoid that extra generation, but the input model exports are already lossy.
Inspect fine texture, edge halos, noise amplification and temporal flicker.
No perceptual quality or temporal stability score is inferred without ground truth.
