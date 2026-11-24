# Scribe 架构说明

> 维护者：Agent-0。接口契约以 `Packages/ScribeCore` 源码为准，AGENTS.md 第 3 节需与之同步。

## 1. 模块依赖图

```
                 ┌──────────────┐
                 │  ScribeCore  │  模型 + 协议（无第三方依赖）
                 └──────▲───────┘
     ┌─────────┬────────┼─────────┬───────────┐
     │         │        │         │           │
ScribeCapture ScribeASR ScribeSession ScribeStorage ScribeAI
 (SCKit/AVF)  (WhisperKit,         (GRDB)
              Speech)
     ▲         ▲        ▲         ▲           ▲
     └─────────┴────────┴─────────┴───────────┘
                         App（Agent-F，组装具体实现并注入）
```

规则：

- 除 ScribeCore 外，各包**只**依赖 ScribeCore（以及白名单中的第三方库），彼此之间不互相依赖。
- ScribeSession 只依赖 `Transcriber` / `AudioCaptureService` 协议，具体引擎由 App 层注入；测试使用 `MockTranscriber` / `MockCaptureService`。
- ScribeCore 不得 import ScreenCaptureKit、Speech、WhisperKit、GRDB，也不得出现 macOS 26 专属 API。
- Mock 位于 `ScribeCore` 包内的独立 product `ScribeCoreTesting`，**只能**被 testTarget 依赖；App 与各包的生产 target 不得依赖它。
- 根 `Package.swift` 只用来聚合依赖，`ScribeWorkspaceTests` 负责验证整张依赖图能一起链接；各包的单元测试在包目录内运行。

## 2. 线程模型

```
[音频回调线程 / SCStream 队列]           ← 实时线程，禁止阻塞、禁止重计算
      │  continuation.yield(TimedBuffer)
      ▼
AsyncStream<TimedBuffer>（remote / mic 各一路，单消费者）
      │  ScribeSession 中每路一个 Task：for await → transcriber.feed(_:)
      ▼
Transcriber 内部队列 / AsyncStream
      │  引擎内部 Task：重采样、VAD、推理
      ▼
AsyncThrowingStream<Segment, Error>（每路一个）
      │  ScribeSession：按时间戳合并（C-2）、串音去重（C-3）
      ▼
UI（@MainActor）与 ScribeStorage（final 片段落盘）
```

约定：

1. **时间基准**：`TimedBuffer.hostTime` 使用 mach ticks。会话开始时，Session 取一个 `sessionOrigin`（mach ticks）传给每个 `Transcriber.start(sessionOrigin:)`，由转写器换算出 `Segment.start/end`（秒）。两路共用同一个起点，因此可以直接合并。
2. **feed 非阻塞**：`feed(_:)` 可在任意线程调用，只做入队。
3. **电平**：采集端在独立 Task 中计算两路 RMS，经 `levels` 流按 10–20 Hz 输出，不在音频回调线程计算。
4. **所有权**：buffer 发出后，发送方不得再修改或复用。
4. **单消费者**：每个 AsyncStream 只允许一个消费者。
5. **错误**：转写器运行期出错时以 `ScribeError` 结束 `segments` 流；采集错误通过 `events` 发出。
6. **结束**：`finish()` 会 flush 剩余音频并结束流；`stop()` 结束采集的三个流。实例都不能重复使用。

## 3. 接口变更流程

1. 提出方（任意 Agent）提交变更请求：动机、建议签名、受影响的模块，不得直接修改 ScribeCore。
2. Agent-0 评估：是否破坏现有实现、能否用新增 API 而不是修改已有 API。
3. 获批后由 Agent-0 修改 ScribeCore，同步更新 AGENTS.md 第 3 节与本文件，并更新 Mock 与测试。
4. 通知所有 Agent，在变更说明中列出需要迁移的调用点；`swift build && swift test` 在全部包中通过后合并。

## 4. 变更记录

