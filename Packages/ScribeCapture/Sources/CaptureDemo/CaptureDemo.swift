import AVFoundation
import CoreGraphics
import Foundation
import ScribeCapture
import ScribeCore

/// 0-2 / A-1 / A-2 / A-4 验收 demo：同时采集系统声音与麦克风 N 秒（默认 10），打印两路 buffer 数、累计时长、格式与时间戳偏差。
///
/// 用法：`swift run CaptureDemo [秒数] [--pause] [--apps <bundleID1,bundleID2,...>] [--list-apps]`
/// - 在运行期间插拔耳机，可观察 CoreAudio 设备事件触发与 `[event] deviceChanged` 流重建（任务 A-1）。
/// - 传入 `--pause`，将在中间自动暂停 3 秒并恢复，验证暂停期间无 buffer/level 输出（任务 A-2）。
/// - 传入 `--apps com.google.Chrome`，只采集指定应用的系统声音（任务 A-4）。
/// - 传入 `--list-apps`，列出当前可共享应用与内置会议软件预设后退出。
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

    static func parseAppBundleIDs(from args: [String]) -> [String]? {
        if let idx = args.firstIndex(of: "--apps"), idx + 1 < args.count {
            let ids = args[idx + 1]
                .split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            return ids.isEmpty ? nil : ids
        }
        if let arg = args.first(where: { $0.hasPrefix("--apps=") }) {
            let value = String(arg.dropFirst("--apps=".count))
            let ids = value
                .split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            return ids.isEmpty ? nil : ids
        }
        return nil
    }

    static func main() async {
        let args = Array(CommandLine.arguments.dropFirst())
        if args.contains("--list-apps") {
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
            exit(0)
        }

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

        let capture = ScreenCaptureKitCapture()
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
            // 运行 2 秒后暂停 3 秒再恢复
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
        print("levels 条数: \(levelCount)（约 \(String(format: "%.1f", Double(levelCount) / max(elapsed, 0.001))) Hz）")
        if !receivedEvents.isEmpty {
            print("接收到的事件: \(receivedEvents)")
        }
        exit(remote.count > 0 && mic.count > 0 ? 0 : 2)
    }
}
