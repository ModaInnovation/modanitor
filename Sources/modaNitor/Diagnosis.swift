import Foundation
import ModaAppCore

enum SlowKind: String, Codable, Sendable {
    case memory, cpu, heat

    var title: String {
        switch self {
        case .memory: tr("内存不足", "Low memory")
        case .cpu: tr("处理器跑满", "CPU full")
        case .heat: tr("过热降速", "Overheating")
        }
    }
}

struct Finding: Identifiable, Equatable {
    enum Level { case bad, warning, info }
    enum Target: Equatable { case app(String), sleep, power }

    /// 同时用来记住「这是我要的」，所以必须在多次启动之间保持不变。
    let id: String
    let level: Level
    let title: String
    let detail: String
    let target: Target
    /// 可以直接退出的应用。
    let quitID: String?
}

struct Report: Equatable {
    let slow: SlowKind?
    let title: String
    let detail: String
    let findings: [Finding]
}

enum Diagnosis {
    static let sleepThreshold: TimeInterval = 3600
    static let vmThreshold: UInt64 = 4 << 30

    /// 这一刻是否已经影响使用。持续多久才算卡顿由 SlowdownLog 判断。
    static func slowKind(_ snapshot: Snapshot) -> SlowKind? {
        slowKind(pressure: snapshot.pressure, hot: snapshot.hot, busy: snapshot.busy)
    }

    static func slowKind(pressure: MemoryPressure, hot: Bool, busy: Double) -> SlowKind? {
        if pressure != .normal { return .memory }
        if hot { return .heat }
        return busy >= 0.9 ? .cpu : nil
    }

    static func topApp(_ snapshot: Snapshot, for kind: SlowKind) -> AppUsage? {
        kind == .memory ? snapshot.apps.max { $0.memory < $1.memory } : snapshot.apps.max { $0.cores < $1.cores }
    }

    static func report(
        _ snapshot: Snapshot, slow: SlowKind?, dismissed: Set<String> = [], performanceCores: Int = 0, now: Date = Date()
    ) -> Report {
        var findings: [Finding] = []
        let top = slow.flatMap { topApp(snapshot, for: $0) }

        if let slow, let top {
            findings.append(Finding(
                id: "slow", level: .bad,
                title: slow == .memory
                    ? tr(Format.chinese("\(top.name) 占了 \(Format.memory(top.memory)) 内存"), "\(top.name) is using \(Format.memory(top.memory))")
                    : tr(Format.chinese("\(top.name) 占了 \(Format.cores(top.cores))处理器"), "\(top.name) is using \(Format.cores(top.cores)) of CPU"),
                detail: tr("现在它占得最多。", "It’s using the most right now."),
                target: .app(top.id), quitID: top.isSystem ? nil : top.id
            ))
        }

        for (owner, since) in longBlockers(snapshot, now: now) {
            guard let app = snapshot.apps.first(where: { $0.id == owner }), !app.isSystem else { continue }
            findings.append(Finding(
                id: "sleep:\(owner)", level: .warning,
                title: tr(Format.chinese("\(app.name) 让 Mac 不能自动休眠"), "\(app.name) is keeping your Mac awake"),
                detail: tr("已经持续 \(Format.duration(now.timeIntervalSince(since)))。", "For \(Format.duration(now.timeIntervalSince(since))) so far."),
                target: .sleep, quitID: app.id
            ))
        }

        if snapshot.power.hasBattery, snapshot.power.pluggedIn, !snapshot.power.charging,
           let current = snapshot.power.batteryMilliamps, current < -300 {
            findings.append(Finding(
                id: "drain", level: .warning,
                title: tr("插着电，电池还在掉电", "Plugged in, but the battery is draining"),
                detail: tr("充电器给的功率不够现在用。", "The charger can’t keep up with current use."),
                target: .power, quitID: nil
            ))
        } else if let watts = snapshot.power.adapterWatts, isLowPower(watts, performanceCores: performanceCores) {
            findings.append(Finding(
                id: "adapter", level: .info,
                title: tr("当前供电只有 \(watts) 瓦", "Only \(watts) W of power is coming in"),
                detail: tr("平时够用，长时间高负载时可能不够。", "Fine for everyday use. It may fall short under sustained load."),
                target: .power, quitID: nil
            ))
        }

        for app in snapshot.apps where app.vmMemory >= vmThreshold && app.id != top?.id {
            findings.append(Finding(
                id: "vm:\(app.id)", level: .info,
                title: tr(Format.chinese("\(app.name) 的虚拟机占了 \(Format.memory(app.vmMemory)) 内存"), "\(app.name)’s virtual machine is using \(Format.memory(app.vmMemory))"),
                detail: tr("虚拟机会一直占着分到的内存。", "Virtual machines hold on to the memory they were given."),
                target: .app(app.id), quitID: nil
            ))
        }

        let visible = findings.filter { $0.id == "slow" || !dismissed.contains($0.id) }
        return Report(slow: slow, title: headline(slow, top: top), detail: subtitle(slow, count: visible.count), findings: visible)
    }

