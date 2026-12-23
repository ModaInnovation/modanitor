<h1 align="center">
  <img src="Resources/modaNitor.png" width="80" alt=""><br>
  modaNitor
</h1>

<p align="center">
  <strong>Diagnostics for your Mac</strong><br>
  Find out why it’s slow, won’t sleep or isn’t getting enough power<br>
  Apple silicon · macOS 15 or later · <a href="README.zh-CN.md" lang="zh-CN">简体中文</a>
</p>

Click the menu bar icon for a one-line verdict, followed by anything worth knowing. Act on each item directly, or mark it as intended.

## Features

- **Usage** groups scattered processes under the app that opened them, so you can tell who started a virtual machine, an agent or a background service.
- **History** charts memory and CPU for every app and process over the past hour, day or week, including ones that have quit. Slowdowns are marked on the chart.
- **Sleep** lists the apps keeping your Mac awake and for how long.
- **Power** shows charger wattage, maximum battery capacity and cycle count. It warns you when the battery drains while plugged in.
- **Slowdowns** records low memory, a full CPU or overheating that lasts 15 seconds or more, so you can check later what was using the most.

No administrator password, Accessibility or Screen Recording access needed. All data stays on this Mac.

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
