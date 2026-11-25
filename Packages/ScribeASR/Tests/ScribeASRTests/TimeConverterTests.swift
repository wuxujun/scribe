import XCTest
@testable import ScribeASR

final class TimeConverterTests: XCTestCase {
    func testTicksToSecondsWithCustomTimebase() {
        // 假设 1 tick = 1 纳秒 (numer=1, denom=1)
        let nanoConverter = TimeConverter(numer: 1, denom: 1)
        XCTAssertEqual(nanoConverter.ticksToSeconds(1_000_000_000), 1.0, accuracy: 1e-6)
        XCTAssertEqual(nanoConverter.ticksToSeconds(500_000_000), 0.5, accuracy: 1e-6)
        XCTAssertEqual(nanoConverter.ticksToSeconds(0), 0.0, accuracy: 1e-6)

        // 假设 1 tick = 24 纳秒 (numer=24, denom=1)
        let customConverter = TimeConverter(numer: 24, denom: 1)
        XCTAssertEqual(customConverter.ticksToSeconds(1_000_000), 0.024, accuracy: 1e-6)
    }

    func testSecondsBetween() {
        let converter = TimeConverter(numer: 1, denom: 1)
        let origin: UInt64 = 10_000_000_000
        let targetLater: UInt64 = 12_500_000_000
        let targetEarlier: UInt64 = 8_000_000_000

        XCTAssertEqual(converter.secondsBetween(origin: origin, target: targetLater), 2.5, accuracy: 1e-6)
        XCTAssertEqual(converter.secondsBetween(origin: origin, target: origin), 0.0, accuracy: 1e-6)
        XCTAssertEqual(converter.secondsBetween(origin: origin, target: targetEarlier), -2.0, accuracy: 1e-6)
    }

    func testSystemTimebase() {
        let converter = TimeConverter()
        XCTAssertGreaterThan(converter.timebase.denom, 0)
        XCTAssertGreaterThan(converter.timebase.numer, 0)

        // 1 亿 ticks 换算出来应当是一个有限正数
        let sec = converter.ticksToSeconds(100_000_000)
        XCTAssertGreaterThan(sec, 0)
        XCTAssertFalse(sec.isNaN)
    }

    func testSecondsToTicks() {
        let converter = TimeConverter(numer: 1, denom: 1)
        XCTAssertEqual(converter.secondsToTicks(1.0), 1_000_000_000)
        XCTAssertEqual(converter.secondsToTicks(0.5), 500_000_000)
        XCTAssertEqual(converter.secondsToTicks(0.0), 0)
    }
}
