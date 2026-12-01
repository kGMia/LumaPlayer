# M5 Pro 模型接入评估 · 2026-11-16

实机：M5 Pro，18 核 CPU / 20 核 GPU / 48 GB，macOS 27.3，Swift 6.4.2。使用现有 Release 测试程序，二进制 SHA256、模型 SHA256 和完整计时保存在 [测量记录](../benchmarks/measurements/m5-pro-20261116.json)。未修改播放器默认档位或打包应用。

## 实测结果

RIFE 4.26，NV12 合成帧，24fps 输入，3 对预热；除 Balanced48 和 720p HQ 为 24 对外，其余为 48 对。以下均为每对源帧平均 / P95 耗时，**不是显示帧率**：

- 1080p → 48fps，Fast：3.95 / 4.31 ms。
- 1080p → 48fps，Balanced：18.35 / 20.28 ms。
- 1080p → 60fps，Balanced：30.25 / 31.48 ms；反转候选运行顺序复测为 31.87 / 33.79 ms。
- 1080p → 48fps，HQ：76.43 / 87.84 ms。
- 1080p → 60fps，HQ：152.45 / 173.43 ms。
- 720p → 48fps，HQ：34.63 / 37.27 ms。

24fps 源帧对预算为 41.67 ms。Balanced48 有较明显余量；Balanced60 可进入实际播放器评估，但必须为解码、呈现及其他 GPU 工作留预算。720p HQ 余量较薄；1080p HQ 在独立模型层面已经超预算。Fast/Balanced/HQ 是同一模型的内部推理缩放档，不能称作三个新模型。

对照 RIFE 4.25 Lite：1080p Balanced48 为 19.51 ms，Balanced60 为 36.75 ms（反序 38.09 ms）；720p HQ48 为 33.03 ms。当前实现没有展示出值得默认替换 4.26 的普遍优势，不能仅按 Lite 名称判断速度。

真实影片补充：Tears of Steel 的 60 秒处，实际尺寸 **1920×800**，不是 1920×1080。原片缺少色彩标签被工具拒绝；仅对新测试副本明确假定 BT.709 SDR，并补齐容器和 H.264 VUI 标签。12 对留一帧重建测试，4.26 Fast/Balanced/HQ 的 PSNR 分别为 38.69 / 40.80 / 41.57 dB；相邻帧性能另测为 7.44 / 14.48 / 57.78 ms。这里只能说明这个短片段的取舍，PSNR 不代表伪影、遮挡或所有自然视频的观感。

SPAN x2/48 Core ML 原型：128×128 → 256×256 单张电影裁剪，1 次预热、12 次调用。FP32 CPU/GPU 平均 3.18 ms；FP16 CPU/NE 平均 1.22 ms。计算计划分别分配 65 个操作至 GPU / NE（另有 2 个未知操作），**不是实测 NE 利用率**。当前小图参考 PSNR 约 47.2 dB，FSRCNNX8 约 40.9 dB；输入通道、色度处理不同，不能据此宣称视频画质全面胜出，更不能线性推算 1080p 性能。

SPAN 导出物仍标记 `unvalidated_numeric_risk`。此前噪声压力输入的精度门槛失败没有被本轮实机速度测试解决，因此暂不加入播放器。参见 [既有精度定位](span-prototype-20261025.md)。

## 接入取舍与下一步

1. **优先现有 RIFE 4.26 Balanced48**：无需新增模型转换。接下来测播放器完整管线，再决定是否让自动档在这台设备上优先试用 Balanced；保留迟滞降档，不能按芯片名称直接取消保护。Balanced60 次之，暂不同时放开 1080p 双模型保护。
2. **先进超分候选：2xLiveActionV1 SPAN**。作者针对真人影片训练，涉及压缩、模糊与光晕退化；官方模型目录声明 Apache-2.0，并提示可能略过锐。这次只完成源码/说明/许可证审查，**未下载或测试该权重，不能把上述标准 SPAN 的结果套用给它**。下一步单独固定权重哈希，适配训练仓库的网络结构和归一化，先做 PyTorch/Core ML 数值对齐，再测 720p、1080p 与 RIFE 并发。通过后才作为可选实验模型接入。
3. **暂缓 HQ 默认化和更重模型**：现有 HQ 的实测已超出 1080p24 的预算。优先优化 Balanced 的真实播放表现，以及 SR 的 Core ML/NE 路线，而不是增加无法实时的开关。