| 版本 | 内容 |
|---|---|
| 0-1 | 落地第 3 节接口，并按评审意见调整：`Transcriber.segments` 改为 `AsyncThrowingStream`；`start(sessionOrigin:)`；`feed(_ input: TimedBuffer)`；`CaptureEvent.permissionLost(PermissionStatus)`、`error(ScribeError)`；`TimedBuffer` 增加 public init；新增 PermissionState/PermissionKind/PermissionStatus、SessionState、ASREngineKind、ASRConfig（含 speaker）、ScribeError；ScribeSession 只依赖 ScribeCore。 |
| 0-1.1 | Mock 拆分为独立 product `ScribeCoreTesting`（`MockCaptureService`、`MockTranscriber`、`TimedBuffer.silence`），各包 testTarget 预置依赖。 |
| 0-1.2 | 新增 `AudioLevels` 与 `AudioCaptureService.levels`（两路 RMS 电平流，供 F-1）；新增 `SessionRecord`（对应 sessions 表，供 D-1/F-4）；`MockCaptureService` 支持 `.levels` 脚本步骤。**破坏性变更**：实现 `AudioCaptureService` 的类型须新增 `levels`。 |
| 0-1.3 | CI 新增 `ScribeCoreTesting` 依赖检查（`.github/scripts/check_testing_deps.py`）：只允许 `.testTarget` 依赖；源码中只允许 `Tests/` 目录或 `#if DEBUG` 包裹的 Preview 文件（`Preview Content/` 或 `*Previews.swift`）import。 |
| 0-2 验收 | `ScreenCaptureKitCapture` 通过(35 测试),收录 `Docs/capture-notes.md`;缓冲策略修订完成(39 测试):`remoteAudio` 1500 / `micAudio` 3000 / `events` 64,`.bufferingNewest`,可配置;设备重建后重置重采样器。**0-2 关闭。** |
| 0-3 验收 | WhisperEngine + AppleSpeechTranscriber 通过(23 测试,2 个 live 测试按设计跳过);修订完成:特殊 token 过滤、start 失败结束流、运行期错误关闭输入、内部流有界、WhisperKit 日志降级、转换器复用、locale 精确匹配。待 Apple 引擎修订后实测确认。**0-3 关闭。** |
| C-1 验收 | `SessionManager`(actor)通过(12 测试),覆盖完整生命周期、非法转换、尾句不丢、异常路径 1/3/4/5、设备事件转发。约定:一个 SessionManager 只服务一次会话(done 后对外流全部结束),App 每次录制新建实例。**C-1 关闭。** 后续小改进:见 agent-prompts.md「C-1 后续」。 |
| C-2 验收 | `SegmentMerger`(actor)+ `MergedSegmentMutation`(upsert/remove)+ `MergedSegmentFilter` 扩展点,接入 `SessionManager.mergedSegments`(25 测试)。合并结果类型留在 ScribeSession:App 依赖全部包可直接消费;Storage(D-2)只接收 `Segment`(isFinal == true),由 App 层转换,不依赖 ScribeSession。**C-2 关闭。** 后续:见 agent-prompts.md「C-2 后续」。 |
| D-1 验收 | ScribeStorage:GRDB 7.12(WAL、迁移 v1、FTS 触发器同步、仅存 final、ValueObservation),27 测试。**D-1 关闭。** D-2 时处理:协议不暴露 GRDB 类型、观察流 `.bufferingNewest(1)`、写入放后台、`StorageError: Sendable`。 |
| E-1 验收 | ScribeAI:OpenAICompatibleClient(complete / stream、字节级 SSE、重试与 Retry-After、取消、HTTPS 校验、默认关闭、apiKey 不泄露)+ MockLLMClient,24 测试。**E-1 关闭。** |
| F-1 验收 | App:XcodeGen 生成的菜单栏工程(LSUIElement、Hardened Runtime、无沙盒),AppModel 每次录制新建 SessionManager;Release build 成功,5 测试通过。CI 新增 xcodebuild 步骤。**F-1 关闭(真机手测待补)。** 已知:「录制中」Preview 因 App target 未链接 ScribeCoreTesting 不显示,F-2 处理;依赖检查脚本不扫描 project.pbxproj。 |
