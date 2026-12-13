#!/usr/bin/env python3
"""Export 2x_AniSD_AC_G6i2b_SPAN_190K to ANE-optimized Core ML (.mlpackage) and verify parity & latency."""
import hashlib
import json
import sys
import time
from pathlib import Path

import coremltools as ct
import numpy as np
import torch
import torch.nn as nn
import torch.nn.functional as F

ROOT = Path(__file__).resolve().parents[1]
DEFAULT_PTH = ROOT / "build/downloads/2x_AniSD_AC_G6i2b_SPAN_190K.pth"
EXPECTED_SHA256 = "8d4223495eb8c87d31c24a030370432d612708e4cac11e833a48563a71fa7f36"
DEFAULT_OUT = ROOT / "build/models/animesr-span-x2.mlpackage"

# Static enumerated shapes for zero-recompilation ANE execution across classic DVD, SD, 720p, and 1080p anime.
# Arbitrary frame dimensions are edge-padded to the tightest fitting bucket and cropped back after 2x SR.
BUCKETS_HW = [
    (480, 640),    # 4:3 NTSC DVD (640x480 -> 1280x960)
    (480, 864),    # 16:9 480p DVD (854x480 -> 1708x960)
    (576, 768),    # 4:3 PAL DVD (768x576 -> 1536x1152)
    (544, 960),    # 16:9 540p (960x540 -> 1920x1080)
    (720, 960),    # 4:3 720p remaster (960x720 -> 1920x1440)
    (720, 1280),   # 16:9 720p HD (1280x720 -> 2560x1440)
    (1080, 1920),  # 16:9 1080p FHD (1920x1080 -> 3840x2160)
]


class Conv3XC(nn.Module):
    def __init__(self, c_in: int, c_out: int, gain1: int = 2, s: int = 1, bias: bool = True):
        super().__init__()
        self.c_in = c_in
        self.c_out = c_out
        self.gain = gain1
        self.s = s
        self.has_bias = bias
        self.sk = nn.Conv2d(c_in, c_out, 1, padding=0, stride=s, bias=bias)
        self.conv = nn.Sequential(
            nn.Conv2d(c_in, c_in * gain1, 1, padding=0, bias=bias),
            nn.Conv2d(c_in * gain1, c_out * gain1, 3, stride=s, padding=0, bias=bias),
            nn.Conv2d(c_out * gain1, c_out, 1, padding=0, bias=bias),
        )
        self.eval_conv = nn.Conv2d(c_in, c_out, 3, padding=1, stride=s, bias=bias)

    def forward_unfused(self, x: torch.Tensor) -> torch.Tensor:
        pad = 1
        x_pad = F.pad(x, (pad, pad, pad, pad), mode="constant", value=0)
        return self.conv(x_pad) + self.sk(x)

    def compute_fused_params(self):
        # Fuse 1x1 -> 3x3 -> 1x1 into a single 3x3 conv, then add 1x1 skip at center.
        w0 = self.conv[0].weight.detach().double()  # (g*cin, cin, 1, 1)
        b0 = self.conv[0].bias.detach().double()
        w1 = self.conv[1].weight.detach().double()  # (g*cout, g*cin, 3, 3)
        b1 = self.conv[1].bias.detach().double()
        w2 = self.conv[2].weight.detach().double()  # (cout, g*cout, 1, 1)
        b2 = self.conv[2].bias.detach().double()
        wsk = self.sk.weight.detach().double()      # (cout, cin, 1, 1)
        bsk = self.sk.bias.detach().double()

        # Combine w1 (g*cout, g*cin, 3, 3) and w0 (g*cin, cin, 1, 1)
        w01 = torch.einsum("oihw,ic->ochw", w1, w0[:, :, 0, 0])
        # Bias b0 passes through w1 summed over spatial 3x3 (valid for zero-padded 3x3 interior;
        # note: at 1px border zero-padding omits b0 outside border, matching standard SPAN eval_conv).
        b01 = torch.einsum("oihw,i->o", w1, b0) + b1
        # Combine w2 (cout, g*cout, 1, 1) with w01
        w_fused = torch.einsum("po,ochw->pchw", w2[:, :, 0, 0], w01)
        b_fused = torch.einsum("po,o->p", w2[:, :, 0, 0], b01) + b2
        # Add 1x1 skip at center (1, 1)
        w_fused[:, :, 1, 1] += wsk[:, :, 0, 0]
        b_fused += bsk
        return w_fused.float(), b_fused.float()

    def forward(self, x: torch.Tensor) -> torch.Tensor:
        return self.eval_conv(x)


