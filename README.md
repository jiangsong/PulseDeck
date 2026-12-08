# PulseDeck

<p align="center">
  <strong>Native macOS Menu Bar All-in-One Productivity Workbench</strong><br/>
  System Telemetry · Screenshot, Markup & In-Place Text Editing · Floating Pins · Disk Space Governance · World Clock & Weather
</p>

<p align="center">
  <a href="#english">English</a> · <a href="#简体中文">简体中文</a> · <a href="./LICENSE">MIT License</a>
</p>

---

<a id="english"></a>

## English

**PulseDeck** is a lightweight, native macOS menu bar workbench written in Swift & C using **SwiftUI, AppKit, Charts, ScreenCaptureKit, Vision, Apple Translation, Mach, libproc, and IOKit**. It unifies real-time hardware monitoring, Snipaste-grade screenshot capture/annotation/pinning, on-device OCR & in-place image text replacement, APFS-aware disk space governance, and world clock/weather/astronomy tools into a single menu bar app.

### Key Features

#### 1. System Telemetry & Hardware Alerts
- **Real-time Metrics**: CPU (per-core, load averages, system/user/idle), GPU & Apple Silicon telemetry, Memory & Swap pressure, Disk I/O & SMART status, Network throughput, Wi-Fi details, VPN status, IP country lookup, and optional packet-level statistics (`PulseDeckPacketStats`).
- **Sensors, Fans & Power**: Temperature/voltage/power sensors via IOKit, fan RPM readouts (with optional experimental Apple Silicon fan target mode via `PULSEDECK_EXPERIMENTAL_FAN_TARGET=1`), battery health & cycle tracking, Bluetooth accessory battery levels, and sleep assertion monitoring.
- **Process Insights & Alerts**: Top resource-consuming processes (`libproc`), custom threshold notification alerts delivered via `PulseDeckAlerts`, flexible menu bar metric layouts (including spacers and combined widgets), and adaptive macOS styling (including Liquid Glass on macOS 26+).

#### 2. Screenshot, Annotation, Floating Pins & In-Place Text Editing
- **Frozen-Screen Capture (`F1`)**: Instant display freeze with automatic window/UI element detection, interactive adjustable selection, pixel magnifier with live RGB/HEX color picker (`C`), and capture history navigation (`,` / `.`).
- **Rich Markup & Redaction**: Arrows, rectangles, ellipses, lines, freehand marker/highlighter, numbered step badges, text annotations, mosaic/blur, sealed redaction, crop, undo/redo, and customizable stroke/fill styles.
- **Universal Clipboard Pinning (`F3`)**: Pin screenshots, images, HEX/RGB color swatches, HTML/RTF snippets, or plain text as always-on-top floating windows — supporting zoom, rotation, flip, opacity scroll, click-through mode, thumbnail collapse, pin groups, and persistence across launches.
- **In-Place Screenshot Text Editing (`R`) & On-Device Translation Overlay**:
  - Click any detected line of text inside a screenshot to edit it directly in place while automatically reconstructing solid or vertical-gradient backgrounds.
  - Uses a threshold-free continuous contrast-energy solver to preserve original **font size, weight (regular/bold), monospace vs. proportional rendering, letter spacing (`kern`), and pixel-accurate baseline alignment** — resilient to dark/light themes, CJK & Latin text, link underlines, and tight terminal rows.
  - **Translate Image In-Place**: Batch-detect and translate all text lines on-device (macOS 15+ Apple Translation) and overlay editable replacements directly onto the screenshot.
- **Multi-Language OCR & Translation**: Fast on-device text recognition via Vision (auto-detecting Chinese, English, Japanese, Korean, French, German, Spanish, etc.) with copy/export and translation panel.

#### 3. Disk Space Governance
- **APFS-Aware Physical Scanning**: Bounded physical disk scanning that avoids double-counting APFS clones and skips nested mount boundaries.
- **Growth Tracking & Safe Cleanup**: Tracks directory growth deltas over time, highlights large/idle files, protects personal/active locations, and provides safe trash & restore workflows with retention budgets.

#### 4. World Clock, Calendar, Weather & Astronomy
- **World Clock & Daylight Map**: Multi-timezone menu bar & popover clocks powered by an offline global city directory (`CityDirectory`) and live world daylight map (`WorldMap`).
- **Calendar, Weather & Solar/Lunar**: Integrated calendar agenda, multi-provider weather & forecast charts (Open-Meteo, 7Timer!, WillyWeather, Xweather, optional Apple WeatherKit), weather advisories, and sunrise/sunset/solar telemetry.

#### 5. Workbench, Multi-Language UI & Automation
- **In-App Language Switcher**: Full localization in **English, 简体中文, 繁體中文, 日本語, Deutsch, and Français**, switchable independently from macOS system language.
- **Settings Backup & Restore**: Export and import complete preferences, menu bar layouts, screenshot settings, and pin groups.
- **CLI & URL Scheme (`pulsedeck://`)**:
  - CLI flags: `--snip`, `--paste`, `--ocr`, `--show-overview`, `--show-tools`
  - URL scheme: `pulsedeck://snip`, `pulsedeck://paste`, `pulsedeck://ocr`, `pulsedeck://toggle-pins`, `pulsedeck://show-tools`

