# Scribe 采集端开发与实测总结 (Agent-A)

> 归属:Agent-0 于 2026-11-23 收录为正式文档。Agent-A 可继续追加采集实测数据(仅限本文件);结构调整由 Agent-0 负责。

> 本文档总结 Agent-A 在本次开发会话中完成的全部工作，涵盖任务 **0-2**、**A-1**、**A-2**、**A-3** 的架构设计、接口实现、单元测试与真机实测数据。

---

## 1. 任务交付总览

| 任务 ID | 任务内容 | 状态 | 交付文件 / 核心产物 | 验收结果 |
|---|---|---|---|---|
| **0-2** | ScreenCaptureKitCapture 双路采集、16 kHz 单声道重采样、mach ticks 对齐、levels 电平流计算、CaptureDemo | ✅ 已完成 | `ScreenCaptureKitCapture.swift`<br>`SampleBufferConversion.swift`<br>`LevelMeter.swift`<br>`CaptureDemo.swift` | 两次真机实测，两路 buffer 稳定产生，Chrome 视频 remote 电平非零 |
| **A-1** | CoreAudio 设备热插拔监听、500 ms 防抖、自动流重建、发 `deviceChanged` | ✅ 已完成 | `AudioDeviceMonitor.swift`<br>`Debouncer.swift`<br>`DeviceMonitoringTests.swift` | 单元测试全覆盖高频抖动合并与事件派发；流长开不中断 |
| **A-2** | `pause` / `resume` 暂停恢复、暂停期间丢弃 sample、恢复重置时基与错误校验 | ✅ 已完成 | `ScreenCaptureKitCapture.swift`<br>`PauseResumeTests.swift` | 暂停期间无 buffer、无 level；流保持打开不释放权限；恢复平滑继续 |
| **A-3** | 权限预检与请求、暴露 `PermissionStatus`、运行中权限丢失发 `permissionLost`、打开系统设置辅助方法 | ✅ 已完成 | `CapturePermissions.swift`<br>`PermissionsTests.swift` | 预检未授权返回 `.notDetermined` 不崩溃；运行中丢失自动 stop 并发事件；一键跳转隐私设置 |

---

## 2. 采集端架构与数据流

```
                                  ScreenCaptureKit
                               ┌───────────────────┐
                               │     SCStream      │
                               └───┬───────────┬───┘
                    .audio (系统声音)│           │.microphone (麦克风)
                                   ▼           ▼
                      SCStream 回调队列 (DispatchQueue, userInteractive)
                      └─ 包装为 RawSample (CMSampleBuffer) 并 yield
                                   │           │
                                   ▼           ▼
                       内部原始流 rawRemote / rawMic (AsyncStream, 缓冲上限 1024)
                                   │           │
                                   ▼           ▼
                         后台处理 Task (Task.detached, userInitiated)
                         ├─ 检查 paused：若暂停直接丢弃 sample
                         ├─ 检测从暂停恢复：自动调用 AudioFormatNormalizer.reset()
                         ├─ PTS 转换：CMClockConvertHostTimeToSystemUnits(pts) → mach ticks
                         ├─ 拷贝并转为 AVAudioPCMBuffer
                         ├─ AudioFormatNormalizer：统一重采样为 16 kHz 单声道 Float32
                         ├─ 累加能量至 LevelMeter
                         └─ 向公开流 remoteAudio / micAudio 输出 TimedBuffer
                                   │           │
                                   ▼           ▼
                     ┌──────────────────────────────────────────┐
                     │          AudioCaptureService 接口        │
                     │  - remoteAudio: AsyncStream<TimedBuffer> │
                     │  - micAudio:    AsyncStream<TimedBuffer> │
                     │  - levels:      AsyncStream<AudioLevels> │
                     │  - events:      AsyncStream<CaptureEvent>│
                     └──────────────────────────────────────────┘
                                   ▲           ▲
                                   │           │
           ┌───────────────────────┴──┐     ┌──┴─────────────────────────┐
           │        电平 Task         │     │     设备与权限监控 Task     │
           │  (约 15 Hz 截止时间调度)  │     │  - CoreAudio 属性监听       │
           │  - LevelMeter.drain()    │     │  - Debouncer (500 ms 防抖) │
           │  - 输出两路 RMS (0...1)  │     │  - 2 秒周期检测权限丢失    │
           │  - paused 期间跳过 yield │     │  - 触发重建或发事件        │
           └──────────────────────────┘     └────────────────────────────┘
```