本轮没有 GUI、长时间负载、双模型并行或 HDR 测试，也没有修改自动降档策略。现有模型程序成功执行不等于播放器已验证实时。GPU 与 Neural Engine 的工作分配须分别测量。

## 复现入口

从项目根目录执行，输出路径必须未存在：

```sh
python3 benchmarks/compare_rife_models.py --tier balanced --pairs 48 --target-fps 60 --output benchmarks/results/NEW-balanced60.json
python3 benchmarks/compare_rife_models.py --tier hq --width 1280 --height 720 --pairs 24 --output benchmarks/results/NEW-720hq.json
native/SPANCoreML/.build/release/iive-span build/models/span-supported-fp32.mlpackage build/span-fixtures/input.png build/span-fixtures/reference.png cpu-gpu 12 benchmarks/results/NEW-span-gpu
```

来源：[Practical-RIFE 模型与 MIT 说明](https://github.com/hzwer/Practical-RIFE)、[RifeMetal 接口与转换限制](https://github.com/cinemore/rife-metal)、[SPAN 官方实现](https://github.com/hongyuanyu/SPAN)、[2xLiveActionV1 说明](https://github.com/jcj83429/upscaling/tree/main/2xLiveActionV1_SPAN)、[其许可证](https://github.com/jcj83429/upscaling/blob/main/2xLiveActionV1_SPAN/LICENSE)。

## 后续执行结果

以下更新上文“尚未测试真人权重”的阶段性结论。详细记录：[后续测量](../benchmarks/measurements/liveaction-followup-20261116.json)。

- **Balanced48 解码管线**：对 3 秒影片副本补黑边至 1920×1080，经 VideoToolbox-copy → 原生 RIFE → null 输出，共 144 帧，PTS 单调且间隔正确，71 张生成帧，错误/降档均为 0。稳态滤镜 P95 17.64 ms。无节流排出吞吐约 117 fps，不能视为屏幕帧率；含首次初始化的均值 23.45 ms，初始化 526.77 ms。本次路径实际包含复制（`swscale-copy` / `bgra-convert`），不是硬解表面直通，也未覆盖显示与音画同步。新增 `benchmarks/rife_decode_pipeline.py` 可复现此检查。
- **2xLiveActionV1 转换已完成**：固定作者提交 `9c785a8c63ee33742797e4ee354dbcf505fc7e1d` 和权重 SHA256 `8b166c75831ea7f694d9058ee9c8df8148af8cc1d2b57e69e6581b15cab572f7`。审查 neosr SPAN 结构后，复用现有拓扑，以 `params` / `no_norm`、零均值和单位输入范围适配；严格加载状态，融合误差为 0。许可证/NOTICE 已保存至 `vendor/span/`。不执行下载代码，权重用 `weights_only=True` 加载。
- **小图精度通过**：128×128 FP16 在 CPU-only 和 CPU+NE 两种配置均通过常量、渐变、噪声及电影裁剪四项检查。CPU+NE 的噪声最大偏差为 5.29/255，电影裁剪为 2.31/255，均在既有门槛内。标准 SPAN 的旧数值问题不应套用到该真人权重。
- **720p 性能不够实时**：1280×720 → 2560×1440，预热 1 次后测 12 次；GPU 平均/P95 为 **45.98/53.23 ms**，CPU+NE 为 **62.83/63.84 ms**，自动调度为 **47.41/48.66 ms**。计划分配分别是 65 GPU 操作、63 NE+2 未知、63 GPU+2 未知。均已超过 24fps 的 41.67 ms 预算，更无法在插帧后的 48fps 运行。720p 输出仍为诊断模型，未完成该尺寸的数值门槛；参考图只是双三次放大，未用其指标评价画质。

因此暂不向播放器添加真人 SPAN 开关，也不取消原有性能保护。下一步优先测 Balanced48 的实际显示、暂停/跳转和音画同步；超分方面评估更轻的网络或针对当前 SPAN 的执行优化，先要求 720p 独立推理有明确余量，再推进并行插帧接入。不能用小图分块来直接推算速度，分块还需检查边缘接缝和重叠计算成本。

复现转换（输出文件必须不存在）：

```sh
python3 scripts/prepare-liveaction-span.py
build/span-toolchain/bin/python scripts/export-span-coreml.py --variant liveaction --precision fp16 --parity-compute cpu-ne --parity-image build/span-fixtures/input.png --output build/models/NEW-liveaction-128.mlpackage
python3 benchmarks/rife_decode_pipeline.py /path/to/tagged-sdr-test.mp4 --output benchmarks/results/NEW-balanced48
```

本轮基础验证：Python 语法通过、两种模型融合误差为 0、错误权重/变体组合被拒绝、上述原生基准完成。没有重新构建应用或更改用户设置。

## 尾部融合收尾 · 2026-11-17

新增可选 `--optimize-tail`：将末尾 3×3 卷积与对应的 1×1 投影合并，拼接通道从 192 降至 144。保留原始模型作为精度参考，不以优化后的 PyTorch 图自行证明等价。转换默认仍不启用该实验选项。

常量、零值、随机输入的非方形/方形 PyTorch 检查最大差异为 5.96e-7；128×128 Core ML GPU 的四项精度检查全部通过，最大差异 1.19/255。720p 影片单帧的融合版/原版 Core ML 输出最大差异为 1/255，平均差异为 0.00094/255；这不是完整尺寸对 PyTorch 的精度验证，也不代表视频时序画质验证。

720p GPU 按“原版→融合版→融合版→原版”顺序，各预热一次、测 24 次：原版两轮平均 43.11 / 44.41 ms，融合版 42.73 / 42.20 ms，合并均值从 **43.76 降到 42.47 ms（约 2.95%）**。这是短测的小幅收益，尚不足以达到实时播放预算，因此不提升为播放器功能。记录见 [原始计时与精度结果](../benchmarks/measurements/liveaction-tail-20261117.json)。

下一步优先级：

1. 用户验证现有 Balanced48 的实际显示与音画同步后，再评估自动档策略。
2. 超分优先选择运算量更低且针对真人训练的模型；当前 48 通道 SPAN 的局部融合收益有限，不宜继续假定小幅改写就能支撑 48fps。
3. 如继续研究当前模型，可测分块对 NE 内存访问的影响，但必须同时计入边缘重叠、拼接与色彩转换成本，再决定是否实现流式接入。

复现融合导出：在上一节转换命令增加 `--optimize-tail`，选择新的输出路径。大尺寸研究仍需 `--allow-parity-risk`，并保持诊断标记。

## 管线收尾 · 2026-11-17

用户确认 1080p Balanced48 流畅。保持自动档和双模型保护不变，本轮删除 BGRA 回退输出中的整帧临时分配/复制：在 CVPixelBuffer 只读锁有效期内同步执行原有 swscale 转换，完成后释放引用。软重置保留串行流的输入暂存表面，显式资源释放仍清空。另修复 EOF 重置误报 BGRA 输出路径；此误报并不能证明此前 NV12 主路径真的执行过 BGRA 转换。

BT.709/Balanced48 输出 144 帧、BT.601/BGRA 回退输出 96 帧，PTS 单调、间隔正确、错误为 0；定向 reset-vs-fresh 测试通过。记录：[管线检查](../benchmarks/measurements/pipeline-copy-20261117.json)。无 GUI 或整体加速比例结论。顺带修复独立 CLI 的 Swift 6 共享可变配置编译错误，以及 Homebrew 升级后 Meson 保留失效 Cellar 路径的问题。
