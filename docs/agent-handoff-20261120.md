# Agent Handoff — 2026-11-20

本交接文档记录 2026-11-20 本次会话中对 **Luma Player**（`/Users/august/Project/video enhancer`）完成的全部修改、验证状态、与工作区既有未提交改动的边界，以及后续本地 Xcode/真机验证步骤。

---

## 1. 本次修改总览

本次共完成 5 项主线改动，全部保持既有对外 API 与核心播放链路兼容：

### 1.1 Metal 渲染管线与色彩/色度归一化优化（含 BT.601 → BT.709 GPU 矩阵转换）
- **Shader 与 C/ObjC 接口**（`native/AppleBackend/NV12Normalize.metal`、`native/AppleBackend/IIVEApple.h`、`native/AppleBackend/NV12Normalizer.m`）：
  - 将 Metal kernel 的 `options` 扩展为 `uint4`（`options.w = bt601`），在单次 compute pass 内实现精确的 BT.601 → BT.709 YCbCr 矩阵转换：
    - `Y709  = Y601 - 0.11818787 * Cb601 - 0.21268507 * Cr601`
    - `Cb709 = 1.01863972 * Cb601 + 0.11461795 * Cr601`
    - `Cr709 = 0.07504945 * Cb601 + 1.02532707 * Cr601`
  - 兼容 8-bit NV12 与 10-bit P010、limited/full range 以及 center/left 色度采样位置。
  - 新增 `iive_nv12_normalize_matrix(..., bool bt601_matrix)`，保留原 `iive_nv12_normalize(...)` 向后兼容。
  - 同步 `NV12Normalizer.m` 内联 shader 源码；新增按 `device.registryID` 索引、带 `NSLock` 保护的 `MTLComputePipelineState` 缓存；每 64 帧及 `dealloc` 时执行 `CVMetalTextureCacheFlush`；输出 `CVPixelBuffer` 透传源 `ColorPrimaries` / `TransferFunction`（缺省回退 BT.709），并补齐 `kCVImageBufferChromaLocationBottomFieldKey = Center`。
- **mpv 滤镜表面获取与路由**（`native/mpv-filter/iive_surface.h`、`native/mpv-filter/iive_surface.c`、`native/mpv-filter/vf_iive_apple.c`）：
  - 新增 `iive_surface_acquire_fsr_nv12(img, &out_left)`，支持 8-bit NV12（center / left 色度）零拷贝直通 Metal FSRCNNX。
  - 扩展 `iive_surface_acquire_fsr_p010` 至 BT.709 矩阵 SDR（含 Display P3 / sRGB / Gamma 2.2）。
  - 扩展 `iive_surface_normalize` 接受 `PL_COLOR_SYSTEM_BT_601`，直接走 GPU `iive_nv12_normalize_matrix(..., bt601 = true)`，减少 `swscale` CPU 回退。
  - 保持 `iive_surface_acquire()` 对 Apple VT 的严格 BT.709/BT.1886 约束，保持零拷贝 FSRCNNX 路径拒绝 HDR 与未转换的 BT.601。
- **视图生命周期清理**（`native/Player/VideoView.m`）：
  - 新增 `- (void)dealloc`，释放前调用 `[self cancelPendingSingleClick]` 防止悬空延迟回调。
- **单测补齐**（`tests/NV12NormalizerSmoke.m`、`tests/vt_surface_smoke.c`）：
  - 新增 Display P3 / sRGB 附件透传、`BottomFieldKey == Center`、BT.601→BT.709 数学精度（误差 `< 1e-6`）与纯红 8-bit GPU 断言，以及 P3/sRGB FSRCNNX 零拷贝接受与 HDR/BT.601 拒绝断言。

### 1.2 原生 AVKit HDR 播放流畅度优化与功能补齐（保持架构简洁）
未引入复杂的 OpenGL→Metal EDR 桥接，而是继续沿用原生 `AVPlayer` / `AVPlayerView` 路径并补齐核心交互体验：
- **`PlayerSystem/PlayerTimeline.swift`**：新增 `setDirectPosition(_ nextPosition: Double, path: String)`，支持 AVKit HDR 播放期间 15 Hz 直接刷新进度条游标。
- **`PlayerSystem/SystemHDRPlayback.swift`**：
  - 监听 `AVPlayerItemDidPlayToEndTime`，补齐播放结束后的队列切歌/循环衔接。
  - 监听 `AVPlayerItem.status` KVO，在 `readyToPlay` 时立即完成交接定位（handoff seek）。
  - 添加 15 Hz `addPeriodicTimeObserver`（`onTimeUpdate`）驱动流畅时间轴同步。
  - 实现合并式（coalesced）关键帧容差预览拖动 `previewScrub(to:)`（最多 1 个在途 seek，`±0.35s` 容差），松手时通过 `seek(_:relative:)` 以 `.zero` 容差精准落点。
  - 新增 `onStateChange` 即时同步播放/暂停态；新增按当前屏幕动态检测的 EDR headroom 状态（`NSScreen.maximumExtendedDynamicRangeColorComponentValue` / `maximumPotentialExtendedDynamicRangeColorComponentValue`）。
  - `SystemHDRSurface` 支持可选 `videoGravity: AVLayerVideoGravity = .resizeAspect`。
  - 在 `finish(restoring:)` 中完整清理所有 KVO、Notification 与 periodic observer。
