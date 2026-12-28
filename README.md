<div align="center">
  <img src="Resources/modaNitor.png" width="84" alt="modaNitor app icon" />
  <h1>modaNitor</h1>
  <p>
    <strong>Free, open-source iStat Menus alternative for Apple Silicon Macs</strong><br />
    Explains <em>why</em> your Mac is slow, won't sleep, or isn't getting enough power — without filling your menu bar with raw sensor gauges.
  </p>
  <p>
    <a href="LICENSE"><img src="https://img.shields.io/badge/License-Apache_2.0-blue.svg" alt="License: Apache 2.0" /></a>
    <a href="#requirements--installation"><img src="https://img.shields.io/badge/macOS-15%2B_Apple_Silicon-black.svg" alt="macOS 15+ Apple Silicon" /></a>
    <a href="https://modainnovation.com/downloads/modanitor"><img src="https://img.shields.io/badge/Download-macOS_App-2ea44f.svg" alt="Download modaNitor for macOS" /></a>
    <a href="https://github.com/ModaInnovation/modanitor/actions/workflows/macos.yml"><img src="https://github.com/ModaInnovation/modanitor/actions/workflows/macos.yml/badge.svg" alt="macOS CI Status" /></a>
  </p>
  <p>
    <a href="https://modainnovation.com/downloads/modanitor"><strong>Download for Mac</strong></a> ·
    <a href="https://modainnovation.com/modanitor">Product Page</a> ·
    <a href="https://modainnovation.com/guides/mac-slow-sleep-power">Slow, Sleep &amp; Power Guide</a> ·
    <a href="https://github.com/ModaInnovation/modanitor/releases/latest">Releases</a> ·
    <a href="README.zh-CN.md" lang="zh-CN">简体中文</a>
  </p>
  <p>
    <a href="#why-modanitor">Why modaNitor</a> ·
    <a href="#key-features">Key Features</a> ·
    <a href="#comparison">Comparison</a> ·
    <a href="#requirements--installation">Requirements &amp; Installation</a> ·
    <a href="#privacy--permissions">Privacy</a> ·
    <a href="#build-from-source">Build from Source</a> ·
    <a href="#part-of-the-moda-innovation-suite">Moda Suite</a>
  </p>
</div>

---

**modaNitor** is a native Swift/SwiftUI macOS diagnostic utility and free, open-source **iStat Menus alternative** built for Apple Silicon Macs. Instead of showing dozens of raw sensor readings, it starts with a one-line verdict in your menu bar, surfaces the cause behind slowdowns, sleep blockers, and charger shortfalls, and lets you act directly or mark expected behavior as intended.

## Why modaNitor

Traditional Mac system monitors show CPU, memory, and battery charts well, but leave you connecting the dots when something feels wrong:

- **Activity Monitor splits related work across dozens of processes.** Virtual machines, browser renderers, background helpers, dev servers, and AI coding agents often hide behind generic runtime names. `modaNitor` groups child processes under the app that launched them and inspects developer & AI child processes on demand to reveal their runtime, listening ports, and working directory.
- **Brief spikes are gone by the time you check.** `modaNitor` logs sustained slowdowns (15 seconds or longer) from low memory pressure, a saturated CPU, or thermal throttling—and marks those windows directly on its 7-day app and process history charts.
- **Sleep and charger issues are invisible in standard gauges.** `modaNitor` tracks macOS sleep assertions (including attributing `coreaudiod` playback assertions back to the real app) and compares live system power draw against charger input so you know immediately when a MacBook is draining while plugged in.
- **Lightweight and zero-permission by default.** Routine monitoring requires no administrator password, Accessibility, Screen Recording, or Full Disk Access. Polling slows down automatically in the background, and all history stays locally on your Mac.

## Key Features

### Menu Bar Verdict & Live Telemetry Popover

- **Minimal menu bar footprint**: Shows a compact template pulse icon that switches to **Slow** during an active slowdown. Enable **Menu bar live readout** in **Settings → General** to display a compact `CPU% · Memory GB` readout beside the icon while healthy without crowding notched MacBook menu bars.
- **Actionable findings**: Click the menu bar icon for a plain-language status verdict and findings list. Each finding offers direct **Quit** (normal termination, never force-quit), **Details** to jump to the relevant page, or **This is intended** to mute expected alerts (restorable in **General**).
- **Live telemetry cards & top apps**: View live **CPU** (% busy and core count), **Memory** (used memory, swap, and memory pressure), **Power** (battery state and system watts, or wall power on desktop Macs), and **Thermal** state (Nominal, Fair, Serious, Critical), followed by the **Top Active Apps** ranked by combined CPU and memory share.

