#!/usr/bin/env python3
"""
Export and calibrate the 256x144 Bilateral Grid ANE model (`bilateral-color-ane.mlpackage`).

Architecture:
  Input:  input_rgb  (1, 3, 144, 256) FP16 in [0, 1] (non-linear BT.709/sRGB)
  Output:
    - anime_grid (1, 96, 9, 16) FP16
        D=8 luma bins x 12 residual 3x4 affine coefficients per (gx, gy, d) cell.
        Identity is 0.0; slicing computes: out = rgb + delta_M * [r, g, b, 1]^T.
        Trained for vintage anime black-floor haze removal, analog color-cast
        white balance neutralization, faded cel pigment recovery, with strict
        identity preservation on clean modern frames and skin/ink protection.
    - hdr_grid   (1, 32, 9, 16) FP16
        D=8 luma bins x 4 physical inverse-tone-mapping parameters per (gx, gy, d) cell:
          ch 0: spec_boost     in [0, 1]  (semantic specular/emissive boost factor)
          ch 1: chroma_boost   in [0, 1]  (highlight saturation preservation in BT.2020)
          ch 2: shadow_anchor  in [-1, 1] (subtle local shadow/midtone contrast anchor)
          ch 3: highlight_gate in [0, 1]  (hardsub / skin / flat-white suppression gate)
        Trained to isolate true specular/emissive highlights (neon, fire, sun glints,
        lamps, bright eyes/magic FX) while anchoring diffuse white, overcast sky,
        skin tones, and bottom-band hardsubs to reference white (zero global brightening).
"""

from __future__ import annotations

import argparse
import json
import shutil
import time
from pathlib import Path

import coremltools as ct
import numpy as np
import torch
import torch.nn as nn
import torch.nn.functional as F


GRID_W = 16
GRID_H = 9
GRID_D = 8
IN_W = 256
IN_H = 144


class BilateralColorNet(nn.Module):
    """Lightweight ANE-friendly 256x144 -> 16x9 bilateral grid predictor."""

    def __init__(self) -> None:
        super().__init__()
        # Strided 3x3 encoder: 256x144 -> 128x72 -> 64x36 -> 32x18 -> 16x9
        self.enc1 = nn.Sequential(
            nn.Conv2d(3, 16, kernel_size=3, stride=2, padding=1),
            nn.SiLU(inplace=True),
        )
        self.enc2 = nn.Sequential(
            nn.Conv2d(16, 24, kernel_size=3, stride=2, padding=1),
            nn.SiLU(inplace=True),
        )
        self.enc3 = nn.Sequential(
            nn.Conv2d(24, 32, kernel_size=3, stride=2, padding=1),
            nn.SiLU(inplace=True),
        )
        self.enc4 = nn.Sequential(
            nn.Conv2d(32, 48, kernel_size=3, stride=2, padding=1),
            nn.SiLU(inplace=True),
        )

        # Local refinement at 16x9 (gives 3x3 neighborhood contrast awareness)
        self.local_refine = nn.Sequential(
            nn.Conv2d(48, 48, kernel_size=3, stride=1, padding=1),
            nn.SiLU(inplace=True),
        )

        # Explicit global RGB statistics (mean/min/max = 9ch) + feature avg/max (96ch) = 105ch
        # Directly exposes black-floor haze (min), analog color cast (mean), and global APL.
        self.global_fc1 = nn.Conv2d(105, 48, kernel_size=1)
        self.global_act = nn.SiLU(inplace=True)
        self.global_fc2 = nn.Conv2d(48, 48, kernel_size=1)

        # Fusion at 16x9 (48 local + 48 global + 6 local cell RGB avg/max = 102ch)
        self.fuse = nn.Sequential(
            nn.Conv2d(102, 64, kernel_size=1),
            nn.SiLU(inplace=True),
            nn.Conv2d(64, 64, kernel_size=3, stride=1, padding=1),
            nn.SiLU(inplace=True),
        )

        # Head 1: anime_grid (8 * 12 = 96 channels), bounded residual affine
        self.anime_head = nn.Conv2d(64, GRID_D * 12, kernel_size=1)
        # Head 2: hdr_grid (8 * 4 = 32 channels)
        self.hdr_head = nn.Conv2d(64, GRID_D * 4, kernel_size=1)

        nn.init.zeros_(self.anime_head.weight)
        nn.init.zeros_(self.anime_head.bias)
        nn.init.zeros_(self.hdr_head.weight)
        nn.init.zeros_(self.hdr_head.bias)

    def forward(self, input_rgb: torch.Tensor) -> tuple[torch.Tensor, torch.Tensor]:
        f = self.enc4(self.enc3(self.enc2(self.enc1(input_rgb))))
        local_f = self.local_refine(f)

        # Exact per-cell (16x9) RGB mean and max for sharp specular localization
        cell_avg = F.avg_pool2d(input_rgb, kernel_size=16, stride=16)
        cell_max = F.max_pool2d(input_rgb, kernel_size=16, stride=16)

        # Global RGB stats (1x1): mean, min (black floor!), max (white peak!)
        rgb_mean = F.adaptive_avg_pool2d(input_rgb, (1, 1))
        rgb_max = F.adaptive_max_pool2d(input_rgb, (1, 1))
        rgb_min = -F.adaptive_max_pool2d(-input_rgb, (1, 1))

        g_avg = F.adaptive_avg_pool2d(local_f, (1, 1))
        g_max = F.adaptive_max_pool2d(local_f, (1, 1))
        g = torch.cat([g_avg, g_max, rgb_mean, rgb_min, rgb_max], dim=1)
        g = self.global_fc2(self.global_act(self.global_fc1(g)))
        g_spatial = g.expand(-1, -1, GRID_H, GRID_W)

        fused = self.fuse(torch.cat([local_f, g_spatial, cell_avg, cell_max], dim=1))

        # Residual affine coefficients bounded softly in [-0.6, 0.6]
        anime_raw = self.anime_head(fused)
        anime_grid = 0.6 * torch.tanh(anime_raw)

        # HDR parameters: ch0,1,3 in [0,1] via sigmoid; ch2 in [-1,1] via tanh
        hdr_raw = self.hdr_head(fused)
        hdr_reshaped = hdr_raw.view(-1, GRID_D, 4, GRID_H, GRID_W)
        c0 = torch.sigmoid(hdr_reshaped[:, :, 0:1, :, :])
        c1 = torch.sigmoid(hdr_reshaped[:, :, 1:2, :, :])
        c2 = torch.tanh(hdr_reshaped[:, :, 2:3, :, :])
        c3 = torch.sigmoid(hdr_reshaped[:, :, 3:4, :, :])
        hdr_grid = torch.cat([c0, c1, c2, c3], dim=2).reshape(-1, GRID_D * 4, GRID_H, GRID_W)

        return anime_grid, hdr_grid


