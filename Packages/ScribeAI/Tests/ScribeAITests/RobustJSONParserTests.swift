import XCTest
@testable import ScribeAI

struct TestModel: Codable, Equatable {
    var title: String
    var keyPoints: [String]
    var count: Int
}

final class RobustJSONParserTests: XCTestCase {
    func testCleanJSON() throws {
        let json = """
        {
            "title": "项目周会",
            "keyPoints": ["要点一", "要点二"],
            "count": 42
        }
        """
        let parsed = try RobustJSONParser.parse(TestModel.self, from: json)
        XCTAssertEqual(parsed.title, "项目周会")
        XCTAssertEqual(parsed.keyPoints, ["要点一", "要点二"])
        XCTAssertEqual(parsed.count, 42)
    }

    func testMarkdownCodeBlockWrapped() throws {
        let wrapped1 = """
        好的，这是提取的 JSON：
        ```json
        {
            "title": "Wrapped JSON",
            "keyPoints": ["P1"],
            "count": 1
        }
        ```
        请查收！
        """
        let parsed1 = try RobustJSONParser.parse(TestModel.self, from: wrapped1)
        XCTAssertEqual(parsed1.title, "Wrapped JSON")

        let wrapped2 = """
        ```
        {
            "title": "No Language Specified",
            "keyPoints": ["P2"],
            "count": 2
        }
        ```
        """
        let parsed2 = try RobustJSONParser.parse(TestModel.self, from: wrapped2)
        XCTAssertEqual(parsed2.title, "No Language Specified")
    }

    func testExtraneousSurroundingText() throws {
        let text = """
        会议记录总结如下：
        {
            "title": "外部文字包裹",
            "keyPoints": ["要点"],
            "count": 10
        }
        若有其他疑问可随时提问。
        """
        let parsed = try RobustJSONParser.parse(TestModel.self, from: text)
        XCTAssertEqual(parsed.title, "外部文字包裹")
        XCTAssertEqual(parsed.count, 10)
    }

    func testTrailingCommas() throws {
        let text = """
        {
            "title": "尾随逗号测试",
            "keyPoints": [
                "条目1",
                "条目2",
            ],
            "count": 99,
        }
        """
        let parsed = try RobustJSONParser.parse(TestModel.self, from: text)
        XCTAssertEqual(parsed.title, "尾随逗号测试")
        XCTAssertEqual(parsed.keyPoints.count, 2)
        XCTAssertEqual(parsed.count, 99)
    }

    func testSingleQuotes() throws {
        let text = """
        {
            'title': '单引号测试',
            'keyPoints': ['第一点', '第二点'],
            'count': 100
        }
        """
        let parsed = try RobustJSONParser.parse(TestModel.self, from: text)
        XCTAssertEqual(parsed.title, "单引号测试")
        XCTAssertEqual(parsed.keyPoints, ["第一点", "第二点"])
        XCTAssertEqual(parsed.count, 100)
    }

    func testUnescapedNewlinesInString() throws {
        let text = "{\n    \"title\": \"第一行\n第二行\",\n    \"keyPoints\": [\"多行文本\n测试\"],\n    \"count\": 1\n}"
        let parsed = try RobustJSONParser.parse(TestModel.self, from: text)
        XCTAssertTrue(parsed.title.contains("第一行"))
        XCTAssertTrue(parsed.title.contains("第二行"))
    }

    func testArrayParsing() throws {
        struct Item: Codable, Equatable {
            var id: Int
            var text: String
        }

        let arrayJson = """
        这是结果：
        [
            {"id": 1, "text": "A",},
            {"id": 2, "text": "B",},
        ]
        """
        let parsed = try RobustJSONParser.parse([Item].self, from: arrayJson)
        XCTAssertEqual(parsed.count, 2)
        XCTAssertEqual(parsed[0].id, 1)
        XCTAssertEqual(parsed[1].text, "B")
    }

    func testNoJSONFoundThrows() {
        let invalid = "这是一段完全没有大括号或方括号的普通闲聊文本。"
        XCTAssertThrowsError(try RobustJSONParser.parse(TestModel.self, from: invalid)) { error in
            guard let parserError = error as? JSONParserError else {
                XCTFail("Expected JSONParserError, got \(error)")
                return
            }
            XCTAssertEqual(parserError, .noJSONFound)
        }
    }

    func testSchemaMismatchThrows() {
        let mismatched = """
        {
            "unexpectedKey": "value"
        }
        """
        XCTAssertThrowsError(try RobustJSONParser.parse(TestModel.self, from: mismatched)) { error in
            guard case JSONParserError.decodingFailed = error else {
                XCTFail("Expected decodingFailed, got \(error)")
                return
            }
        }
    }
}