### Slowdown Detection & History

- **Three concrete slowdown causes**: Flags **Low memory** (macOS memory pressure warning or critical), **Overheating** (serious or critical thermal state), and **CPU full** (≥ 90% host CPU utilization).
- **Sustained slowdown log**: Records any slowdown lasting **15 seconds or more** (closing the event after 30 seconds of recovery so one episode is not split into fragments) along with the top consuming app during that window. Retains up to 200 events for 30 days locally.
- **7-day searchable Usage History**: Records per-minute memory and CPU usage for apps and sub-processes—including ones that have already quit—over **1 hour**, **24 hours**, or **7 days** in a local SQLite database. Charts highlight slowdown intervals, break cleanly across sleep or inactive gaps, and support sorting by App, Average, Peak, or Active time plus instant search (`⌘F`).

### App-Grouped Usage & Lazy Dev/AI Attribution

- **Disk activity** tracks process disk reads and logical writes, including repeated overwrites. Sort by live rates or today's totals. Expand an app and select a PID to see its trend, or review totals and average rates over 1 hour, 24 hours, 7 days or 30 days.
- Switch to **SSD health** in **Disk activity** to compare whole-drive write rates over the same period. Where available, read NVMe SMART critical warnings, estimated endurance used and lifetime host writes without administrator access.
- **Sustained write alerts** are off by default. Enable and adjust them in **Disk activity** or **General**. The default threshold is 1 MB/s of logical writes across an app’s processes for 5 minutes. Brief spikes are filtered out. Each episode alerts once. Alerts rearm after 30 seconds below 80% of the threshold or a full monitoring window below the threshold. Click the notification to inspect the app and its PIDs. Expand an app to mute it and restore alerts from either settings panel.
- **File tracing** starts from the file icon beside a running app or PID in **Disk activity**. Authorize a 30-second trace and sort by read or write counts or bytes to spot repeated overwrites. Stop anytime and review results until you close the sheet.
- **Responsible-app grouping**: Rolls scattered helper processes, background services, and Apple Virtualization VMs (`com.apple.Virtualization.VirtualMachine`) up under the outermost `.app` that opened them, showing combined memory, CPU cores, process count, and **Started by** parent chains.
- **VM memory awareness**: Highlights virtual machines holding 4 GB or more of memory, noting that allocated VM memory is not returned immediately when idle.
- **On-demand Dev & AI process inspection**: Expanding an app row in **Usage** inspects its same-user child processes directly via `libproc` (with zero spawned subprocesses) to identify **Claude**, **Codex**, **OpenCode**, **Next.js**, **Vite**, **uv**, **Python**, **Node.js**, **QEMU**, **Tart**, **Swift**, **Cargo**, and **Go**—displaying each child's **PID**, **listening TCP ports** (IPv4/IPv6), **working directory**, and memory, with a safe **Stop** action (`SIGTERM` after verifying PID + start time).
- **Safe quitting**: **Quit** sends a standard termination request (`NSRunningApplication.terminate()` for apps, `SIGTERM` for unambiguous user CLI processes) with confirmation and never force-quits or targets macOS system processes.

### Sleep Blocker Diagnostics

- **Real-owner attribution**: Reads macOS IOKit power assertions (`PreventUserIdleSystemSleep`, `PreventSystemSleep`, `NoIdleSleepAssertion`, `PreventUserIdleDisplaySleep`, `NoDisplaySleepAssertion`), filters out `powerd` display-awake assertions, and maps `coreaudiod` audio assertions back to the app playing audio.
- **Long-blocker alerts**: Lists every app preventing automatic sleep with elapsed duration and direct **Quit**, and raises a finding when a non-system app keeps your Mac awake for **1 hour or more**.

### Power, Charger & Battery Diagnostics

- **Charger vs. system draw**: Displays charger wattage, voltage, and current alongside battery charge, cycle count, and **Maximum capacity** matching macOS System Settings.
- **Plugged-in drain & underpowered adapter warnings**: Alerts when your Mac is plugged in and not charging while still drawing > 300 mA from the battery, and flags low-wattage chargers (< 30 W on chips with ≤ 4 performance cores; < 60 W on chips with > 4 performance cores).
- **Aligned 7-day power charts**: Plots **Battery level** (with plugged-in spans shaded) above **Power draw** (Mac usage vs. charger input) over 1 hour, 24 hours, or 7 days so shortfalls are visible at a glance. Desktop Macs display wall power cleanly.