def slice_anime_grid(rgb: torch.Tensor, anime_grid: torch.Tensor) -> torch.Tensor:
    """Differentiable trilinear slice matching Metal BilateralColorCoreML kernel."""
    b, _, h, w = rgb.shape
    device = rgb.device

    luma = (0.2126 * rgb[:, 0:1] + 0.7152 * rgb[:, 1:2] + 0.0722 * rgb[:, 2:3]).clamp(0.0, 1.0)
    grid_5d = anime_grid.view(b, GRID_D, 12, GRID_H, GRID_W).permute(0, 2, 1, 3, 4).contiguous()

    xs = torch.linspace(-1.0, 1.0, w, device=device)
    ys = torch.linspace(-1.0, 1.0, h, device=device)
    yy, xx = torch.meshgrid(ys, xs, indexing="ij")
    xx = xx.unsqueeze(0).expand(b, -1, -1)
    yy = yy.unsqueeze(0).expand(b, -1, -1)
    zz = luma.squeeze(1) * 2.0 - 1.0

    sample_coords = torch.stack([xx, yy, zz], dim=-1).unsqueeze(1)
    coeffs = F.grid_sample(
        grid_5d,
        sample_coords,
        mode="bilinear",
        padding_mode="border",
        align_corners=True,
    ).squeeze(2)

    r, g, bl = rgb[:, 0:1], rgb[:, 1:2], rgb[:, 2:3]
    dr = coeffs[:, 0:1] * r + coeffs[:, 1:2] * g + coeffs[:, 2:3] * bl + coeffs[:, 3:4]
    dg = coeffs[:, 4:5] * r + coeffs[:, 5:6] * g + coeffs[:, 6:7] * bl + coeffs[:, 7:8]
    db = coeffs[:, 8:9] * r + coeffs[:, 9:10] * g + coeffs[:, 10:11] * bl + coeffs[:, 11:12]

    return (rgb + torch.cat([dr, dg, db], dim=1)).clamp(0.0, 1.0)


