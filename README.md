<div align="center">
  <img src="Resources/modaNitor.png" width="84" alt="modaNitor app icon" />
  <h1>modaNitor</h1>
  <p>
    <strong>Free, open-source iStat Menus alternative for Apple Silicon Macs</strong><br />
    Explains <em>why</em> your Mac is slow, writing heavily to disk, refusing to sleep, or losing power — without filling your menu bar with raw sensor gauges.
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

**modaNitor** is a native Swift/SwiftUI macOS diagnostic utility and free, open-source **iStat Menus alternative** built for Apple Silicon Macs. Instead of showing dozens of raw sensor readings, it starts with a one-line verdict in your menu bar, surfaces the cause behind slowdowns, sustained disk writes, sleep blockers, and charger shortfalls, tracks 30-day per-drive SSD health, and lets you act directly or mute individual alerts.

## Why modaNitor

Traditional Mac system monitors show CPU, memory, and battery charts well, but leave you connecting the dots when something feels wrong:

- **Activity Monitor splits related work across dozens of processes.** Virtual machines, browser renderers, background helpers, dev servers, and AI coding agents often hide behind generic runtime names. `modaNitor` groups child processes under the app that launched them and inspects developer & AI child processes on demand to reveal their runtime, listening ports, and working directory.
- **Brief spikes are gone by the time you check.** `modaNitor` logs sustained slowdowns (15 seconds or longer) from low memory pressure, a saturated CPU, or thermal throttling—and marks those windows directly on its 7-day app and process history charts.
- **Runaway background writes and SSD wear go unnoticed.** `modaNitor` tracks per-app and per-PID disk reads and logical writes (including repeated overwrites) for 30 days, sends opt-in **Sustained write alerts**, offers optional 30-second file tracing to spot repeatedly overwritten paths, and compares 30-day per-drive write trends alongside read-only NVMe SMART health.
- **Sleep and charger issues are invisible in standard gauges.** `modaNitor` tracks macOS sleep assertions (including attributing `coreaudiod` playback assertions back to the real app) and compares live system power draw against charger input so you know immediately when a MacBook is draining while plugged in.
- **Lightweight and zero-permission for routine monitoring.** Core monitoring—including process disk activity and NVMe SMART health—requires no administrator password, Accessibility, Screen Recording, or Full Disk Access (only optional on-demand 30-second file tracing requests macOS administrator approval for `fs_usage`). Polling slows down automatically in the background, and all history stays locally on your Mac.

## Key Features

### Menu Bar Verdict & Live Telemetry Popover

- **Minimal menu bar footprint**: Shows a compact template pulse icon that switches to **Slow** during an active slowdown. Enable **Menu bar live readout** in **Settings → General** to display a compact `CPU% · Memory GB` readout beside the icon while healthy without crowding notched MacBook menu bars.
- **Actionable findings**: Click the menu bar icon to check your Mac’s status. Choose **Details** to open the relevant page. Where available, **Quit** asks the app to quit normally, and **Mute alert** turns off that specific alert. You can restore muted alerts in **General**.
- **Live telemetry cards & top apps**: View live **CPU** (% busy and core count), **Memory** (used memory, swap, and memory pressure), **Power** (battery state and system watts, or wall power on desktop Macs), and **Thermal** state (Nominal, Fair, Serious, Critical), followed by the **Top Active Apps** ranked by combined CPU and memory share.

### Slowdown Detection & History

- **Three concrete slowdown causes**: Flags **Low memory** (macOS memory pressure warning or critical), **Overheating** (serious or critical thermal state), and **CPU full** (≥ 90% host CPU utilization).
- **Sustained slowdown log**: Records any slowdown lasting **15 seconds or more** (closing the event after 30 seconds of recovery so one episode is not split into fragments) along with the top consuming app during that window. Retains up to 200 events for 30 days locally.
- **7-day searchable Usage History**: Records per-minute memory and CPU usage for apps and sub-processes—including ones that have already quit—over **1 hour**, **24 hours**, or **7 days** in a local SQLite database. Charts highlight slowdown intervals, break cleanly across sleep or inactive gaps, and support sorting by App, Average, Peak, or Active time plus instant search (`⌘F`).

### Disk Activity, Sustained Write Alerts & SSD Health