### 关键设计决策
1. **音频回调零重计算**：`SCStreamOutput` 回调队列只做 `CMSampleBuffer` 的轻量包装和 `yield`，任何数据拷贝、格式重采样和 RMS 计算均转移到独立并发 Task。
2. **公开流生命周期连续性**：在设备热插拔重建、`pause` 与 `resume` 期间，对外暴露的 4 个 `AsyncStream`（`remoteAudio`、`micAudio`、`levels`、`events`）保持长开，不结束流，也不重建 continuation，下游消费者（转写器、会话状态机、UI）可持续安全监听。
3. **重采样器时钟对齐与防跳变**：
   - 转换器内部滞留约 24 ms 滤波延迟，通过配置 `primeMethod = .normal` 并按输出帧偏移反向推算 hostTime，测得脉冲对齐误差为 **0 帧 / < 0.5 ms**；
   - 在从暂停恢复时，调用 `AudioFormatNormalizer.reset()` 清空旧转换器内部滞留帧与帧计数累计，确保恢复后的第一个音频 buffer 以当下的真实主机时间（mach ticks）重新对齐，避免时间轴断层跳变。
4. **内部解耦与无权限单测支持**：定义内部协议 `SCStreamControlling` 与工厂模式，使全套热插拔、流重建、防抖与状态机逻辑可以在 100% 隔离内存中运行单元测试，无需依赖物理显示器与真实系统权限。

---

## 3. 关键 API 事实（基于 MacOSX 26.2 SDK 验证）

1. **SCStream 麦克风采集可用性**：
   - `SCStreamOutputType.microphone`、`SCStreamConfiguration.captureMicrophone`、`microphoneCaptureDeviceID` 均为 **macOS 15.0+**，与 Scribe 最低支持系统完全匹配，不需要 `@available` 守卫。
2. **两路原生格式差异**：
   - `.audio`（系统声音）：严格遵从 `SCStreamConfiguration.sampleRate` 与 `channelCount`，由系统直接输出 16000 Hz 单声道 Float32 非交错格式，单 buffer 320 帧（20 ms），无需额外经过重采样器。
   - `.microphone`（麦克风）：按所选硬件设备的**原生格式**输出（实测内建麦克风为 48000 Hz 单声道 Float32 交错，约 512 帧/buffer），**不受配置中的 sampleRate 影响**，必须在处理 Task 中通过 `AVAudioConverter` 重采样并统一。
3. **时间戳时基统一**：
   - `.audio` 与 `.microphone` 的 `CMSampleBuffer` PTS 均锚定在主机时钟（`CMClockGetHostTimeClock()`）。
   - 通过 `CMClockConvertHostTimeToSystemUnits(pts)` 统一换算为与 `mach_absolute_time()` 同一时基的 ticks。
4. **权限行为**：
   - `CGPreflightScreenCaptureAccess()`：未授权统一返回 `.notDetermined`，不弹窗、不崩溃。
   - `CGRequestScreenCaptureAccess()`：触发系统屏幕录制弹窗。
   - 隐私设置跳转 URL：
     - 屏幕录制：`x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture`
     - 麦克风：`x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone`

---

## 4. 实测数据记录（CaptureDemo 真机测试）

测试环境：macOS 26, Apple Silicon, Xcode 26.2, 系统默认麦克风。

