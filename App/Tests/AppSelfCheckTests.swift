import AVFoundation
import Foundation
@testable import Scribe
import ScribeASR
import ScribeCapture
import ScribeCore
import ScribeCoreTesting
import ScribeSession
import ScribeStorage
import XCTest

@MainActor
final class AppSelfCheckTests: XCTestCase {
    private var tempWorkDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempWorkDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ScribeAppSelfCheckTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempWorkDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempWorkDir {
            try? FileManager.default.removeItem(at: tempWorkDir)
        }
        tempWorkDir = nil
        try super.tearDownWithError()
    }

    // MARK: - 1. 命令行参数解析与 RuntimeEnvironment 自检识别

    func testCommandLineParsingDefaultsAndAllFlags() throws {
        // 1) 非自检启动返回 nil
        let normalArgs = ["/Applications/Scribe.app/Contents/MacOS/Scribe"]
        XCTAssertFalse(RuntimeEnvironment.isSelfCheck(arguments: normalArgs))
        XCTAssertNil(try AppSelfCheckConfiguration.parse(arguments: normalArgs, pid: 12345))

        // 2) 默认参数解析
        let defaultArgs = ["Scribe", "--self-check"]
        XCTAssertTrue(RuntimeEnvironment.isSelfCheck(arguments: defaultArgs))
        let defaultConfig = try XCTUnwrap(AppSelfCheckConfiguration.parse(arguments: defaultArgs, pid: 54321))
        XCTAssertEqual(defaultConfig.mode, .record)
        XCTAssertEqual(defaultConfig.workDirectoryURL.path, "/tmp/scribe-selfcheck-54321")
        XCTAssertEqual(defaultConfig.durationSeconds, 20.0, accuracy: 0.001)
        XCTAssertFalse(defaultConfig.saveAudio)
        XCTAssertEqual(defaultConfig.enginePreference, .auto)
        XCTAssertTrue(defaultConfig.targetBundleIDs.isEmpty)
        XCTAssertNil(defaultConfig.expectedText)
        XCTAssertFalse(defaultConfig.includeTranscript)
        XCTAssertNil(defaultConfig.crashAfterSeconds)

        // 3) 完整参数解析（含 --expected-text 文件读取）
        let expectedTextFile = tempWorkDir.appendingPathComponent("ref.txt")
        try "今天我们讨论会议纪要与里程碑。".write(to: expectedTextFile, atomically: true, encoding: .utf8)

        let fullArgs = [
            "Scribe",
            "--self-check",
            "--work-dir", tempWorkDir.path,
            "--duration", "15",
            "--save-audio",
            "--engine", "whisper",
            "--apps", "com.tencent.meeting, us.zoom.xos ,com.tencent.meeting",
            "--expected-text", expectedTextFile.path,
            "--include-transcript",
            "--crash-after", "8"
        ]
        let fullConfig = try XCTUnwrap(AppSelfCheckConfiguration.parse(arguments: fullArgs))
        XCTAssertEqual(fullConfig.mode, .record)
        XCTAssertEqual(fullConfig.workDirectoryURL.standardizedFileURL, tempWorkDir.standardizedFileURL)
        XCTAssertEqual(fullConfig.durationSeconds, 15.0, accuracy: 0.001)
        XCTAssertTrue(fullConfig.saveAudio)
        XCTAssertEqual(fullConfig.enginePreference, .whisper)
        XCTAssertEqual(fullConfig.targetBundleIDs, ["com.tencent.meeting", "us.zoom.xos"])
        XCTAssertEqual(fullConfig.expectedText, "今天我们讨论会议纪要与里程碑。")
        XCTAssertTrue(fullConfig.includeTranscript)
        XCTAssertEqual(fullConfig.crashAfterSeconds, 8.0)

        // 4) 第二阶段 --self-check-recover 解析
        let recoverArgs = ["Scribe", "--self-check-recover", "--work-dir", tempWorkDir.path]
        XCTAssertTrue(RuntimeEnvironment.isSelfCheck(arguments: recoverArgs))
        let recoverConfig = try XCTUnwrap(AppSelfCheckConfiguration.parse(arguments: recoverArgs))
        XCTAssertEqual(recoverConfig.mode, .recover)
        XCTAssertEqual(recoverConfig.workDirectoryURL.standardizedFileURL, tempWorkDir.standardizedFileURL)

        // 5) 非法参数抛错
        XCTAssertThrowsError(try AppSelfCheckConfiguration.parse(arguments: ["Scribe", "--self-check", "--duration", "0"]))
        XCTAssertThrowsError(try AppSelfCheckConfiguration.parse(arguments: ["Scribe", "--self-check", "--engine", "unknown"]))
        XCTAssertThrowsError(try AppSelfCheckConfiguration.parse(arguments: ["Scribe", "--self-check", "--crash-after", "-2"]))
        XCTAssertThrowsError(try AppSelfCheckConfiguration.parse(arguments: ["Scribe", "--self-check", "--work-dir"]))
    }

    // MARK: - 2. 隔离路径验证（绝不落到 ~/Library/Application Support/Scribe）

    func testSelfCheckIsolatedContextNeverTouchesRealApplicationSupport() async throws {
        let realAppSupportScribe = FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("Scribe")
            .standardizedFileURL.path

        let config = AppSelfCheckConfiguration(
            mode: .record,
            workDirectoryURL: tempWorkDir,
            durationSeconds: 5,
            saveAudio: true
        )

        XCTAssertFalse(
            config.databaseFileURL.standardizedFileURL.path.hasPrefix(realAppSupportScribe),
            "自检数据库路径绝不能指向 ~/Library/Application Support/Scribe"
        )
        XCTAssertFalse(
            config.audioRootDirectoryURL.standardizedFileURL.path.hasPrefix(realAppSupportScribe),
            "自检音频根目录绝不能指向 ~/Library/Application Support/Scribe"
        )
        XCTAssertTrue(config.databaseFileURL.path.hasPrefix(tempWorkDir.path))
        XCTAssertTrue(config.audioRootDirectoryURL.path.hasPrefix(tempWorkDir.path))

        let context = try AppSelfCheckIsolatedContext(
            workDirectoryURL: tempWorkDir,
            permissionChecker: MockPermissionChecker(screenRecording: .granted, microphone: .granted)
        )
        defer { context.shutdown() }

        // 验证数据库文件创建在 work-dir 下
        XCTAssertTrue(FileManager.default.fileExists(atPath: config.databaseFileURL.path))

        // 验证 API Key 写入的是内存 Keychain，绝不写系统 Keychain
        context.settingsStore.aiAPIKey = "sk-test-isolated-key"
        await context.settingsStore.flushPendingWrites()
        XCTAssertTrue(context.keychain.storedAccounts.contains(SettingsStore.aiAPIKeyAccount))

        // 验证不弹引导窗、不显示真实字幕窗
        XCTAssertEqual(context.permissionWindowManager.showCallCount, 0)
        XCTAssertEqual(context.subtitleWindowManager.showCallCount, 0)
    }

    // MARK: - 3. 未授权时 permission.* 直接 fail，其余检查项 skip，退出码为 1

    func testPermissionDeniedFailsAndSkipsRemainingChecks() async throws {
        let context = try AppSelfCheckIsolatedContext(
            workDirectoryURL: tempWorkDir,
            permissionChecker: MockPermissionChecker(screenRecording: .notDetermined, microphone: .granted)
        )
        defer { context.shutdown() }
        let config = AppSelfCheckConfiguration(
            mode: .record,
            workDirectoryURL: tempWorkDir,
            durationSeconds: 5,
            saveAudio: true
        )
        let runner = AppSelfCheckRunner(
            configuration: config,
            context: context,
            sleeper: { _ in }
        )

        let report = try await runner.run()
        XCTAssertTrue(report.hasFailures)
        XCTAssertEqual(report.exitCode, 1)
        XCTAssertNil(report.transcript, "未传 --include-transcript 时报告不得包含 transcript 字段")

        let byID = Dictionary(uniqueKeysWithValues: report.checks.map { ($0.id, $0) })
        XCTAssertEqual(byID["permission.screenRecording"]?.status, .fail)
        XCTAssertEqual(byID["permission.microphone"]?.status, .pass)
        XCTAssertEqual(byID["engine.decision"]?.status, .skip)
        XCTAssertEqual(byID["persist.session"]?.status, .skip)
        XCTAssertEqual(byID["audio.files"]?.status, .skip)
        XCTAssertEqual(byID["delete.cascade"]?.status, .skip)

        // 验证 app-report.json 已写入 work-dir
        XCTAssertTrue(FileManager.default.fileExists(atPath: config.reportFileURL.path))
    }

    // MARK: - 4. 完整第一阶段自检录制（含 --save-audio、音频对齐、CER 计算、级联删除与报告生成）

    func testFullRecordSelfCheckWithSaveAudioAlignmentAndCascadeDelete() async throws {
        let workDir = self.tempWorkDir!
        let originTicks: UInt64 = 1_000_000_000
        let sampleRate = 16_000.0
        let durationSec = 2.0

        // 构造 2.0 秒音频：前 0.4s 静音，0.4s..1.6s 为 440Hz 正弦发声（用于验证 audio.alignment 能量起点 0.4s vs 首个片段 start 0.45s）
        let totalFrames = Int(sampleRate * durationSec)
        let onsetFrame = Int(sampleRate * 0.4)
        let endVoiceFrame = Int(sampleRate * 1.6)
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false)!
        let remotePCM = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(totalFrames)))
        remotePCM.frameLength = AVAudioFrameCount(totalFrames)
        if let ch = remotePCM.floatChannelData?[0] {
            for idx in 0..<totalFrames {
                if idx >= onsetFrame && idx < endVoiceFrame {
                    ch[idx] = 0.25 * sin(Float(2.0 * Double.pi * 440.0 * Double(idx) / sampleRate))
                } else {
                    ch[idx] = 0.0
                }
            }
        }
        let remoteTimedBuffer = TimedBuffer(buffer: remotePCM, hostTime: originTicks)
        let micTimedBuffer = TimedBuffer.silence(frames: AVAudioFrameCount(totalFrames), hostTime: originTicks, sampleRate: sampleRate)

        let remoteSeg = Segment(
            id: UUID(),
            speaker: .remote,
            start: 0.45,
            end: 1.55,
            text: "欢迎参加今天的项目自检会议",
            isFinal: true
        )
        let meSeg = Segment(
            id: UUID(),
            speaker: .me,
            start: 1.60,
            end: 1.95,
            text: "收到我们开始吧",
            isFinal: true
        )

        let expectedDecision = ASRFactoryDecision(
            requestedEngine: .whisper,
            selectedEngine: .whisper,
            isFallback: false,
            reason: .explicitSelection
        )

        let context = try AppSelfCheckIsolatedContext(
            workDirectoryURL: workDir,
            permissionChecker: MockPermissionChecker(screenRecording: .granted, microphone: .granted),
            tapAwareSessionManagerFactory: { _, audioTap, _ in
                let capture = MockCaptureService(script: [
                    .mic(micTimedBuffer),
                    .remote(remoteTimedBuffer)
                ])
                let me = MockTranscriber(
                    config: ASRConfig(engine: .whisper, speaker: .me),
                    script: [meSeg]
                )
                let remote = MockTranscriber(
                    config: ASRConfig(engine: .whisper, speaker: .remote),
                    script: [remoteSeg]
                )
                let manager = SessionManager(
                    captureService: capture,
                    meTranscriber: me,
                    remoteTranscriber: remote,
                    machTimeProvider: { originTicks },
                    audioTap: audioTap
                )
                return (manager, expectedDecision)
            },
            audioArchiveWriterFactory: { sessionId, _ in
                AudioArchiveWriter(
                    sessionId: sessionId,
                    sessionOrigin: originTicks,
                    baseDirectoryURL: workDir
                )
            }
        )
        defer { context.shutdown() }

        let config = AppSelfCheckConfiguration(
            mode: .record,
            workDirectoryURL: workDir,
            durationSeconds: durationSec,
            saveAudio: true,
            enginePreference: .whisper,
            targetBundleIDs: [],
            expectedText: "欢迎参加今天的项目自检会议",
            includeTranscript: true
        )

        let runner = AppSelfCheckRunner(
            configuration: config,
            context: context,
            sleeper: { _ in
                // 给后台 AudioArchiveWriter 一点时间完成 AAC 写入
                try? await Task.sleep(nanoseconds: 150_000_000)
            }
        )

        let report = try await runner.run()
        let failedItems = report.checks.filter { $0.status == SelfCheckStatus.fail }
        XCTAssertFalse(
            report.hasFailures,
            "自检不应有 fail 项: \(failedItems)"
        )
        XCTAssertEqual(report.exitCode, 0)

        let byID: [String: SelfCheckItem] = Dictionary(uniqueKeysWithValues: report.checks.map { ($0.id, $0) })
        XCTAssertEqual(byID["permission.screenRecording"]?.status, .pass)
        XCTAssertEqual(byID["permission.microphone"]?.status, .pass)
        XCTAssertEqual(byID["engine.decision"]?.status, .pass)
        XCTAssertEqual(byID["segments.me.final"]?.status, .pass)
        XCTAssertEqual(byID["segments.remote.final"]?.status, .pass)
        XCTAssertEqual(byID["persist.session"]?.status, .pass)
        XCTAssertEqual(byID["crosstalk.droppedCount"]?.status, .pass)
        XCTAssertEqual(byID["mic_source_fallback"]?.status, .pass)
        XCTAssertEqual(byID["audio.files"]?.status, .pass)
        XCTAssertEqual(byID["mic_remote_leakage"]?.status, .pass)
        XCTAssertNotNil(byID["mic_remote_leakage"]?.value.objectValue?["vpio_channel_peaks"])
        XCTAssertEqual(byID["audio.alignment"]?.status, .pass)
        XCTAssertEqual(byID["delete.cascade"]?.status, .pass)

        // 验证 CER 仅记录且为 0.0
        if case let .object(remoteVal) = byID["segments.remote.final"]?.value {
            XCTAssertEqual(remoteVal["finalCount"]?.intValue, 1)
            XCTAssertEqual(remoteVal["cer"]?.doubleValue ?? -1, 0.0, accuracy: 0.0001)
        } else {
            XCTFail("Expected object value for segments.remote.final")
        }

        // 验证 --include-transcript 时写入了 transcript 字段
        XCTAssertEqual(report.transcript?["remote"], "欢迎参加今天的项目自检会议")
        XCTAssertEqual(report.transcript?["me"], "收到我们开始吧")

        // 验证 JSON 报告文件可反序列化
        let reportData = try Data(contentsOf: config.reportFileURL)
        let decoded = try JSONDecoder().decode(AppSelfCheckReport.self, from: reportData)
        XCTAssertEqual(decoded.tool, "ScribeApp")
        XCTAssertEqual(decoded.version, 1)
        XCTAssertEqual(decoded.checks.count, report.checks.count)
    }

    // MARK: - 5. 强杀 (--crash-after) 与第二阶段恢复 (--self-check-recover) 端到端验证

    func testCrashAfterAndRecoverSecondStageEndToEnd() async throws {
        let workDir = self.tempWorkDir!
        let originTicks: UInt64 = 2_000_000_000

        let remoteSeg1 = Segment(
            id: UUID(),
            speaker: .remote,
            start: 0.2,
            end: 1.2,
            text: "强杀前第一句已落盘内容",
            isFinal: true
        )
        let meSeg1 = Segment(
            id: UUID(),
            speaker: .me,
            start: 1.3,
            end: 2.1,
            text: "强杀前第二句已落盘内容",
            isFinal: true
        )

        var didTriggerCrash = false

        // 第一阶段：模拟录制 3 秒后触发 --crash-after（不走 stop 与 recorder.end）
        do {
            let context1 = try AppSelfCheckIsolatedContext(
                workDirectoryURL: workDir,
                permissionChecker: MockPermissionChecker(screenRecording: .granted, microphone: .granted),
                tapAwareSessionManagerFactory: { _, audioTap, _ in
                    let capture = MockCaptureService(script: [
                        .remote(.silence(frames: 4800, hostTime: originTicks)),
                        .mic(.silence(frames: 4800, hostTime: originTicks))
                    ])
                    let me = MockTranscriber(
                        config: ASRConfig(engine: .whisper, speaker: .me),
                        script: [meSeg1]
                    )
                    let remote = MockTranscriber(
                        config: ASRConfig(engine: .whisper, speaker: .remote),
                        script: [remoteSeg1]
                    )
                    // 缩短沉默超时以便在模拟强杀前即刻冲刷出合并流 final 片段
                    let fastMergerConfig = SegmentMergerConfiguration(
                        toleranceWindow: 0.05,
                        silenceTimeout: 0.05,
                        maxHoldDuration: 0.1
                    )
                    let manager = SessionManager(
                        captureService: capture,
                        meTranscriber: me,
                        remoteTranscriber: remote,
                        machTimeProvider: { originTicks },
                        mergerConfiguration: fastMergerConfig,
                        audioTap: audioTap
                    )
                    return (manager, nil)
                },
                audioArchiveWriterFactory: { sessionId, _ in
                    AudioArchiveWriter(
                        sessionId: sessionId,
                        sessionOrigin: originTicks,
                        baseDirectoryURL: workDir
                    )
                }
            )
            defer { context1.shutdown() }

            let crashConfig = AppSelfCheckConfiguration(
                mode: .record,
                workDirectoryURL: workDir,
                durationSeconds: 10.0,
                saveAudio: true,
                crashAfterSeconds: 0.3
            )

            let runner1 = AppSelfCheckRunner(
                configuration: crashConfig,
                context: context1,
                sleeper: { _ in
                    // 等待合并流产出并排入 SessionRecorder，模拟强杀前的录制阶段
                    try? await Task.sleep(nanoseconds: 250_000_000)
                },
                crashHandler: {
                    didTriggerCrash = true
                }
            )

            _ = try await runner1.run()
            XCTAssertTrue(didTriggerCrash, "应当触发 crashHandler")
        }

        // 等待第一阶段后台任务释放 SQLite 句柄
        try await Task.sleep(nanoseconds: 200_000_000)

        // 第二阶段：全新上下文启动 `--self-check-recover --work-dir <workDir>`
        let context2 = try AppSelfCheckIsolatedContext(
            workDirectoryURL: workDir,
            permissionChecker: MockPermissionChecker(screenRecording: .granted, microphone: .granted)
        )
        defer { context2.shutdown() }
        let recoverConfig = AppSelfCheckConfiguration(
            mode: .recover,
            workDirectoryURL: workDir
        )
        let runner2 = AppSelfCheckRunner(
            configuration: recoverConfig,
            context: context2
        )

        let recoverReport = try await runner2.run()
        let failedRecoverItems = recoverReport.checks.filter { $0.status == SelfCheckStatus.fail }
        XCTAssertFalse(
            recoverReport.hasFailures,
            "第二阶段崩溃恢复自检不应有 fail 项: \(failedRecoverItems)"
        )
        XCTAssertEqual(recoverReport.exitCode, 0)

        let byID: [String: SelfCheckItem] = Dictionary(uniqueKeysWithValues: recoverReport.checks.map { ($0.id, $0) })
        XCTAssertEqual(byID["recover.unfinishedDetected"]?.status, .pass)
        XCTAssertEqual(byID["recover.unfinishedDetected"]?.value, .int(1))
        XCTAssertEqual(byID["recover.segmentCount"]?.status, .pass)
        XCTAssertGreaterThanOrEqual(byID["recover.segmentCount"]?.value.intValue ?? 0, 1)
        XCTAssertEqual(byID["recover.endedAt"]?.status, .pass)
        XCTAssertEqual(byID["recover.audio.playable"]?.status, .pass)
        XCTAssertEqual(byID["delete.cascade"]?.status, .pass)
    }

    // MARK: - 6. S-3 排查回归测试：stop() 后立即 waitForPendingPersistence() 绝不漏掉尾部冲刷 final 与 endedAt

    /// 模拟 me 侧全程无 segment、remote 侧有一条在录制期已落盘的早期 final，以及一条仅在 `stop()` 尾部冲刷时才释放的 final（如 SegmentMerger 缓冲的最后一句）。
    /// 验证 `await model.stop()` 后紧接 `await model.waitForPendingPersistence()`（中间不轮询等待 `stateTask`）时：
    /// 1. `pendingEndScheduling` 已在 `stop()` 返回前同步就位；
    /// 2. 尾部冲刷出的第 2 条 final 片段与 `recorder.end(endedAt:)` 均在 `waitForPendingPersistence()` 返回前完整落盘；
    /// 3. 数据库中 `ended_at` 非空，且 `storedFinalCount (2) == inMemoryFinalCount (2)`。
    func testStopImmediatelyFollowedByWaitForPendingPersistenceFlushesTailSegmentAndSetsEndedAt() async throws {
        let workDir = self.tempWorkDir!
        let originTicks: UInt64 = 3_000_000_000

        // 第 1 条 remote final (start 0.21s <= watermark 5.78s - toleranceWindow 1.5s = 4.28s) 在 feed 第 2 条后即可在录制中输出，
        // 第 2 条 remote final (start 4.50s > 4.28s) 会留在 SegmentMerger 缓冲中，直到 manager.stop() 冲刷才进入 mergedSegments 流。
        let earlyRemoteSeg = Segment(
            id: UUID(),
            speaker: .remote,
            start: 0.21,
            end: 3.80,
            text: "第一段语音在录制期间已冲刷",
            isFinal: true
        )
        let tailFlushedRemoteSeg = Segment(
            id: UUID(),
            speaker: .remote,
            start: 4.50,
            end: 5.78,
            text: "第二段尾部语音仅在stop冲刷时释放",
            isFinal: true
        )

        let context = try AppSelfCheckIsolatedContext(
            workDirectoryURL: workDir,
            permissionChecker: MockPermissionChecker(screenRecording: .granted, microphone: .granted),
            tapAwareSessionManagerFactory: { _, audioTap, _ in
                let capture = MockCaptureService(script: [
                    .remote(.silence(frames: 3200, hostTime: originTicks)),
                    .mic(.silence(frames: 3200, hostTime: originTicks))
                ])
                // me 侧全程 0 segment（模拟只播放系统声音、无麦克风人声输入）
                let me = MockTranscriber(
                    config: ASRConfig(engine: .appleSpeech, speaker: .me),
                    script: []
                )
                let remote = MockTranscriber(
                    config: ASRConfig(engine: .appleSpeech, speaker: .remote),
                    script: [earlyRemoteSeg, tailFlushedRemoteSeg]
                )
                // silenceTimeout 设长，确保 tailFlushedRemoteSeg 仅在 stop() 时由 SegmentMerger.finish() 冲刷输出
                let mergerConfig = SegmentMergerConfiguration(
                    toleranceWindow: 1.5,
                    silenceTimeout: 60.0,
                    maxHoldDuration: 60.0
                )
                let manager = SessionManager(
                    captureService: capture,
                    meTranscriber: me,
                    remoteTranscriber: remote,
                    machTimeProvider: { originTicks },
                    mergerConfiguration: mergerConfig,
                    audioTap: audioTap
                )
                return (manager, ASRFactoryDecision(
                    requestedEngine: nil,
                    selectedEngine: .appleSpeech,
                    isFallback: false,
                    reason: .defaultSelection
                ))
            }
        )
        defer { context.shutdown() }

        let config = AppSelfCheckConfiguration(
            mode: .record,
            workDirectoryURL: workDir,
            durationSeconds: 0.2,
            saveAudio: false,
            enginePreference: .auto
        )

        let runner = AppSelfCheckRunner(
            configuration: config,
            context: context,
            sleeper: { _ in
                // 仅短暂等待让第 1 条片段进入落盘，第 2 条仍滞留在 SegmentMerger 缓冲中等待 stop() 冲刷
                try? await Task.sleep(nanoseconds: 80_000_000)
            }
        )

        let report = try await runner.run()
        let byID: [String: SelfCheckItem] = Dictionary(uniqueKeysWithValues: report.checks.map { ($0.id, $0) })

        let persistItem = try XCTUnwrap(byID["persist.session"])
        XCTAssertEqual(persistItem.status, SelfCheckStatus.pass, "persist.session 必须 pass: \(persistItem.detail)")
        if case let .object(val) = persistItem.value {
            XCTAssertEqual(val["endedAtNonNil"]?.boolValue, true, "stop + waitForPendingPersistence 后 ended_at 必须已写入")
            XCTAssertEqual(val["storedFinalCount"]?.intValue, 2, "尾部冲刷的第 2 条 final 片段也必须落盘")
            XCTAssertEqual(val["inMemoryFinalCount"]?.intValue, 2)
            XCTAssertEqual(val["countsMatch"]?.boolValue, true)
        } else {
            XCTFail("Expected object value for persist.session")
        }

        // me 侧 0 条，remote 侧 2 条
        if case let .object(meVal) = byID["segments.me.final"]?.value {
            XCTAssertEqual(meVal["finalCount"]?.intValue, 0)
        }
        if case let .object(remoteVal) = byID["segments.remote.final"]?.value {
            XCTAssertEqual(remoteVal["finalCount"]?.intValue, 2)
        }
    }

    // MARK: - 7. S-3 排查回归测试：AppleSpeech 将前导静音并入首句 start 时的 audio.alignment 校验

    func testAudioAlignmentHandlesLeadingSilenceMergedByAppleSpeechWithoutLooseningThreshold() throws {
        // 1) 场景 A：afplay 延迟约 2s 播放 3.88s 音频，remote.m4a 检测到发声区间 [1.900s, 5.780s]，
        //    Apple SpeechTranscriber 将前导静音并入首句 start=0.210s，结束时间 end=5.780s 与真实发声结束点完全对齐（差 0.000s <= 0.30s）
        let appleSpeechMergedSeg = Segment(
            id: UUID(),
            speaker: .remote,
            start: 0.210,
            end: 5.780,
            text: "欢迎使用语音转文字应用测试",
            isFinal: true
        )
        let alignedItem = AppSelfCheckEvaluator.evaluateAudioAlignment(
            saveAudioEnabled: true,
            detectedOnsetSec: 1.900,
            firstRemoteFinalSegment: appleSpeechMergedSeg,
            allRemoteFinalSegments: [appleSpeechMergedSeg],
            detectedVoiceEndSec: 5.780,
            selectedEngine: .appleSpeech,
            toleranceSec: 0.30
        )
        XCTAssertEqual(alignedItem.status, SelfCheckStatus.pass, "前导静音被引擎并入首句但发声结束点在 0.30s 内对齐时应判 pass")
        if case let .object(val) = alignedItem.value {
            XCTAssertEqual(val["alignmentMode"]?.stringValue, "leadingSilenceMergedIntoSegment")
            XCTAssertEqual(val["endAbsDiffSec"]?.doubleValue ?? -1, 0.0, accuracy: 0.001)
            XCTAssertEqual(val["premergedLeadingSilenceSec"]?.doubleValue ?? -1, 1.69, accuracy: 0.001)
        } else {
            XCTFail("Expected object value for audio.alignment")
        }

        // 2) 场景 B（真机实测）：remote.m4a 发声区间 [2.000s, 5.840s]，Apple SpeechTranscriber 将首包静音起点 (0.179s <= 0.30s)
        //    与尾部 VAD 确认静音一并归入该渐进式分析段 [0.179s, 8.279s]
        let appleSpeechProgressiveWindowSeg = Segment(
            id: UUID(),
            speaker: .remote,
            start: 0.179,
            end: 8.279,
            text: "欢迎使用语音转文字应用",
            isFinal: true
        )
        let progressiveItem = AppSelfCheckEvaluator.evaluateAudioAlignment(
            saveAudioEnabled: true,
            detectedOnsetSec: 2.000,
            firstRemoteFinalSegment: appleSpeechProgressiveWindowSeg,
            allRemoteFinalSegments: [appleSpeechProgressiveWindowSeg],
            detectedVoiceEndSec: 5.840,
            selectedEngine: .appleSpeech,
            toleranceSec: 0.30
        )
        XCTAssertEqual(progressiveItem.status, SelfCheckStatus.pass, "流首包与 sessionOrigin 对齐 (0.179s <= 0.30s) 且完整覆盖发声区间时应判 pass")
        if case let .object(val) = progressiveItem.value {
            XCTAssertEqual(val["alignmentMode"]?.stringValue, "streamOriginAnchoredSpan")
            XCTAssertEqual(val["originAnchorDiffSec"]?.doubleValue ?? -1, 0.179, accuracy: 0.001)
            XCTAssertEqual(val["absDiffSec"]?.doubleValue ?? -1, 0.179, accuracy: 0.001)
        } else {
            XCTFail("Expected object value for audio.alignment")
        }

        // 3) 反向验证 1（确保未放宽 0.30s 阈值掩盖真实偏移）：
        //    若 sessionOrigin 真发生了 1.69s 偏移（片段整体前移为 [0.210s, 4.090s]，而 m4a 发声区间仍为 [1.900s, 5.780s]），
        //    此时片段 end (4.090s) 早于发声结束点 (5.780s) 1.69s (> 0.30s)，未完整覆盖发声区间，必须判 fail！
        let trulyMisalignedSeg = Segment(
            id: UUID(),
            speaker: .remote,
            start: 0.210,
            end: 4.090,
            text: "时间轴真正失步的片段",
            isFinal: true
        )
        let failedItem = AppSelfCheckEvaluator.evaluateAudioAlignment(
            saveAudioEnabled: true,
            detectedOnsetSec: 1.900,
            firstRemoteFinalSegment: trulyMisalignedSeg,
            allRemoteFinalSegments: [trulyMisalignedSeg],
            detectedVoiceEndSec: 5.780,
            selectedEngine: .appleSpeech,
            toleranceSec: 0.30
        )
        XCTAssertEqual(
            failedItem.status,
            SelfCheckStatus.fail,
            "当片段起止时间相对音频发声区间整体前移（未覆盖发声结束点）超过 0.30s 时，必须严格判 fail"
        )

        // 4) 反向验证 2：若首句 start 既未对齐 onset (2.000s)，也未锚定在 sessionOrigin 0.0s (例如 start=0.850s > 0.30s)，
        //    且 end=8.500s 也未与 voiceEnd (5.840s) 对齐，必须判 fail！
        let unanchoredSeg = Segment(
            id: UUID(),
            speaker: .remote,
            start: 0.850,
            end: 8.500,
            text: "起点既不对齐onset也不对齐origin",
            isFinal: true
        )
        let unanchoredFailedItem = AppSelfCheckEvaluator.evaluateAudioAlignment(
            saveAudioEnabled: true,
            detectedOnsetSec: 2.000,
            firstRemoteFinalSegment: unanchoredSeg,
            allRemoteFinalSegments: [unanchoredSeg],
            detectedVoiceEndSec: 5.840,
            selectedEngine: .appleSpeech,
            toleranceSec: 0.30
        )
        XCTAssertEqual(unanchoredFailedItem.status, SelfCheckStatus.fail)
    }

    // MARK: - 8. --crash-after N 语义测试（N 秒内已有 final / N 秒后才有 final / 超时无 final）

    private func makeCrashTimingTestContext(workDir: URL, originTicks: UInt64 = 4_000_000_000) throws -> AppSelfCheckIsolatedContext {
        try AppSelfCheckIsolatedContext(
            workDirectoryURL: workDir,
            permissionChecker: MockPermissionChecker(screenRecording: .granted, microphone: .granted),
            tapAwareSessionManagerFactory: { _, audioTap, _ in
                let capture = MockCaptureService(script: [
                    .remote(.silence(frames: 4800, hostTime: originTicks)),
                    .mic(.silence(frames: 4800, hostTime: originTicks))
                ])
                let me = MockTranscriber(
                    config: ASRConfig(engine: .whisper, speaker: .me),
                    script: []
                )
                let remote = MockTranscriber(
                    config: ASRConfig(engine: .whisper, speaker: .remote),
                    script: []
                )
                let manager = SessionManager(
                    captureService: capture,
                    meTranscriber: me,
                    remoteTranscriber: remote,
                    machTimeProvider: { originTicks },
                    audioTap: audioTap
                )
                return (manager, nil)
            }
        )
    }

    func testCrashAfterWhenFinalPersistedWithinMinWait() async throws {
        let workDir = self.tempWorkDir!
        let context = try makeCrashTimingTestContext(workDir: workDir)
        defer { context.shutdown() }

        let clock = FakeCrashClock()
        var didTriggerCrash = false

        let config = AppSelfCheckConfiguration(
            mode: .record,
            workDirectoryURL: workDir,
            durationSeconds: 20.0,
            saveAudio: false,
            crashAfterSeconds: 8.0
        )

        let runner = AppSelfCheckRunner(
            configuration: config,
            context: context,
            sleeper: { seconds in
                clock.advance(by: seconds)
            },
            crashHandler: {
                didTriggerCrash = true
            },
            nowProvider: {
                clock.now
            },
            persistedSegmentCountProvider: { _ in
                // 模拟第 3 秒时已有 2 条 final 落盘（早于 N=8s）
                clock.elapsed >= 3.0 ? 2 : 0
            }
        )

        let report = try await runner.run()
        XCTAssertTrue(didTriggerCrash, "N 秒内已有 final 落盘时应在满 N 秒后触发强杀")
        XCTAssertFalse(report.hasFailures)
        XCTAssertEqual(report.exitCode, 0)
        XCTAssertEqual(clock.recordedSleeps, [8.0], "应先睡满 N=8s 再检查并强杀，不提前强杀")

        let byID = Dictionary(uniqueKeysWithValues: report.checks.map { ($0.id, $0) })
        let crashItem = try XCTUnwrap(byID["crash.trigger"])
        XCTAssertEqual(crashItem.status, .pass)
        let crashObj = try XCTUnwrap(crashItem.value.objectValue)
        XCTAssertEqual(crashObj["crashAtSec"]?.doubleValue ?? -1, 8.0, accuracy: 0.001)
        XCTAssertEqual(crashObj["persistedSegmentCount"]?.intValue, 2)
    }

    func testCrashAfterWaitsUntilFinalPersistedAfterMinWait() async throws {
        let workDir = self.tempWorkDir!
        let context = try makeCrashTimingTestContext(workDir: workDir)
        defer { context.shutdown() }

        let clock = FakeCrashClock()
        var didTriggerCrash = false

        let config = AppSelfCheckConfiguration(
            mode: .record,
            workDirectoryURL: workDir,
            durationSeconds: 20.0,
            saveAudio: false,
            crashAfterSeconds: 8.0
        )

        let runner = AppSelfCheckRunner(
            configuration: config,
            context: context,
            sleeper: { seconds in
                clock.advance(by: seconds)
            },
            crashHandler: {
                didTriggerCrash = true
            },
            nowProvider: {
                clock.now
            },
            persistedSegmentCountProvider: { _ in
                // 模拟 AppleSpeech 长句到 19.9s 才输出并落盘第 1 条 final
                clock.elapsed >= 19.9 ? 1 : 0
            }
        )

        let report = try await runner.run()
        XCTAssertTrue(didTriggerCrash, "N 秒后且上限 (N+30s) 内等到 final 落盘时应触发强杀")
        XCTAssertFalse(report.hasFailures)
        XCTAssertEqual(report.exitCode, 0)
        XCTAssertEqual(clock.recordedSleeps.first, 8.0)
        XCTAssertGreaterThan(clock.recordedSleeps.count, 1, "8s 时无 final，应继续轮询等待")

        let byID = Dictionary(uniqueKeysWithValues: report.checks.map { ($0.id, $0) })
        let crashItem = try XCTUnwrap(byID["crash.trigger"])
        XCTAssertEqual(crashItem.status, .pass)
        let crashObj = try XCTUnwrap(crashItem.value.objectValue)
        XCTAssertEqual(crashObj["crashAtSec"]?.doubleValue ?? -1, 20.0, accuracy: 0.001)
        XCTAssertEqual(crashObj["persistedSegmentCount"]?.intValue, 1)
    }

    func testCrashAfterTimeoutWithoutFinalMarksFailAndDoesNotCrash() async throws {
        let workDir = self.tempWorkDir!
        let context = try makeCrashTimingTestContext(workDir: workDir)
        defer { context.shutdown() }

        let clock = FakeCrashClock()
        var didTriggerCrash = false

        let config = AppSelfCheckConfiguration(
            mode: .record,
            workDirectoryURL: workDir,
            durationSeconds: 20.0,
            saveAudio: false,
            crashAfterSeconds: 8.0
        )

        let runner = AppSelfCheckRunner(
            configuration: config,
            context: context,
            sleeper: { seconds in
                clock.advance(by: seconds)
            },
            crashHandler: {
                didTriggerCrash = true
            },
            nowProvider: {
                clock.now
            },
            persistedSegmentCountProvider: { _ in
                // 模拟全程无 final 落盘
                0
            }
        )

        let report = try await runner.run()
        XCTAssertFalse(didTriggerCrash, "等待 N+30s 超时仍无 final 时不得调用 crashHandler 强杀")
        XCTAssertTrue(report.hasFailures, "超时无 final 必须记 fail，不得伪装 pass")
        XCTAssertEqual(report.exitCode, 1)
        XCTAssertEqual(clock.elapsed, 38.0, accuracy: 0.001)

        let byID = Dictionary(uniqueKeysWithValues: report.checks.map { ($0.id, $0) })
        let crashItem = try XCTUnwrap(byID["crash.trigger"])
        XCTAssertEqual(crashItem.status, .fail)
        let crashObj = try XCTUnwrap(crashItem.value.objectValue)
        XCTAssertEqual(crashObj["crashAtSec"]?.doubleValue ?? -1, 38.0, accuracy: 0.001)
        XCTAssertEqual(crashObj["persistedSegmentCount"]?.intValue, 0)
        XCTAssertTrue(
            crashItem.detail.contains("强杀前无 final 片段,无法验证恢复"),
            "fail detail 应包含明确原因，实际: \(crashItem.detail)"
        )
    }

    // MARK: - 9. F-14 --mic-source / TimingAudioCaptureService / mic_remote_leakage

    func testParseMicSourceOption() throws {
        let sc = try XCTUnwrap(AppSelfCheckConfiguration.parse(arguments: ["Scribe", "--self-check", "--mic-source", "scstream"]))
        XCTAssertEqual(sc.micSource, .scstream)

        let vpio = try XCTUnwrap(AppSelfCheckConfiguration.parse(arguments: ["Scribe", "--self-check", "--mic-source", "VPIO"]))
        XCTAssertEqual(vpio.micSource, .vpio)

        let defaultCfg = try XCTUnwrap(AppSelfCheckConfiguration.parse(arguments: ["Scribe", "--self-check"]))
        XCTAssertNil(defaultCfg.micSource)

        XCTAssertThrowsError(try AppSelfCheckConfiguration.parse(arguments: ["Scribe", "--self-check", "--mic-source", "invalid"])) { error in
            XCTAssertEqual(error as? AppSelfCheckCLIError, .invalidMicSource("invalid"))
        }
    }

    func testTimingAudioCaptureServiceMeasuresStartAndStopDuration() async throws {
        let mock = MockCaptureService()
        let timing = TimingAudioCaptureService(underlying: mock)
        try await timing.start(filter: .allSystemAudio)
        try await Task.sleep(nanoseconds: 20_000_000)
        await timing.stop()
        XCTAssertGreaterThanOrEqual(timing.startDurationSec, 0)
        XCTAssertGreaterThanOrEqual(timing.stopDurationSec, 0)
        XCTAssertEqual(timing.totalStartStopOverheadSec, timing.startDurationSec + timing.stopDurationSec, accuracy: 0.0001)
    }

    func testEvaluateMicRemoteLeakageIncludesVpioChannelPeaksAndLibraryDBFS() throws {
        let dir = self.tempWorkDir!
        let meURL = dir.appendingPathComponent("me.wav")
        let remoteURL = dir.appendingPathComponent("remote.wav")
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let meBuffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1600))
        meBuffer.frameLength = 1600
        let remoteBuffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1600))
        remoteBuffer.frameLength = 1600
        if let meData = meBuffer.floatChannelData?[0], let remData = remoteBuffer.floatChannelData?[0] {
            for i in 0..<1600 {
                meData[i] = 0.01 * sin(Float(i) * 0.1)
                remData[i] = 0.2 * sin(Float(i) * 0.1)
            }
        }
        let meFile = try AVAudioFile(forWriting: meURL, settings: format.settings)
        try meFile.write(from: meBuffer)
        let remFile = try AVAudioFile(forWriting: remoteURL, settings: format.settings)
        try remFile.write(from: remoteBuffer)

        let item = AppSelfCheckEvaluator.evaluateMicRemoteLeakage(
            meAudioURL: meURL,
            remoteAudioURL: remoteURL,
            micSource: .vpio,
            vpioChannelPeaks: [0.25, 0.05]
        )
        XCTAssertEqual(item.id, "mic_remote_leakage")
        XCTAssertEqual(item.status, .pass)
        let obj = try XCTUnwrap(item.value.objectValue)
        XCTAssertEqual(obj["mic_source"]?.stringValue, "vpio")
        XCTAssertNotNil(obj["me_dbfs"]?.doubleValue)
        XCTAssertNotNil(obj["remote_dbfs"]?.doubleValue)
        if case let .array(peaks)? = obj["vpio_channel_peaks"] {
            XCTAssertEqual(peaks.count, 2)
            XCTAssertEqual(peaks[0].doubleValue ?? 0, 0.25, accuracy: 0.001)
            XCTAssertEqual(peaks[1].doubleValue ?? 0, 0.05, accuracy: 0.001)
        } else {
            XCTFail("Expected vpio_channel_peaks array")
        }
    }

    func testParseMicSourceMissingValueAndCaseInsensitivity() throws {
        let lowerVpio = try XCTUnwrap(AppSelfCheckConfiguration.parse(arguments: ["Scribe", "--self-check", "--mic-source", "vpio"]))
        XCTAssertEqual(lowerVpio.micSource, .vpio)

        let upperScstream = try XCTUnwrap(AppSelfCheckConfiguration.parse(arguments: ["Scribe", "--self-check", "--mic-source", "SCSTREAM"]))
        XCTAssertEqual(upperScstream.micSource, .scstream)

        XCTAssertThrowsError(try AppSelfCheckConfiguration.parse(arguments: ["Scribe", "--self-check", "--mic-source"])) { error in
            XCTAssertEqual(error as? AppSelfCheckCLIError, .missingValue(flag: "--mic-source"))
        }
    }

    func testSelfCheckWithoutSaveAudioSkipsAudioFilesAndOmitsMicRemoteLeakage() async throws {
        let context = try AppSelfCheckIsolatedContext(
            workDirectoryURL: tempWorkDir,
            permissionChecker: MockPermissionChecker(screenRecording: .granted, microphone: .granted),
            tapAwareSessionManagerFactory: { _, _, _ in
                let capture = MockCaptureService(script: [
                    .remote(TimedBuffer.silence(frames: 1600, hostTime: 100)),
                ])
                let me = MockTranscriber(config: ASRConfig(engine: .whisper, speaker: .me))
                let remote = MockTranscriber(
                    config: ASRConfig(engine: .whisper, speaker: .remote),
                    script: [Segment(speaker: .remote, start: 0.1, end: 0.4, text: "测试", isFinal: true)]
                )
                return (SessionManager(captureService: capture, meTranscriber: me, remoteTranscriber: remote), nil)
            }
        )
        defer { context.shutdown() }

        let config = AppSelfCheckConfiguration(
            mode: .record,
            workDirectoryURL: tempWorkDir,
            durationSeconds: 0.2,
            saveAudio: false
        )
        let runner = AppSelfCheckRunner(
            configuration: config,
            context: context,
            sleeper: { _ in try? await Task.sleep(nanoseconds: 50_000_000) }
        )
        let report = try await runner.run()
        let byID = Dictionary(uniqueKeysWithValues: report.checks.map { ($0.id, $0) })
        XCTAssertEqual(byID["audio.files"]?.status, .skip)
        XCTAssertNil(byID["mic_remote_leakage"])
    }

    func testEvaluateAudioFilesWithVPIOStartStopOverhead() throws {
        let okMe = AudioFileInspectionResult(exists: true, canOpen: true, durationSec: 3.50, errorDescription: nil)
        let okRemote = AudioFileInspectionResult(exists: true, canOpen: true, durationSec: 3.50, errorDescription: nil)

        // VPIO 启停耗时 0.70 s，基础录制 3.00 s -> 有效目标 3.70 s，误差 0.20 s <= 0.50 s -> pass
        let vpioPass = AppSelfCheckEvaluator.evaluateAudioFiles(
            saveAudioEnabled: true,
            targetDurationSec: 3.00 + 0.70,
            meResult: okMe,
            remoteResult: okRemote,
            actualRecordingDurationSec: 3.02,
            micSource: .vpio,
            captureStartDurationSec: 0.50,
            captureStopDurationSec: 0.20,
            captureStartedAt: Date(timeIntervalSince1970: 1000),
            captureStoppedAt: Date(timeIntervalSince1970: 1003.22),
            baseTargetDurationSec: 3.00
        )
        XCTAssertEqual(vpioPass.status, .pass)
        XCTAssertTrue(vpioPass.detail.contains("实际录制=3.02s"))
        XCTAssertTrue(vpioPass.detail.contains("启停耗时=vpio 0.70s (start=0.50s, stop=0.20s)"))
        XCTAssertFalse(vpioPass.detail.contains("不计入目标"))
        let vpioObj = try XCTUnwrap(vpioPass.value.objectValue)
        XCTAssertEqual(vpioObj["actualRecordingDurationSec"]?.doubleValue ?? -1, 3.02, accuracy: 0.001)
        XCTAssertEqual(vpioObj["effectiveTargetDurationSec"]?.doubleValue ?? -1, 3.70, accuracy: 0.001)
        XCTAssertEqual(vpioObj["targetDurationSec"]?.doubleValue ?? -1, 3.00, accuracy: 0.001)
        XCTAssertEqual(vpioObj["vpioStartStopDurationSec"]?.doubleValue ?? -1, 0.70, accuracy: 0.001)

        // scstream 启停耗时不计入目标，detail 明确标注「不计入目标」
        let scPass = AppSelfCheckEvaluator.evaluateAudioFiles(
            saveAudioEnabled: true,
            targetDurationSec: 3.00,
            meResult: AudioFileInspectionResult(exists: true, canOpen: true, durationSec: 3.10, errorDescription: nil),
            remoteResult: AudioFileInspectionResult(exists: true, canOpen: true, durationSec: 3.10, errorDescription: nil),
            actualRecordingDurationSec: 3.01,
            micSource: .scstream,
            captureStartDurationSec: 0.20,
            captureStopDurationSec: 0.05,
            baseTargetDurationSec: 3.00
        )
        XCTAssertEqual(scPass.status, .pass)
        XCTAssertTrue(scPass.detail.contains("实际录制=3.01s"))
        XCTAssertTrue(scPass.detail.contains("启停耗时=scstream 0.25s (start=0.20s, stop=0.05s, 不计入目标)"))
        let scObj = try XCTUnwrap(scPass.value.objectValue)
        XCTAssertEqual(scObj["vpioStartStopDurationSec"], .null)

        // VPIO 偏离有效目标 > 0.50 s (3.00 vs 3.70, Δ=0.70) -> fail
        let shortMe = AudioFileInspectionResult(exists: true, canOpen: true, durationSec: 3.00, errorDescription: nil)
        let shortRemote = AudioFileInspectionResult(exists: true, canOpen: true, durationSec: 3.00, errorDescription: nil)
        let vpioFail = AppSelfCheckEvaluator.evaluateAudioFiles(
            saveAudioEnabled: true,
            targetDurationSec: 3.00 + 0.70,
            meResult: shortMe,
            remoteResult: shortRemote
        )
        XCTAssertEqual(vpioFail.status, .fail)

        // scstream 无启停补偿，目标 3.00 s，文件 3.70 s (Δ=0.70 > 0.50) -> fail
        let longMe = AudioFileInspectionResult(exists: true, canOpen: true, durationSec: 3.70, errorDescription: nil)
        let longRemote = AudioFileInspectionResult(exists: true, canOpen: true, durationSec: 3.70, errorDescription: nil)
        let scstreamFail = AppSelfCheckEvaluator.evaluateAudioFiles(
            saveAudioEnabled: true,
            targetDurationSec: 3.00,
            meResult: longMe,
            remoteResult: longRemote
        )
        XCTAssertEqual(scstreamFail.status, .fail)
    }

    func testEvaluateMicSourceFallbackPassAndFallbackCases() throws {
        let scPass = AppSelfCheckEvaluator.evaluateMicSourceFallback(
            requestedMicSource: .scstream,
            activeMicSource: .scstream,
            fallbackReason: nil,
            vpioChannelPeaks: []
        )
        XCTAssertEqual(scPass.id, "mic_source_fallback")
        XCTAssertEqual(scPass.status, .pass)
        XCTAssertTrue(scPass.detail.contains("未触发回退"))
        let scObj = try XCTUnwrap(scPass.value.objectValue)
        XCTAssertEqual(scObj["requestedMicSource"]?.stringValue, "scstream")
        XCTAssertEqual(scObj["activeMicSource"]?.stringValue, "scstream")
        XCTAssertEqual(scObj["didFallback"]?.boolValue, false)
        XCTAssertEqual(scObj["fallbackReason"], .null)

        let vpioPass = AppSelfCheckEvaluator.evaluateMicSourceFallback(
            requestedMicSource: .vpio,
            activeMicSource: .vpio,
            fallbackReason: nil,
            vpioChannelPeaks: [0.0628, 0.0628]
        )
        XCTAssertEqual(vpioPass.status, .pass)
        XCTAssertTrue(vpioPass.detail.contains("VPIO 麦克风采集正常生效"))
        let vpioObj = try XCTUnwrap(vpioPass.value.objectValue)
        XCTAssertEqual(vpioObj["didFallback"]?.boolValue, false)
        if case let .array(peaks)? = vpioObj["vpioChannelPeaks"] {
            XCTAssertEqual(peaks.count, 2)
        } else {
            XCTFail("Expected vpioChannelPeaks array")
        }

        let fallbackFail = AppSelfCheckEvaluator.evaluateMicSourceFallback(
            requestedMicSource: .vpio,
            activeMicSource: .scstream,
            fallbackReason: "VPIO mic capture failed, falling back to scstream: -10877",
            vpioChannelPeaks: []
        )
        XCTAssertEqual(fallbackFail.status, .fail)
        XCTAssertTrue(fallbackFail.detail.contains("回退至 scstream"))
        let failObj = try XCTUnwrap(fallbackFail.value.objectValue)
        XCTAssertEqual(failObj["requestedMicSource"]?.stringValue, "vpio")
        XCTAssertEqual(failObj["activeMicSource"]?.stringValue, "scstream")
        XCTAssertEqual(failObj["didFallback"]?.boolValue, true)
        XCTAssertEqual(
            failObj["fallbackReason"]?.stringValue,
            "VPIO mic capture failed, falling back to scstream: -10877"
        )
    }

    func testEvaluateCrashRecoveryAudioPlayablePassAndFailureCases() {
        let sampleSession = SessionRecord(id: UUID(), title: "恢复", startedAt: Date(), endedAt: Date(), engine: .whisper)
        let passItems = AppSelfCheckEvaluator.evaluateRecoveryChecks(
            unfinishedCount: 1,
            segmentCount: 1,
            recoveredSession: sampleSession,
            hasAudioArtifactsOnDisk: true,
            audioAvailability: .playable(hasMeTrack: true, hasRemoteTrack: true, warningMessage: nil),
            audioDurationSec: 3.20,
            expectedAudioDurationSec: 3.00,
            cascadeSessionDeletedFromDB: true,
            cascadeAudioDirectoryExistsAfterDelete: false
        )
        XCTAssertEqual(passItems.first(where: { $0.id == "recover.audio.playable" })?.status, .pass)

        let overDiffItems = AppSelfCheckEvaluator.evaluateRecoveryChecks(
            unfinishedCount: 1,
            segmentCount: 1,
            recoveredSession: sampleSession,
            hasAudioArtifactsOnDisk: true,
            audioAvailability: .playable(hasMeTrack: true, hasRemoteTrack: true, warningMessage: nil),
            audioDurationSec: 1.00,
            expectedAudioDurationSec: 3.00,
            cascadeSessionDeletedFromDB: true,
            cascadeAudioDirectoryExistsAfterDelete: false
        )
        XCTAssertEqual(overDiffItems.first(where: { $0.id == "recover.audio.playable" })?.status, .fail)

        let unavailableItems = AppSelfCheckEvaluator.evaluateRecoveryChecks(
            unfinishedCount: 1,
            segmentCount: 1,
            recoveredSession: sampleSession,
            hasAudioArtifactsOnDisk: true,
            audioAvailability: .unavailable(reason: "corrupted"),
            audioDurationSec: nil,
            expectedAudioDurationSec: 3.00,
            cascadeSessionDeletedFromDB: true,
            cascadeAudioDirectoryExistsAfterDelete: false
        )
        XCTAssertEqual(unavailableItems.first(where: { $0.id == "recover.audio.playable" })?.status, .fail)
    }
}

private final class FakeCrashClock: @unchecked Sendable {
    private let lock = NSLock()
    private let startDate = Date(timeIntervalSince1970: 1_700_000_000)
    private var currentDate: Date
    private var sleeps: [TimeInterval] = []

    init() {
        self.currentDate = startDate
    }

    var now: Date {
        lock.lock()
        defer { lock.unlock() }
        return currentDate
    }

    var elapsed: TimeInterval {
        lock.lock()
        defer { lock.unlock() }
        return currentDate.timeIntervalSince(startDate)
    }

    var recordedSleeps: [TimeInterval] {
        lock.lock()
        defer { lock.unlock() }
        return sleeps
    }

    func advance(by seconds: TimeInterval) {
        lock.lock()
        defer { lock.unlock() }
        sleeps.append(seconds)
        currentDate = currentDate.addingTimeInterval(seconds)
    }
}