- **`native/Player/Modern/PlayerModel.swift`**：
  - 新增 `metalSRColorSupported`（允许 `bt.709` 与 `bt.601` 矩阵 SDR 走 Metal FSRCNNX 与分屏对比，同时保留 `nativeSRColorSupported` 对 Apple VT 的严格约束）。
  - `systemHDRActive` 激活时关闭 `VideoView` 亮度采样，避免不必要的离屏读取。
  - HDR 模式下将 `previewScrub` 路由至 `systemHDRPlayback.previewScrub(to:)`；播放/暂停切换时即时弹出 OSD、更新 `paused`/`timeline`、隐藏续播提示并同步 `nowPlaying`。

### 1.3 超大 Swift 文件模块化拆分
所有拆分均保持原有对外类型名与 API 不变，并已同步注册至 `LumaPlayer.xcodeproj/project.pbxproj` 与 `scripts/create-xcode-project.py`：
- **`PlayerSystem/PlayQueueView.swift`**（4,328 行 → 765 行，拆分为 4 个文件）：
  - `PlayerSystem/PlayQueueView.swift`（765 行）：播放队列 UI 与共享封面/倒影/按压样式组件。
  - `PlayerSystem/MediaNFOMetadata.swift`（671 行）：`MediaNFOMetadata`、`NFOXMLDelegate`、`NFOParser`、`MediaNFOCache`。
  - `PlayerSystem/LocalMediaBrowserRows.swift`（1,286 行）：目录索引、文件夹摘要、`BrowserEntry` / `BrowserStack` / `BrowserMediaSection` 及行/详情视图。
  - `PlayerSystem/LocalMediaBrowser.swift`（1,620 行）：`LocalMediaBrowser` 主视图。
- **`native/Player/Modern/VideoInformation.swift`**（2,469 行 → 1,786 行，拆分为 4 个文件）：
  - `native/Player/Modern/VideoInformation.swift`（1,786 行）：HUD 与信息面板视图。
  - `native/Player/Modern/MediaArtworkTheme.swift`（469 行）：`MediaArtworkTheme` 主题色提取。
  - `native/Player/Modern/PictureAndDecoderSettings.swift`（185 行）：`DecoderSettings`、`PictureSettings` 及 `PlayerModel` 画面/解码扩展。
  - `native/Player/Modern/CurrentMediaMetadataResolver.swift`（38 行）：`CurrentMediaMetadataResolver` 元数据解析器。
- **`native/Player/Modern/PlayerModel.swift`**（1,961 行 → 1,771 行，抽离 2 个子模块）：
  - `native/Player/Modern/SubtitleAppearanceController.swift`（153 行）：`SubtitleAppearanceCommandPlan` 与 `PlayerModel` 字幕样式/轨道选择/外挂加载/自动发现。
  - `native/Player/Modern/PlayerMetricsRecorder.swift`（110 行）：`PlayerModel` 性能录制、导出与定位。

### 1.4 分层回归测试入口与检查脚本修复
- **`scripts/dev.py`**：
  - 新增 `--suite {fast,native,packaging,all}`、`--list`、`--continue-on-error`，汇总 42 项检查（`fast`: 23、`native`: 15、`packaging`: 4）。
  - 增加带 `OSError` 保护的 `DEVELOPER_DIR` 智能回退逻辑，同时保持 `build`、`package`、`--dry-run`、`check transport frame-step` 等原有调用方式完全兼容。