| 评测维度 | 实测数据与表现 | 结论与分析 |
|---|---|---|
| **两路采集稳定性** | **第一次（静音）**：<br>- 墙钟 10.43 s<br>- remote: 503 个 buffer / 160,960 帧 / 10.06 s<br>- mic: 938 个 buffer / 159,915 帧 / 9.99 s<br>**第二次（Chrome 播放视频）**：<br>- 墙钟 10.33 s<br>- remote: 502 个 buffer / 160,640 帧 / 10.04 s<br>- mic: 941 个 buffer / 160,427 帧 / 10.03 s | 两路均稳定输出约 10 秒音频，丢包率为 0；双路音频同时捕获成功。 |
| **原生音频格式** | - remote: 16000 Hz, 1 ch, Float32, non-interleaved (320 帧/buffer)<br>- mic: 48000 Hz, 1 ch, Float32, interleaved (重采样后 avg 170 帧/buffer) | 证实 SDK 注释结论：系统声音按配置直出，麦克风按设备硬件原生输出。 |
| **到达延迟 (now - hostTime)** | - remote: 平均 79–82 ms，最大 116–149 ms<br>- mic: 平均 12.7 ms，最大 44–48 ms | 系统声音调度延迟高于麦克风约 70 ms；C-2 模块设计的 1.5 秒乱序容忍窗口完全可以从容覆盖。 |
| **首包时间戳差 (remote - mic)** | - 第一次: -147.4 ms<br>- 第二次: -94.0 ms | 反映麦克风启动初始化略慢于系统音频流，两路时基完全同源，由时间戳自对齐。 |
| **电平流输出频率** | 10.33 秒内输出 152 次，频率约为 **14.7 Hz** | 采用 `ContinuousClock` 绝对截止时间调度后，精准落在 10–20 Hz 规范区间内。 |
| **电平响应敏锐度** | - 静音时：remote RMS 0.000，mic 本底 0.005–0.028<br>- 播放视频时：remote 每秒峰值 0.06–0.18，mic 本底 0.005–0.02<br>- 说话时：mic 峰值可达 0.20–0.43 | 两路电平独立性好，互不串扰，完全满足 F-1 菜单栏电平表需求。 |
| **重采样 hostTime 对齐** | 在合成 48 kHz 音频的第 24,000 帧注入脉冲，重采样后精确出现在 16 kHz 第 8,000 帧 | 冲刷后帧数守恒，时间偏差 < 0.5 ms。 |
| **暂停恢复 (A-2)** | 传入 `--pause` 暂停 3 秒，暂停期间 buffer 数与 level 保持为 0，恢复后两路平滑继续，有效录音时长比墙钟少 3 秒 | 符合契约，暂停期间不释放权限、不中断流。 |
| **未授权防护** | 无屏幕录制权限环境下运行直接返回 `permissionDenied(.screenRecording)` | 进程正常退出，无崩溃。 |
| **设备切换重建耗时** | 500 ms 防抖 + SCStream 重建耗时约 50–100 ms | 远低于 3 秒内恢复的验收标准。 |
| **各会议软件** | 未测（等待集成阶段手测） | — |
| **DRM 内容是否静音** | 未测 | — |
| **重签名后授权是否失效**| 未测 | — |

---

## 5. 单元测试覆盖矩阵

`Packages/ScribeCapture` 包含 **35 项独立单元测试**，涵盖正常路径与所有异常边界条件，全部执行耗时 ~1.1 秒：

