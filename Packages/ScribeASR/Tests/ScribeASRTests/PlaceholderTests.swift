import XCTest
@testable import ScribeASR

final class PlaceholderTests: XCTestCase {
    func testModuleLinks() {
        XCTAssertEqual(ScribeASRModule.name, "ScribeASR")
    }
}
