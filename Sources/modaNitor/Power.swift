import Foundation
import IOKit
import IOKit.ps
import IOKit.pwr_mgt

/// 一个正在阻止自动休眠的进程。
struct SleepBlocker: Equatable, Sendable {
    let pid: pid_t
    let since: Date
    let reason: String
}

struct PowerState: Equatable, Sendable {
    var hasBattery = false
    var pluggedIn = false
    var charging = false
    var percent: Int?
    var adapterWatts: Int?
    var adapterVolts: Double?
    var adapterAmps: Double?
    var cycles: Int?
    /// 毫安，负数表示电池在放电。
    var batteryMilliamps: Int?
    /// 充电器实际送进来的功率。读不到时为 nil，没插电时为 0。
    var inputWatts: Double?
    /// 整台 Mac 正在用的功率。
    var loadWatts: Double?
}

enum Power {
    /// powerd 的「屏幕亮着」不算，屏幕一关就会解除。
    static func blockers() -> [SleepBlocker] {
        var result: Unmanaged<CFDictionary>?
        guard IOPMCopyAssertionsByProcess(&result) == kIOReturnSuccess,
              let byProcess = result?.takeRetainedValue() as? [NSNumber: [[String: Any]]] else { return [] }
        return byProcess.flatMap { pid, list in list.compactMap { parse($0, pid: pid.int32Value) } }
            .filter { baseName($0.pid) != "powerd" }
    }

    static func parse(_ assertion: [String: Any], pid: pid_t) -> SleepBlocker? {
        let types = ["PreventUserIdleSystemSleep", "PreventSystemSleep", "NoIdleSleepAssertion", "PreventUserIdleDisplaySleep", "NoDisplaySleepAssertion"]
        guard let type = assertion["AssertType"] as? String, types.contains(type),
              let since = assertion["AssertStartWhen"] as? Date else { return nil }
        // 播放声音时由 coreaudiod 代为申请，这里还原成真正在播放的应用。
        let owner = (assertion["AssertionOnBehalfOfPID"] as? NSNumber)?.int32Value ?? pid
        return SleepBlocker(pid: owner, since: since, reason: assertion["AssertName"] as? String ?? "")
    }

    private static func baseName(_ pid: pid_t) -> String {
        Sampler.executablePath(pid).map(Usage.baseName) ?? ""
    }

    static func state() -> PowerState {
        var state = PowerState()
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
        if service != 0 {
            defer { IOObjectRelease(service) }
            var properties: Unmanaged<CFMutableDictionary>?
            if IORegistryEntryCreateCFProperties(service, &properties, kCFAllocatorDefault, 0) == KERN_SUCCESS,
               let battery = properties?.takeRetainedValue() as? [String: Any], battery["BatteryInstalled"] as? Bool != false {
                state.hasBattery = true
                state.pluggedIn = battery["ExternalConnected"] as? Bool ?? false
                state.charging = battery["IsCharging"] as? Bool ?? false
                state.percent = battery["CurrentCapacity"] as? Int
                state.cycles = battery["CycleCount"] as? Int
                // 放电时是负数，部分机型以无符号数返回，按位还原。
                state.batteryMilliamps = (battery["InstantAmperage"] as? NSNumber).map { Int($0.int64Value) }
                (state.inputWatts, state.loadWatts) = watts(battery, pluggedIn: state.pluggedIn)
            }
        }
        if let adapter = IOPSCopyExternalPowerAdapterDetails()?.takeRetainedValue() as? [String: Any] {
            state.adapterWatts = adapter["Watts"] as? Int
            state.adapterVolts = (adapter["AdapterVoltage"] as? Double).map { $0 / 1000 }
            state.adapterAmps = (adapter["Current"] as? Double).map { $0 / 1000 }
        }
        return state
    }

    /// 插电时用系统的功耗读数。用电池时充电器读数可能还停在拔掉之前，改用电池放电的电压乘电流。
    static func watts(_ battery: [String: Any], pluggedIn: Bool) -> (input: Double?, load: Double?) {
        func number(_ value: Any?) -> Double? { (value as? NSNumber).map { Double($0.int64Value) } }
        guard pluggedIn else {
            guard let volts = number(battery["Voltage"]), let amps = number(battery["Amperage"]) else { return (0, nil) }
            return (0, max(0, -volts * amps / 1_000_000))
        }
        let telemetry = battery["PowerTelemetryData"] as? [String: Any]
        return (number(telemetry?["SystemPowerIn"]).map { $0 / 1000 }, number(telemetry?["SystemLoad"]).map { $0 / 1000 })
    }

    /// 与「系统设置」一致的电池最大容量。自己用设计容量换算会和系统显示的不同，所以直接读系统报告。
    static func maximumCapacity() -> String? {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/sbin/system_profiler")
        task.arguments = ["SPPowerDataType", "-json"]
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = FileHandle.nullDevice
        guard (try? task.run()) != nil else { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        return parseMaximumCapacity(data)
    }

    static func parseMaximumCapacity(_ data: Data) -> String? {
        let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        let items = root?["SPPowerDataType"] as? [[String: Any]] ?? []
        return items.lazy.compactMap { ($0["sppower_battery_health_info"] as? [String: Any])?["sppower_battery_health_maximum_capacity"] as? String }.first
    }
}