- **修复与适配的检查脚本**：
  - `scripts/check-ui-refresh.sh`：修复 `PlayerTelemetryState` 迁移为 `@MainActor @Observable final class` 后引发的 `ValueError: substring not found`。
  - `scripts/check-nfo-write.py`：指向新的 `MediaNFOMetadata.swift`，并补齐缺失的 3 个 `Writer` 测试桩（`readLocalNFO`、`clearFileIndex`、`invalidateLocalPath`）。
  - `scripts/check-current-metadata.py`：更新源路径为 `MediaNFOMetadata.swift` 与 `CurrentMediaMetadataResolver.swift`。
  - `scripts/check-browser-grouping.py` & `tests/BrowserGroupingSmoke.swift`：更新源路径为 `LocalMediaBrowserRows.swift`，匹配 `internal` 可见性，使用 `env.setdefault('DEVELOPER_DIR', ...)`。
  - `scripts/check-artwork-theme.py`：更新源路径为 `MediaArtworkTheme.swift`，使用 `env.setdefault('DEVELOPER_DIR', ...)`。
  - `scripts/check-queue-selection.py` & `scripts/check-spotlight-scope.py`：将硬编码 `DEVELOPER_DIR` 改为 `env.setdefault('DEVELOPER_DIR', ...)`。

---

## 2. 本次会话文件变更清单

### 2.1 修改的文件（25 个）
| 分类 | 文件路径 |
|---|---|
| Metal / AppleBackend | `native/AppleBackend/NV12Normalize.metal` |
| Metal / AppleBackend | `native/AppleBackend/NV12Normalizer.m` |
| Metal / AppleBackend | `native/AppleBackend/IIVEApple.h` |
| mpv 滤镜 | `native/mpv-filter/iive_surface.h` |
| mpv 滤镜 | `native/mpv-filter/iive_surface.c` |
| mpv 滤镜 | `native/mpv-filter/vf_iive_apple.c` |
| 播放器核心与 HDR | `native/Player/VideoView.m` |
| 播放器核心与 HDR | `native/Player/Modern/PlayerModel.swift` |
| 播放器核心与 HDR | `native/Player/Modern/VideoInformation.swift` |
| 播放器核心与 HDR | `PlayerSystem/PlayQueueView.swift` |
| 播放器核心与 HDR | `PlayerSystem/PlayerTimeline.swift` |
| 播放器核心与 HDR | `PlayerSystem/SystemHDRPlayback.swift` |
| 工程与构建脚本 | `LumaPlayer.xcodeproj/project.pbxproj` |
| 工程与构建脚本 | `scripts/create-xcode-project.py` |
| 工程与构建脚本 | `scripts/dev.py` |
| 回归检查与单测 | `scripts/check-artwork-theme.py` |
| 回归检查与单测 | `scripts/check-browser-grouping.py` |
| 回归检查与单测 | `scripts/check-current-metadata.py` |
| 回归检查与单测 | `scripts/check-nfo-write.py` |
| 回归检查与单测 | `scripts/check-queue-selection.py` |
| 回归检查与单测 | `scripts/check-spotlight-scope.py` |
| 回归检查与单测 | `scripts/check-ui-refresh.sh` |
| 回归检查与单测 | `tests/BrowserGroupingSmoke.swift` |
| 回归检查与单测 | `tests/NV12NormalizerSmoke.m` |
| 回归检查与单测 | `tests/vt_surface_smoke.c` |

### 2.2 新增的文件（8 个 Swift 模块 + 本文档）
- `PlayerSystem/MediaNFOMetadata.swift`
- `PlayerSystem/LocalMediaBrowserRows.swift`
- `PlayerSystem/LocalMediaBrowser.swift`
- `native/Player/Modern/MediaArtworkTheme.swift`
- `native/Player/Modern/PictureAndDecoderSettings.swift`
- `native/Player/Modern/CurrentMediaMetadataResolver.swift`
- `native/Player/Modern/SubtitleAppearanceController.swift`
- `native/Player/Modern/PlayerMetricsRecorder.swift`
- `docs/agent-handoff-20261120.md`（本文档）

### 2.3 工作区既有未提交改动（非本次会话修改，提交时注意区分）
本次会话开始前工作区已存在以下未提交文件（主要涉及本地化字符串与 PiperSR / SPAN / RIFE 实验），本次未触碰：
- **已修改**：`Localizable.xcstrings`、`native/FSRCNNXMetal/Sources/FSRCNNXMetal/FSRCNNXModel.swift`、`native/Player/Modern/PlayerView.swift`、`native/RIFEBackend/Sources/EnhancerCore/FrameProcessor.swift`、`native/RIFEBackend/Sources/RIFEBridge/Stream.swift`、`native/mpv-filter/iive_latency.h`、`native/mpv-filter/vf_iive_rife.c`、`scripts/build-mpv.sh`、`scripts/export-span-coreml.py`、`scripts/span_coreml_model.py`、`tests/latency_window_smoke.c`、`vendor/rife-metal/Sources/RifeMetal/RifeStream.swift`、`vendor/rife-metal/Sources/rife-metal-cli/RifeMetalCLI.swift`、`vendor/rife-metal/Tests/RifeMetalTests/RifeStreamTests.swift`。
- **未跟踪**：`benchmarks/PiperSRBench.swift`、`benchmarks/compare_pipersr_video.py`、`benchmarks/measurements/`、`benchmarks/rife_decode_pipeline.py`、`docs/m5-pro-model-evaluation-20261116.md`、`docs/pipersr-evaluation-20261117.md`、`native/PiperSR/`、`scripts/build-pipersr.sh`、`scripts/prepare-liveaction-span.py`、`scripts/prepare-pipersr.py`、`vendor/pipersr/`、`vendor/span/LIVEACTION-LICENSE.txt`、`vendor/span/LIVEACTION-NOTICE.txt`。