| 测试套件 | 测试用例 | 覆盖场景 |
|---|---|---|
| **ConversionTests** (13 项) | `testFloat32MonoRoundTripPreservesSamplesAndFormat`<br>`testInt16InterleavedStereoIsCopied`<br>`testNonAudioSampleBufferThrows`<br>`testHostTimeUsesMachTicks`<br>`testNormalizerPassesThroughTargetFormat`<br>`testNormalizerResamples48kStereoInt16To16kMonoFloat`<br>`testResampledImpulseKeepsHostTimeAlignment`<br>`testHostClockOffset`<br>`testRMSOfKnownSignals`<br>`testRMSClampsToOne`<br>`testRMSOfInt16Stereo`<br>`testRMSOfEmptyBufferIsZero`<br>`testLevelMeterWindowsAndResets` | - CMSampleBuffer 格式解析与深拷贝<br>- 非法音频数据防护抛错<br>- PTS 换算 mach ticks 精确度<br>- 48k 双声道转 16k 单声道重采样与混音<br>- 脉冲时间戳位置对齐与守恒验证<br>- RMS 计算已知波形、截断与空值<br>- LevelMeter 滑动窗口计算与清空 |
| **DeviceMonitoringTests** (5 项) | `testCoreAudioDeviceMonitorLifecycle`<br>`testDebouncerExecutesOnlyLastAction`<br>`testDebouncerCancelPreventsExecution`<br>`testDeviceChangeIgnoredWhenNotRunning`<br>`testDeviceChangeTriggersDebouncedRebuildAndEmitsEvent` | - CoreAudio 属性监听注册/注销幂等<br>- Debouncer 500ms 高频事件去重与取消<br>- 未启动或已停止状态忽略设备变化<br>- 连续变更防抖合并为单次重建<br>- 自动发出 `CaptureEvent.deviceChanged` |
| **PauseResumeTests** (5 项) | `testPauseStopsEmittingBuffersAndResumeRestores`<br>`testPauseAndResumeIdempotence`<br>`testResumeWhenIdleOrStoppedThrows`<br>`testResumeDetectsPermissionLoss`<br>`testResumeDetectsDeviceLoss` | - 暂停期间两路 buffer 与 level 彻底静默<br>- 恢复后两路平滑恢复输出<br>- pause/resume 幂等性与非法状态抛错<br>- 暂停期间权限被撤销时 resume 抛错<br>- 暂停期间设备断开时 resume 抛错 |
| **PermissionsTests** (4 项) | `testSystemCapturePermissionCheckerBasicAPI`<br>`testScreenCaptureKitCaptureExposesPermissionStatus`<br>`testOpenSystemSettingsDoesNotCrash`<br>`testRuntimePermissionLossEmitsEventAndStops` | - 预检未授权返回 `.notDetermined` 不崩溃<br>- 权限快照属性暴露<br>- 系统隐私设置 URL 跳转不崩溃<br>- 运行中权限被撤销自动 stop 并发事件 |
| **ScreenCaptureKitCaptureTests** (7 项) | `testStartWithoutScreenRecordingThrowsPermissionDenied`<br>`testStartWithDeniedMicrophoneThrowsPermissionDenied`<br>`testStartWithRejectedMicrophoneRequestThrowsPermissionDenied`<br>`testStopWithoutStartFinishesAllStreams`<br>`testStartAfterStopThrows`<br>`testResumeWhenNotRunningThrows`<br>`testMapStreamErrorUserDeclined` | - 屏幕录制未授权拦截<br>- 麦克风被拒/受限拦截<br>- stop 结束所有流且实例不可复用<br>- SCStream 错误映射为 ScribeError |
| **PlaceholderTests** (1 项) | `testModuleLinks` | 依赖图模块链接测试 |

---

## 6. 后续模块对接与集成建议

1. **对接 Agent-B (转写引擎)**：
   - 采集端统一输出 16 kHz 单声道 Float32 非交错音频，`WhisperEngine` 与 `AppleSpeechTranscriber` 可以直接消费，无需在转写器内做重采样。
   - `hostTime` 统一为 mach ticks，两路转写器传入同一个 `sessionOrigin` 即可直接换算相对秒数。
2. **对接 Agent-C (会话与合并)**：
   - 实测显示系统声音比麦克风平均慢约 70–80 ms（最大 150 ms），C-2 模块默认 1.5 秒的乱序容忍窗口非常宽裕；
   - 监听 `events` 流中的 `.deviceChanged` 与 `.permissionLost`，配合会话状态机做相应提示。
3. **对接 Agent-F (UI 层)**：
   - F-1 菜单栏电平表可直接消费 `levels: AsyncStream<AudioLevels>`，刷新频率已稳定在 14.7 Hz；
   - F-3 权限引导页可直接调用 `SystemCapturePermissionChecker.currentStatus()` 获取初始状态，并使用 `SystemCapturePermissionChecker.openSystemSettings(for:)` 响应用户点击跳转。


---

## 7. 按应用过滤实测与实现记录 (A-4)

> 追加日期：2026-11-26（Agent-A，任务 A-4）。

### 实现与 Bundle ID 预设查证

- **过滤实现**：
  - 使用 `SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)` 获取运行中应用；
  - 有目标应用在运行时，构造 `SCContentFilter(display: display, including: apps, exceptingWindows: [])`，系统声音仅来自所选应用，麦克风采集不受影响；
  - 无任何目标应用在运行时，不抛出 `deviceUnavailable`，保持采集流运行（`capturesAudio = false` 使 `remoteAudio` 保持静音，麦克风正常输出），并通过 `events` 发出 `.error(ScreenCaptureKitCapture.noTargetAppsRunningError(bundleIDs:))` 可识别状态；
  - 录制期间通过 `NSWorkspace` 监听应用启动/退出事件，匹配目标 Bundle ID 后经 500 ms 防抖复用 A-1 重建流程自动更新 `SCContentFilter` 并发出 `.deviceChanged`。