def make_synthetic_batch(
    batch_size: int, device: torch.device, rng: np.random.Generator
) -> tuple[torch.Tensor, torch.Tensor, torch.Tensor, torch.Tensor, torch.Tensor]:
    x_anime_list = []
    y_anime_list = []
    is_clean_list = []
    x_hdr_list = []
    t_hdr_list = []

    yy_np, xx_np = np.meshgrid(
        np.linspace(0.0, 1.0, IN_H, dtype=np.float32),
        np.linspace(0.0, 1.0, IN_W, dtype=np.float32),
        indexing="ij",
    )

    for _ in range(batch_size):
        # --- 1. Anime restoration sample ---
        clean = np.zeros((3, IN_H, IN_W), dtype=np.float32)
        bg_top = rng.uniform(0.08, 0.78, size=3).astype(np.float32)
        bg_bot = rng.uniform(0.05, 0.70, size=3).astype(np.float32)
        for c in range(3):
            clean[c] = bg_top[c] * (1.0 - yy_np) + bg_bot[c] * yy_np

        for _r in range(3):
            cx, cy = rng.uniform(0.15, 0.85), rng.uniform(0.15, 0.85)
            rx, ry = rng.uniform(0.08, 0.28), rng.uniform(0.08, 0.28)
            mask = (((xx_np - cx) / rx) ** 2 + ((yy_np - cy) / ry) ** 2) < 1.0
            col = rng.uniform(0.12, 0.92, size=3).astype(np.float32)
            mean_c = col.mean()
            col = np.clip(mean_c + (col - mean_c) * rng.uniform(1.1, 1.6), 0.05, 0.96)
            for c in range(3):
                clean[c, mask] = col[c]

        sx, sy = rng.uniform(0.25, 0.75), rng.uniform(0.25, 0.65)
        skin_mask = (((xx_np - sx) / 0.11) ** 2 + ((yy_np - sy) / 0.16) ** 2) < 1.0
        skin_col = np.array(
            [rng.uniform(0.76, 0.90), rng.uniform(0.58, 0.72), rng.uniform(0.46, 0.60)],
            dtype=np.float32,
        )
        for c in range(3):
            clean[c, skin_mask] = skin_col[c]

        ink_mask = (np.abs(xx_np - sx) < 0.008) & skin_mask
        ink_mask |= (np.abs(((xx_np - sx) / 0.11) ** 2 + ((yy_np - sy) / 0.16) ** 2 - 1.0) < 0.11)
        # Ensure clean frames always have real dark ink anchor near 0.005..0.020
        clean[:, ink_mask] = rng.uniform(0.004, 0.018)

        is_clean = rng.random() < 0.40
        if is_clean:
            degraded = clean.copy()
        else:
            sat_drop = rng.uniform(0.68, 0.88)
            luma_c = 0.2126 * clean[0] + 0.7152 * clean[1] + 0.0722 * clean[2]
            degraded = luma_c[None, :, :] + (clean - luma_c[None, :, :]) * sat_drop
            cast_type = rng.integers(0, 3)
            if cast_type == 0:  # yellowed/warm aged film
                gain = np.array([rng.uniform(1.04, 1.14), rng.uniform(1.00, 1.05), rng.uniform(0.80, 0.92)], dtype=np.float32)
            elif cast_type == 1:  # greenish/cyan DVD
                gain = np.array([rng.uniform(0.86, 0.95), rng.uniform(1.03, 1.11), rng.uniform(0.95, 1.04)], dtype=np.float32)
            else:  # magenta/reddish VHS
                gain = np.array([rng.uniform(1.04, 1.12), rng.uniform(0.85, 0.94), rng.uniform(1.02, 1.10)], dtype=np.float32)
            degraded = degraded * gain[:, None, None]
            haze = rng.uniform(0.045, 0.115)
            hi_comp = rng.uniform(0.86, 0.95)
            degraded = np.clip(degraded * (hi_comp - haze) + haze, 0.0, 1.0)

        x_anime_list.append(degraded)
        y_anime_list.append(clean)
        is_clean_list.append(1.0 if is_clean else 0.0)

        # --- 2. Semantic HDR10 Inverse Tone Mapping sample ---
        scene_type = rng.integers(0, 5)
        img = np.zeros((3, IN_H, IN_W), dtype=np.float32)
        target_grid = np.zeros((GRID_D, 4, GRID_H, GRID_W), dtype=np.float32)
        target_grid[:, 3, :, :] = 1.0

        if scene_type == 0:
            # Night / dark indoor scene with localized emissive neon/lamps/fire
            base_bg = rng.uniform(0.02, 0.16, size=3).astype(np.float32)
            img[:] = base_bg[:, None, None] * (0.7 + 0.6 * yy_np[None, :, :])
            n_lights = int(rng.integers(2, 6))
            for _l in range(n_lights):
                lx = rng.uniform(0.10, 0.90)
                ly = rng.uniform(0.10, 0.78)
                rad = rng.uniform(0.035, 0.095)
                dist2 = ((xx_np - lx) / rad) ** 2 + ((yy_np - ly) / (rad * 1.35)) ** 2
                glow = np.exp(-dist2 * 1.4).astype(np.float32)
                light_col = rng.choice(
                    [
                        [1.0, 0.94, 0.80],
                        [1.0, 0.42, 0.12],
                        [0.25, 0.85, 1.0],
                        [1.0, 0.25, 0.80],
                        [0.95, 0.98, 1.0],
                    ]
                ).astype(np.float32)
                for c in range(3):
                    img[c] = np.clip(img[c] + glow * light_col[c] * rng.uniform(0.88, 1.0), 0.0, 1.0)
                gx = int(np.clip(lx * GRID_W, 0, GRID_W - 1))
                gy = int(np.clip(ly * GRID_H, 0, GRID_H - 1))
                for dy in (-1, 0, 1):
                    for dx in (-1, 0, 1):
                        nx, ny = gx + dx, gy + dy
                        if 0 <= nx < GRID_W and 0 <= ny < GRID_H:
                            w_fall = 1.0 if (dx == 0 and dy == 0) else 0.55
                            target_grid[5, 0, ny, nx] = max(target_grid[5, 0, ny, nx], 0.45 * w_fall)
                            target_grid[6, 0, ny, nx] = max(target_grid[6, 0, ny, nx], 0.82 * w_fall)
                            target_grid[7, 0, ny, nx] = max(target_grid[7, 0, ny, nx], 0.98 * w_fall)
                            target_grid[5:8, 1, ny, nx] = np.maximum(target_grid[5:8, 1, ny, nx], 0.72 * w_fall)
            target_grid[0:2, 2, :, :] = -0.12

        elif scene_type == 1:
            # Flat bright scene: overcast sky, white wall, snow -> ZERO/MINIMAL boost!
            base_hi = rng.uniform(0.72, 0.94, size=3).astype(np.float32)
            avg_hi = base_hi.mean()
            base_hi = avg_hi + (base_hi - avg_hi) * 0.25
            grad = 1.0 - 0.08 * yy_np
            for c in range(3):
                img[c] = np.clip(base_hi[c] * grad + rng.normal(0.0, 0.008, size=(IN_H, IN_W)), 0.0, 1.0)
            target_grid[:, 0, :, :] = 0.01
            target_grid[:, 1, :, :] = 0.05
            target_grid[:, 2, :, :] = 0.0
            target_grid[:, 3, :, :] = 0.12

        elif scene_type == 2:
            # Daylight outdoor scene + localized sun/water specular glints
            sky_col = np.array([0.45, 0.68, 0.94], dtype=np.float32) * rng.uniform(0.85, 1.05)
            gnd_col = np.array([0.22, 0.34, 0.20], dtype=np.float32) * rng.uniform(0.75, 1.2)
            horizon = rng.uniform(0.40, 0.60)
            sky_mask = yy_np < horizon
            for c in range(3):
                img[c, sky_mask] = np.clip(sky_col[c], 0.0, 0.96)
                img[c, ~sky_mask] = np.clip(gnd_col[c], 0.0, 0.96)
            sky_gy_end = int(np.clip(horizon * GRID_H, 1, GRID_H - 1))
            target_grid[6:8, 0, :sky_gy_end, :] = 0.16
            target_grid[6:8, 1, :sky_gy_end, :] = 0.25
            sx = rng.uniform(0.15, 0.85)
            sy = rng.uniform(0.10, horizon - 0.05)
            sun = np.exp(-(((xx_np - sx) / 0.055) ** 2 + ((yy_np - sy) / 0.075) ** 2) * 1.8)
            for c in range(3):
                img[c] = np.clip(img[c] + sun * 0.95, 0.0, 1.0)
            gx = int(np.clip(sx * GRID_W, 0, GRID_W - 1))
            gy = int(np.clip(sy * GRID_H, 0, GRID_H - 1))
            target_grid[6, 0, gy, gx] = 0.72
            target_grid[7, 0, gy, gx] = 0.95
            target_grid[6:8, 1, gy, gx] = 0.50

        elif scene_type == 3:
            # Portrait / warm skin close-up with bright background rim light
            bg = rng.uniform(0.12, 0.42, size=3).astype(np.float32)
            img[:] = bg[:, None, None]
            skin_mask = (((xx_np - 0.5) / 0.24) ** 2 + ((yy_np - 0.5) / 0.32) ** 2) < 1.0
            skin_c = np.array([rng.uniform(0.80, 0.94), rng.uniform(0.62, 0.78), rng.uniform(0.50, 0.66)], dtype=np.float32)
            for c in range(3):
                img[c, skin_mask] = skin_c[c]
            target_grid[:, 0, 2:7, 4:12] = 0.0
            target_grid[:, 3, 2:7, 4:12] = 0.05
            lx = rng.choice([0.12, 0.88])
            ly = rng.uniform(0.18, 0.40)
            rim = np.exp(-(((xx_np - lx) / 0.05) ** 2 + ((yy_np - ly) / 0.07) ** 2) * 1.8)
            for c in range(3):
                img[c] = np.clip(img[c] + rim * 0.95, 0.0, 1.0)
            gx = int(np.clip(lx * GRID_W, 0, GRID_W - 1))
            gy = int(np.clip(ly * GRID_H, 0, GRID_H - 1))
            target_grid[6:8, 0, gy, gx] = 0.85

        else:
            # Dark/midtone scene with bright white hardsubs in bottom 15% + real specular at top
            bg = rng.uniform(0.06, 0.24, size=3).astype(np.float32)
            img[:] = bg[:, None, None]
            sub_y0, sub_y1 = int(IN_H * 0.84), int(IN_H * 0.93)
            for bx in range(int(IN_W * 0.22), int(IN_W * 0.78), 10):
                img[:, sub_y0:sub_y1, bx : bx + 6] = 0.97
            target_grid[:, 0, GRID_H - 2 :, :] = 0.0
            target_grid[:, 3, GRID_H - 2 :, :] = 0.0
            lx = rng.uniform(0.20, 0.80)
            ly = rng.uniform(0.15, 0.50)
            glow = np.exp(-(((xx_np - lx) / 0.055) ** 2 + ((yy_np - ly) / 0.075) ** 2) * 1.6)
            for c in range(3):
                img[c] = np.clip(img[c] + glow * 0.95, 0.0, 1.0)
            gx = int(np.clip(lx * GRID_W, 0, GRID_W - 1))
            gy = int(np.clip(ly * GRID_H, 0, GRID_H - 1))
            target_grid[6, 0, gy, gx] = 0.78
            target_grid[7, 0, gy, gx] = 0.96
            target_grid[6:8, 1, gy, gx] = 0.55

        x_hdr_list.append(img)
        t_hdr_list.append(target_grid.reshape(GRID_D * 4, GRID_H, GRID_W))

    return (
        torch.from_numpy(np.stack(x_anime_list)).to(device),
        torch.from_numpy(np.stack(y_anime_list)).to(device),
        torch.tensor(is_clean_list, dtype=torch.float32, device=device),
        torch.from_numpy(np.stack(x_hdr_list)).to(device),
        torch.from_numpy(np.stack(t_hdr_list)).to(device),
    )