    /// 每个应用只保留最早的一条，且持续超过一小时才值得提醒。
    static func longBlockers(_ snapshot: Snapshot, now: Date) -> [(owner: String, since: Date)] {
        var earliest: [String: Date] = [:]
        for blocker in snapshot.blockers {
            guard let owner = snapshot.ownerByPID[blocker.pid] else { continue }
            earliest[owner] = min(earliest[owner] ?? .distantFuture, blocker.since)
        }
        return earliest.filter { now.timeIntervalSince($0.value) >= sleepThreshold }
            .sorted { $0.value < $1.value }.map { ($0.key, $0.value) }
    }

    /// ponytail: 按性能核数量粗分机型。基础款芯片最多 4 个性能核，30 瓦就够；更大的芯片低于 60 瓦才提醒。
    /// 苹果改变核心配置后需要换成按机型查表。
    static func isLowPower(_ watts: Int, performanceCores: Int) -> Bool {
        watts > 0 && watts < (performanceCores > 4 ? 60 : 30)
    }

    private static func headline(_ slow: SlowKind?, top: AppUsage?) -> String {
        guard let slow else { return tr("运行正常", "Running normally") }
        let name = top?.name ?? tr("系统", "the system")
        return switch slow {
        case .memory: tr(Format.chinese("内存紧张，\(name) 占得最多"), "Memory is tight. \(name) is using the most")
        case .cpu: tr(Format.chinese("处理器快跑满了，\(name) 占得最多"), "The CPU is nearly full. \(name) is using the most")
        case .heat: tr("Mac 过热，正在降速", "Your Mac is hot and slowing down")
        }
    }

    private static func subtitle(_ slow: SlowKind?, count: Int) -> String {
        switch slow {
        case .memory: tr("系统正在压缩内存，或拿硬盘顶替，所以会变慢。", "macOS is compressing memory or using the disk instead, which slows things down.")
        case .cpu: tr("其他应用要排队，反应会变慢。", "Other apps have to wait their turn.")
        case .heat: tr("降低占用，或移到通风的地方。", "Lower the load, or move it somewhere cooler.")
        case nil:
            count == 0
                ? tr("没有需要处理的事。", "Nothing needs your attention.")
                : tr("有 \(count) 件事值得知道。", count == 1 ? "1 thing worth knowing." : "\(count) things worth knowing.")
        }
    }

    /// 展开一行时的说明。只写能从读数里确认的内容。
    static func explanation(_ app: AppUsage) -> String {
        var parts: [String] = []
        if app.vmMemory > 0 {
            parts.append(tr("其中 \(Format.memory(app.vmMemory)) 是虚拟机占的，闲着时也不会马上还给系统。",
                            "\(Format.memory(app.vmMemory)) of this is a virtual machine. It isn’t returned right away, even when idle."))
        } else if app.count > 1 {
            parts.append(tr("\(app.count) 个进程合在一起算，最大的一个是 \(Usage.baseName(app.largest.path))，占 \(Format.memory(app.largest.memory))。",
                            "\(app.count) processes counted together. The largest is \(Usage.baseName(app.largest.path)) at \(Format.memory(app.largest.memory))."))
        }
        if app.isSystem {
            parts.append(tr("这是 macOS 自带的进程，不建议手动结束。", "This ships with macOS. Ending it isn’t recommended."))
        }
        if app.estimated {
            parts.append(tr("系统不允许读取它的精确占用，内存是估计值。", "macOS doesn’t allow an exact reading, so memory is an estimate."))
        }
        return parts.isEmpty ? tr("只有一个进程。", "A single process.") : parts.joined(separator: tr("", " "))
    }
}

enum Format {
    /// 应用名可能以中文或英文结尾。两侧都是汉字时去掉中间的空格。
    static func chinese(_ text: String) -> String {
        text.replacingOccurrences(of: #"(?<=\p{Han}) (?=\p{Han})"#, with: "", options: .regularExpression)
    }

    static func memory(_ bytes: UInt64) -> String {
        let gigabytes = Double(bytes) / Double(1 << 30)
        return gigabytes >= 1 ? String(format: "%.1f GB", gigabytes) : "\(Int((Double(bytes) / Double(1 << 20)).rounded())) MB"
    }

    static func cores(_ value: Double) -> String {
        if value < 0.05 { return tr("几乎不占", "~0") }
        let text = String(format: "%.1f", value)
        return tr("\(text) 核", text == "1.0" ? "1.0 core" : "\(text) cores")
    }

    /// 表格里用的短格式。中文本来就短，和正文一致。
    static func shortDuration(_ seconds: TimeInterval) -> String {
        let full = duration(seconds)
        return tr(full, full.replacingOccurrences(of: #" hours?"#, with: " h", options: .regularExpression)
            .replacingOccurrences(of: #" minutes?"#, with: " min", options: .regularExpression))
    }

    static func duration(_ seconds: TimeInterval) -> String {
        let minutes = max(1, Int((seconds / 60).rounded(.down)))
        let (days, hours, rest) = (minutes / 1440, minutes / 60 % 24, minutes % 60)
        var parts: [String] = []
        if days > 0 { parts.append(tr("\(days) 天", days == 1 ? "1 day" : "\(days) days")) }
        if hours > 0 { parts.append(tr("\(hours) 小时", hours == 1 ? "1 hour" : "\(hours) hours")) }
        if rest > 0, days == 0 { parts.append(tr("\(rest) 分钟", rest == 1 ? "1 minute" : "\(rest) minutes")) }
        return parts.joined(separator: " ")
    }
}
