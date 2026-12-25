<h1 align="center">
  <img src="Resources/modaNitor.png" width="80" alt=""><br>
  modaNitor
</h1>

<p align="center">
  <strong>Diagnostics for your Mac</strong><br>
  Find out why it’s slow, won’t sleep or isn’t getting enough power<br>
  Apple silicon · macOS 15 or later · Free and open source
</p>

<p align="center">
  <a href="https://modainnovation.com/modanitor/download"><strong>Download for Mac</strong></a> ·
  <a href="https://modainnovation.com/modanitor">Website</a> ·
  <a href="README.zh-CN.md" lang="zh-CN">简体中文</a>
</p>

Looking for a free, open-source **iStat Menus alternative**? modaNitor focuses on explaining the cause rather than showing every sensor. It’s part of Moda, a free and open-source [Setapp alternative](https://github.com/ModaInnovation).

Click the menu bar icon for a one-line verdict, followed by anything worth knowing. Act on each item directly, or mark it as intended.

## Features

- **Usage** groups scattered processes under the app that opened them, so you can tell who started a virtual machine, an agent or a background service. Search by app or process name.
- **History** charts memory and CPU for every app and process over the past hour, day or week, including ones that have quit, and is searchable too. Slowdowns are marked on the chart.
- **Sleep** lists the apps keeping your Mac awake and for how long.
- **Power** shows charger wattage, maximum battery capacity and cycle count, and charts battery level and power use over time so you can see when the charger falls short. It warns you when the battery drains while plugged in.
- **Slowdowns** records low memory, a full CPU or overheating that lasts 15 seconds or more, so you can check later what was using the most.

No administrator password, Accessibility or Screen Recording access needed. Usage, history, power data and slowdowns stay on this Mac. The app goes online only to check for updates, which you can turn off in **Updates**.

## Installation

1. [Download the latest DMG](https://modainnovation.com/modanitor/download), open it and drag **modaNitor** to **Applications**.
2. Open modaNitor from **Applications**. If macOS blocks the first launch, open **System Settings → Privacy & Security** and choose **Open Anyway**.
3. modaNitor runs in the menu bar. If the menu bar is full and the icon is hidden, open the app again to show its window.

## Known limits

- macOS doesn’t allow exact readings for system processes or other users’ processes. Their memory is shown as an estimate.
- Grouping relies on an undocumented Apple interface. If macOS removes it, each process is counted on its own.
- Quit sends a normal request and never force-quits.

## Build from source

Requires Xcode 26.3 or later.

    bash Tests/run.sh
    ./setup-signing.sh
    ./build.sh

To export screenshots of every page for review:

    MODANITOR_RENDER=/tmp/shots swift test --filter testRenderPages

## License

Apache License 2.0

Other product names are trademarks of their owners. Moda Innovation isn’t affiliated with them.