---

### Default Shortcuts

| Shortcut | Action |
| :--- | :--- |
| `F1` | Start frozen-screen capture |
| `F3` | Pin clipboard content (image / text / HTML / color) to screen |
| `C` *(during capture)* | Copy pixel color under magnifier (RGB / HEX) |
| `,` / `.` *(during capture)* | Browse screenshot capture history |
| `R` *(in markup editor)* | Toggle **Edit Text in Image** (in-place text replacement) |
| `⌘Z` / `⇧⌘Z` | Undo / Redo markup and text edits |
| `Enter` / `Esc` | Commit edit / Cancel current selection or tool |

---

### Requirements

- **macOS 13.5+** (Apple Silicon `arm64` or Intel `x86_64`; on-device Apple Translation requires macOS 15.0+)
- **Xcode / Swift 5.9+** command-line toolchain

### Build & Run

```bash
# Run all unit tests
swift test

# Build the macOS app bundle (defaults to host architecture, ad-hoc signed)
./build-app.sh
open dist/PulseDeck.app
```

#### Optional Build Environment Variables

| Variable | Description |
| :--- | :--- |
| `PULSEDECK_ARCH` | Target architecture (`arm64` or `x86_64`) |
| `PULSEDECK_SIGN_IDENTITY` | Custom Developer ID / Apple Development code-signing identity |
| `PULSEDECK_VERSION` / `PULSEDECK_BUILD` | Override bundle marketing version and build number |
| `PULSEDECK_DIST_DIR` | Custom output directory (defaults to `dist/`) |
| `PULSEDECK_EXPERIMENTAL_FAN_TARGET=1` | Enable experimental Apple Silicon target fan RPM control |

---

### Project Structure

```text
PulseDeck/
├── Package.swift                  # SwiftPM manifest (macOS 13+, 3 executables, 2 libraries, 2 test targets)
├── build-app.sh                   # App bundle packaging, localization linting, helper bundling & signing
├── Sources/
│   ├── PulseDeck/                 # Main SwiftUI + AppKit app, screenshot workbench, space governance, weather & clocks
│   ├── Telemetry/                 # C telemetry library (IOKit, Mach, SMART, packet capture via libpcap)
│   ├── NotificationDelivery/      # Shared alert notification payload & delivery helper
│   ├── PulseDeckAlerts/           # Background alert delivery helper app
│   └── PulseDeckPacketStats/      # Privileged packet statistics helper executable
├── Resources/                     # App icon (.icns) and .lproj localizations (zh-Hans, zh-Hant, ja, de, fr)
├── Tests/
│   ├── ImageToolsTests/           # Screenshot capture, markup, Snipaste parity, OCR & in-place text replacement tests
│   └── SpaceManagementTests/      # APFS physical scanning, growth tracking & safe cleanup tests
└── tools/                         # Icon generator & offline IP-country dataset builder
```

---

<a id="简体中文"></a>

## 简体中文

**PulseDeck** 是一款轻量级原生 macOS 菜单栏全能效率工作台，基于 **Swift / C** 与苹果原生框架（**SwiftUI、AppKit、Charts、ScreenCaptureKit、Vision、Apple Translation、Mach、libproc、IOKit**）独立构建。它将**系统硬件实时监控与告警**、**Snipaste 级冻结截屏 / 标注 / 贴图 / 原位图片改字与翻译**、**磁盘空间治理**以及**世界时钟 / 日历 / 天气 / 天文**整合在同一个原生菜单栏应用中。

### 核心功能

#### 1. 系统硬件监控与智能告警
- **全方位实时遥测**：CPU（分核占用、负载均值、系统/用户/空闲占比）、GPU 与 Apple Silicon 芯片遥测、内存与交换空间压力、磁盘 I/O 与 SMART 健康状态、网络实时吞吐、Wi-Fi 详情、VPN 状态、IP 归属地查询及可选数据包级统计（`PulseDeckPacketStats`）。
- **传感器、风扇与电源**：基于 IOKit 的温度/电压/功耗传感器读数、风扇转速监控（支持通过 `PULSEDECK_EXPERIMENTAL_FAN_TARGET=1` 构建 Apple Silicon 实验性目标转速控制版）、电池健康与循环计数、蓝牙外设电量及防休眠断言监控。
- **进程排行与自定义告警**：基于 `libproc` 的高占用进程实时榜单、独立告警助手（`PulseDeckAlerts`）阈值通知、高度可定制的菜单栏布局与分隔器，并在 macOS 26+ 自动适配 Liquid Glass 视觉风格。

