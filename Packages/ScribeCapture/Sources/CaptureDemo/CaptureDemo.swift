import AVFoundation
import CoreGraphics
import Foundation
import os
import ScribeCapture
import ScribeCore

/// 0-2 / A-1 / A-2 / A-4 / S-1 验收 demo：
///
/// 1. 常规模式：
///    `swift run CaptureDemo [秒数] [--pause] [--apps <bundleID1,bundleID2,...>] [--list-apps]`
/// 2. 自检模式（任务 S-1）：
///    `swift run -c release CaptureDemo --self-check [--duration <秒,默认 15>] --out-dir <目录> [--apps <bundleID,...>] [--expect-remote] [--expect-mic]`
///    输出 `<out-dir>/me.wav`、`<out-dir>/remote.wav`（16 kHz 单声道 PCM16，原样写入采集输出，不做时间轴补齐）与 `<out-dir>/capture-report.json`。
///    任一检查项 `fail` 时退出码为 1。
/// 3. 设备热插拔监听模式（任务 S-1 附加）：
///    `swift run CaptureDemo --watch-devices <秒>`
///    只做设备监听，打印每次 `deviceChanged` 与之后首个 buffer 的恢复耗时。
@main
struct CaptureDemo {
    struct Stats: Sendable {
        var name: String
        var count = 0
        var frames: Int64 = 0
        var format = "-"
        var firstHostTime: UInt64?
        var lastHostTime: UInt64?
        var latencySumMs = 0.0
        var latencyMaxMs = 0.0
        var minFrames = Int.max
        var maxFrames = 0

        var durationSeconds: Double = 0
        var averageLatencyMs: Double { count > 0 ? latencySumMs / Double(count) : 0 }
    }

    static func consume(_ stream: AsyncStream<TimedBuffer>, name: String) async -> Stats {
        var stats = Stats(name: name)
        for await item in stream {
            let now = mach_absolute_time()
            let buffer = item.buffer
            stats.count += 1
            stats.frames += Int64(buffer.frameLength)
            stats.durationSeconds += Double(buffer.frameLength) / buffer.format.sampleRate
            stats.format = "\(Int(buffer.format.sampleRate)) Hz / \(buffer.format.channelCount) ch / "
                + "\(buffer.format.commonFormat == .pcmFormatFloat32 ? "Float32" : "\(buffer.format.commonFormat.rawValue)")"
                + " / \(buffer.format.isInterleaved ? "interleaved" : "non-interleaved")"

            stats.minFrames = min(stats.minFrames, Int(buffer.frameLength))
            stats.maxFrames = max(stats.maxFrames, Int(buffer.frameLength))
            if stats.firstHostTime == nil { stats.firstHostTime = item.hostTime }
            stats.lastHostTime = item.hostTime
            let latency = now >= item.hostTime
                ? AVAudioTime.seconds(forHostTime: now - item.hostTime) * 1000
                : -AVAudioTime.seconds(forHostTime: item.hostTime - now) * 1000
            stats.latencySumMs += latency
            stats.latencyMaxMs = max(stats.latencyMaxMs, latency)
        }
        return stats
    }

    // MARK: CLI Argument Parsing

    static func parseStringOption(_ flag: String, from args: [String]) -> String? {
        if let idx = args.firstIndex(of: flag), idx + 1 < args.count {
            return args[idx + 1]
        }
        let prefix = "\(flag)="
        if let arg = args.first(where: { $0.hasPrefix(prefix) }) {
            return String(arg.dropFirst(prefix.count))
        }
        return nil
    }

    static func parseDoubleOption(_ flag: String, from args: [String]) -> Double? {
        guard let raw = parseStringOption(flag, from: args) else { return nil }
        return Double(raw)
    }

