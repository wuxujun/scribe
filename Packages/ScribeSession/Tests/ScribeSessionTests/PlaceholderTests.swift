import XCTest
@testable import ScribeSession

final class PlaceholderTests: XCTestCase {
    func testModuleLinks() {
        XCTAssertEqual(ScribeSessionModule.name, "ScribeSession")
    }
}