#### 2. 冻结截屏、专业标注、万能贴图与原位图片改字
- **冻结截屏（`F1`）**：瞬时冻结屏幕并自动识别窗口/界面元素，支持自由微调选区、像素放大镜与实时取色器（`C` 复制 RGB/HEX），支持历史截屏回溯（`,` / `.`）。
- **完整标注与脱敏工具**：箭头、矩形、椭圆、直线、画笔/荧光笔、序号步骤气泡、文字标注、马赛克/高斯模糊、封存打码、裁剪、撤销/重做与自定义样式面板。
- **万能剪贴板贴图（`F3`）**：一键将截图、图片、色值（HEX/RGB）、HTML/RTF 富文本或纯文本固定为置顶悬浮窗，支持缩放、旋转、翻转、滚轮调透明度、鼠标穿透、缩略图折叠、分组管理与重启持久化。
- **截图文字原位修改（`R`）与端侧整图翻译覆盖**：
  - 点击截图中的任意识别文本行即可原位直接修改文字，自动重建纯色或纵向渐变背景并无缝覆盖原文。
  - 内置**无固定阈值连续能量分位数与笔画厚度自校准算法**，自动还原原图的**字号、字重（常规/加粗）、等宽/比例字体、字距（`kern`）与像素级基线对齐**，兼容深浅主题、中英混排、链接下划线与紧凑终端行。
  - **整图原位翻译**：调用 macOS 15+ 系统端侧翻译批量识别并替换图中文字，翻译结果可直接二次编辑与一键撤销。
- **多语言离线 OCR 与翻译**：基于 Apple Vision 自动识别简繁体中文、英文、日文、韩文、法文、德文、西班牙文等，支持快速复制与翻译窗口。

#### 3. 磁盘空间治理
- **APFS 物理空间精准扫描**：避免重复统计 APFS 克隆文件，自动跳过嵌套挂载边界，快速定位真实磁盘占用。
- **增长趋势追踪与安全清理**：按时间窗口追踪目录增量变化，标记大体积与长期闲置文件，保护个人敏感与使用中目录，提供可还原的安全回收站清理与预算提醒。

#### 4. 世界时钟、日历、天气与天文
- **世界时钟与昼夜地图**：支持多时区菜单栏与面板时钟，内置离线全球城市目录（`CityDirectory`）与实时昼夜光照地图（`WorldMap`）。
- **日历、天气与日出日落**：集成日程预览、多数据源天气与趋势图表（Open-Meteo、7Timer!、WillyWeather、Xweather 及可选 Apple WeatherKit）、气象预警与日出日落天文信息。

#### 5. 工作台、多语言界面与自动化集成
- **应用内独立多语言切换**：完整支持 **English、简体中文、繁體中文、日本語、Deutsch、Français** 6 种语言，可在应用设置中独立切换，不受系统语言限制。
- **配置备份与迁移**：支持导出/导入全部偏好设置、菜单栏布局、截屏选项与贴图分组。
- **命令行与 URL Scheme（`pulsedeck://`）**：
  - 命令行参数：`--snip`、`--paste`、`--ocr`、`--show-overview`、`--show-tools`
  - URL Scheme：`pulsedeck://snip`、`pulsedeck://paste`、`pulsedeck://ocr`、`pulsedeck://toggle-pins`、`pulsedeck://show-tools`

---

### 常用快捷键

| 快捷键 | 功能说明 |
| :--- | :--- |
| `F1` | 启动冻结截屏 |
| `F3` | 将剪贴板内容（图片 / 文本 / HTML / 色值）贴图到屏幕 |
| `C` *(截屏时)* | 复制放大镜当前像素色值（RGB / HEX） |
| `,` / `.` *(截屏时)* | 切换历史截屏记录 |
| `R` *(标注编辑时)* | 切换 **原位修改图片文字** 模式 |
| `⌘Z` / `⇧⌘Z` | 撤销 / 重做标注与改字操作 |
| `Enter` / `Esc` | 确认编辑 / 取消当前选区或退出工具 |

---

### 环境要求与构建运行

- **系统要求**：macOS 13.5+（支持 Apple Silicon `arm64` 与 Intel `x86_64`；系统端侧翻译需 macOS 15.0+）
- **开发工具**：Xcode / Swift 5.9+ 命令行工具链

```bash
# 运行全部单元测试
swift test

# 打包构建 macOS 应用（默认按当前架构生成 ad-hoc 签名包）
./build-app.sh
open dist/PulseDeck.app
```

#### 可选构建环境变量

| 变量 | 说明 |
| :--- | :--- |
| `PULSEDECK_ARCH` | 指定目标架构（`arm64` 或 `x86_64`） |
| `PULSEDECK_SIGN_IDENTITY` | 指定自定义 Developer ID / Apple Development 签名证书 |
| `PULSEDECK_VERSION` / `PULSEDECK_BUILD` | 指定应用版本号与构建号 |
| `PULSEDECK_DIST_DIR` | 自定义输出目录（默认为 `dist/`） |
| `PULSEDECK_EXPERIMENTAL_FAN_TARGET=1` | 启用 Apple Silicon 实验性风扇目标转速控制 |

---

### 许可证

本项目基于 [MIT License](./LICENSE) 开源。