    static func parseBoolOption(_ flag: String, from args: [String]) -> Bool? {
        if let raw = parseStringOption(flag, from: args)?.lowercased() {
            if raw == "true" || raw == "1" || raw == "yes" { return true }
            if raw == "false" || raw == "0" || raw == "no" { return false }
        }
        if args.contains(flag) { return true }
        return nil
    }

    static func parseAppBundleIDs(from args: [String]) -> [String]? {
        guard let raw = parseStringOption("--apps", from: args) else { return nil }
        let ids = raw
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return ids.isEmpty ? nil : ids
    }

    static func makeCaptureConfiguration(from args: [String]) -> (config: ScreenCaptureKitCapture.Configuration, analyzeLeakage: Bool) {
        let micSourceRaw = parseStringOption("--mic-source", from: args)
        let micSource = micSourceRaw.flatMap(MicSource.init(rawValue:)) ?? .scstream
        let captureMicrophone = !args.contains("--no-mic")

        let duckingLevel = parseStringOption("--vpio-ducking", from: args)
            .flatMap(VPIODuckingConfiguration.DuckingLevel.init(rawValue:)) ?? .min
        let advDucking = parseBoolOption("--vpio-adv-ducking", from: args) ?? false
        let applyTiming = parseStringOption("--vpio-apply-timing", from: args)
            .flatMap(VPIODuckingConfiguration.ApplyTiming.init(rawValue:)) ?? .beforePrepare
        let useDirectAU = args.contains("--vpio-direct-au")
        let legacyDuckZero = args.contains("--vpio-legacy-duck-zero")
        let enableAGC = parseBoolOption("--vpio-agc", from: args)
        let muteOutput = parseBoolOption("--vpio-mute-output", from: args)
        let bypassVP = parseBoolOption("--vpio-bypass", from: args)

        let vpioDucking = VPIODuckingConfiguration(
            enableAdvancedDucking: advDucking,
            duckingLevel: duckingLevel,
            applyTiming: applyTiming,
            useDirectAudioUnitAPI: useDirectAU,
            tryLegacyDuckNonVoiceAudioZero: legacyDuckZero,
            enableAGC: enableAGC,
            muteOutput: muteOutput,
            bypassVoiceProcessing: bypassVP
        )

        let config = ScreenCaptureKitCapture.Configuration(
            excludesCurrentProcessAudio: false,
            captureMicrophone: captureMicrophone,
            micSource: micSource,
            vpioDucking: vpioDucking
        )
        let analyzeLeakage = args.contains("--self-check") || args.contains("--leakage") || micSourceRaw != nil
        return (config, analyzeLeakage)
    }

    // MARK: Main Entry

    static func main() async {
        let args = Array(CommandLine.arguments.dropFirst())

        if args.contains("--list-apps") {
            await runListApps()
            exit(0)
        }

        if args.contains("--watch-devices") || args.contains(where: { $0.hasPrefix("--watch-devices=") }) {
            let watchSec = parseDoubleOption("--watch-devices", from: args)
                ?? args.first(where: { Double($0) != nil }).flatMap(Double.init)
                ?? 30.0
            let code = await runWatchDevices(durationSec: watchSec, args: args)
            exit(code)
        }

        if args.contains("--self-check") {
            let code = await runSelfCheck(args: args)
            exit(code)
        }

        await runInteractiveDemo(args: args)
    }

    // MARK: --list-apps

    static func runListApps() async {
        print("=== 内置会议软件预设 ===")
        for preset in ScreenCaptureKitCapture.meetingAppPresets {
            print("- \(preset.name): \(preset.bundleIDs.joined(separator: ", ")) (\(preset.verificationNote))")
        }
        print("\n=== 当前可共享运行中应用 ===")
        do {
            let apps = try await ScreenCaptureKitCapture.availableApplications()
            for app in apps {
                print("- \(app.applicationName) [\(app.bundleIdentifier)] (pid: \(app.processID))")
            }
        } catch {
            print("获取应用列表失败: \(error)")
        }
    }

