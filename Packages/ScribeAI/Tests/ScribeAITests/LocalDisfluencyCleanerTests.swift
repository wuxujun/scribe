import XCTest
@testable import ScribeAI

final class LocalDisfluencyCleanerTests: XCTestCase {
    // MARK: - 陈述句反例（句中含疑问词但非疑问句，应保守补「。」）

    func testDeclarativeSentencesWithQuestionWordsEndWithPeriod() {
        let cases: [(input: String, expected: String)] = [
            ("我不知道谁负责这块", "我不知道谁负责这块。"),
            ("不管怎么样我们先上线", "不管怎么样我们先上线。"),
            ("等什么时候有空再说", "等什么时候有空再说。"),
            ("这个方案如何落地已经定了", "这个方案如何落地已经定了。"),
            ("至于为什么会报错我们还在排查", "至于为什么会报错我们还在排查。"),
            ("具体需要多少预算等财务审批通过", "具体需要多少预算等财务审批通过。"),
            ("他已经告诉我哪里出了问题", "他已经告诉我哪里出了问题。"),
            ("我们讨论了能不能按时交付的风险", "我们讨论了能不能按时交付的风险。"),
            ("目前还不确定会不会影响线上服务", "目前还不确定会不会影响线上服务。"),
            ("我也不清楚昨天几点结束的会议", "我也不清楚昨天几点结束的会议。")
        ]

        XCTAssertGreaterThanOrEqual(cases.count, 8)
        for (index, item) in cases.enumerated() {
            XCTAssertEqual(
                LocalDisfluencyCleaner.clean(item.input),
                item.expected,
                "Declarative counter-example #\(index + 1) should end with period"
            )
        }
    }

    // MARK: - 疑问句正例（句末疑问语气词/短语及原有疑问句样例，应补「？」）

    func testQuestionSentencesEndWithQuestionMark() {
        let cases: [(input: String, expected: String)] = [
            // 原有疑问句样例
            ("关于下周一的跨部门评审会议时间定了吗", "关于下周一的跨部门评审会议时间定了吗？"),
            ("呃，这个方案的技术可行性大家觉得怎么样呢", "这个方案的技术可行性大家觉得怎么样呢？"),
            ("请问这个功能什么时候可以提测发布", "请问这个功能什么时候可以提测发布？"),
            ("呃，请问这个Swift版本的SDK目前支持后台运行吗", "请问这个Swift版本的SDK目前支持后台运行吗？"),
            ("就是说，在macOS 15系统上AudioCaptureService可以正常捕获声音吗", "在macOS 15系统上AudioCaptureService可以正常捕获声音吗？"),
            // 句末语气词与疑问短语
            ("我们明天上午先过一遍方案吧", "我们明天上午先过一遍方案吧？"),
            ("这个界面改完之后大家觉得怎么样", "这个界面改完之后大家觉得怎么样？"),
            ("这次发布主要改了音频采集模块是不是", "这次发布主要改了音频采集模块是不是？"),
            ("这个接口返回的是毫秒时间戳对不对", "这个接口返回的是毫秒时间戳对不对？"),
            ("今晚八点前把补丁合进去能不能", "今晚八点前把补丁合进去能不能？"),
            ("明天上午十点拉个短会可不可以", "明天上午十点拉个短会可不可以？"),
            ("这样改动影响旧版本数据会不会", "这样改动影响旧版本数据会不会？"),
            ("目前测试覆盖率大概是多少", "目前测试覆盖率大概是多少？"),
            ("明天的评审会安排在几点", "明天的评审会安排在几点？")
        ]

        for (index, item) in cases.enumerated() {
            XCTAssertEqual(
                LocalDisfluencyCleaner.clean(item.input),
                item.expected,
                "Question example #\(index + 1) should end with question mark"
            )
        }
    }

    // MARK: - 边界情况

    func testTrailingPausePunctuationReplacedConservatively() {
        XCTAssertEqual(
            LocalDisfluencyCleaner.clean("我不知道谁负责这块，"),
            "我不知道谁负责这块。"
        )
        XCTAssertEqual(
            LocalDisfluencyCleaner.clean("这个方案大家觉得怎么样，"),
            "这个方案大家觉得怎么样？"
        )
    }

    func testExistingTerminalPunctuationIsPreserved() {
        XCTAssertEqual(
            LocalDisfluencyCleaner.clean("我不知道谁负责这块。"),
            "我不知道谁负责这块。"
        )
        XCTAssertEqual(
            LocalDisfluencyCleaner.clean("这个方案真的可行？"),
            "这个方案真的可行？"
        )
    }
}
