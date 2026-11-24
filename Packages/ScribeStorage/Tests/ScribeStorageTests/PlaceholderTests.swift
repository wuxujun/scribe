import XCTest
@testable import ScribeStorage

final class PlaceholderTests: XCTestCase {
    func testModuleLinks() {
        XCTAssertEqual(ScribeStorageModule.name, "ScribeStorage")
    }
}
