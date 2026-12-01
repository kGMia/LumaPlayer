# PiperSR 候选测试 · 2026-11-17

已检查作者模型说明、实际 Core ML 输入输出、推理源码及权重许可证。独立 Swift 基准为 `benchmarks/PiperSRBench.swift`，固定权重下载为 `scripts/prepare-pipersr.py`，原始计时见 [测量记录](../benchmarks/measurements/pipersr-20261117.json)。权重使用 CC BY 4.0；未复制或执行作者 AGPL Python 推理代码，模型未打包进播放器。

M5 Pro / 20 GPU 核 / 48 GB，Release Swift，预热 3 次后同一电影图像重复 24 次：

- 640×360 → 1280×720：GPU 平均/P95 **7.57/7.83 ms**；CPU+NE **11.35/11.42 ms**。
- 1280×720 → 2560×1440：GPU **28.70/29.37 ms**；CPU+NE **47.09/54.48 ms**。
- 两种配置的计算计划分别将 31 项操作分配至 GPU、NE；并非实测利用率。输出尺寸、有限值及 RGB 数值范围检查通过。

模型实际采用 Float32 NCHW 输入/输出（内部可用 FP16）。计时包括 Core ML prediction 调用，排除解码、RGB 打包、色彩转换、呈现与音频，因此不能直接当作视频帧率。没有 PyTorch 参考权重对齐、感知画质或时序稳定性结论。它是自然图像超分候选，不等于已经验证的真人影片修复模型。作者提供的枚举尺寸包含 720p，未包含 1080p；不可直接修改接口数字宣称支持更大尺寸。

**决策：进入独立连续视频原型，暂不增加播放器开关。** 优先测试 GPU、720p24、单独超分；测量 NV12/BGRA → RGB 张量 → 输出表面的完整开销，并与 FSRCNNX 在同一自然影片片段对比。暂不采用更慢的 NE 路径，也不叠加 RIFE48（20.83 ms/输出帧预算已经低于单模型耗时）。不要依照模型宣传名称选择执行设备。

复现：

```sh
python3 scripts/prepare-pipersr.py
xcrun swiftc -O -parse-as-library benchmarks/PiperSRBench.swift -o build/pipersr-bench
build/pipersr-bench .research/pipersr-video/PiperSR_2x_video_720p.mlpackage cpu-gpu 1280 720 build/pipersr-1280.f32 benchmarks/results/NEW-pipersr.json
```

输入文件是 `[1,3,H,W]`、RGB `[0,1]`、连续小端 Float32；本次从既有 `build/liveaction-720-fixture/input.png` 生成，输入哈希已记录。所有测试使用本地数据，没有上传影片。未修改播放器默认设置或重新打包应用。

