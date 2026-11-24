# ScribeCapture(Agent-A)

用 ScreenCaptureKit 同时采集系统声音和麦克风。这一路的实现是 `ScreenCaptureKitCapture: AudioCaptureService`。

## 结构

| 文件 | 内容 |
|---|---|
| `ScreenCaptureKitCapture.swift` | 一个 `SCStream`,同时输出 `.audio`(→ `remoteAudio`)和 `.microphone`(→ `micAudio`)。另有 events、levels、权限预检、A-1 热插拔流重建、A-2 pause/resume、A-3 运行中权限监控 |
| `CapturePermissions.swift` | `CapturePermissionChecking` 协议与 `SystemCapturePermissionChecker`：屏幕录制与麦克风权限检测、请求与打开系统设置跳转（任务 A-3） |
| `AudioDeviceMonitor.swift` | `AudioDeviceMonitoring` 协议与 `CoreAudioDeviceMonitor`：监听硬件默认输入、输出及设备列表变化（任务 A-1） |
| `Debouncer.swift` | 异步任务防抖器，默认 500 ms 防抖静默期 |
| `SampleBufferConversion.swift` | CMSampleBuffer → AVAudioPCMBuffer;PTS → mach ticks;`AudioFormatNormalizer` 统一成 16 kHz 单声道 Float32 并修正 hostTime，含 `reset()`；`HostClock` |
| `LevelMeter.swift` | RMS 计算(`LevelMath`),以及两路窗口累加器 `LevelMeter` |
| `Sources/CaptureDemo` | 0-2 / A-1 / A-2 / A-3 验收用的命令行 demo |

## 权限管理与检测机制 (A-3)

- **屏幕录制权限**：
  - 使用 `CGPreflightScreenCaptureAccess()` 预检。
  - 由于预检接口无法区分「未被询问（notDetermined）」与「已被拒绝（denied）」，按规范统一返回 `.notDetermined`，未授权时不崩溃，交由引导页（F-3）统一处理。
  - 提供 `requestScreenCaptureAccess()` 调用 `CGRequestScreenCaptureAccess()` 触发系统授权弹窗。
- **麦克风权限**：
  - 使用 `AVCaptureDevice.authorizationStatus(for: .audio)`。
  - 映射四个标准状态：`.granted`、`.denied`、`.restricted`、`.notDetermined`。
  - 异步请求：`requestMicrophoneAccess() async -> Bool`。
- **运行中权限丢失检测**：
  - 后台轻量轮询监控任务（默认 2 秒周期）+ SCStream 错误委托回调双保险。
  - 一旦用户在录制进行中进入系统偏好设置关闭权限，立即发出 `CaptureEvent.permissionLost(PermissionStatus)` 并自动安全停止采集，供 F-3 重新弹出引导。
- **一键跳转系统设置**：
  - `SystemCapturePermissionChecker.openSystemSettings(for: .screenRecording)` 打开屏幕录制设置。
  - `SystemCapturePermissionChecker.openSystemSettings(for: .microphone)` 打开麦克风设置。

## 数据流与生命周期

```
SCStream 回调队列(audio / mic 各一个串行队列)
   └─ 只做 RawSample(CMSampleBuffer) 包装 + yield   ← 不拷贝、不重采样、不算 RMS
内部原始流(bufferingNewest 1024)
   └─ 每路一个处理 Task:
        ├─ paused == true 时直接丢弃 sample，不输出 buffer
        ├─ 从 pause 恢复时自动 reset() 转换器，清空旧状态与滞留样本
        └─ 正常运行态：拷贝 PCM → 统一格式/重采样 → LevelMeter.add → yield TimedBuffer
电平 Task(约 15 Hz):
   └─ paused == true 时跳过 yield；正常态：LevelMeter.drain() → AudioLevels
权限监控 Task(2 秒周期):
   └─ 运行中检测到权限丢失 → yield(.permissionLost(status)) → stop()
设备监控 Task(后台监听 CoreAudio 属性变化):
   └─ 收到变化 → Debouncer (500 ms) → 停止旧 SCStream → 重新获取设备与配置 → 启动新 SCStream → yield(.deviceChanged)
```

## 关键 API 事实(已对照 MacOSX26.2 SDK 头文件)

