import CNVMe
import CryptoKit
import Foundation
import IOKit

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
    var temporary: Bool { id.hasPrefix("~") }

    var isolated: Self {
        var copy = self
        copy.id = "~" + Self.digest("\(Self.session)-\(connection)")
        return copy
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
        guard IOIteratorIsValid(iterator) != 0 else { return nil }
        return devices.sorted { a, b in
            if (a.builtIn == true) != (b.builtIn == true) { return a.builtIn == true }
            return a.name < b.name
        }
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
            let capacity = property(media, "Size") as? UInt64
            let id = historyID(info, capacity: capacity, mediaUUID: property(media, "UUID") as? String,
                               interconnect: bus?["Physical Interconnect"] as? String)
            let drive = Self(id: id, connection: connection, name: name, capacity: capacity, builtIn: builtIn,
                             readHealth: { SSDHealth.read(service: serviceID) }, written: stats?["Bytes (Write)"] as? UInt64)
            return id.isEmpty ? drive.isolated : drive
        }
        return nil
    }

    static func historyID(_ info: [String: Any], capacity: UInt64?, mediaUUID: String?, interconnect: String?) -> String {
        guard let capacity, capacity > 0 else { return "" }
        // 只认整盘介质 UUID。USB 等桥接总线可能只提供转接器的型号和序列号。
        if let uuid = mediaUUID.flatMap(UUID.init(uuidString:)), Set(uuid.uuidString).count > 2 {
            return digest("media\0\(uuid.uuidString)\0\(capacity)")
        }
        guard let interconnect, ["Apple Fabric", "PCI-Express", "PCI", "SATA", "ATA"].contains(interconnect),
              let model = info["Product Name"] as? String, !model.isEmpty,
              let serial = (info["Serial Number"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              Set(serial).count > 1, !["unknown", "none", "n/a"].contains(serial.lowercased()) else { return "" }
        return digest("drive\0\(model)\0\(serial)\0\(capacity)")
    }

    private static func digest(_ key: String) -> String {
        Data(SHA256.hash(data: Data(key.utf8)).prefix(16)).base64EncodedString()
    }
}
