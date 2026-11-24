import XCTest
@testable import ScribeCapture

final class PlaceholderTests: XCTestCase {
    func testModuleLinks() {
        XCTAssertEqual(ScribeCaptureModule.name, "ScribeCapture")
    }
}