来源：[作者模型卡与接口](https://huggingface.co/ModelPiper/PiperSR-2x)、[作者仓库](https://github.com/ModelPiper/PiperSR)、[权重许可](https://github.com/ModelPiper/PiperSR/blob/master/MODEL_LICENSE)。

## 连续视频原型 · 2026-11-18

已新增 `native/PiperSR` Swift Package，可在 Xcode 单独打开；构建入口 `scripts/build-pipersr.sh`。仅生成测试 MOV，无音频、不接入播放器。串行处理、限定缓冲容量、保留输入 PTS，拒绝未知/HDR 色彩及旋转源。输出先恢复 BT.709，再编码；没有把图像模型的 sRGB 数值直接标记为 BT.709。

同一 720p24 影片片段处理 48 帧：

- PiperSR：完整处理平均 **41.38 ms**，P95 **42.35 ms**；其中推理 **31.12 ms**、输入转换 **1.41 ms**、输出转换 **8.85 ms**。包含预热和编码排空的整段吞吐 **23.40 fps**。
- FSRCNNX8：完整处理平均 **3.44 ms**，P95 **5.83 ms**；有 5 次有限输出池背压重试，计入处理时间。该对照使用原生 NV12 路径，不承担 PiperSR 的 RGB 张量转换。
- 初版逐像素输出转换 **13.20 ms**，已用系统 Accelerate/vImage 降为上述 **8.85 ms**。两轮推理与编码状态也有差异，不能把整段吞吐变化全部归因于 vImage。
- 两段 MOV 经 ffprobe 验证：均为 **2560×1440、48 帧、BT.709**，输出 PTS 与输入前 48 帧逐一匹配。没有感知画质、时序闪烁、实际显示或音画同步结论。测试输出分别为 `build/piper-vimage-stream.mov`、`build/fsrcnnx-retry-stream.mov`。

详细记录：[连续处理测量](../benchmarks/measurements/pipersr-stream-20261118.json)。FSRCNNX 错误类型公开以便原型准确识别池容量背压；未改变播放器处理策略。失败输出会清理，成功输出拒绝覆盖。

结论：PiperSR 已证明连续视频输入→推理→按 PTS 输出可行，但仍无足够实时余量，暂不新增播放器开关。下一步将 RGB 张量转换迁往 Metal/共享缓冲，并用同一片段复测；还需要检查 RGB/BGRA 通道、数值范围和色彩转换的一致性后才能接入。当前 CPU 转换仍保留为正确性参考，不应仅为速度省略色彩管理。

## Metal 输出转换 · 2026-11-19

已将 Float32 NCHW → BGRA 的有限值检查、限幅、量化与通道排列迁到 Metal，原型默认启用；`--cpu-output` 保留 vImage 对照。一次显式张量拷贝到复用共享缓冲，随后等待 GPU 完成再进入原有 Core Image 色彩转换；不是 Core ML 零拷贝。未改变播放器。

同一 720p24 片段，每轮 48 帧，按 Metal / CPU / CPU / Metal 顺序运行：

- 输出转换（含色彩转换）：CPU **8.61–8.63 ms** → Metal **4.12–4.17 ms**，降低约 **52%**。
- 完整处理均值：**41.95–42.03 ms** → **37.42–37.56 ms**；Metal P95 **38.30–39.01 ms**。
- 包括预热与编码排空的吞吐：**23.22 fps** → **25.86 fps**。推理仍约 **32.2–32.3 ms**，现为主要瓶颈。
- 3 项转换测试通过，覆盖通道/取整/复用、非有限值及带填充张量。四段输出均验证 2560×1440、48 帧、BT.709，PTS 与源逐帧匹配。未验证长时间实时呈现、感知画质或音画同步。

[完整实测记录](../benchmarks/measurements/pipersr-metal-20261119.json)。当前短片已超过 24fps 吞吐，但余量有限，仍不适合与 RIFE48 组合。下一步优先对比自然影片中的细节、噪声放大和时序稳定性；确认画质收益后再做有容量上限、可取消且可降级的播放器实验后端。暂不为约 1.1 ms 的输入打包引入更复杂的异步管线。

## 同源视觉对比工具 · 2026-11-19

新增 `benchmarks/compare_pipersr_video.py`：对现有源片、FSRCNNX8 与 PiperSR 输出校验尺寸、BT.709 和逐帧 PTS，生成三栏等像素裁切视频、首/中/末 PNG 及本地 HTML。支持指定裁切区域，记录输入哈希，拒绝覆盖输出目录。默认 48 帧；没有自动给出画质胜负。当前样片位于 `build/piper-review-20261119-final/index.html`。视觉判断交给用户；下一步据此决定是否值得增加 PiperSR 实验后端，再验证更长片段的时序与运行余量。

## 采用决策

用户目测反馈：PiperSR 收益不大，观感不如 FSRCNNX8。因此暂停播放器集成，仅保留独立原型与测量记录。后续优先改善现有 FSRCNNX8 / RIFE 管线；不将短片吞吐超过 24fps 当作采用依据。
