# Luma Player

面向 Apple Silicon 的 macOS 原生视频播放器，基于 `libmpv`（`vo=gpu-next` Metal/Vulkan）与 SwiftUI / AppKit 构建，集成 Apple VideoToolbox 光流插帧、MetalFX / FSRCNNX / RIFE 实时 AI 增强、原生 HDR/EDR 输出、多声道空间音频以及本地与远程媒体管理。

## 功能概览

- **播放与实时 AI 增强**：
  - 默认采用 `vo=gpu-next`（Metal / MoltenVK）渲染管线（保留 OpenGL EDR 兼容回退）与 VideoToolbox 硬件解码。
  - 内置 **Apple `VTFrameProcessor` 2×/4× 光流插帧**（支持 SDR 与 HDR10 P010、第 0 帧零等待直出与单 `MTLCommandBuffer` 融合管线）、**MetalFX 2× 超分**、**FSRCNNX 8/16**（MPSGraph 双缓冲异步）、**RIFE** 实时插帧（MPSGraph）与动漫线条超分着色器。
  - RIFE 与 FSRCNNX 均支持 `.mpsgraphpackage` 持久化磁盘编译缓存，消除冷启动重编卡顿；内置 Auto-Profile 智能配置、动态热/帧率保护与分屏 / A-B 实时对比。
- **HDR、色彩与显示同步**：支持原生 Metal HDR / EDR 输出、Dolby Vision RPU 原生色调映射、显示器 ICC 描述档同步、跨屏与休眠唤醒自动同步 EDR headroom 与 ProMotion VRR 刷新率，以及 16-bit HDR 截图。
- **音频与实时双语字幕**：通过 `ao_avfoundation` 支持 macOS 原生多声道空间音频；支持外挂字幕、顶部/底部双字幕、基于 Apple Speech 的本地实时字幕与 Apple Translation 实时双语翻译，并支持一键导出会话实时双语 `.srt` 字幕。
- **窗口与画中画**：提供原生全屏、独立浮动迷你播放器与 macOS 系统原生画中画，支持窗口悬浮置顶与多窗口播放。
- **媒体浏览与网络播放**：内置本地文件夹浏览器（列表 / 海报墙）、播放队列、NFO 与在线影视元数据匹配、章节识别与无损写入；支持直链、WebDAV、Jellyfin / Emby / Plex 与 OneDrive 远程目录浏览和流式播放。
- **系统集成、诊断与更新**：完整声明音视频与字幕文件类型关联（可设为默认播放器）及 `lumaplayer://open?url=` URL Scheme；支持系统媒体键 / Now Playing / App Intents、画面文字识别（Live Text）、快捷键自定义、一键导出脱敏诊断报告（JSON）与性能录制（JSONL），并内置更新检查通道（兼容 Sparkle 2）；界面支持英文、简体中文与繁体中文。

## 运行与构建环境

- Apple Silicon Mac（`arm64`）
- macOS 26.0 及以上
- 从源码构建需要安装 Xcode 与 Homebrew（打包时依赖 `ffmpeg`）

## 从源码构建与发行

### 使用 Xcode 运行

打开根目录下的 `LumaPlayer.xcodeproj`，选择 **Luma Player** scheme，目标设备选择 **My Mac** 后直接构建运行。

### 命令行打包独立应用

```bash
bash scripts/build-player-modern.sh Release
```

参数支持 `Debug` 或 `Release`，打包后的独立应用位于 `build/Luma Player.app`。

检查独立包的动态库链接与代码签名：

```bash
bash scripts/verify-release-bundle.sh "build/Luma Player.app"
```

### 发行签名、公证与 DMG 打包

正式外发（Developer ID + Hardened Runtime + Apple Notarization + LZMA DMG）：

```bash
bash scripts/release-dmg.sh \
  --developer-id "Developer ID Application: Your Name (TEAMID)" \
  --notary-profile "luma-notary"
```

本地无证书快速生成 DMG 演练：

```bash
bash scripts/release-dmg.sh --skip-build --skip-notarize
```

生成 Sparkle 2 `appcast.xml` 与原生 `latest.json` 更新源：

```bash
python3 scripts/generate-appcast.py \
  --dmg dist/LumaPlayer-0.4.0-arm64.dmg \
  --download-url "<HTTPS_DOWNLOAD_URL>"
```

> **提示**：工程与原生引擎已锁定 `MACOSX_DEPLOYMENT_TARGET=26.0`。外发支持 macOS 26.0+ 的正式版时，请在 macOS 26 构建环境（如 GitHub Actions `macos-26` Runner）中执行打包，以确保内嵌的 Homebrew 依赖库均为 `minos 26.0`。

## 目录结构

- `LumaPlayer.xcodeproj`：Xcode 工程文件（锁定 `arm64`、`MACOSX_DEPLOYMENT_TARGET=26.0`）
- `PlayerSystem/`：窗口管理、画中画、时间轴、播放队列、本地/远程浏览、实时双语字幕、章节与元数据模块
- `native/`：主播放器 SwiftUI/AppKit 视图、`VideoView`、mpv 桥接层、Apple/RIFE/FSRCNNX 原生增强后端与 mpv 滤镜
- `plugin/`：打包所需的 GLSL 超分着色器与对应许可文件
- `scripts/`：原生后端编译、mpv 构建、资源打包、签名公证、DMG 与 Appcast 生成脚本
- `benchmarks/`：渲染器与 AI 增强管线实机压测脚本
- `vendor/`：第三方增强组件与模型许可声明

## 许可协议

本项目采用 **GPL-3.0-or-later** 许可协议发布，详见 [LICENSE](LICENSE)。第三方组件、着色器及模型权重的版权与许可说明见 [THIRD-PARTY.md](THIRD-PARTY.md)。