- **内置常见会议软件预设 (`AppFilterPreset.meetingPresets`)**：
  - 腾讯会议：`com.tencent.meeting`（本机 `/Applications/TencentMeeting.app/Contents/Info.plist` 实测确认）
  - 钉钉：`com.alibaba.DingTalkMac`（本机 `/Applications/DingTalk.app/Contents/Info.plist` 实测确认）
  - Google Chrome：`com.google.Chrome`（本机 `/Applications/Google Chrome.app/Contents/Info.plist` 实测确认）
  - Safari：`com.apple.Safari`（本机 `/Applications/Safari.app/Contents/Info.plist` 实测确认）
  - Zoom：`us.zoom.xos`（Zoom macOS 桌面端标准 Bundle ID，未在本机安装，待真机实测）
  - Microsoft Teams：`com.microsoft.teams2`、`com.microsoft.teams`（新版/经典版 Teams，未在本机安装，待真机实测）
  - 飞书 / Lark：`com.electron.lark`、`com.bytedance.macos.feishu`（官网版与 Mac App Store 版，未在本机安装，待真机实测）

### 真机多应用隔离手测状态

- **单元测试**：`AppFilterTests`（4 项新增测试，总计 43 项）全部通过，覆盖预设完整性、应用过滤参数与匹配、无目标应用不抛错且发可识别状态事件、目标应用启动/退出触发防抖重建（无关应用不触发）。
- **手测命令**：`swift run CaptureDemo 15 --apps com.google.Chrome`（同时支持 `--list-apps` 列出可共享应用）。
- **各会议软件真机音频隔离实测**：
  - Google Chrome（对比其他发声应用）：待在有屏幕录制权限的桌面终端实测后补充实测电平与切换行为。
  - 腾讯会议 / Zoom / Teams / 飞书 / 钉钉 / Safari：待真机会议场景实测后补充。

---

## 8. 自检模式抖动拆分与静音判定实测结论 (S-1 / S-1 修订)

> 追加日期：2026-11-28（Agent-A，任务 S-1 修订）。

### 1. 原始回调抖动 (`callbackJitter`) vs 输出时间戳连续性 (`outputJitter`)

- **成因与区分**：
  - `AudioFormatNormalizer`（`SampleBufferConversion.swift`）在将麦克风原生格式（如 48 kHz）重采样为 16 kHz 时，按「锚点 `anchorHostTime` + 已产出帧偏移 `producedFrames - anchorTargetFrames`」合成下游 `TimedBuffer.hostTime`；只要重采样器不发生 `reset()`，相邻输出 buffer 的 `hostTime 差 − 帧时长` 恒等于 **0.00 ms**。
  - 系统声音（`.audio`）原生即为 16 kHz 单声道 Float32（320 帧 = 20.00 ms），走直通分支原样透传 `CMSampleBuffer` PTS；由于系统音频合成时钟按精确帧步进打标，其 PTS 相邻差与 20 ms 帧时长偏差也极小（实测 `p50 = 0.00 ms`、`p95 = 0.00 ms`、`max = 0.04 ms`）。
  - 第 4 节记录的「mic 最大约 44–48 ms」是**到达墙钟延迟**（`mach_absolute_time() - hostTime`，受内核音频缓冲与线程调度影响），而非重采样后合成的相邻 `TimedBuffer.hostTime` 抖动。
- **双组统计设计**：
  - `timing.mic.callbackJitter` / `timing.remote.callbackJitter`：通过仅在 `--self-check` 时启用的只读诊断回调 `ScreenCaptureKitCapture.setRawSampleTimingHandler`，在后台处理 Task 中（转换与重采样前）记录原始 `CMSampleBuffer` 的 PTS、原始帧数与原始采样率，统计 `|PTS 差 − 原始帧时长|` 的 `p50 / p95 / max (ms)`。音频回调线程仍严格只做 `yield`，生产路径零开销。
  - `timing.mic.outputJitter` / `timing.remote.outputJitter`：保留对公开流 `TimedBuffer.hostTime` 的统计（`mic` 重采样输出 `p50 = 0.00 ms`、`p95 = 0.00 ms`、`max = 0.00 ms`；`remote` 输出 `p50 = 0.00 ms`、`p95 = 0.00 ms`、`max = 0.04 ms`），用于证明交给下游转写器（Agent-B）与音频归档（Agent-D）的时间轴天然连续无跳变。
  - 单元测试合成序列验证：当原始 48 kHz 回调存在 `[-25, +48] ms` 抖动时，`timing.mic.callbackJitter` 准确反映 `p50 = 12.00 ms, max = 48.00 ms`，而 `timing.mic.outputJitter` 保持 `p50 = 0.00 ms, max = 0.00 ms`。真机授权终端重跑 `--self-check` 的实测 `callbackJitter` 与 `outputJitter` 分位数直接写入 `capture-report.json`。

