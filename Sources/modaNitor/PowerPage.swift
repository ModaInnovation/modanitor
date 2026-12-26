import ModaAppCore
import ModaDesign
import SwiftUI

struct PowerPage: View {
    @ObservedObject var monitor: Monitor

    var body: some View {
        let power = monitor.snapshot?.power ?? PowerState()
        if power.hasBattery { PowerHistory(monitor: monitor) }
        ModaSettingsSection(tr("充电器", "Charger")) {
            if let watts = power.adapterWatts, watts > 0 {
                ModaSettingRow(tr("供电功率", "Power"), detail: Diagnosis.isLowPower(watts, performanceCores: monitor.performanceCores)
                    ? tr("平时够用。想在高负载时也稳定，换用功率更高的充电器，直接插在 Mac 上。", "Fine for everyday use. For sustained heavy work, plug a higher-wattage charger straight into your Mac.") : nil) {
                    value(tr("\(watts) 瓦", "\(watts) W"))
                }
                if let volts = power.adapterVolts, let amps = power.adapterAmps {
                    ModaSettingsDivider()
                    ModaSettingRow(tr("电压和电流", "Voltage and current")) { value(String(format: "%.0f V · %.1f A", volts, amps)) }
                }
            } else {
                ModaSettingRow(power.hasBattery ? tr("没有连接充电器", "No charger connected") : tr("这台 Mac 直接用电源供电", "This Mac runs on wall power")) { EmptyView() }
            }
        }
        if power.hasBattery {
            ModaSettingsSection(tr("电池", "Battery")) {
                ModaSettingRow(tr("电量", "Charge"), detail: status(power)) { value(power.percent.map { "\($0)%" } ?? "—") }
                ModaSettingsDivider()
                ModaSettingRow(tr("最大容量", "Maximum capacity"), detail: tr("与「系统设置」一致，相对于全新时。", "Same as System Settings, relative to new.")) {
                    value(monitor.maximumCapacity ?? "—")
                }
                ModaSettingsDivider()
                ModaSettingRow(tr("循环次数", "Cycle count")) { value(power.cycles.map(String.init) ?? "—") }
            }
            .task { await monitor.loadMaximumCapacity() }
        }
    }

    private func status(_ power: PowerState) -> String {
        if !power.pluggedIn { return tr("正在使用电池", "On battery") }
        if power.charging { return tr("正在充电", "Charging") }
        if let current = power.batteryMilliamps, current < -300 { return tr("插着电，但还在掉电", "Plugged in, but draining") }
        return tr("已接通电源，没有在充电", "Plugged in, not charging")
    }

    private func value(_ text: String) -> some View {
        Text(verbatim: text).font(ModaTypography.body.monospacedDigit()).foregroundStyle(ModaTheme.quiet)
    }
}