### Adaptive Sampling & Opt-In Notifications

- **Low overhead**: Polls every **3 seconds** while the popover or window is open and drops to **10 seconds** in the background. Estimated readings for system/other-user processes run only while the UI is open or a slowdown is active (throttled to at most once every 30 seconds), avoiding idle `ps` forks.
- **Opt-in macOS alerts**: System notifications are off by default. Enable **Slowdown alerts** (rate-limited to once every 10 minutes), **Sleep blocker alerts** (after 1 hour, once per blocker until cleared, respecting "This is intended") or **Sustained write alerts**. Verify delivery with **Send Test Notification** and click an alert to open the corresponding page.

## Comparison

`modaNitor` is designed for **cause-first diagnostics** rather than comprehensive raw hardware telemetry. Choose the tool that matches how you monitor your Mac:

| Capability | modaNitor | [iStat Menus](https://bjango.com/mac/istatmenus/) | [Stats](https://github.com/exelban/stats) |
| :--- | :--- | :--- | :--- |
| **Price & License** | Free & open source (Apache 2.0) | Paid commercial license / Setapp (closed source) | Free & open source (MIT) |
| **Primary focus** | Explains *why* your Mac is slow, awake, or draining | Full menu bar telemetry, graphs & sensor suite | Customizable menu bar system monitor modules |
| **Sustained slowdown log** | Built-in (≥ 15 s low memory, CPU full, or thermal throttling) | Manual inspection via historical graphs | Live & short-term module graphs |
| **Sleep blocker diagnostics** | Built-in (with `coreaudiod` owner attribution & 1 h alerts) | Not a dedicated sleep-assertion view | Not a dedicated sleep-assertion view |
| **Charger shortfall & power history** | Live drain warning + aligned 7-day battery & wattage charts | Battery, power, adapter wattage & historical graphs | Battery & wattage telemetry |
| **App-grouped usage & Dev/AI attribution** | Groups child processes by launching app; lazy Dev/AI child inspection (ports, CWD, safe Stop) | Per-process CPU/memory top lists | Per-process CPU/memory top lists |
| **Network, Disk I/O, fan & per-sensor temps** | Disk activity by app and PID | Full suite (network, disk, GPU, fans, temperatures, weather, clocks) | Broad modules (CPU, GPU, RAM, disk, network, sensors, Bluetooth) |
| **Permissions & privacy** | Admin approval for optional file tracing only, local data, no telemetry | Optional helper for fan control & elevated metrics | Runs locally; optional helper/permissions vary by module |
| **Platform** | macOS 15+ (Apple Silicon), native Swift/SwiftUI | macOS (Apple Silicon & Intel) | macOS (Apple Silicon & Intel) |

## Requirements & Installation

- **System requirements**: **macOS 15 (Sequoia) or later** on **Apple Silicon** (M1 or newer).
- **Languages**: English and Simplified Chinese (`en`, `zh-Hans`).

### Standalone Download

1. Download the latest release from the [modaNitor Download Page](https://modainnovation.com/downloads/modanitor) (or [direct DMG](https://modainnovation.com/modanitor/download) / [GitHub Releases](https://github.com/ModaInnovation/modanitor/releases/latest)).
2. Open the `.dmg` and drag **modaNitor** to **Applications**.
3. Launch **modaNitor** from **Applications**. It runs in your menu bar; if the menu bar is crowded and the icon is hidden, open **modaNitor** again to bring up its window.

### Install via Moda Hub

Prefer one place to install and update all Moda utilities? Download [Moda Hub](https://modainnovation.com/modahub/download) or browse all releases at [modainnovation.com/downloads](https://modainnovation.com/downloads).

### Known Limits

- **System & other-user processes**: macOS does not allow unprivileged apps to read exact physical memory footprints for system or other-user processes; `modaNitor` shows those as estimates.
- **Process grouping**: Grouping child processes under their launching app relies on an undocumented Apple interface (`responsibility_get_pid_responsible_for_pid`). If macOS removes it, processes fall back to individual accounting.
- **Safe termination**: **Quit** and **Stop** always send normal termination requests (`terminate()` / `SIGTERM`) and never force-quit.
- Disk activity requires two consecutive readings. Cached reads and short-lived processes can be missed. Logical writes can differ from physical SSD writes. Historical rates use the total observed time in the selected range.
- SSD trends use changes in IOKit block driver counters. Sampling starts a new baseline after sleep, a disconnect or a counter reset. SMART host writes use 512,000 bytes per unit. Actual NAND writes are unknown. Some external drives expose neither a solid-state media type nor health data.
- File tracing counts successful read and write calls per path and process, including cache hits. It covers your processes present at the start and stops when any exits. Memory-mapped I/O and short-lived activity can be missed. Calls without a verified path or process are omitted.

## Privacy & Permissions

- Disk activity is aggregated by minute and kept on this Mac for 30 days. **Clear history** in **History** clears disk activity along with usage and power history.
- SSD history stores a device key, observed time and bytes written. The key is a local digest of capacity and the whole-drive UUID, falling back to model and serial number on direct connections. Missing or conflicting identities limit history to the current connection and app session. Conflicting keys expire with history.
- **Optional file tracing** uses macOS administrator authorization for `fs_usage`. It reads paths and call metadata only. Results stay in memory on your Mac for the current trace.
- **100% local storage**: Usage history (`history.sqlite`, 7-day rolling retention, skipping tiny processes below 50 MB / 0.02 cores) and slowdown logs (`slowdowns.json`, 30-day retention) are stored only under `~/Library/Application Support/modaNitor/` on your Mac and can be cleared anytime from the app.
- **No accounts, no telemetry**: `modaNitor` collects no analytics and disables Sparkle system profiling (`SUEnableSystemProfiling = false`).
- **Optional update checks**: The only network activity is checking for signed Sparkle updates, which you can disable in **Updates**.

## Build from Source

Requires **macOS 15+ (Apple Silicon)** with **Xcode / Swift 6.0+** developer tools installed.

```bash
git clone https://github.com/ModaInnovation/modanitor.git
cd modanitor

# Run the unit and live system test suite
bash Tests/run.sh

# Build the release binary
swift build -c release
```

To export light and dark UI screenshots of every page for visual review:

```bash
MODANITOR_RENDER=/tmp/shots swift test --filter testRenderPages
```

### Contributing

Bug reports and pull requests are welcome on [GitHub](https://github.com/ModaInnovation/modanitor). Core diagnostic rules live in [`Sources/modaNitor/Diagnosis.swift`](Sources/modaNitor/Diagnosis.swift), process sampling and grouping in [`Sources/modaNitor/Sampler.swift`](Sources/modaNitor/Sampler.swift) and [`Sources/modaNitor/Usage.swift`](Sources/modaNitor/Usage.swift), and on-demand developer/AI child attribution in [`Sources/modaNitor/DevAttribution.swift`](Sources/modaNitor/DevAttribution.swift).

## License

Licensed under the [Apache License 2.0](LICENSE).

## Part of the Moda Innovation Suite

**modaNitor** is part of [Moda Innovation](https://modainnovation.com) — a free, open-source suite of native Apple Silicon macOS utilities, installable individually or together via [Moda Hub](https://modainnovation.com/downloads).

| App | What it does | Links |
| :--- | :--- | :--- |
| **modaNitor** | Mac diagnostics that explain why your Mac is slow, won't sleep, or lacks power | [Website](https://modainnovation.com/modanitor) · [GitHub](https://github.com/ModaInnovation/modanitor) |
| **modaClean** | Developer & AI coding disk cleaner, folder size map, and related-file app uninstaller | [Website](https://modainnovation.com/modaclean) · [GitHub](https://github.com/ModaInnovation/modaclean) |
| **modaBar** | Menu bar icon manager with search, notch support, and multi-display handling | [Website](https://modainnovation.com/modabar) · [GitHub](https://github.com/ModaInnovation/modabar) |
| **modaShot** | Native screenshot, scrolling capture, annotation, OCR, GIF, and screen recording tool | [Website](https://modainnovation.com/modashot) · [GitHub](https://github.com/ModaInnovation/modashot) |
| **modaTile** | Window manager with drag snapping, keyboard shortcuts, custom layouts, and window groups | [Website](https://modainnovation.com/modatile) · [GitHub](https://github.com/ModaInnovation/modatile) |
| **modaPaste** | Local-first clipboard manager with searchable history, pinned items, and quick paste | [Website](https://modainnovation.com/modapaste) · [GitHub](https://github.com/ModaInnovation/modapaste) |

---

<sub>Other product names are trademarks of their respective owners. Moda Innovation is not affiliated with them.</sub>