    // MARK: --self-check (Task S-1)

    static func runSelfCheck(args: [String]) async -> Int32 {
        let durationSec = parseDoubleOption("--duration", from: args) ?? 15.0
        let outDirPath = parseStringOption("--out-dir", from: args)
            ?? "/tmp/scribe-capture-selfcheck-\(ProcessInfo.processInfo.processIdentifier)"
        let outDirURL = URL(fileURLWithPath: outDirPath, isDirectory: true)
        let expectRemote = args.contains("--expect-remote")
        let expectMic = args.contains("--expect-mic")
        let appBundleIDs = parseAppBundleIDs(from: args)
        let filter: CaptureFilter = appBundleIDs.map { .apps(bundleIDs: $0) } ?? .allSystemAudio

        do {
            try FileManager.default.createDirectory(at: outDirURL, withIntermediateDirectories: true)
        } catch {
            fputs("创建输出目录失败 (\(outDirPath)): \(error)\n", stderr)
            return 1
        }

        let meWavURL = outDirURL.appendingPathComponent("me.wav")
        let remoteWavURL = outDirURL.appendingPathComponent("remote.wav")
        let reportURL = outDirURL.appendingPathComponent("capture-report.json")

        let meWavWriter: CaptureWavWriter
        let remoteWavWriter: CaptureWavWriter
        do {
            meWavWriter = try CaptureWavWriter(url: meWavURL, sampleRate: 16_000)
            remoteWavWriter = try CaptureWavWriter(url: remoteWavURL, sampleRate: 16_000)
        } catch {
            fputs("初始化 WAV 文件失败: \(error)\n", stderr)
            return 1
        }

        let startedAt = Date()
        let sessionOriginHostTime = mach_absolute_time()
        let permissions = SystemCapturePermissionChecker()
        let permissionStatus = permissions.currentStatus()

        // 未授权时不调用弹窗、不启动 SCStream，直接输出完整报告（未授权项 fail，其余项 skip 并写明原因）并關閉空 WAV 文件
        if !permissionStatus.isFullyGranted {
            try? meWavWriter.close()
            try? remoteWavWriter.close()
            let elapsed = Date().timeIntervalSince(startedAt)
            let report = CaptureSelfCheckEvaluator.evaluate(CaptureSelfCheckInput(
                startedAt: startedAt,
                requestedDurationSec: durationSec,
                actualElapsedSec: elapsed,
                expectMic: expectMic,
                expectRemote: expectRemote,
                permissionStatus: permissionStatus
            ))
            return writeAndSummarizeReport(
                report,
                reportURL: reportURL,
                meWavURL: meWavURL,
                remoteWavURL: remoteWavURL
            )
        }

        let (captureConfig, analyzeLeakage) = makeCaptureConfiguration(from: args)
        let capture = ScreenCaptureKitCapture(configuration: captureConfig)

        let rawSamplesLock = OSAllocatedUnfairLock(initialState: (mic: [BufferTimingSample](), remote: [BufferTimingSample]()))
        rawSamplesLock.withLock {
            $0.mic.reserveCapacity(1500)
            $0.remote.reserveCapacity(1500)
        }
        capture.setRawSampleTimingHandler { isMic, sample in
            rawSamplesLock.withLock {
                if isMic {
                    $0.mic.append(sample)
                } else {
                    $0.remote.append(sample)
                }
            }
        }

        let remoteTask = Task.detached { () -> StreamMetrics in
            await consumeSelfCheckStream(capture.remoteAudio, wavWriter: remoteWavWriter)
        }
        let micTask = Task.detached { () -> StreamMetrics in
            await consumeSelfCheckStream(capture.micAudio, wavWriter: meWavWriter)
        }
        let eventsTask = Task.detached { () -> [TimestampedCaptureEvent] in
            var list: [TimestampedCaptureEvent] = []
            for await event in capture.events {
                let now = mach_absolute_time()
                let relSec = max(0, CaptureTimingAnalyzer.signedSecondsBetween(from: sessionOriginHostTime, to: now))
                list.append(TimestampedCaptureEvent(event: event, relativeSeconds: relSec))
            }
            return list
        }
        let levelsTask = Task.detached { () -> (mic: LevelChannelMetrics, remote: LevelChannelMetrics) in
            var mic = LevelChannelMetrics()
            var remote = LevelChannelMetrics()
            for await level in capture.levels {
                mic.sampleCount += 1
                mic.maxRMS = max(mic.maxRMS, level.mic)
                if level.mic > 0 { mic.nonZeroCount += 1 }

                remote.sampleCount += 1
                remote.maxRMS = max(remote.maxRMS, level.remote)
                if level.remote > 0 { remote.nonZeroCount += 1 }
            }
            return (mic, remote)
        }

        let recordStart = Date()
        var startErrorString: String?
        do {
            try await capture.start(filter: filter)
        } catch {
            startErrorString = String(describing: error)
            await capture.stop()
        }

        if startErrorString == nil {
            try? await Task.sleep(for: .seconds(durationSec))
            await capture.stop()
        }

        let actualElapsed = Date().timeIntervalSince(recordStart)
        var remoteMetrics = await remoteTask.value
        var micMetrics = await micTask.value
        let levelMetrics = await levelsTask.value
        let receivedEvents = await eventsTask.value
        capture.setRawSampleTimingHandler(nil)

        try? meWavWriter.close()
        try? remoteWavWriter.close()

        let rawSamples = rawSamplesLock.withLock { $0 }
        let natives = capture.nativeFormats
        remoteMetrics.nativeFormat = natives.remote
        micMetrics.nativeFormat = natives.mic
        remoteMetrics.callbackTimingSamples = rawSamples.remote
        micMetrics.callbackTimingSamples = rawSamples.mic
        remoteMetrics.wavDurationSec = remoteWavWriter.durationSeconds
        micMetrics.wavDurationSec = meWavWriter.durationSeconds

        let rawPeaks = capture.rawPeakLevels
        var micLevels = levelMetrics.mic
        var remoteLevels = levelMetrics.remote
        micLevels.rawCallbackPeak = rawPeaks.mic
        remoteLevels.rawCallbackPeak = rawPeaks.remote

        let leakageMetrics: CaptureLeakageMetrics? = analyzeLeakage
            ? CaptureLeakageAnalyzer.analyze(
                meWavURL: meWavURL,
                remoteWavURL: remoteWavURL,
                micSource: capture.activeMicSource.rawValue
            )
            : nil

        // 重新获取结束时的最终权限快照（以防仅麦克风在 start 时首次获权）
        let finalPermissions = permissions.currentStatus()

        let report = CaptureSelfCheckEvaluator.evaluate(CaptureSelfCheckInput(
            startedAt: startedAt,
            requestedDurationSec: durationSec,
            actualElapsedSec: actualElapsed,
            expectMic: expectMic,
            expectRemote: expectRemote,
            permissionStatus: finalPermissions,
            startError: startErrorString,
            micStream: micMetrics,
            remoteStream: remoteMetrics,
            micLevels: micLevels,
            remoteLevels: remoteLevels,
            events: receivedEvents,
            leakageMetrics: leakageMetrics
        ))

        return writeAndSummarizeReport(
            report,
            reportURL: reportURL,
            meWavURL: meWavURL,
            remoteWavURL: remoteWavURL
        )
    }