def grid_tv_loss(grid: torch.Tensor) -> torch.Tensor:
    dx = (grid[:, :, :, 1:] - grid[:, :, :, :-1]).abs().mean()
    dy = (grid[:, :, 1:, :] - grid[:, :, :-1, :]).abs().mean()
    return dx + dy


def weighted_hdr_loss(pred: torch.Tensor, target: torch.Tensor) -> torch.Tensor:
    """Up-weight sparse positive specular cells so localized HDR highlights train sharply."""
    p = pred.view(-1, GRID_D, 4, GRID_H, GRID_W)
    t = target.view(-1, GRID_D, 4, GRID_H, GRID_W)
    diff = F.smooth_l1_loss(p, t, beta=0.05, reduction="none")
    # Strongly weight cells with positive spec_boost or suppressed highlight_gate
    weights = torch.ones_like(diff)
    pos_spec = (t[:, :, 0:1, :, :] > 0.15).float()
    suppressed = (t[:, :, 3:4, :, :] < 0.30).float()
    weights[:, :, 0:1] = 1.0 + 18.0 * pos_spec + 4.0 * suppressed
    weights[:, :, 1:2] = 1.0 + 10.0 * pos_spec
    weights[:, :, 3:4] = 1.0 + 4.0 * suppressed
    return (diff * weights).mean()