- **App & PID disk activity (30-day history)**: Open **Disk activity** (**Apps & PIDs**) to track process disk reads and logical writes—including repeated overwrites to the same file even when file size does not change. Sort by live rates (`Read/s`, `Write/s`) or today's totals (`Read today`, `Written today`), search by app, process name, or PID (`⌘F`), expand an app and select a PID to isolate its trend, or review totals and average rates (computed over actual observed time) across **Live** (last 3 minutes), **1 hour**, **24 hours**, **7 days**, or **30 days**.
- **Sustained write alerts**: Off by default. Enable and customize them in **Disk activity** or **General**. Defaults to **1 MB/s** of combined logical writes across an app's processes sustained for **5 minutes** (configurable from **0.1–1,000 MB/s** and **1–60 minutes**). Brief spikes are filtered out; each episode alerts once and rearms after **30 seconds** below 80% of the threshold or a full monitoring window below the threshold. Each notification displays the **app name**, **total bytes written**, **duration**, and **average rate**; click it to jump to **Disk activity** focused on that app and its processes. Expand an app (or use the focused alert bar) to **mute** write alerts for that app, and **restore** them anytime from **Disk activity** or **General**. Totals aggregate per-process logical writes and may differ from physical SSD writes.
- **SSD health & 30-day drive write trends**: Switch to **SSD health** inside **Disk activity** to inspect per-device whole-drive write trends, total bytes written, and actual observed time over **Live** (last 3 minutes), **1 hour**, **24 hours**, **7 days**, or **30 days**, alongside total bytes written since the storage driver loaded. Periods without consecutive readings (sleep, disconnect, or counter resets) are left blank as gaps. On drives supporting **NVMe SMART**, read-only queries—requiring no administrator access and run only while the **SSD health** view is visible—show **critical warnings** (decoded when non-zero), **manufacturer-estimated endurance used**, and **lifetime host writes** (512,000 bytes per unit). Whole-drive trends read IOKit storage driver write counters and **Apps & PIDs** aggregates process logical writes; **neither measures physical writes inside the NAND flash memory**.
- **On-demand 30-second file tracing**: Click the file icon beside a running app or PID in **Disk activity** and choose **Authorize & Trace** to run an administrator-approved `fs_usage` trace for up to **30 seconds** (stoppable anytime, up to 128 processes per app target). Sort by **Reads**, **Writes**, **Read**, or **Written** to spot repeatedly overwritten files; results stay in memory until you close the trace sheet.

### App-Grouped Usage & Lazy Dev/AI Attribution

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

- **Low overhead**: Polls every **3 seconds** while the popover or window is open and drops to **10 seconds** in the background (with a 2-second coalescing tolerance). Estimated readings for system/other-user processes run only while the UI is open or a slowdown is active (throttled to at most once every 30 seconds), avoiding idle `ps` forks.
- **Opt-in macOS alerts**: System notifications are off by default. Enable **Slowdown alerts** (in **General**, rate-limited to once every 10 minutes), **Sleep blocker alerts** (in **Sleep**, after 1 hour, once per blocker until cleared, excluding apps with muted sleep alerts), or **Sustained write alerts** (in **Disk activity** or **General**, customizable rate and duration with per-app mute/restore). Verify delivery with **Send Test Notification** in **General**, and click any alert to jump straight to the relevant page.

## Comparison

`modaNitor` is designed for **cause-first diagnostics** rather than comprehensive raw hardware telemetry. Choose the tool that matches how you monitor your Mac:

| Capability | modaNitor | [iStat Menus](https://bjango.com/mac/istatmenus/) | [Stats](https://github.com/exelban/stats) |
| :--- | :--- | :--- | :--- |
| **Price & License** | Free & open source (Apache 2.0) | Paid commercial license / Setapp (closed source) | Free & open source (MIT) |
| **Primary focus** | Explains *why* your Mac is slow, writing heavily, awake, or draining | Full menu bar telemetry, graphs & sensor suite | Customizable menu bar system monitor modules |
| **Sustained slowdown log** | Built-in (≥ 15 s low memory, CPU full, or thermal throttling) | Manual inspection via historical graphs | Live & short-term module graphs |
| **Disk activity, write alerts & SSD health** | App & PID read/write history (30 d), sustained write alerts, optional 30 s file tracing, 30 d per-drive write trends & read-only NVMe SMART | Disk I/O, space & SMART graphs | Disk usage, I/O & SMART modules |
| **Sleep blocker diagnostics** | Built-in (with `coreaudiod` owner attribution & 1 h alerts) | Not a dedicated sleep-assertion view | Not a dedicated sleep-assertion view |
| **Charger shortfall & power history** | Live drain warning + aligned 7-day battery & wattage charts | Battery, power, adapter wattage & historical graphs | Battery & wattage telemetry |
| **App-grouped usage & Dev/AI attribution** | Groups child processes by launching app; lazy Dev/AI child inspection (ports, CWD, safe Stop) | Per-process CPU/memory top lists | Per-process CPU/memory top lists |
| **Network** | Per-app traffic history (30 d) and bandwidth charts, a searchable connection list with country flags, and a live route map from each app through the proxy, interface and gateway to its destinations, plus VM, container and VPN networks | Bandwidth graphs | Bandwidth module |
| **GPU, fan RPM & per-sensor temps** | Not included (focuses on slowdowns, network routes, disk activity & SSD health, sleep, and power) | Full suite (network, GPU, fans, temperatures, weather, clocks) | Broad modules (GPU, network, sensors, Bluetooth) |
| **Permissions & privacy** | Zero permissions for routine monitoring (admin approval for optional 30 s file tracing only); 100% local, no telemetry | Optional helper for fan control & elevated metrics | Runs locally; optional helper/permissions vary by module |
| **Platform** | macOS 15+ (Apple Silicon), native Swift/SwiftUI | macOS (Apple Silicon & Intel) | macOS (Apple Silicon & Intel) |

### What modaNitor does NOT include

To stay focused on actionable diagnostics with minimal overhead, `modaNitor` intentionally omits:

- **Menu bar network speed**: Traffic history, connections and routes live in **Network**. There is no speed readout in the menu bar.
- **Fan RPM, fan control & per-sensor temperatures**: Reports macOS system thermal state (Nominal, Fair, Serious, Critical) rather than individual die/chassis sensor temperatures or fan speed controls.
- **GPU utilization & menu bar widgets**: No GPU load/VRAM gauges, Bluetooth battery meters, weather, or world clocks.
- **Physical NAND flash write measurement**: Whole-drive write trends come from IOKit storage driver counters, **Apps & PIDs** aggregates per-process logical writes, and NVMe SMART reports host write units—none of these measure internal NAND flash writes or SSD write amplification.
- **Force-quitting or killing macOS system processes**: **Quit** and **Stop** always send normal termination requests (`terminate()` / `SIGTERM`) and skip macOS system processes.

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
- **Disk activity**: Requires two consecutive readings. Cached reads and short-lived processes can be missed. Process logical writes can differ from physical SSD writes. Historical average rates divide by the total observed time in the selected range.
- **Network destinations**: Direct connections show addresses, not host names. Host names for proxied connections need a mihomo-based client set as the system proxy.
- **Country flags**: Inferred from IP addresses with data from [DB-IP](https://db-ip.com) and can be wrong. Cloudflare’s anycast addresses have no fixed location and use their registered country. Proxied host names show where they resolve near your proxy’s exit.
- **Network traffic**: Proxied traffic counts for both the app and the proxy, so apps can add up to more than this Mac’s total. For connections that close between readings, your own processes use the final byte counts reported by an undocumented Apple framework (`NetworkStatistics`); system processes are estimated. If macOS removes the framework, all of them are estimated.
- **SSD health & drive trends**: Whole-drive trends use deltas in IOKit `IOBlockStorageDriver` write counters and establish a new baseline after sleep, a disconnect, or a counter reset (leaving gaps where consecutive readings are unavailable). NVMe SMART lifetime host writes use 512,000 bytes per unit. Neither storage driver counters nor process logical writes reflect actual physical writes inside NAND flash memory. Some external drives expose neither a solid-state media type nor NVMe SMART health data.
- **File tracing**: Counts successful read and write calls per regular file path and process, including cache hits and repeated overwrites. Covers your running processes present at the start (up to 128 processes per app target) and stops if any exits. Memory-mapped I/O and short-lived activity can be missed; calls without a verified process or regular file are omitted.

## Privacy & Permissions

- **Zero permissions for routine monitoring**: Core CPU, memory, thermal, sleep, power, process disk activity, and read-only NVMe SMART monitoring require no administrator password, Accessibility, Screen Recording, or Full Disk Access.
- **Optional file tracing**: Only on-demand 30-second file tracing uses macOS administrator authorization for `fs_usage`. It reads file paths and call metadata only (never file contents), and results stay in memory on your Mac until you close the trace sheet.
- **100% local storage**: Stored only under `~/Library/Application Support/modaNitor/` on your Mac:
  - `history.sqlite` retains app/process usage (skipping tiny processes below 50 MB / 0.02 cores) and power history for **7 days**, and per-minute disk activity, per-app network totals, hourly per-site network totals and per-drive SSD write history for **30 days**. **Clear history** in **History** permanently clears usage, disk activity, network, SSD, and power history.
  - `slowdowns.json` retains up to 200 slowdown events for **30 days**.
- **Privacy-preserving local identifiers**: Muted apps for sustained write alerts store a local SHA-256 digest and display name rather than full user paths. SSD history stores a local digest of capacity and the whole-drive UUID (falling back to model and serial number on direct connections), observed time, and bytes written; missing or conflicting identities limit history to the current connection and app session, and conflicting keys expire with history.
- **No accounts, no telemetry**: `modaNitor` collects no analytics and disables Sparkle system profiling (`SUEnableSystemProfiling = false`).
- **Network**: Reads connection addresses, ports and byte counts every 5 seconds in the background, never contents. Per-app totals (by minute) and per-app totals for each site, as main domain or IP address (by hour), are saved on this Mac for 30 days. It makes read-only queries to a mihomo-based proxy’s local control socket for destination host names. Country flags come from a bundled IP database and need no network access. Looking up proxied host names is off by default; when you turn it on, host names are sent through your proxy to Cloudflare DNS (cloudflare-dns.com). Change it in **General**. **Trace internet path** runs only when clicked: it traces hops to your public DNS server (or 1.1.1.1) and asks Cloudflare for your public IP.
- **Optional update checks**: Apart from **Trace internet path** and the optional site lookup, the only network activity is checking for signed Sparkle updates, which you can disable in **Updates**.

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

Bug reports and pull requests are welcome on [GitHub](https://github.com/ModaInnovation/modanitor). Core diagnostic rules live in [`Sources/modaNitor/Diagnosis.swift`](Sources/modaNitor/Diagnosis.swift), process sampling and grouping in [`Sources/modaNitor/Sampler.swift`](Sources/modaNitor/Sampler.swift) and [`Sources/modaNitor/Usage.swift`](Sources/modaNitor/Usage.swift), disk activity, sustained write alerts, SSD health, and file tracing in [`Sources/modaNitor/DiskActivity.swift`](Sources/modaNitor/DiskActivity.swift), [`Sources/modaNitor/WriteAlerts.swift`](Sources/modaNitor/WriteAlerts.swift), [`Sources/modaNitor/SSD.swift`](Sources/modaNitor/SSD.swift), and [`Sources/modaNitor/FileTrace.swift`](Sources/modaNitor/FileTrace.swift), and on-demand developer/AI child attribution in [`Sources/modaNitor/DevAttribution.swift`](Sources/modaNitor/DevAttribution.swift).

## License

Licensed under the [Apache License 2.0](LICENSE).

## Part of the Moda Innovation Suite

**modaNitor** is part of [Moda Innovation](https://modainnovation.com) — a free, open-source suite of native Apple Silicon macOS utilities, installable individually or together via [Moda Hub](https://modainnovation.com/downloads).

| App | What it does | Links |
| :--- | :--- | :--- |
| **modaNitor** | Mac diagnostics for slowdowns, disk activity & SSD health, sleep blockers, and charger shortfalls | [Website](https://modainnovation.com/modanitor) · [GitHub](https://github.com/ModaInnovation/modanitor) |
| **modaClean** | Developer & AI coding disk cleaner, folder size map, and related-file app uninstaller | [Website](https://modainnovation.com/modaclean) · [GitHub](https://github.com/ModaInnovation/modaclean) |
| **modaBar** | Menu bar icon manager with search, notch support, and multi-display handling | [Website](https://modainnovation.com/modabar) · [GitHub](https://github.com/ModaInnovation/modabar) |
| **modaShot** | Native screenshot, scrolling capture, annotation, OCR, GIF, and screen recording tool | [Website](https://modainnovation.com/modashot) · [GitHub](https://github.com/ModaInnovation/modashot) |
| **modaTile** | Window manager with drag snapping, keyboard shortcuts, custom layouts, and window groups | [Website](https://modainnovation.com/modatile) · [GitHub](https://github.com/ModaInnovation/modatile) |
| **modaPaste** | Local-first clipboard manager with searchable history, pinned items, and quick paste | [Website](https://modainnovation.com/modapaste) · [GitHub](https://github.com/ModaInnovation/modapaste) |

---

<sub>Other product names are trademarks of their respective owners. Moda Innovation is not affiliated with them.</sub>