    private static func consumeSelfCheckStream(
        _ stream: AsyncStream<TimedBuffer>,
        wavWriter: CaptureWavWriter
    ) async -> StreamMetrics {
        var count = 0
        var totalFrames: Int64 = 0
        var sampleRate: Double = 0
        var samples: [BufferTimingSample] = []
        samples.reserveCapacity(1500)

        for await item in stream {
            let buffer = item.buffer
            let frames = Int(buffer.frameLength)
            let rate = buffer.format.sampleRate
            count += 1
            totalFrames += Int64(frames)
            sampleRate = rate
            samples.append(BufferTimingSample(
                hostTime: item.hostTime,
                frameCount: frames,
                sampleRate: rate
            ))
            try? wavWriter.append(buffer)
        }

        return StreamMetrics(
            bufferCount: count,
            totalFrames: totalFrames,
            sampleRate: sampleRate,
            timingSamples: samples,
            wavDurationSec: wavWriter.durationSeconds
        )
    }

    private static func writeAndSummarizeReport(
        _ report: CaptureSelfCheckReport,
        reportURL: URL,
        meWavURL: URL,
        remoteWavURL: URL
    ) -> Int32 {
        do {
            let jsonData = try report.encodePrettyJSON()
            try jsonData.write(to: reportURL, options: .atomic)
        } catch {
            fputs("写入自检报告失败 (\(reportURL.path)): \(error)\n", stderr)
            return 1
        }

        let passCount = report.checks.filter { $0.status == .pass }.count
        let failCount = report.checks.filter { $0.status == .fail }.count
        let skipCount = report.checks.filter { $0.status == .skip }.count

        print("=== CaptureDemo --self-check Report ===")
        print(String(format: "startedAt:   %@", report.startedAt))
        print(String(format: "durationSec: %.3f s", report.durationSec))
        print("me.wav:      \(meWavURL.path)")
        print("remote.wav:  \(remoteWavURL.path)")
        print("report.json: \(reportURL.path)")
        print("---------------------------------------")
        for check in report.checks {
            let badge = check.status.rawValue.uppercased().padding(toLength: 4, withPad: " ", startingAt: 0)
            print("[\(badge)] \(check.id): \(check.detail)")
        }
        print("---------------------------------------")
        print("Summary: pass=\(passCount) fail=\(failCount) skip=\(skipCount)")

        return report.hasFailures ? 1 : 0
    }