def train_model(steps: int, batch_size: int, seed: int) -> BilateralColorNet:
    torch.manual_seed(seed)
    rng = np.random.default_rng(seed)
    device = torch.device("mps" if torch.backends.mps.is_available() else "cpu")
    print(f"[bilateral] Training BilateralColorNet on {device} ({steps} steps, bs={batch_size})...")

    model = BilateralColorNet().to(device)
    opt = torch.optim.AdamW(model.parameters(), lr=3.5e-3, weight_decay=1e-4)
    sched = torch.optim.lr_scheduler.CosineAnnealingLR(opt, T_max=steps, eta_min=2e-4)

    t0 = time.perf_counter()
    for step in range(1, steps + 1):
        x_anime, y_anime, is_clean, x_hdr, t_hdr = make_synthetic_batch(batch_size, device, rng)

        opt.zero_grad(set_to_none=True)

        anime_grid, _ = model(x_anime)
        pred_anime = slice_anime_grid(x_anime, anime_grid)
        loss_anime_l1 = F.l1_loss(pred_anime, y_anime)
        # Strict identity regularization on clean modern frames
        clean_mask = is_clean.view(-1, 1, 1, 1)
        loss_clean_id = (anime_grid.abs() * clean_mask).mean() * 0.60
        loss_anime_tv = 0.015 * grid_tv_loss(anime_grid)

        _, hdr_grid = model(x_hdr)
        loss_hdr = weighted_hdr_loss(hdr_grid, t_hdr) + 0.01 * grid_tv_loss(hdr_grid)

        loss = loss_anime_l1 + loss_clean_id + loss_anime_tv + 1.2 * loss_hdr
        loss.backward()
        opt.step()
        sched.step()

        if step % 60 == 0 or step == steps:
            dt = time.perf_counter() - t0
            print(
                f"  step {step:3d}/{steps}: anime_l1={loss_anime_l1.item():.4f} "
                f"clean_id={loss_clean_id.item():.4f} hdr_loss={loss_hdr.item():.4f} ({dt:.1f}s)"
            )

    model.eval().cpu()
    return model


