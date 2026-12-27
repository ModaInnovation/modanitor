<h1 align="center">
  <img src="Resources/modaNitor.png" width="80" alt=""><br>
  modaNitor
</h1>

<p align="center">
  <strong>Mac 诊断工具</strong><br>
  说清楚 Mac 为什么变慢、为什么不休眠、供电够不够<br>
  Apple 芯片 · macOS 15 或更高版本 · 免费开源
</p>

<p align="center">
  <a href="https://modainnovation.com/modanitor/download"><strong>下载 Mac 版</strong></a> ·
  <a href="https://modainnovation.com/modanitor/zh">官网</a> ·
  <a href="README.md" lang="en">English</a>
</p>

modaNitor 是免费开源的 **iStat Menus 平替**，重点是说清原因，而不是列出所有传感器读数。它属于 Moda 系列，一套免费开源的 [Setapp 平替](https://github.com/ModaInnovation)。

点菜单栏图标，先看到一句结论，再看到值得知道的事。每一条都能直接处理，或者标记为「这是我要的」。

## 功能

- **占用**：把零散的进程归到真正打开它的应用。虚拟机、AI 助手和后台服务都能看到是谁启动的。可以按应用或进程名称搜索。
- **历史**：查看每个应用和进程过去 1 小时、24 小时或 7 天的内存和处理器曲线，已经退出的也在，同样可以搜索。卡顿时段会标在图上。
- **磁盘活动**：按应用和 PID 查看实时读写速率、今日累计，或查看近 1 小时、24 小时、7 天、30 天的累计和趋势。点击表头排序，展开应用后点击进程查看它的曲线。数据每分钟汇总一次，保留 30 天，可在「历史」中清空。
- **休眠**：列出正在阻止 Mac 自动休眠的应用，以及持续了多久。
- **供电**：查看充电器功率、电池最大容量和循环次数，并用曲线显示过去的电量和功率，充电器什么时候不够用一眼就能看到。插着电仍在掉电时会提醒。
- **卡顿记录**：内存不足、处理器跑满或过热持续 15 秒以上会被记下来，事后也能查到当时谁占得最多。

不需要管理员密码，也不需要辅助功能或录屏权限。占用、历史、供电数据和卡顿记录只存在这台 Mac 上。应用只在检查更新时联网，可以在「更新」里关闭。

## 安装

1. [下载最新 DMG](https://modainnovation.com/modanitor/download)，打开后把 **modaNitor** 拖入「应用程序」。
2. 从「应用程序」启动。如果系统拦截首次启动，请到「系统设置 → 隐私与安全性」选择「仍要打开」。
3. modaNitor 常驻菜单栏。菜单栏位置不够、图标被收起时，再打开一次应用就会显示主窗口。

## 已知限制

- 其他用户和系统的进程不允许读取精确占用，内存显示为估计值。
- 磁盘活动只统计能连续读取的进程。逻辑写入包含对同一文件的重复覆盖，和 SSD 的物理写入量可能不同。命中缓存的读取、两次采样之间就退出的进程可能漏计。历史平均速率按这段时间内实际观测的总秒数计算。
- 进程归属使用苹果未公开的接口。系统移除该接口后，会退回为每个进程各算各的。
- 「退出」只发送正常退出请求，不会强制结束。

## 本机构建

需要 Xcode 26.3 或更新版本。

    bash Tests/run.sh
    ./setup-signing.sh
    ./build.sh

检查界面时可以导出全部页面的截图：

    MODANITOR_RENDER=/tmp/shots swift test --filter testRenderPages

## 许可证

Apache License 2.0

文中提到的其他产品名称是各自所有者的商标，与 Moda Innovation 没有关联。