    // MARK: --watch-devices <秒> (Task S-1 Additional)

    static func runWatchDevices(durationSec: Double, args: [String]) async -> Int32 {
        let appBundleIDs = parseAppBundleIDs(from: args)
        let filter: CaptureFilter = appBundleIDs.map { .apps(bundleIDs: $0) } ?? .allSystemAudio
        let permissions = SystemCapturePermissionChecker()
        let status = permissions.currentStatus()

        print("=== CaptureDemo --watch-devices (\(String(format: "%.1f", durationSec)) s) ===")
        print("权限状态: screenRecording=\(status.screenRecording.rawValue), microphone=\(status.microphone.rawValue)")
        guard status.isFullyGranted else {
            fputs("未授予屏幕录制或麦克风权限，无法启动流进行热插拔恢复测试。\n", stderr)
            return 1
        }

        let sessionOrigin = mach_absolute_time()
        let trackerLock = OSAllocatedUnfairLock(initialState: DeviceRecoveryTracker(sessionOriginHostTime: sessionOrigin))
        let (captureConfig, _) = makeCaptureConfiguration(from: args)
        let capture = ScreenCaptureKitCapture(configuration: captureConfig)

        let micTask = Task.detached {
            for await _ in capture.micAudio {
                let now = mach_absolute_time()
                if let hit = trackerLock.withLock({ $0.recordBufferArrival(isMic: true, at: now) }) {
                    print(String(
                        format: "  -> [deviceChanged #%d] 首个 mic buffer 已恢复，耗时: %.1f ms",
                        hit.index, hit.recoveryMs
                    ))
                }
            }
        }

        let remoteTask = Task.detached {
            for await _ in capture.remoteAudio {
                let now = mach_absolute_time()
                if let hit = trackerLock.withLock({ $0.recordBufferArrival(isMic: false, at: now) }) {
                    print(String(
                        format: "  -> [deviceChanged #%d] 首个 remote buffer 已恢复，耗时: %.1f ms",
                        hit.index, hit.recoveryMs
                    ))
                }
            }
        }

        let eventsTask = Task.detached {
            for await event in capture.events {
                let now = mach_absolute_time()
                switch event {
                case .deviceChanged:
                    let rec = trackerLock.withLock { $0.recordDeviceChanged(at: now) }
                    print(String(
                        format: "[+%.2fs] 收到 CaptureEvent.deviceChanged (#%d)，等待首个音频 buffer...",
                        rec.eventRelativeSec, rec.index
                    ))
                default:
                    let relSec = max(0, CaptureTimingAnalyzer.signedSecondsBetween(from: sessionOrigin, to: now))
                    print(String(format: "[+%.2fs] 收到事件: %@", relSec, String(describing: event)))
                }
            }
        }

        let levelsTask = Task.detached {
            for await _ in capture.levels {}
        }

        do {
            try await capture.start(filter: filter)
        } catch {
            fputs("启动采集失败: \(error)\n", stderr)
            await capture.stop()
            _ = await (micTask.value, remoteTask.value, eventsTask.value, levelsTask.value)
            return 1
        }

        print("正在监听设备热插拔 \(String(format: "%.1f", durationSec)) 秒（请插拔耳机或切换默认输入/输出设备）...")
        try? await Task.sleep(for: .seconds(durationSec))
        await capture.stop()
        _ = await (micTask.value, remoteTask.value, eventsTask.value, levelsTask.value)

        let records = trackerLock.withLock { $0.records }
        print("\n=== 设备热插拔监听报告 (共 \(records.count) 次 deviceChanged) ===")
        if records.isEmpty {
            print("期间未检测到 deviceChanged 事件。")
        } else {
            for rec in records {
                let micStr = rec.micRecoveryMs.map { String(format: "%.1f ms", $0) } ?? "未收到"
                let remoteStr = rec.remoteRecoveryMs.map { String(format: "%.1f ms", $0) } ?? "未收到"
                let fastestStr = rec.firstAnyBufferRecoveryMs.map { String(format: "%.1f ms", $0) } ?? "未收到"
                print(String(
                    format: "#%d @ +%.2fs | 首个 buffer 恢复: %.@ (mic: %@, remote: %@)",
                    rec.index, rec.eventRelativeSec, fastestStr, micStr, remoteStr
                ))
            }
        }
        return 0
    }