---

## 3. 验证状态与沙箱限制说明

### 3.1 已在 CLI 沙箱中通过的检查
- `bash scripts/test-nv12-normalizer.sh`：
  - `libIIVEApple.dylib` 编译并导出 `_iive_nv12_create`、`_iive_nv12_destroy`、`_iive_nv12_normalize`、`_iive_nv12_normalize_matrix`。
  - P010 与 BT.601→BT.709 参考数学测试全部通过（0 failures）；GPU 测试因 CLI 沙箱限制自动跳过。
- `meson setup --clearcache --reconfigure build/mpv ... && ninja -C build/mpv libmpv.2.dylib`：完整编译与链接通过。
- `tests/vt_surface_smoke.c`：与 `libmpv.2.dylib` 编译链接通过（运行时 IOSurface 分配受 CLI 沙箱限制）。
- `plutil -lint LumaPlayer.xcodeproj/project.pbxproj`：`OK`。
- `python3 scripts/dev.py check --suite fast --continue-on-error`：**22 / 23 通过**（含 `ui-refresh`、`nfo-write`、`browser-grouping`、`current-metadata`、`artwork-theme`、`queue-selection`、`spotlight-scope`、`hdr-math`、`transport` 等）；唯一未在沙箱通过的 `live-text` 需要完整 Xcode 的 `SwiftUIMacros` 插件。
- 所有新增与修改 Swift 文件通过 `xcrun swiftc -parse`，`VideoView.m` 通过 `xcrun clang -fsyntax-only`，所有本次修改文件通过 `git diff --check`。

### 3.2 需在本地 Mac / 完整 Xcode 环境下执行的验证命令
由于 CLI 沙箱无法读取 `/Applications/Xcode.app`、初始化 Metal 设备或分配 IOSurface，接手后建议在本地终端按序执行：

```bash
# 1. 运行 Metal GPU 真实像素归一化与 BT.601->BT.709 测试
bash scripts/test-nv12-normalizer.sh

# 2. 运行真实 IOSurface 下的 vt-surface 冒烟测试
python3 scripts/check-vt-surface.py

# 3. 使用完整 Xcode 运行全部 fast 回归套件（确认 live-text 通过，达到 23/23）
python3 scripts/dev.py check --suite fast

# 4. 完整构建现代播放器 Debug 包（含 SwiftUI 宏编译、MSAL 链接与签名）
bash scripts/build-player-modern.sh Debug
```

### 3.3 建议的本地人工 GUI 验收项
1. **4K HDR（MP4 / MOV / M4V）原生播放**：验证拖动进度条时的关键帧预览流畅度与松手精准定位、空格键暂停/播放即时 OSD 与 15 Hz 进度条同步、播完自动切下一集/循环，以及外接或内置 XDR 屏幕下的 EDR headroom 状态显示。
2. **Display P3 / BT.601 SDR 播放**：开启 Metal FSRCNNX 与分屏对比，确认色彩准确且无明显偏色或 CPU 回退抖动。
3. **播放队列与本地媒体浏览器 / 视频信息面板 / 字幕样式与性能录制**：确认模块拆分后各项 UI 交互与 NFO 读写行为无回归。

---

## 4. 后续建议交接优先级
1. 先执行第 3.2 节的 4 条本地验证命令，确认 Xcode 全量构建与 GPU/IOSurface 实测通过后，将本次改动按模块分批 commit（注意与第 2.3 节既有实验改动隔离）。
2. 如需继续收敛 `PlayerModel.swift`（当前 1,771 行），后续可评估将轨道选择/云端续播或 `@Observable` 状态切片继续拆分。
3. 视发布节奏补充 `README.md` / `CHANGELOG.md` 中关于 BT.601 GPU 矩阵转换、HDR 交互优化及 `scripts/dev.py --suite` 分层测试入口的说明。
