import XCTest
@testable import VirtualCore

final class SuggestedMemoryTests: XCTestCase {
    private func suggested(forHostGigabytes host: UInt64) -> UInt64 {
        UInt64.suggestedMemorySize(forHostMemory: host * .storageGigabyte) / .storageGigabyte
    }

    func testSmallMacsGetFourGigabytes() {
        XCTAssertEqual(suggested(forHostGigabytes: 8), 4)
        XCTAssertEqual(suggested(forHostGigabytes: 16), 4)
    }

    func testMidSizedMacsGetAQuarterOfTheirMemory() {
        XCTAssertEqual(suggested(forHostGigabytes: 18), 4)
        XCTAssertEqual(suggested(forHostGigabytes: 24), 6)
        XCTAssertEqual(suggested(forHostGigabytes: 28), 7)
    }

    func testLargeMacsGetNoMoreThanEightGigabytes() {
        XCTAssertEqual(suggested(forHostGigabytes: 32), 8)
        XCTAssertEqual(suggested(forHostGigabytes: 64), 8)
        XCTAssertEqual(suggested(forHostGigabytes: 512), 8)
    }

    func testNeverMoreThanHalfOfTheMac() {
        XCTAssertEqual(suggested(forHostGigabytes: 6), 3)
    }

    func testWindowsDefaultUsesTheSuggestedSize() {
        XCTAssertEqual(VBMacDevice.defaultWindows.memorySize, UInt64.vb_suggestedMemorySize)
        XCTAssertLessThanOrEqual(VBMacDevice.defaultWindows.memorySize, 8 * .storageGigabyte)
    }
}