### 2. `--expect-mic` / `--expect-remote` 静音防失真判定

- 当指定 `--expect-mic` 或 `--expect-remote` 时，对应通道的 `levels.<channel>` 检查不再只看样本数，同时校验：
  - `nonZeroRatio >= 0.05`（默认阈值，可通过 `CaptureSelfCheckInput.minLevelNonZeroRatio` 配置）
  - `maxRMS >= 0.001`（默认阈值，可通过 `CaptureSelfCheckInput.minLevelMaxRMS` 配置）
- 任一指标低于阈值（或未收到任何电平样本）时，`levels.<channel>` 必判 `fail`，`threshold` 字段写入 `{"minMaxRMS": 0.001, "minNonZeroRatio": 0.05}`，`detail` 明确提示「该路全程静音」。
- 未指定 `--expect-*` 时保持只记录实际 `maxRMS` 与 `nonZeroRatio`，`threshold` 为 `null`，静音仍判 `pass`。
- 实测对比（负责人本机 10 s 自检）：
  - 全程未播放音频时指定 `--expect-remote`：`remote` 虽然收到 503 个静音 buffer，但 `maxRMS = 0`、`nonZeroRatio = 0`，现准确拦截并判 `fail`（提示「该路全程静音」）；
  - 采集启动 2 秒后通过 `afplay /tmp/s2.wav` 播放音频：`levels.remote` 实测 `maxRMS = 0.1800`、`nonZeroRatio = 0.395 (60/152)`，`levels.mic` 实测 `maxRMS = 0.0109`、`nonZeroRatio = 1.00 (152/152)`，双路均满足阈值判 `pass`。

### 3. S-1 二次修订更正说明：`callbackPTSJitter` 与 `callbackSchedulingDelay` 的区分

> 更正说明：S-1 首次修订中的 `callbackJitter` 当时统计的是 PTS 相邻差，未捕捉调度延迟本身；本次（S-1 二次修订）将其拆分为 `timing.*.callbackPTSJitter` 并补充 `timing.*.callbackSchedulingDelay` 字段。

- **为什么首次修订的 `callbackJitter` 在真机重跑中仍趋近于 0**：
  - S-1 首次修订虽然在重采样前取了原始 `CMSampleBuffer` 的 `SampleBufferConversion.hostTime(of:)`，但该值来自 `CMSampleBufferGetPresentationTimeStamp`（PTS），即音频驱动按硬件采样时钟连续推算的**理论采样时间戳**（48 kHz 下每 512 帧恒定递增 `10.667 ms`，16 kHz 下每 320 帧恒定递增 `20.000 ms`）。
  - 因此无论系统线程调度器唤醒 `SCStreamOutput` 回调队列的延迟有多大，PTS 相邻差 `|PTS[i] - PTS[i-1] - frameDuration|` 恒趋近于 `0`（真机实测 `mic` 为 `p50 = 0.00 ms, max = 0.00 ms`，`remote` 为 `p50 = 0.00 ms, max = 0.04 ms`），它反映的是**音频驱动打 PTS 时间戳的均匀性**，而非回调被系统调度器实际唤醒的时刻抖动。
  - 本文第 4 节所记录的「`mic` 平均 `12.7 ms`、最大 `44–48 ms`；`remote` 平均 `79–82 ms`、最大 `116–149 ms`」，当时在 `CaptureDemo` 中测量的是 `mach_absolute_time() - hostTime`（即**回调到达墙钟时刻相对 PTS 的调度/管线延迟**）。