def evaluate_and_export(model: BilateralColorNet, out_path: Path, report_path: Path) -> None:
    out_path.parent.mkdir(parents=True, exist_ok=True)
    example = torch.rand(1, 3, IN_H, IN_W, dtype=torch.float32)
    with torch.no_grad():
        pt_anime, pt_hdr = model(example)
        traced = torch.jit.trace(model, example)

    print(f"[bilateral] Converting to Core ML MLProgram FP16 -> {out_path}")
    mlmodel = ct.convert(
        traced,
        convert_to="mlprogram",
        minimum_deployment_target=ct.target.macOS15,
        compute_precision=ct.precision.FLOAT16,
        compute_units=ct.ComputeUnit.ALL,
        inputs=[
            ct.TensorType(
                name="input_rgb",
                shape=(1, 3, IN_H, IN_W),
                dtype=np.float16,
            )
        ],
        outputs=[
            ct.TensorType(name="anime_grid", dtype=np.float16),
            ct.TensorType(name="hdr_grid", dtype=np.float16),
        ],
    )
    mlmodel.author = "Luma Player (BilateralColorNet 256x144 ANE)"
    mlmodel.short_description = (
        "256x144 semantic bilateral grid predictor for vintage anime color restoration "
        "and SDR->HDR10 PQ specular inverse tone mapping."
    )
    if out_path.exists():
        shutil.rmtree(out_path)
    mlmodel.save(str(out_path))

    reloaded = ct.models.MLModel(str(out_path), compute_units=ct.ComputeUnit.ALL)
    inp_np = example.numpy().astype(np.float16)

    for _ in range(10):
        pred = reloaded.predict({"input_rgb": inp_np})

    cml_anime = pred["anime_grid"].astype(np.float32)
    cml_hdr = pred["hdr_grid"].astype(np.float32)
    anime_max_err = float(np.max(np.abs(cml_anime - pt_anime.numpy())))
    hdr_max_err = float(np.max(np.abs(cml_hdr - pt_hdr.numpy())))

    times_ms = []
    for _ in range(50):
        t0 = time.perf_counter()
        reloaded.predict({"input_rgb": inp_np})
        times_ms.append((time.perf_counter() - t0) * 1000.0)
    median_ms = float(np.median(times_ms))
    p95_ms = float(np.percentile(times_ms, 95))

    # Semantic sanity probes:
    flat_white = np.full((1, 3, IN_H, IN_W), 0.86, dtype=np.float16)
    night_spot = np.full((1, 3, IN_H, IN_W), 0.06, dtype=np.float16)
    night_spot[:, :, 56:88, 112:144] = 0.98
    hardsub_scene = np.full((1, 3, IN_H, IN_W), 0.12, dtype=np.float16)
    hardsub_scene[:, :, int(IN_H * 0.84) : int(IN_H * 0.93), 60:196] = 0.97

    pred_flat = reloaded.predict({"input_rgb": flat_white})["hdr_grid"].reshape(GRID_D, 4, GRID_H, GRID_W)
    pred_spot = reloaded.predict({"input_rgb": night_spot})["hdr_grid"].reshape(GRID_D, 4, GRID_H, GRID_W)
    pred_sub = reloaded.predict({"input_rgb": hardsub_scene})["hdr_grid"].reshape(GRID_D, 4, GRID_H, GRID_W)

    flat_spec = float(pred_flat[7, 0].mean())
    spot_spec = float(pred_spot[7, 0, 4, 8])
    sub_spec = float(pred_sub[7, 0, GRID_H - 1, 4:12].mean())

    clean_probe = np.linspace(0.01, 0.90, IN_W, dtype=np.float32)[None, None, None, :]
    clean_probe = np.broadcast_to(clean_probe, (1, 3, IN_H, IN_W)).copy()
    hazy_probe = np.clip(
        clean_probe * np.array([1.09, 1.02, 0.84], dtype=np.float32)[None, :, None, None] * 0.84 + 0.085,
        0.0,
        1.0,
    )
    pred_clean = reloaded.predict({"input_rgb": clean_probe.astype(np.float16)})["anime_grid"]
    pred_hazy = reloaded.predict({"input_rgb": hazy_probe.astype(np.float16)})["anime_grid"]
    clean_delta_rms = float(np.sqrt(np.mean(pred_clean.astype(np.float32) ** 2)))
    hazy_delta_rms = float(np.sqrt(np.mean(pred_hazy.astype(np.float32) ** 2)))

    report = {
        "model": str(out_path),
        "input_shape": [1, 3, IN_H, IN_W],
        "anime_grid_shape": [1, GRID_D * 12, GRID_H, GRID_W],
        "hdr_grid_shape": [1, GRID_D * 4, GRID_H, GRID_W],
        "parity_anime_max_abs_err": round(anime_max_err, 6),
        "parity_hdr_max_abs_err": round(hdr_max_err, 6),
        "ane_latency_median_ms": round(median_ms, 3),
        "ane_latency_p95_ms": round(p95_ms, 3),
        "probe_flat_white_spec_boost": round(flat_spec, 4),
        "probe_night_spot_spec_boost": round(spot_spec, 4),
        "probe_hardsub_spec_boost": round(sub_spec, 4),
        "probe_clean_anime_delta_rms": round(clean_delta_rms, 4),
        "probe_hazy_anime_delta_rms": round(hazy_delta_rms, 4),
    }
    report_path.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    print("[bilateral] Export & benchmark summary:")
    print(json.dumps(report, indent=2))


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--steps", type=int, default=260)
    parser.add_argument("--batch-size", type=int, default=16)
    parser.add_argument("--seed", type=int, default=42)
    parser.add_argument(
        "--out",
        type=Path,
        default=Path("build/models/bilateral-color-ane.mlpackage"),
    )
    parser.add_argument(
        "--report",
        type=Path,
        default=Path("build/models/bilateral-color-ane.json"),
    )
    args = parser.parse_args()

    model = train_model(args.steps, args.batch_size, args.seed)
    evaluate_and_export(model, args.out, args.report)


if __name__ == "__main__":
    main()
