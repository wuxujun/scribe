import XCTest
import GRDB
@testable import ScribeStorage

final class HotwordsAndSettingsTests: XCTestCase {
    var db: ScribeDatabase!

    override func setUpWithError() throws {
        db = try ScribeDatabase.inMemory()
    }

    func testHotwordsCRUD() throws {
        var h1 = HotwordRecord(word: "Scribe", weight: 2.0)
        var h2 = HotwordRecord(word: "WhisperKit", weight: 1.5)

        h1 = try db.repository.saveHotword(h1)
        h2 = try db.repository.saveHotword(h2)

        XCTAssertNotNil(h1.id)
        XCTAssertNotNil(h2.id)

        let all = try db.repository.fetchHotwords()
        XCTAssertEqual(all.count, 2)
        XCTAssertEqual(all[0].word, "Scribe")
        XCTAssertEqual(all[1].word, "WhisperKit")

        // 按 ID 删除
        if let id1 = h1.id {
            try db.repository.deleteHotword(id: id1)
        }
        XCTAssertEqual(try db.repository.fetchHotwords().count, 1)

        // 按 Word 删除
        try db.repository.deleteHotword(word: "WhisperKit")
        XCTAssertEqual(try db.repository.fetchHotwords().count, 0)
    }

    func testSettingsCRUD() throws {
        XCTAssertNil(try db.repository.settingValue(forKey: "default_engine"))

        try db.repository.setSettingValue("whisper", forKey: "default_engine")
        XCTAssertEqual(try db.repository.settingValue(forKey: "default_engine"), "whisper")

        // 更新
        try db.repository.setSettingValue("appleSpeech", forKey: "default_engine")
        XCTAssertEqual(try db.repository.settingValue(forKey: "default_engine"), "appleSpeech")

        // 删除（传 nil）
        try db.repository.setSettingValue(nil, forKey: "default_engine")
        XCTAssertNil(try db.repository.settingValue(forKey: "default_engine"))
    }
}