- **S-1 二次修订的实现与两次结论的区别**：
  1. **回调线程入口采集 `callbackWallClock`**：在 `SCStreamOutput.stream(_:didOutputSampleBuffer:of:)` 回调函数体内（回调队列，早于 `feedRawSample` 转发到 `AsyncStream` 之前），立即调用 `mach_absolute_time()` 记录回调被唤醒的墙钟时刻 `callbackWallClock`，与该 sample 的原始 PTS 一并通过只读诊断回调上报（诊断回调为 `nil` 的生产路径仅多一次 `mach_absolute_time()` 调用，不改变 `feedRawSample` 转发路径与生产性能）。
  2. **报告同时输出两套原始回调指标（共 6 项 `timing.*` 抖动/延迟指标）**：
     - `timing.mic.callbackPTSJitter` / `timing.remote.callbackPTSJitter`：统计 `|相邻 PTS 差 − 原始帧时长|`（`p50Ms / p95Ms / maxMs`），验证驱动硬件采样时钟 PTS 无跳变、无丢帧（`mic` 恒为 `0.00 ms`，`remote` `max ≈ 0.04 ms`）。
     - `timing.mic.callbackSchedulingDelay` / `timing.remote.callbackSchedulingDelay`：基于 `delay = callbackWallClock − PTS`，同时给出：
       - **相邻差绝对值分布**（`|Δ(callbackWallClock − PTS)|`，字段 `p50Ms / p95Ms / maxMs` 及 `adjacentDiffMs`）：刻画相邻两次回调被系统调度唤醒的延迟抖动幅度；
       - **该值本身（非差值）分布**（`callbackWallClock − PTS`，字段 `delayP50Ms / delayP95Ms / delayMaxMs / delayMinMs` 及 `delayMs`）：直接刻画「回调晚于首帧 PTS 多久」（包含单包帧时长缓冲 + CoreAudio/ScreenCaptureKit IPC 与队列调度延迟），对应第 4 节「`mic` 最大约 `44–48 ms`、`remote` 最大约 `116–149 ms`」的量级来源。
     - `timing.mic.outputJitter` / `timing.remote.outputJitter`：统计重采样与格式统一后公开流 `TimedBuffer.hostTime` 的 `|相邻 hostTime 差 − 帧时长|`，验证交付给下游 ASR 与存储的时间轴连续稳定。
  3. **单元测试验证**：`SelfCheckTests.testCallbackPTSJitterZeroWhileCallbackSchedulingDelayDetects48MsWallClockJitter` 合成「PTS 严格按 512 帧 / 48 kHz 均匀步进、但 `callbackWallClock` 带 `48 ms` 调度抖动」的样本序列，验证 `timing.mic.callbackPTSJitter` 的 `p50 / p95 / max` 均为 `0.00 ms`，而 `timing.mic.callbackSchedulingDelay` 的 `maxMs` 与 `delayMaxMs` 均准确测出 `48.00 ms`。

### 4. VPIO（VoiceProcessingIO）防回声与 Ducking 实验结论（R-A7 / KI-13）

- **架构与时间轴**：`MicSource.vpio` 下 `SCStreamConfiguration.captureMicrophone = false`，由 `VPIOMicCapture` 通过 `AVAudioEngine` + `setVoiceProcessingEnabled(true)` 采集麦克风，并以静音 `AVAudioSourceNode` → `mainMixerNode(outputVolume = 0)` → `outputNode` 驱动 VPIO 输出端渲染；多声道输入通过 `AVAudioConverter.channelMap = [0]` 取第 0 声道重采样为 16 kHz 单声道 Float32，使用 `AVAudioTime.hostTime`（与 `SCStream` 同属 mach absolute time 时基）。若 VPIO 启动失败则自动回退到 `.scstream` 并发出 `CaptureEvent.error(.deviceUnavailable("VPIO mic capture failed, falling back to scstream: …"))`。
- **Ducking 实测结论（KI-13）**：
  - macOS 上 `AVAudioVoiceProcessingOtherAudioDuckingConfiguration.Level` / `AUVoiceIOOtherAudioDuckingLevel` 仅提供 `Default / Min / Mid / Max` 四档，无关闭（off）选项。
  - 尝试通过底层 AudioUnit 调用已废弃的 `kAUVoiceIOProperty_DuckNonVoiceAudio`（property ID `2102`）设为 `0` 时，macOS 返回 `-10879`（`kAudioUnitErr_InvalidProperty`）。
  - 即使配置 `enableAdvancedDucking = false` 与 `duckingLevel = .min`（默认值），启用 VPIO 仍会将其他应用播放音量压低约 **8–10 dB**，无法关闭；因此 App 默认仍使用 `.scstream`，仅在用户显式开启扬声器防回声时启用 VPIO。
