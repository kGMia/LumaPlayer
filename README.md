# Luma Player

面向 Apple Silicon 的 macOS 原生视频播放器，基于 `libmpv` 与 SwiftUI / AppKit 构建，集成 Metal 实时超分、光流插帧、HDR/EDR 输出、多声道空间音频以及本地与远程媒体管理。

## 功能概览

- **播放与实时增强**：支持 VideoToolbox 硬件解码，内置 FSRCNNX 8/16、MetalFX、动漫线条超分着色器以及基于 Metal / MPSGraph 的 RIFE 实时插帧，可按负载自动调节并在播放中实时对比前后画面。
- **HDR 与色彩管理**：支持 macOS 原生 HDR 与 Metal EDR（Extended Linear Display P3）输出、Dolby Vision RPU 色调映射、显示器 ICC 描述档同步以及 HDR 截图。
- **音频与字幕**：通过 `ao_avfoundation` 支持 macOS 原生多声道空间音频；支持外挂字幕、顶部双字幕以及基于 Apple 本地语音识别的实时字幕。
- **窗口与画中画**：提供原生全屏、独立浮动迷你播放器与 macOS 系统原生画中画（可在设置中切换），支持窗口悬浮置顶与多窗口播放。
- **媒体浏览与网络播放**：内置本地文件夹浏览器与播放队列、NFO 与在线影视元数据匹配、章节识别与无损写入；支持直链、WebDAV 与 OneDrive 远程目录浏览和流式播放。
- **系统集成与本地化**：支持系统媒体键 / Now Playing、画面文字识别（Live Text）与快捷键自定义；界面支持英文、简体中文与繁体中文。

## 运行与构建环境

- Apple Silicon Mac（arm64）
- macOS 26 及以上
- 从源码构建需要安装 Xcode 与 Homebrew（打包时依赖 `ffmpeg`）

## 从源码构建

### 使用 Xcode 运行

打开根目录下的 `LumaPlayer.xcodeproj`，选择 **Luma Player** scheme，目标设备选择 **My Mac** 后直接构建运行。

### 命令行打包独立应用

```bash
bash scripts/build-player-modern.sh Release
```

参数支持 `Debug` 或 `Release`，打包后的独立应用位于 `build/Luma Player.app`。

如需检查独立包的动态库链接与代码签名，可运行：

```bash
bash scripts/verify-release-bundle.sh "build/Luma Player.app"
```

## 目录结构

- `LumaPlayer.xcodeproj`：Xcode 工程文件
- `PlayerSystem/`：窗口管理、画中画、时间轴、播放队列、本地/远程浏览、章节与元数据模块
- `native/`：主播放器 SwiftUI/AppKit 视图、`VideoView`、mpv 桥接层、Apple/RIFE/FSRCNNX 原生增强后端与 mpv 滤镜
- `plugin/`：打包所需的 GLSL 超分着色器与对应许可文件
- `scripts/`：原生后端编译、mpv 构建、资源打包与签名校验脚本
- `vendor/`：第三方增强组件与模型许可声明

## 许可协议

本项目采用 **GPL-3.0-or-later** 许可协议发布，详见 [LICENSE](LICENSE)。第三方组件、着色器及模型权重的版权与许可说明见 [THIRD-PARTY.md](THIRD-PARTY.md)。
