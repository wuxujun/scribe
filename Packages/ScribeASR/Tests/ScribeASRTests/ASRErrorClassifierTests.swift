import Foundation
import ScribeCore
import XCTest
@testable import ScribeASR

final class ASRErrorClassifierTests: XCTestCase {
    func testIsCancellationRecognizesAllCancellationVariants() {
        XCTAssertTrue(ASRErrorClassifier.isCancellation(CancellationError()))
        XCTAssertTrue(ASRErrorClassifier.isCancellation(NSError(domain: "Swift.CancellationError", code: 1)))
        XCTAssertTrue(ASRErrorClassifier.isCancellation(URLError(.cancelled)))
        XCTAssertTrue(
            ASRErrorClassifier.isCancellation(NSError(domain: NSURLErrorDomain, code: NSURLErrorCancelled))
        )
        XCTAssertTrue(ASRErrorClassifier.isCancellation(CocoaError(.userCancelled)))
        XCTAssertTrue(
            ASRErrorClassifier.isCancellation(NSError(domain: NSCocoaErrorDomain, code: NSUserCancelledError))
        )
        XCTAssertTrue(
            ASRErrorClassifier.isCancellation(NSError(domain: NSPOSIXErrorDomain, code: Int(ECANCELED)))
        )

        let nested = NSError(
            domain: "com.scribe.test",
            code: 99,
            userInfo: [NSUnderlyingErrorKey: CancellationError()]
        )
        XCTAssertTrue(ASRErrorClassifier.isCancellation(nested))

        // 递归 4 层应识别，超过 4 层（第 5 层）不再识别
        var depth4: Error = CancellationError()
        for idx in 1...4 {
            depth4 = NSError(domain: "com.scribe.test", code: idx, userInfo: [NSUnderlyingErrorKey: depth4])
        }
        XCTAssertTrue(ASRErrorClassifier.isCancellation(depth4))

        let depth5 = NSError(domain: "com.scribe.test", code: 5, userInfo: [NSUnderlyingErrorKey: depth4])
        XCTAssertFalse(ASRErrorClassifier.isCancellation(depth5))
    }

    func testIsCancellationRejectsNonCancellationErrors() {
        let regularNSError = NSError(
            domain: "com.scribe.test",
            code: 42,
            userInfo: [NSLocalizedDescriptionKey: "real failure"]
        )
        XCTAssertFalse(ASRErrorClassifier.isCancellation(regularNSError))
        XCTAssertFalse(ASRErrorClassifier.isCancellation(URLError(.timedOut)))
        XCTAssertFalse(ASRErrorClassifier.isCancellation(ScribeError.underlying("CancellationError: [Swift.CancellationError code=1]")))
        XCTAssertFalse(ASRErrorClassifier.isCancellation(ScribeError.engineUnavailable(.appleSpeech)))
    }

    func testWrapAsScribeErrorWrapsRegularErrorsAndPreservesScribeError() {
        let regular = NSError(
            domain: "com.scribe.test",
            code: 500,
            userInfo: [NSLocalizedDescriptionKey: "server boom"]
        )
        let wrapped = ASRErrorClassifier.wrapAsScribeError(regular)
        if case let .underlying(message) = wrapped {
            XCTAssertTrue(message.contains("[com.scribe.test code=500]"))
            XCTAssertTrue(message.contains("server boom"))
        } else {
            XCTFail("Expected .underlying, got \(wrapped)")
        }

        let existing = ScribeError.unsupportedLocale("xx-YY")
        XCTAssertEqual(ASRErrorClassifier.wrapAsScribeError(existing), existing)
    }
}
