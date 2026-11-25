import XCTest
import ScribeCore
@testable import ScribeAI

/// 对照样例集测试（覆盖口癖、缺标点、中英混合、数字四大典型场景，不少于 20 组）。
/// 验收标准：清理后不改变语义，完全满足预期期望，且全部通过安全回退保护。
final class CleaningSampleDatasetTests: XCTestCase {
    struct SampleCase {
        let id: Int
        let category: String
        let input: String
        let expected: String
    }

    /// 22 组极具代表性的中文会议与技术交流转写样例
    private let samples: [SampleCase] = [
        // 场景 1: 口癖清理（句首语气词、叠词重复、句中停顿）
        SampleCase(
            id: 1,
            category: "口癖清理",
            input: "嗯，今天我们团队要同步一下本周的研发计划",
            expected: "今天我们团队要同步一下本周的研发计划。"
        ),
        SampleCase(
            id: 2,
            category: "口癖清理",
            input: "就是说，我们在服务端接口增加缓存机制可以降低延迟",
            expected: "我们在服务端接口增加缓存机制可以降低延迟。"
        ),
        SampleCase(
            id: 3,
            category: "口癖清理",
            input: "啊，大家先看一下我刚才在群里分享的这篇设计文档",
            expected: "大家先看一下我刚才在群里分享的这篇设计文档。"
        ),
        SampleCase(
            id: 4,
            category: "口癖清理",
            input: "我们，嗯，目前正在排查这个线上崩溃的问题",
            expected: "我们目前正在排查这个线上崩溃的问题。"
        ),
        SampleCase(
            id: 5,
            category: "口癖清理",
            input: "对对对，客户端直接调用这个接口就可以获取用户配置了",
            expected: "对，客户端直接调用这个接口就可以获取用户配置了。"
        ),
        SampleCase(
            id: 6,
            category: "口癖清理",
            input: "那个那个，我们需要把Docker镜像推送到内部私有Registry",
            expected: "我们需要把Docker镜像推送到内部私有Registry。"
        ),

        // 场景 2: 标点补全与修复（缺失句末标点、疑问句判定、连缀重复标点）
        SampleCase(
            id: 7,
            category: "缺标点修复",
            input: "关于下周一的跨部门评审会议时间定了吗",
            expected: "关于下周一的跨部门评审会议时间定了吗？"
        ),
        SampleCase(
            id: 8,
            category: "缺标点修复",
            input: "呃，这个方案的技术可行性大家觉得怎么样呢",
            expected: "这个方案的技术可行性大家觉得怎么样呢？"
        ),
        SampleCase(
            id: 9,
            category: "缺标点修复",
            input: "请问这个功能什么时候可以提测发布",
            expected: "请问这个功能什么时候可以提测发布？"
        ),
        SampleCase(
            id: 10,
            category: "缺标点修复",
            input: "今天下午所有测试用例都已经执行完毕了，",
            expected: "今天下午所有测试用例都已经执行完毕了。"
        ),
        SampleCase(
            id: 11,
            category: "缺标点修复",
            input: "架构重构第一阶段顺利验收，，接下来进入第二阶段",
            expected: "架构重构第一阶段顺利验收，接下来进入第二阶段。"
        ),

        // 场景 3: 中英混合场景（英文专有名词、API、Git术语完整保留）
        SampleCase(
            id: 12,
            category: "中英混合",
            input: "这个PR已经merge到main分支了并且通过了所有CI测试",
            expected: "这个PR已经merge到main分支了并且通过了所有CI测试。"
        ),
        SampleCase(
            id: 13,
            category: "中英混合",
            input: "在macOS和iOS平台上我们需要分别适配不同的音频API",
            expected: "在macOS和iOS平台上我们需要分别适配不同的音频API。"
        ),
        SampleCase(
            id: 14,
            category: "中英混合",
            input: "呃，请问这个Swift版本的SDK目前支持后台运行吗",
            expected: "请问这个Swift版本的SDK目前支持后台运行吗？"
        ),
        SampleCase(
            id: 15,
            category: "中英混合",
            input: "关于OpenAI和Claude的API调用成本我们需要做个对比",
            expected: "关于OpenAI和Claude的API调用成本我们需要做个对比。"
        ),
        SampleCase(
            id: 16,
            category: "中英混合",
            input: "就是说，在macOS 15系统上AudioCaptureService可以正常捕获声音吗",
            expected: "在macOS 15系统上AudioCaptureService可以正常捕获声音吗？"
        ),

        // 场景 4: 数字场景（日期、时间、百分比、金额、小数完整保留）
        SampleCase(
            id: 17,
            category: "数字保护",
            input: "预计这个功能模块需要3到5个工作日才能完成开发",
            expected: "预计这个功能模块需要3到5个工作日才能完成开发。"
        ),
        SampleCase(
            id: 18,
            category: "数字保护",
            input: "第一季度的服务器基础设施预算大约是100万元",
            expected: "第一季度的服务器基础设施预算大约是100万元。"
        ),
        SampleCase(
            id: 19,
            category: "数字保护",
            input: "测试用例覆盖率从65%提升到了85%以上",
            expected: "测试用例覆盖率从65%提升到了85%以上。"
        ),
        SampleCase(
            id: 20,
            category: "数字保护",
            input: "会议定在2026年12月15日上午10点30分在3号会议室",
            expected: "会议定在2026年12月15日上午10点30分在3号会议室。"
        ),
        SampleCase(
            id: 21,
            category: "数字保护",
            input: "算法模型的推理延迟目前稳定在15.5毫秒左右",
            expected: "算法模型的推理延迟目前稳定在15.5毫秒左右。"
        ),
        SampleCase(
            id: 22,
            category: "综合场景",
            input: "嗯，iPhone 16上的Metal渲染性能比上一代提升了约25%",
            expected: "iPhone 16上的Metal渲染性能比上一代提升了约25%。"
        )
    ]