class SPAB(nn.Module):
    def __init__(self, in_channels: int, mid_channels: int = None, out_channels: int = None, bias: bool = True):
        super().__init__()
        mid_channels = mid_channels or in_channels
        out_channels = out_channels or in_channels
        self.c1_r = Conv3XC(in_channels, mid_channels, gain1=2, s=1, bias=bias)
        self.c2_r = Conv3XC(mid_channels, mid_channels, gain1=2, s=1, bias=bias)
        self.c3_r = Conv3XC(mid_channels, out_channels, gain1=2, s=1, bias=bias)
        self.act1 = nn.SiLU(inplace=False)
        self.act2 = nn.SiLU(inplace=False)

    def forward(self, x: torch.Tensor):
        out1 = self.c1_r(x)
        out1_a = self.act1(out1)
        out2 = self.c2_r(out1_a)
        out2_a = self.act2(out2)
        out3 = self.c3_r(out2_a)
        sim_att = torch.sigmoid(out3) - 0.5
        out = (out3 + x) * sim_att
        return out, out1, sim_att


class SPANFused(nn.Module):
    def __init__(self, num_in_ch: int = 3, num_out_ch: int = 3, feature_channels: int = 48, upscale: int = 2, bias: bool = True):
        super().__init__()
        self.register_buffer("no_norm", torch.zeros(1))
        self.conv_1 = Conv3XC(num_in_ch, feature_channels, gain1=2, s=1, bias=bias)
        self.block_1 = SPAB(feature_channels, bias=bias)
        self.block_2 = SPAB(feature_channels, bias=bias)
        self.block_3 = SPAB(feature_channels, bias=bias)
        self.block_4 = SPAB(feature_channels, bias=bias)
        self.block_5 = SPAB(feature_channels, bias=bias)
        self.block_6 = SPAB(feature_channels, bias=bias)
        self.conv_cat = nn.Conv2d(feature_channels * 4, feature_channels, kernel_size=1, bias=bias)
        self.conv_2 = Conv3XC(feature_channels, feature_channels, gain1=2, s=1, bias=bias)
        self.upsampler = nn.Sequential(
            nn.Conv2d(feature_channels, num_out_ch * (upscale ** 2), kernel_size=3, padding=1, bias=bias),
            nn.PixelShuffle(upscale),
        )

    def fuse_all(self):
        max_diff = 0.0
        for name, mod in self.named_modules():
            if isinstance(mod, Conv3XC):
                wf, bf = mod.compute_fused_params()
                diff_w = (wf - mod.eval_conv.weight.detach()).abs().max().item()
                diff_b = (bf - mod.eval_conv.bias.detach()).abs().max().item()
                max_diff = max(max_diff, diff_w, diff_b)
                mod.eval_conv.weight.data.copy_(wf)
                mod.eval_conv.bias.data.copy_(bf)
        return max_diff

    def forward(self, x: torch.Tensor) -> torch.Tensor:
        out_feature = self.conv_1(x)
        out_b1, _, _ = self.block_1(out_feature)
        out_b2, _, _ = self.block_2(out_b1)
        out_b3, _, _ = self.block_3(out_b2)
        out_b4, _, _ = self.block_4(out_b3)
        out_b5, _, _ = self.block_5(out_b4)
        out_b6, out_b5_2, _ = self.block_6(out_b5)
        out_b6 = self.conv_2(out_b6)
        out = self.conv_cat(torch.cat([out_feature, out_b6, out_b1, out_b5_2], dim=1))
        output = self.upsampler(out)
        return torch.clamp(output, 0.0, 1.0)


