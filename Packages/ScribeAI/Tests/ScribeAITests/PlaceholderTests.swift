import XCTest
@testable import ScribeAI

final class PlaceholderTests: XCTestCase {
    func testModuleLinks() {
        XCTAssertEqual(ScribeAIModule.name, "ScribeAI")
    }
}