    func testAllBenchmarkSamplesCleanAccurately() {
        let config = CleaningConfiguration(
            isEnabled: true,
            mode: .ruleBased,
            maxEditDistanceRatio: 0.3,
            minLengthRatio: 0.3,
            maxLengthRatio: 1.5
        )

        var passedCount = 0

        for sample in samples {
            let cleaned = LocalDisfluencyCleaner.clean(sample.input)
            XCTAssertEqual(
                cleaned,
                sample.expected,
                "Sample #\(sample.id) (\(sample.category)) failed cleaning expectation"
            )

            // 经过安全防护校验，验证绝对不会触发误回退
            let eval = CleaningSafetyGuard.evaluate(
                originalText: sample.input,
                cleanedText: cleaned,
                configuration: config
            )
            XCTAssertFalse(
                eval.isFallback,
                "Sample #\(sample.id) accidentally triggered fallback: \(String(describing: eval.reason))"
            )
            XCTAssertNil(eval.reason)
            XCTAssertEqual(eval.text, sample.expected)
            XCTAssertLessThanOrEqual(
                eval.editDistanceRatio,
                config.maxEditDistanceRatio,
                "Sample #\(sample.id) exceeded max edit distance ratio"
            )

            passedCount += 1
        }

        XCTAssertEqual(passedCount, 22)
    }

    func testBatchCleaningWithCleanerOnAllSamples() async throws {
        let config = CleaningConfiguration(isEnabled: true, mode: .ruleBased)
        let cleaner = TranscriptCleaner(configuration: config)

        let segments = samples.map { sample in
            Segment(
                id: UUID(),
                speaker: sample.id % 2 == 0 ? .remote : .me,
                start: Double(sample.id) * 2.0,
                end: Double(sample.id) * 2.0 + 1.8,
                text: sample.input,
                isFinal: true
            )
        }

        let result = try await cleaner.clean(segments: segments)

        XCTAssertEqual(result.totalCount, 22)
        XCTAssertEqual(result.cleanedCount, 22)
        XCTAssertEqual(result.fallbackCount, 0)

        for (index, cleanedSeg) in result.segments.enumerated() {
            let sample = samples[index]
            XCTAssertEqual(cleanedSeg.originalText, sample.input)
            XCTAssertEqual(cleanedSeg.cleanedText, sample.expected)
            XCTAssertFalse(cleanedSeg.isFallback)
            XCTAssertNil(cleanedSeg.fallbackReason)
        }
    }
}
