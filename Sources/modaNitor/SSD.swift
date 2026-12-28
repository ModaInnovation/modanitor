import CNVMe
import CryptoKit
import Foundation
import IOKit
import os

enum SSDHealth: Equatable, Sendable {
    case smart(warning: UInt8, used: UInt8, hostBytes: Double?)
    case unsupported, denied, unavailable

    static func decode(_ status: IOReturn, _ data: NVMeHealth) -> Self {
        switch status {
        case kIOReturnNotPermitted, kIOReturnNotPrivileged: return .denied
        case kIOReturnUnsupported: return .unsupported
        case kIOReturnSuccess where data.warning != .max:
            // NVMe 的 128 位计数以千个 512 字节为一单位，零表示未报告。
            let units = Double(data.unitsHigh) * 0x1p64 + Double(data.unitsLow)
            let valid = units > 0 && !(data.unitsHigh == .max && data.unitsLow == .max)
            return .smart(warning: data.warning, used: data.used, hostBytes: valid ? units * 512_000 : nil)
        default: return .unavailable
        }
    }

    static func read(service: UInt64?) -> Self {
        guard let service else { return .unsupported }
        let device = IOServiceGetMatchingService(kIOMainPortDefault, IORegistryEntryIDMatching(service))
        guard device != 0 else { return .unavailable }
        defer { IOObjectRelease(device) }
        var data = NVMeHealth()
        let status = ReadNVMeHealth(device, &data)
        return decode(status, data)
    }
}

struct SSDDevice: Identifiable, Sendable {
    var id: String
    let connection: UInt64
    let name: String
    let capacity: UInt64?
    let builtIn: Bool?
    let readHealth: @Sendable () -> SSDHealth
    let written: UInt64?

    // 仅在进程内保留本次连接的随机前缀，避免重启后复用注册表编号。
    private static let session = UUID().uuidString
    private static let ambiguous = OSAllocatedUnfairLock(initialState: Set<String>())
    var temporary: Bool { id.hasPrefix("~") }

    static func identify(_ devices: [Self]) -> [Self] {
        // 同一转接器型号可能为多块盘提供相同序列号。拔走其中一块后也不能复用旧历史。
        let conflicts = ambiguous.withLock { keys in
            for (key, group) in Dictionary(grouping: devices, by: \.id) where group.count > 1 {
                keys.insert(key)
            }
            return keys
        }
        var result = devices
        for index in result.indices {
            let device = result[index]
            if device.id.isEmpty || conflicts.contains(device.id) {
                result[index].id = "~" + digest("\(session)-\(device.connection)")
            }
        }
        return result.sorted { a, b in
            if (a.builtIn == true) != (b.builtIn == true) { return a.builtIn == true }
            return a.name < b.name
        }
    }

    static func sample() -> [Self]? {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOBlockStorageDriver"),
                                           &iterator) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(iterator) }
        var devices: [Self] = []
        while case let driver = IOIteratorNext(iterator), driver != 0 {
            defer { IOObjectRelease(driver) }
            if let device = read(driver: driver) { devices.append(device) }
        }
        return IOIteratorIsValid(iterator) != 0 ? identify(devices) : nil
    }

    private static func property(_ entry: io_registry_entry_t, _ key: String) -> Any? {
        IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
    }

    private static func read(driver: io_service_t) -> Self? {
        var device: io_registry_entry_t = 0
        guard IORegistryEntryGetParentEntry(driver, kIOServicePlane, &device) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(device) }
        guard IOObjectConformsTo(device, "IOBlockStorageDevice") != 0,
              let info = property(device, "Device Characteristics") as? [String: Any],
              info["Medium Type"] as? String == "Solid State" else { return nil }
        let bus = property(device, "Protocol Characteristics") as? [String: Any]
        guard bus?["Physical Interconnect"] as? String != "Virtual Interface" else { return nil }

        // 只取驱动直接挂载的整盘。APFS 容器本身也可能标有 Whole，不能递归查找。
        var children: io_iterator_t = 0
        guard IORegistryEntryGetChildIterator(driver, kIOServicePlane, &children) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(children) }
        while case let media = IOIteratorNext(children), media != 0 {
            defer { IOObjectRelease(media) }
            var connection: UInt64 = 0, service: UInt64 = 0
            guard IOObjectConformsTo(media, "IOMedia") != 0, property(media, "Whole") as? Bool == true,
                  let name = property(media, "BSD Name") as? String,
                  IORegistryEntryGetRegistryEntryID(media, &connection) == KERN_SUCCESS else { continue }
            let stats = property(driver, "Statistics") as? [String: Any]
            let builtIn: Bool?
            switch bus?["Physical Interconnect Location"] as? String {
            case "Internal": builtIn = true
            case "External": builtIn = false
            default: builtIn = nil
            }
            let capable = property(device, "NVMe SMART Capable") as? Bool == true
                && IORegistryEntryGetRegistryEntryID(device, &service) == KERN_SUCCESS
            let serviceID = capable ? service : nil
            return Self(id: historyID(info), connection: connection, name: name,
                        capacity: property(media, "Size") as? UInt64, builtIn: builtIn,
                        readHealth: { SSDHealth.read(service: serviceID) }, written: stats?["Bytes (Write)"] as? UInt64)
        }
        return nil
    }

    static func historyID(_ info: [String: Any]) -> String {
        guard let serial = (info["Serial Number"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              Set(serial).count > 1, !["unknown", "none", "n/a"].contains(serial.lowercased()) else { return "" }
        let model = info["Product Name"] as? String ?? ""
        return digest("\(model)\0\(serial)")
    }

    private static func digest(_ key: String) -> String {
        Data(SHA256.hash(data: Data(key.utf8)).prefix(16)).base64EncodedString()
    }
}