    // MARK: Interactive Demo (0-2 / A-1 / A-2 / A-4)

    static func runInteractiveDemo(args: [String]) async {
        let shouldTestPause = args.contains("--pause")
        let appBundleIDs = parseAppBundleIDs(from: args)
        let filter: CaptureFilter = appBundleIDs.map { .apps(bundleIDs: $0) } ?? .allSystemAudio
        let seconds = args.first(where: { Double($0) != nil }).flatMap(Double.init) ?? 10
        let permissions = SystemCapturePermissionChecker()
        print("权限: \(permissions.currentStatus())")
        print("过滤模式: \(filter)")
        if permissions.screenRecordingState() != .granted {
            print("屏幕录制未授权，调用 CGRequestScreenCaptureAccess() 请求（授权后需重启终端）。")
            _ = CGRequestScreenCaptureAccess()
        }

        let (captureConfig, _) = makeCaptureConfiguration(from: args)
        let capture = ScreenCaptureKitCapture(configuration: captureConfig)
        let remoteTask = Task.detached { await consume(capture.remoteAudio, name: "remote(系统声音)") }
        let micTask = Task.detached { await consume(capture.micAudio, name: "mic(麦克风)") }
        let eventsTask = Task.detached { () -> [CaptureEvent] in
            var list: [CaptureEvent] = []
            for await event in capture.events {
                print("[event] \(event)")
                list.append(event)
            }
            return list
        }
        let levelsTask = Task.detached { () -> Int in
            var n = 0
            var peakRemote: Float = 0, peakMic: Float = 0
            for await level in capture.levels {
                n += 1
                peakRemote = max(peakRemote, level.remote)
                peakMic = max(peakMic, level.mic)
                if n % 15 == 0 {
                    print(String(format: "[levels] remote %.3f  mic %.3f  (1s 峰值 remote %.3f mic %.3f)",
                                 level.remote, level.mic, peakRemote, peakMic))
                    peakRemote = 0; peakMic = 0
                }
            }
            return n
        }

        let startedAt = Date()
        do {
            try await capture.start(filter: filter)
        } catch {
            print("start 失败: \(error)")
            await capture.stop()
            _ = await (remoteTask.value, micTask.value, levelsTask.value, eventsTask.value)
            exit(1)
        }
        print("采集中 \(seconds) 秒…（可播放视频、对麦克风说话，或插拔耳机测试 A-1 热插拔）")

        if shouldTestPause && seconds >= 6 {
            try? await Task.sleep(for: .seconds(2))
            print("\n[A-2 手测] 正在暂停 capture.pause()（应看到 levels 停止刷新，无新 buffer）...")
            await capture.pause()
            try? await Task.sleep(for: .seconds(3))
            print("[A-2 手测] 正在恢复 capture.resume()（应看到 levels 恢复刷新）...\n")
            try? await capture.resume()
            let remaining = max(seconds - 5, 1)
            try? await Task.sleep(for: .seconds(remaining))
        } else {
            try? await Task.sleep(for: .seconds(seconds))
        }

        await capture.stop()
        let elapsed = Date().timeIntervalSince(startedAt)

        let remote = await remoteTask.value
        let mic = await micTask.value
        let levelCount = await levelsTask.value
        let receivedEvents = await eventsTask.value

        print("\n==== 结果（墙钟 \(String(format: "%.2f", elapsed)) s）====")
        if shouldTestPause {
            print("提示：已执行 3 秒暂停验证，有效录音时长应约少于墙钟 3 秒")
        }
        for s in [remote, mic] {
            print("\(s.name): buffers=\(s.count) frames=\(s.frames) duration=\(String(format: "%.2f", s.durationSeconds)) s")
            print("    format: \(s.format)")
            if s.count > 0 {
                print("    frames/buffer: avg \(s.frames / Int64(s.count)), min \(s.minFrames), max \(s.maxFrames)（min 通常是 stop/rebuild 时冲刷出的尾部）")
            }
            print("    回调延迟(到达时 now - hostTime): avg \(String(format: "%.1f", s.averageLatencyMs)) ms, max \(String(format: "%.1f", s.latencyMaxMs)) ms")
        }
        if let r = remote.firstHostTime, let m = mic.firstHostTime {
            let diff = r >= m ? AVAudioTime.seconds(forHostTime: r - m) : -AVAudioTime.seconds(forHostTime: m - r)
            print("首个 buffer hostTime 差 (remote - mic): \(String(format: "%.1f", diff * 1000)) ms（反映两路启动先后，不是时钟偏差）")
        }
        print("原生格式: remote=\(capture.nativeFormats.remote ?? "-")  mic=\(capture.nativeFormats.mic ?? "-")")
        if capture.activeMicSource != .scstream || !capture.vpioChannelPeaks.isEmpty {
            print("micSource: \(capture.activeMicSource.rawValue), vpioChannelPeaks: \(capture.vpioChannelPeaks)")
        }
        print("levels 条数: \(levelCount)（约 \(String(format: "%.1f", Double(levelCount) / max(elapsed, 0.001))) Hz）")
        if !receivedEvents.isEmpty {
            print("接收到的事件: \(receivedEvents)")
        }
        exit(remote.count > 0 && mic.count > 0 ? 0 : 2)
    }
}
