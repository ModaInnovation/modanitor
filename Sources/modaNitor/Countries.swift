import AppKit
import ModaAppCore
import ModaDesign
import SwiftUI

/// 随应用附带的 IP 国家库。文件只做内存映射，用到哪页才读哪页，查询不联网。
struct CountryDatabase: Sendable {
    static let folder: URL? = {
        if let url = Bundle.main.url(forResource: "countries", withExtension: "bin", subdirectory: "geo") { return url.deletingLastPathComponent() }
        #if DEBUG
        // swift test 没有应用包，直接读仓库里的资源。
        return URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../Resources/geo").standardizedFileURL
        #else
        return nil
        #endif
    }()
    static let shared = folder.flatMap { CountryDatabase(url: $0.appendingPathComponent("countries.bin")) }

    private let data: Data
    private let names: [String]
    private let v4: Int, v6: Int
    private let v6Start: Int, v4Start: Int, v6Code: Int, v4Code: Int

    init?(url: URL) {
        guard let data = try? Data(contentsOf: url, options: .alwaysMapped), data.count > 16, data.prefix(4) == Data("MNC1".utf8) else { return nil }
        func count(_ offset: Int) -> Int { data.withUnsafeBytes { Int(UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self))) } }
        let total = count(4)
        v4 = count(8)
        v6 = count(12)
        v6Start = (16 + total * 2 + 7) / 8 * 8
        v4Start = v6Start + v6 * 8
        v6Code = v4Start + v4 * 4
        v4Code = v6Code + v6
        guard v4 > 0, v6 > 0, data.count == v4Code + v4 else { return nil }
        names = (0..<total).map { String(decoding: data[(16 + $0 * 2)..<(18 + $0 * 2)], as: UTF8.self) }
        self.data = data
    }

    /// 两位国家或地区代码。内网和没有登记的地址返回 nil。
    func code(of address: IPAddress) -> String? {
        guard !address.isPrivate, !address.isLoopback, !address.isLinkLocal, !address.isMulticast, !address.isUnspecified else { return nil }
        return data.withUnsafeBytes { raw in
            let index: Int
            if address.isV4 {
                let key = address.bytes.reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
                let found = Self.last(v4) { UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: v4Start + $0 * 4, as: UInt32.self)) <= key }
                index = Int(raw[v4Code + found])
            } else {
                let key = address.bytes.prefix(8).reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
                let found = Self.last(v6) { UInt64(littleEndian: raw.loadUnaligned(fromByteOffset: v6Start + $0 * 8, as: UInt64.self)) <= key }
                index = Int(raw[v6Code + found])
            }
            return index > 0 && index <= names.count ? names[index - 1] : nil
        }
    }

    /// 最后一个满足条件的位置。第一段从 0 开始，所以总能找到。
    private static func last(_ count: Int, where matches: (Int) -> Bool) -> Int {
        var low = 0, high = count
        while high - low > 1 {
            let middle = (low + high) / 2
            if matches(middle) { low = middle } else { high = middle }
        }
        return low
    }

    static func name(_ code: String) -> String { ModaLocale.shared.locale.localizedString(forRegionCode: code) ?? code }
}

/// 旗帜只在第一次用到时画成位图，之后刷新不再解析矢量图。
@MainActor
enum Flag {
    private static var images: [String: NSImage?] = [:]

    static func image(_ code: String) -> NSImage? {
        if let known = images[code] { return known }
        let image = draw(code)
        images[code] = .some(image)
        return image
    }

    private static func draw(_ code: String) -> NSImage? {
        guard let url = CountryDatabase.folder?.appendingPathComponent("flags/\(code.lowercased()).svg"), let vector = NSImage(contentsOf: url),
              let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 64, pixelsHigh: 64, bitsPerSample: 8, samplesPerPixel: 4,
                                            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
              let context = NSGraphicsContext(bitmapImageRep: bitmap) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        context.imageInterpolation = .high
        vector.draw(in: NSRect(x: 0, y: 0, width: 64, height: 64))
        NSGraphicsContext.restoreGraphicsState()
        let image = NSImage(size: NSSize(width: 32, height: 32))
        image.addRepresentation(bitmap)
        return image
    }

    /// 个别属地没有矢量旗，用系统的国旗符号补上。
    nonisolated static func symbol(_ code: String) -> String {
        String(String.UnicodeScalarView(code.uppercased().unicodeScalars.compactMap { UnicodeScalar(0x1F1E6 + $0.value - 65) }))
    }
}

/// 目标所在的国家或地区，多个时叠放。
struct FlagStack: View {
    let codes: [String]
    var size: CGFloat = 14
    var limit = 3

    var body: some View {
        HStack(spacing: -size * 0.28) {
            ForEach(Array(codes.prefix(limit).enumerated()), id: \.element) { index, code in
                flag(code).zIndex(Double(limit - index))
            }
            if codes.count > limit {
                Text(verbatim: "+\(codes.count - limit)").font(.system(size: size * 0.68).monospacedDigit()).foregroundStyle(ModaTheme.quiet).padding(.leading, size * 0.28 + 2)
            }
        }
        .fixedSize()
        .help(title).accessibilityElement().accessibilityLabel(title)
    }

    private var title: String { codes.map(CountryDatabase.name).joined(separator: tr("、", ", ")) }

    @ViewBuilder private func flag(_ code: String) -> some View {
        if let image = Flag.image(code) {
            Image(nsImage: image).resizable().frame(width: size, height: size)
                .overlay(Circle().strokeBorder(ModaTheme.card, lineWidth: codes.count > 1 ? 1 : 0))
        } else {
            Text(verbatim: Flag.symbol(code)).font(.system(size: size * 0.85)).frame(width: size, height: size)
        }
    }
}
