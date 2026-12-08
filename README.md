# PulseDeck

<p align="center">
  <strong>Native macOS Menu Bar All-in-One Productivity Workbench</strong><br/>
  System Telemetry · Screenshot, Markup & In-Place Text Editing · Floating Pins · Disk Space Governance · World Clock & Weather
</p>

<p align="center">
  <strong>English</strong> · <a href="./README.zh-CN.md">简体中文</a> · <a href="./LICENSE">MIT License</a>
</p>

---

**PulseDeck** is a lightweight, native macOS menu bar workbench written in Swift & C using **SwiftUI, AppKit, Charts, ScreenCaptureKit, Vision, Apple Translation, Mach, libproc, and IOKit**. It unifies real-time hardware monitoring, Snipaste-grade screenshot capture/annotation/pinning, on-device OCR & in-place image text replacement, APFS-aware disk space governance, and world clock/weather/astronomy tools into a single menu bar app.

## Key Features

### 1. System Telemetry & Hardware Alerts
- **Real-time Metrics**: CPU (per-core, load averages, system/user/idle), GPU & Apple Silicon telemetry, Memory & Swap pressure, Disk I/O & SMART status, Network throughput, Wi-Fi details, VPN status, IP country lookup, and optional packet-level statistics (`PulseDeckPacketStats`).
- **Sensors, Fans & Power**: Temperature/voltage/power sensors via IOKit, fan RPM readouts (with optional experimental Apple Silicon fan target mode via `PULSEDECK_EXPERIMENTAL_FAN_TARGET=1`), battery health & cycle tracking, Bluetooth accessory battery levels, and sleep assertion monitoring.
- **Process Insights & Alerts**: Top resource-consuming processes (`libproc`), custom threshold notification alerts delivered via `PulseDeckAlerts`, flexible menu bar metric layouts (including spacers and combined widgets), and adaptive macOS styling (including Liquid Glass on macOS 26+).

### 2. Screenshot, Annotation, Floating Pins & In-Place Text Editing
- **Frozen-Screen Capture (`F1`)**: Instant display freeze with automatic window/UI element detection, interactive adjustable selection, pixel magnifier with live RGB/HEX color picker (`C`), and capture history navigation (`,` / `.`).
- **Rich Markup & Redaction**: Arrows, rectangles, ellipses, lines, freehand marker/highlighter, numbered step badges, text annotations, mosaic/blur, sealed redaction, crop, undo/redo, and customizable stroke/fill styles.
- **Universal Clipboard Pinning (`F3`)**: Pin screenshots, images, HEX/RGB color swatches, HTML/RTF snippets, or plain text as always-on-top floating windows — supporting zoom, rotation, flip, opacity scroll, click-through mode, thumbnail collapse, pin groups, and persistence across launches.
- **In-Place Screenshot Text Editing (`R`) & On-Device Translation Overlay**:
  - Click any detected line of text inside a screenshot to edit it directly in place while automatically reconstructing solid or vertical-gradient backgrounds.
  - Uses a threshold-free continuous contrast-energy solver to preserve original **font size, weight (regular/bold), monospace vs. proportional rendering, letter spacing (`kern`), and pixel-accurate baseline alignment** — resilient to dark/light themes, CJK & Latin text, link underlines, and tight terminal rows.
  - **Translate Image In-Place**: Batch-detect and translate all text lines on-device (macOS 15+ Apple Translation) and overlay editable replacements directly onto the screenshot.
- **Multi-Language OCR & Translation**: Fast on-device text recognition via Vision (auto-detecting Chinese, English, Japanese, Korean, French, German, Spanish, etc.) with copy/export and translation panel.

### 3. Disk Space Governance
- **APFS-Aware Physical Scanning**: Bounded physical disk scanning that avoids double-counting APFS clones and skips nested mount boundaries.
- **Growth Tracking & Safe Cleanup**: Tracks directory growth deltas over time, highlights large/idle files, protects personal/active locations, and provides safe trash & restore workflows with retention budgets.

### 4. World Clock, Calendar, Weather & Astronomy
- **World Clock & Daylight Map**: Multi-timezone menu bar & popover clocks powered by an offline global city directory (`CityDirectory`) and live world daylight map (`WorldMap`).
- **Calendar, Weather & Solar/Lunar**: Integrated calendar agenda, multi-provider weather & forecast charts (Open-Meteo, 7Timer!, WillyWeather, Xweather, optional Apple WeatherKit), weather advisories, and sunrise/sunset/solar telemetry.

### 5. Workbench, Multi-Language UI & Automation
- **In-App Language Switcher**: Full localization in **English, 简体中文, 繁體中文, 日本語, Deutsch, and Français**, switchable independently from macOS system language.
- **Settings Backup & Restore**: Export and import complete preferences, menu bar layouts, screenshot settings, and pin groups.
- **CLI & URL Scheme (`pulsedeck://`)**:
  - CLI flags: `--snip`, `--paste`, `--ocr`, `--show-overview`, `--show-tools`
  - URL scheme: `pulsedeck://snip`, `pulsedeck://paste`, `pulsedeck://ocr`, `pulsedeck://toggle-pins`, `pulsedeck://show-tools`

## Default Shortcuts

| Shortcut | Action |
| :--- | :--- |
| `F1` | Start frozen-screen capture |
| `F3` | Pin clipboard content (image / text / HTML / color) to screen |
| `C` *(during capture)* | Copy pixel color under magnifier (RGB / HEX) |
| `,` / `.` *(during capture)* | Browse screenshot capture history |
| `R` *(in markup editor)* | Toggle **Edit Text in Image** (in-place text replacement) |
| `⌘Z` / `⇧⌘Z` | Undo / Redo markup and text edits |
| `Enter` / `Esc` | Commit edit / Cancel current selection or tool |

## Requirements

- **macOS 13.5+** (Apple Silicon `arm64` or Intel `x86_64`; on-device Apple Translation requires macOS 15.0+)
- **Xcode / Swift 5.9+** command-line toolchain

## Build & Run

```bash
# Run all unit tests
swift test

# Build the macOS app bundle (defaults to host architecture, ad-hoc signed)
./build-app.sh
open dist/PulseDeck.app
```

### Optional Build Environment Variables

| Variable | Description |
| :--- | :--- |
| `PULSEDECK_ARCH` | Target architecture (`arm64` or `x86_64`) |
| `PULSEDECK_SIGN_IDENTITY` | Custom Developer ID / Apple Development code-signing identity |
| `PULSEDECK_VERSION` / `PULSEDECK_BUILD` | Override bundle marketing version and build number |
| `PULSEDECK_DIST_DIR` | Custom output directory (defaults to `dist/`) |
| `PULSEDECK_EXPERIMENTAL_FAN_TARGET=1` | Enable experimental Apple Silicon target fan RPM control |

## Project Structure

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

## License

Released under the [MIT License](./LICENSE).
