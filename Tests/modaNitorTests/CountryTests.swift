import XCTest
@testable import modaNitor

final class CountryTests: XCTestCase {
    func testAddressesMapToCountries() throws {
        let database = try XCTUnwrap(CountryDatabase.shared)
        func code(_ text: String) -> String? { IPAddress(text).flatMap(database.code) }
        XCTAssertEqual(code("8.8.8.8"), "US")
        XCTAssertEqual(code("114.114.114.114"), "CN")
        XCTAssertEqual(code("133.11.0.1"), "JP")
        XCTAssertEqual(code("193.0.6.139"), "NL")
        XCTAssertEqual(code("2600:1f18::1"), "US")
        XCTAssertEqual(code("2400:3200::1"), "CN")
        // 内容分发节点按实际位置；全球共用的 Cloudflare 按登记地。
        XCTAssertEqual(code("23.44.138.149"), "SG")
        XCTAssertEqual(code("104.16.123.96"), "US")
        XCTAssertEqual(code("2606:4700::1111"), "US")
        for local in ["10.0.0.1", "127.0.0.1", "192.168.1.1", "fe80::1", "0.0.0.0"] { XCTAssertNil(code(local), local) }
        // 首尾两端不能越界。
        _ = [code("255.255.255.254"), code("0.0.0.1"), code("ffff::1"), code("::2")]
    }

    func testLookupsStayFast() throws {
        let database = try XCTUnwrap(CountryDatabase.shared)
        let addresses = (0..<100_000).compactMap { index in IPAddress(bytes: withUnsafeBytes(of: UInt32(truncatingIfNeeded: index &* 2_654_435_761)) { Array($0) }) }
        let start = DispatchTime.now().uptimeNanoseconds
        let found = addresses.reduce(0) { $0 + (database.code(of: $1) == nil ? 0 : 1) }
        let micros = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e3 / Double(addresses.count)
        print("每次查询", micros, "微秒，命中", found)
        XCTAssertGreaterThan(found, 50_000)
        XCTAssertLessThan(micros, 50)
    }

    @MainActor func testFlagsDrawAndFallBack() {
        XCTAssertNotNil(Flag.image("US"))
        XCTAssertNil(Flag.image("SH"))
        XCTAssertEqual(Flag.symbol("SH"), "\u{1F1F8}\u{1F1ED}")
    }
}