def check_activations(model: nn.Module, x: torch.Tensor, label: str):
    peaks = []
    hooks = []

    def make_hook(name):
        def _hook(_m, _inp, out):
            t = out[0] if isinstance(out, tuple) else out
            peaks.append((name, float(t.abs().max().item())))
        return _hook

    for name, mod in model.named_modules():
        if isinstance(mod, (nn.Conv2d, SPAB)):
            hooks.append(mod.register_forward_hook(make_hook(name)))
    with torch.no_grad():
        y = model(x)
    for h in hooks:
        h.remove()
    peaks.sort(key=lambda kv: kv[1], reverse=True)
    top3 = ", ".join(f"{n}={v:.1f}" for n, v in peaks[:3])
    print(f"  [act {label}] max_peak={peaks[0][1]:.2f} ({top3}) out_range=[{y.min().item():.4f}, {y.max().item():.4f}]")
    return y, peaks[0][1]


def main():
    pth_path = Path(sys.argv[1]) if len(sys.argv) > 1 else DEFAULT_PTH
    out_path = Path(sys.argv[2]) if len(sys.argv) > 2 else DEFAULT_OUT
    if not pth_path.exists():
        print(f"error: checkpoint not found: {pth_path}", file=sys.stderr)
        sys.exit(1)

    sha = hashlib.sha256(pth_path.read_bytes()).hexdigest()
    print(f"Checkpoint: {pth_path.name} sha256={sha}")
    if sha != EXPECTED_SHA256:
        print(f"warning: sha256 differs from expected {EXPECTED_SHA256}", file=sys.stderr)

    raw = torch.load(pth_path, map_location="cpu", weights_only=True)
    sd = raw.get("params_ema") or raw.get("params") or raw

    model = SPANFused(num_in_ch=3, num_out_ch=3, feature_channels=48, upscale=2, bias=True)
    missing, unexpected = model.load_state_dict(sd, strict=True)
    assert not missing and not unexpected, f"state_dict mismatch: {missing} / {unexpected}"
    model.eval()
    eval_diff = model.fuse_all()
    print(f"Conv3XC eval_conv vs re-fused max diff: {eval_diff:.3e}")

    # Check activation ranges on constant, ramp, noise, and real fixture image.
    rng = np.random.default_rng(42)
    x_const = torch.full((1, 3, 128, 128), 0.5, dtype=torch.float32)
    ramp_1d = torch.linspace(0.0, 1.0, 128, dtype=torch.float32)
    x_ramp = ramp_1d.view(1, 1, 1, 128).expand(1, 3, 128, 128).contiguous()
    x_noise = torch.from_numpy(rng.uniform(0.0, 1.0, size=(1, 3, 128, 128)).astype(np.float32))
    cases = {"constant": x_const, "ramp": x_ramp, "noise": x_noise}

    fixture_img = ROOT / "build/span-fixtures/input.png"
    if fixture_img.exists():
        from PIL import Image
        arr = np.asarray(Image.open(fixture_img).convert("RGB").resize((128, 128)), dtype=np.float32) / 255.0
        cases["real_image"] = torch.from_numpy(arr.transpose(2, 0, 1)[None].copy())

    torch_refs = {}
    max_act_all = 0.0
    for name, x in cases.items():
        y, peak = check_activations(model, x, name)
        torch_refs[name] = y.numpy()
        max_act_all = max(max_act_all, peak)

    # Trace on 480x640 (small canonical bucket)
    example = torch.rand((1, 3, 480, 640), dtype=torch.float32)
    with torch.no_grad():
        traced = torch.jit.trace(model, example)

    # 1) Parity test at 128x128 with Core ML FP16 on ALL compute units (ANE+GPU+CPU)
    print("\nConverting 128x128 diagnostic mlprogram (FP16) for numerical parity check...")
    ml_diag = ct.convert(
        traced,
        convert_to="mlprogram",
        inputs=[ct.TensorType(name="input", shape=(1, 3, 128, 128), dtype=np.float16)],
        outputs=[ct.TensorType(name="output", dtype=np.float16)],
        compute_precision=ct.precision.FLOAT16,
        compute_units=ct.ComputeUnit.ALL,
        minimum_deployment_target=ct.target.macOS15,
    )
    parity_report = {}
    all_passed = True
    for name, x in cases.items():
        pred = ml_diag.predict({"input": x.numpy().astype(np.float16)})["output"].astype(np.float32)
        ref = torch_refs[name]
        diff = np.abs(pred - ref) * 255.0
        mae = float(diff.mean())
        rmse = float(np.sqrt((diff ** 2).mean()))
        max_err = float(diff.max())
        passed = (mae <= 1.0 and rmse <= 1.5 and max_err <= 8.0)
        all_passed = all_passed and passed
        parity_report[name] = {"mae": mae, "rmse": rmse, "max": max_err, "passed": passed}
        print(f"  [CoreML FP16 parity {name:10s}] MAE={mae:.4f} RMSE={rmse:.4f} MAX={max_err:.4f} (code values / 255) -> {'PASS' if passed else 'FAIL'}")

    # 2) Export production multi-bucket EnumeratedShapes mlpackage
    print(f"\nExporting production EnumeratedShapes Core ML package -> {out_path}")
    enum_shapes = [(1, 3, h, w) for (h, w) in BUCKETS_HW]
    ml_prod = ct.convert(
        traced,
        convert_to="mlprogram",
        inputs=[ct.TensorType(name="input", shape=ct.EnumeratedShapes(shapes=enum_shapes), dtype=np.float16)],
        outputs=[ct.TensorType(name="output", dtype=np.float16)],
        compute_precision=ct.precision.FLOAT16,
        compute_units=ct.ComputeUnit.ALL,
        minimum_deployment_target=ct.target.macOS15,
    )
    ml_prod.short_description = "2x_AniSD_AC_G6i2b_SPAN_190K (Vintage Anime 2x Restoration, ANE FP16)"
    ml_prod.author = "Sirosky (AniSD Suite, CC-BY-NC-4.0); Core ML export by Luma Player"
    ml_prod.license = "CC-BY-NC-4.0"
    out_path.parent.mkdir(parents=True, exist_ok=True)
    ml_prod.save(str(out_path))
    print(f"Saved: {out_path}")

    # 3) Benchmark real latency on ANE+GPU+CPU (ComputeUnit.ALL) across key buckets
    print("\nBenchmarking real inference latency (ComputeUnit.ALL)...")
    bench_results = {}
    for (h, w) in [(480, 640), (720, 1280), (1080, 1920)]:
        inp = {"input": np.random.uniform(0.0, 1.0, size=(1, 3, h, w)).astype(np.float16)}
        # Warmup (includes ANE plan compile for this bucket)
        t_warm0 = time.perf_counter()
        _ = ml_prod.predict(inp)
        warm_ms = (time.perf_counter() - t_warm0) * 1000.0
        _ = ml_prod.predict(inp)
        iters = 10 if h <= 720 else 5
        times = []
        for _ in range(iters):
            t0 = time.perf_counter()
            _ = ml_prod.predict(inp)
            times.append((time.perf_counter() - t0) * 1000.0)
        med = float(np.median(times))
        p95 = float(np.percentile(times, 95))
        fps = 1000.0 / med if med > 0 else 0.0
        bench_results[f"{w}x{h}"] = {"warmup_ms": round(warm_ms, 2), "median_ms": round(med, 2), "p95_ms": round(p95, 2), "fps": round(fps, 1)}
        print(f"  [{w}x{h} -> {w*2}x{h*2}] warmup={warm_ms:.1f}ms  median={med:.2f}ms  p95={p95:.2f}ms  ({fps:.1f} fps)")

    meta = {
        "model": "2x_AniSD_AC_G6i2b_SPAN_190K",
        "license": "CC-BY-NC-4.0",
        "checkpoint_sha256": sha,
        "feature_channels": 48,
        "upscale": 2,
        "precision": "fp16",
        "max_activation_peak": round(max_act_all, 3),
        "buckets_hw": BUCKETS_HW,
        "parity_all_passed": all_passed,
        "parity": parity_report,
        "benchmark": bench_results,
    }
    meta_path = out_path.with_suffix(".json")
    meta_path.write_text(json.dumps(meta, indent=2) + "\n")
    print(f"Wrote metadata: {meta_path}")


if __name__ == "__main__":
    main()