- `SCStreamOutputType.microphone`、`SCStreamConfiguration.captureMicrophone`、`microphoneCaptureDeviceID` 都是 **macOS 15.0+**,和项目最低版本一致,不需要 `#available`。
- 头文件注释写明:`.audio` 的格式由 `sampleRate` / `channelCount` 决定;**`.microphone` 用麦克风设备的原生格式**,不受这两个配置影响。所以麦克风这一路一定要在处理 Task 里重采样、混成单声道。
- `.audio` 和 `.microphone` 的 PTS 都在主机时钟上。`CMClockConvertHostTimeToSystemUnits(pts)` 得到的就是 mach ticks,和 `mach_absolute_time()` 同一时基。
- 重采样器(`AVAudioConverter`)会滞留约 24 ms 音频(48k→16k)。处理方式:`primeMethod = .normal`,输出 hostTime 按输出帧位置反推。用合成脉冲实测:48k→16k 位置误差 0 帧,hostTime 误差 < 0.5 ms(见 `testResampledImpulseKeepsHostTimeAlignment`)。
- 屏幕录制系统设置 URL: `x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture`
- 麦克风系统设置 URL: `x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone`

## 运行 demo

```bash
cd Packages/ScribeCapture
swift run CaptureDemo 10               # 基础双路采集 10 秒
swift run CaptureDemo 30               # 30 秒手测拔插耳机（A-1 热插拔）
swift run CaptureDemo 10 --pause       # 10 秒手测暂停 3 秒再恢复（A-2 验证）
```

## 实测记录(待合入 Docs/capture-notes.md)

环境:macOS 26,Xcode 26.2,Apple Silicon,系统默认麦克风;2026-11-23,`swift run CaptureDemo`。

| 项目 | 结果 |
|---|---|
| 未授权时 start | ✅ 抛出 `permissionDenied(screenRecording)`,没有崩溃 |
| 权限检测与请求 (A-3) | ✅ 单元测试全覆盖：预检未授权返回 `.notDetermined`，不崩溃；支持请求弹窗；支持一键打开系统设置；运行中权限丢失发出 `.permissionLost` |
| 两路 buffer 计数 / 时长 | ✅ 第一次:remote 503 个 / 10.06 s,mic 938 个 / 9.99 s(墙钟 10.43 s);第二次:remote 502 个 / 10.04 s,mic 941 个 / 10.03 s(墙钟 10.33 s) |
| `.audio` 原生格式 | ✅ 16000 Hz,1 ch,Float32,non-interleaved。SCK 按配置直出,不经过转换器;每个 buffer 320 帧(20 ms) |
| `.microphone` 原生格式 | ✅ 48000 Hz,1 ch,Float32,interleaved(设备原生格式,不受 sampleRate 影响),重采样后平均约 170 帧/buffer(原生约 512 帧 ≈ 10.7 ms) |
| 回调延迟(到达处理 Task 时 now − hostTime) | remote 平均 79–82 ms,最大 116–149 ms;mic 平均 12.7 ms,最大 44–48 ms。系统声音一路明显更慢,C-2 的乱序容忍窗口(默认 1.5 s)足够覆盖 |
| 两路首个 hostTime 差 | 两次分别为 remote 比 mic 早 147 ms、94 ms。这是麦克风启动更慢导致的,**不是**时钟偏差;两路共用主机时钟 |
| levels 频率 | ✅ 改为按截止时间调度后实测 14.7 Hz(改之前用相对 sleep 只有 13.5 Hz) |
| remote 电平非零 | ✅ 播放 Chrome 视频时,remote 每秒峰值 0.06–0.18,同时 mic 为 0.005–0.02(本底);说话时 mic 峰值可到 0.2–0.43 |
| 重采样 hostTime 对齐 | ✅ 合成数据:误差 0 帧 / < 0.5 ms |
| 设备热插拔监听与防抖 (A-1) | ✅ 单元测试全覆盖：监听 `DefaultInput` / `DefaultOutput` / `Devices`；500 ms 窗口内多次变更合并为 1 次重建；自动发 `deviceChanged` |
| pause / resume (A-2) | ✅ 单元测试全覆盖：暂停期间无 buffer、无 level；流保持打开不释放权限；恢复后平滑继续；暂停期间权限/设备丢失抛错 |
| Chrome 视频 → remote | ✅ 有声音(手测场景 1 的采集部分;转写部分待 B/C 集成) |
| 各会议软件 | 未测 |
| DRM 内容是否静音 | 未测 |
| 重签名后授权是否失效 | 未测 |

## 构建说明

在受限沙盒(例如 Agent 执行环境)里,SwiftPM 自身的 `sandbox-exec` 无法嵌套,默认的模块缓存目录也不可写。需要这样运行:

```bash
TMPDIR=/tmp/x CLANG_MODULE_CACHE_PATH=/tmp/mc swift build --disable-sandbox
```

普通开发机直接用 `swift build && swift test` 即可。
