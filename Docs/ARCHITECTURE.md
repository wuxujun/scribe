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
| B-1 验收 | `ASRFactory.make / makeWithDecision`(返回 `ASRFactoryDecision`:请求引擎、实际引擎、是否回退、原因);macOS 15 默认 Whisper,macOS 26 暂定 AppleSpeech(待 0-4);Apple 不可用 / locale 不支持 / cloud → 回退 Whisper,可禁用回退。15 测试。**B-1 关闭。** |
| B-2 验收 | WhisperEngine 滑动窗口 5 s / 重叠 1 s、能量 VAD(30 ms 帧、RMS < 0.02 持续 0.6 s 提前切窗,整窗静音不送模型)、`TextOverlapDeduplicator` 跨窗去重、积压 > 15 s 丢最旧。参数可配置,均待实测。ScribeASR 共 53 测试(2 live 跳过)。**B-2 关闭。** 待确认:去重中的简繁归一化不得改写输出文本(B-4 负责)。 |
| C-3 验收 | C-2 后续完成(`silenceTimeout`、os.Logger);`CrosstalkFilter`(偏移 0.3 s、相似度 0.8、最短 4 字、最多持有 2 s,丢弃时 `.remove` 草稿,可关闭,`droppedCount`)接入 SessionManager。ScribeSession 共 39 测试。**C-3 关闭。** |
| D-2 验收 | D-1 遗留已处理(协议去 GRDB 类型、async 接口、观察流 bufferingNewest(1)、StorageError: Sendable);`SessionRecorder`(actor:begin / record / flush / end,20 条或 2 s 一批,积压上限 500,失败重试,metrics),含强杀模拟测试。ScribeStorage 共 37 测试。**D-2 关闭。** 待补:kill -9 手测步骤文档。 |
| B-3 验收 | WhisperEngine 中间推理输出 volatile(`SegmentIdTracker` 保证 id 稳定,`enableInterimResults` 可关闭)。ScribeASR 共 83 测试(2 live 跳过)。**B-3 关闭。** 已用 9.4 s 音频实测:volatile → final 同 id 正常。 |
| B-4 验收 | `ChineseScriptNormalizer`(OpenCCSwift 0.1.3,MIT,纯 Swift 内置词典,hk → tw → cn,词组最长匹配,可关闭),两引擎 volatile / final 均转换。**B-4 关闭。** 注意:opencc-swift 为 0.1.x,升级需评审。 |
| 0-4 进度 | `ASRBenchmark` 框架、CER / 归一化 / manifest 解析(11 测试)完成;素材未提供,全部结果「未实测」。报告第 5 节的数值与建议为推测,**不作为 B-1 默认引擎与参数校准依据**。0-4 保持打开,待素材到位后实测。 |
| D-3 验收 | 迁移 `v2_cjk_fts`(新增 `cjk_text` 列、按字切分 + unicode61 + 短语查询、回填已有数据、重建触发器);`SearchService` + 高亮 + 查询转义,含 v1→v2 迁移测试。**D-3 关闭。** |
| D-4 验收 | TXT / Markdown / SRT / VTT / JSON 导出,字幕拆行(20 字 / 7 s)与时间格式反向校验,快照测试。ScribeStorage 共 72 测试。**D-4 关闭。** |
| E-2 验收 | TranscriptFormatter / Chunker / RobustJSONParser / MeetingPostProcessor(摘要 map-reduce、待办带来源时间戳、逐片段翻译 id 对应)、版本化 Prompts、进度与取消。**E-2 关闭。** |
| F-3 验收 | 权限引导窗口与 ViewModel(三种状态、自动刷新、缺权限自动弹出)。**F-3 关闭(真机手测待补)。** |
| F-2 验收 | NSPanel 字幕窗(非激活、跨 Space、全屏辅助、点击穿透、透明度、位置持久化);接入 ASRFactory 与 SessionRecorder(Application Support/Scribe/scribe.sqlite);Preview 改用 PreviewStubs。App 共 27 测试。**F-2 关闭(真机手测待补)。** |
| E-3 验收 | `TranscriptCleaner`(本地规则 `LocalDisfluencyCleaner` 与 LLM 两种模式,默认关闭)、`CleaningSafetyGuard`(编辑距离 > 30%、数字 / 英文变化、长度异常 → 回退原文)、`CleanedSegment` 同时保留原文与清理结果,不修改 `Segment`;22 组对照样例。ScribeAI 共 82 测试。**E-3 关闭。** 后续:本地规则的疑问句判定过宽(见 agent-prompts.md「E-3 后续」)。 |
| B-2 缺陷 | 实测发现跨窗重复:「然后我们主相去」(7.44–9.04 s)之后又出「我们主相确认」(9.04–9.40 s)。原因:窗口末尾被截断的词在两个窗口里识别结果不同,精确前后缀匹配失效。修复见 agent-prompts.md「B-2 后续」。 |
| KI-6 修复 | Agent-0 经授权代修 ScribeStorage / App:`SessionRecorder` 同一实例可服务多个会话(生命周期写入文档注释);AppModel 落盘失败可见。 |
| F-0 / F-4 / F-5 / F-6 验收 | 固定签名(Signing.xcconfig + 本地 Signing.local.xcconfig)、重启提示;设置页(SettingsStore + Keychain);历史 / 搜索 / 详情 / 导出 / 摘要入口;Carbon 全局快捷键。**关闭。** |
| KI-5 / KI-6 修复 | AppleSpeechTranscriber:AnalyzerTimeline + TaskGroup 协调 + 自动重建;SessionRecorder 可复用,AppModel 在会话 done 且合并流消费完后再 end。Release 手测:同一次启动 3 次录制片段 12 / 11 / 6,无 backpressure、无 track stopped。 |
| KI-8 修复 | `RuntimeEnvironment.isRunningUnitTests`:测试宿主中使用内存数据库、Mock 热键后端、内存 Keychain、隔离 UserDefaults,App 入口不自动弹引导 / 注册热键。App 共 75 测试。 |
| 第五批验收(代码审查) | KI-1:WhisperEngine 窗口尾部不定稿(非结束窗口只定稿 end ≤ 窗口结束 − overlap,finish 整窗定稿),含实测序列复现测试;KI-2:句末疑问判定改为只看句末语气词 / 疑问短语或句首「请问」;D-5:Repository 新增 fetchUnfinishedSessions / recover / discard / cleanupEmptyUnfinishedSessions,迁移 v3_sessions_ended_at_index,App 启动提示与历史窗口操作;A-4:SCContentFilter(including:) 按应用过滤、ShareableApplications 列表与会议软件预设、NSWorkspace 启动 / 退出监听 + 防抖重建、无目标应用时 remote 静音并发出 .error(.deviceUnavailable("no target apps running…"))。本机测试全部通过(ASR 106 / AI 86 / Storage 82 / Capture 43 / App 80)。**KI-1、KI-2 关闭;D-5、A-4 代码验收通过,真机手测待补。** |
| 0-1.4 | `CaptureEvent` 新增 `noTargetAppsRunning(bundleIDs:)`(A-4)。ScreenCaptureKitCapture 改为发出该事件(旧的 `noTargetAppsRunningError` 标记 deprecated);SessionManager 只转发、不进入错误流、不改变状态。**破坏性变更**:对 CaptureEvent 做 exhaustive switch 的代码需补该 case(目前仅 SessionManager,已更新)。 |
| A-4 接入验收(代码审查) | App:设置页「采集范围」(全部系统声音 / 指定应用,会议预设 + 运行中应用列表,RunningApplicationProvider 可替身);AppModel 处理 `.noTargetAppsRunning` 显示等待提示,`.deviceChanged` 后清除,菜单栏与字幕窗同步。App 共 82 测试。待测试与手测确认。 |
| G-1~G-4 验收(代码审查) | Scripts/build.sh(archive + developer-id export + Hardened Runtime / entitlements / codesign 校验,未配置证书时明确失败)、notarize.sh(notarytool + stapler + spctl,日志写 Release/logs/)、make-dmg.sh(hdiutil + 签名公证)、appcast.sh(generate_appcast);均支持 --dry-run 与 set -euo pipefail。Release/CHECKLIST.md、SPARKLE.md(Sparkle 2.10.1)、appcast.xml.template。release.env 已加入 .gitignore。真实发布需付费 Developer Program,未实测。Sparkle 集成到 App 待 Agent-F。 |
| G-5 + appcast 修复验收(代码审查) | Scripts/appcast.sh:正式运行必须显式配置 SPARKLE_BIN_DIR / --sparkle-bin,否则报错退出(负责人本机实测 exit=1);--dry-run 只在 build/SourcePackages/artifacts、.build/artifacts、DerivedData/Scribe-* 中查找(实测命中 Scribe 自身 build/,未命中 Maccy);运行前核对 generate_appcast 所属 Sparkle 版本与 Package.resolved(2.10.1)一致,构造 2.9.0 时拦截。release.env.example 注释更新。G-5:README.md、Release/PRIVACY.md、PERMISSIONS.md、FAQ.md,抽查设置项名称与 App 界面一致。变更范围限于 Scripts/、Release/、README.md。shellcheck 本机未安装,未检查(bash -n 通过)。**G-5 关闭。** 后续:D-6c 上线时同步更新 PRIVACY.md「不保存录音」与 FAQ;PERMISSIONS.md「撤销后 2 秒内停止」待 M1 T-21 实测;FAQ 第 4 节 KI-7 表述(实为一次超时永久关闭中间推理)随 0-4 修复 KI-7 时更正。 |
| Sparkle 接入验收(代码审查) | App:project.yml 新增 Sparkle(from 2.10.1,仅 Scribe target);Info.plist SUFeedURL / SUPublicEDKey 为空占位、SUEnableAutomaticChecks = true;entitlements 不变(仍只有 audio-input);UpdaterController 经 SparkleUpdaterControlling 协议隔离,配置为空或无效时不启动、菜单「检查更新…(未配置更新源)」禁用,测试宿主不创建 updater,「自动检查更新」存 SettingsStore 并与 Sparkle 同步;设置新增「通用」Tab。SessionRecording 适配 ScribeStorage 新签名 end(endedAt:audioPath:)(audioPath 暂传 nil,D-6c 接入)。codesign -dv:Sparkle.framework 为 Apple Development 签名、flags=runtime;build.sh 的 --deep --strict 校验覆盖内嵌 Updater.app / XPC / Autoupdate,无需变更。Debug / Release BUILD SUCCEEDED,App 测试 87 项通过(2026-11-27 负责人本机确认:Executed 87 tests, 0 failures)。**Sparkle 接入关闭(端到端更新待 G-2,未实测)。** 后续小改:updater 启动失败时文案应为「更新组件启动失败」而非「未配置更新源」。 |
| D-6b 审查(不通过,待修订) | AudioArchiveWriter / AudioArchiveTimeline(只改 ScribeStorage,包内独立时间轴,不依赖 ScribeASR):入队只读拷贝 + `.bufferingNewest(1500)` 丢最旧计数、写入与 audioPath 更新错误不外抛、删除 / discard / 空会话清理联动删除音频目录、XCTest 下用临时目录、AAC 32 kbps(双轨约 28.8 MB/小时),Agent 自报 ScribeStorage 88 测试通过。**不通过原因**:每个 buffer 都按 hostTime 判定,gap / jitter 阈值 20 ms 小于 mic 回调抖动(约 48 ms,capture-notes),正常音频会被反复裁剪真实样本并插入静音(断字 / 咔哒声)。修订:首包定位后按样本数连续拼接,仅晚出 > 0.2 s 重新定位,偏早不裁剪(漂移 > 0.5 s 兜底),见 agent-prompts.md「D-6b 修订」。流程:D-6b 先于 D-6a 验收开工,接口未变,不返工。 |
| D-6b 修订验收(代码审查) | AudioArchiveTimeline 改为 KI-5 策略:首包按 hostTime 定位(早于 origin 裁剪、晚于 origin 补静音);之后按 writtenFrames 连续拼接;仅晚出 > reanchorThreshold(0.2 s)重新定位补静音;偏早不裁剪,仅超过 driftLimit(0.5 s)兜底裁剪并限频日志;新增 reanchorCount / 最大正负偏差 / driftTrimCount 指标。新增 ±50 ms 抖动 10 分钟零补零丢、上游丢弃 0.5 s 补静音测试。ScribeStorage 90 测试通过,workspace 链接测试通过。只改 ScribeStorage。**D-6b 关闭。** 已知:单次 < 0.2 s 的上游丢弃不补静音,其后音频整体提前至多 0.2 s(累计超阈值时重新定位),对点击跳转可接受;Configuration 中 gapThreshold / jitterTolerance 兼容别名(语义已变)建议在 D-6c 前删除,非阻塞。 |
| D-6a 验收(代码审查) | ScribeSession:`SessionManager.AudioTap = @Sendable (TimedBuffer, Speaker) -> Void`,三个 init 可选注入(默认 nil);两路转发 Task 在 feed 之后同步调用,文档注释写明调用线程(协作线程池、两路可并发)、只读所有权、非阻塞、停止时最后一次调用早于采集流结束。新增 3 测试(同 buffer 同序同 speaker 且暂停期间不收到 / nil 行为不变 / 慢旁路不影响转写与 stop)。ScribeSession 43 测试通过(40 + 3)。只改 ScribeSession。**D-6a 关闭。** 注意:旁路同步调用,实现若阻塞会拖慢该路转发,契约要求消费方只入队(AudioArchiveWriter 已满足);SessionManager 不等待旁路后续落盘,由消费方在 stop 后 finish。 |
| B-5 验收(代码审查) | ScribeASR:`WhisperHotwordPromptBuilder`(去重、按 weight 稳定降序、tokenizer 编码为 DecodingOptions.promptTokens、过滤特殊 token、按 maxPromptTokens 默认 64 截断,WhisperKit 上限 111)、复读提示检测丢弃(阈值 0.75,计数);空热词时 promptTokens == nil 行为不变。AppleSpeech:SDK 核查(SpeechTranscriber 初始化器无词汇入口,TranscriptionOption 仅 etiquetteReplacements;AnalysisContext.contextualStrings 文档仅声明用于 DictationTranscriber)→ 不支持,`supportsHotwords = false`,日志与 ASRFactoryDecision.hotwordsEffectNote 注明。近音替换兜底:评估为风险过高不做(中文无分词边界、同音碰撞密集,CleaningSafetyGuard 拦不住单处同音误替),认可。ASRBenchmark 增加热词开关,无素材时 untested,不编造数据。ScribeASR 113 测试通过(106 + 7),workspace 链接测试通过。只改 ScribeASR。**B-5 关闭。** 待实测:SpeechTranscriber + AnalysisContext.contextualStrings 是否实际生效(KI-9,0-4 时对照)。 |
| D-6c 审查(不通过,待修订) | App:设置 → 存储「保存录音」(默认关闭,28.8 MB/小时估算、目录与 Finder 按钮、录制中修改下次生效);开启时每次录制创建 AudioArchiveWriter 并由 AppModel 强持有,audioTap 注入 SessionManager;收尾在持久化串行队列中按 writer.finish(updating:in:) → recorder.end(endedAt:audioPath:) 执行(排在 .done 且合并流消费完之后);关闭时不创建 writer;历史详情双 AVAudioPlayer 回放(混合 / 仅我 / 仅对方)、时间戳跳转、播放高亮,无音频不显示控件;删除联动删除音频目录;PRIVACY / FAQ 按开关更新。App 93 测试通过(Agent 自报)。只改 App/ 与 Release/(已授权)。**不通过原因**:writer 的 sessionOrigin 在 manager.start 返回后才设置,而转发 Task 已在 start 内启动,首块 buffer 可能先到,writer 以首块 hostTime 兜底为起点,m4a 与转写时间轴偏移采集启动延迟。修订见 agent-prompts.md「D-6c 修订」。非阻塞:HistoryViewModel 删除时重复调用 deleteAudio(Repository 已联动,无害);kill -9 后 m4a 无 moov 不可播放,记 KI-10。 |
| D-6c 修订验收(代码审查) | AppModel.start() 先取 `origin = machTimeProvider()`(可注入),以 (sessionID, origin) 创建 AudioArchiveWriter,并经 tapAwareSessionManagerFactory 传 `{ origin }` 给 SessionManager,转写与录音共用同一 0 秒;删除 start 之后的 setSessionOrigin(仅保留一致性校验日志)。新增 2 测试:首个 audioTap 回调时 writer origin 已等于 manager.sessionOrigin;采集在 start 返回前送出首包(启动延迟 0.25 s)时前置补 4000 帧静音而非以首包为起点。App 95 测试通过,Debug / Release build 通过,workspace 链接测试通过。只改 App/。**D-6c 关闭,D-6 全部关闭。** 待手测:开始录制 3 秒后说话,点击时间戳播放误差 < 0.3 s;M1 / D-5 / A-4 手测时一并执行。非阻塞:旧便捷工厂(sessionManagerFactory / configuredSessionManagerFactory,仅测试使用)丢弃 audioTap,开启保存录音时会产生空文件,建议后续收敛为单一工厂;HistoryViewModel 重复调用 deleteAudio。 |
| H-1 验收(代码审查) | App:HotwordStore(@Observable @MainActor,由 SettingsStore 组合持有,库操作 Task.detached 串行后台,测试宿主走内存库;去空白、大小写不敏感去重、32 字符 / 200 条上限、权重 0.5–3.0 步长 0.5、批量粘贴按换行 / 逗号 / 顿号拆分);设置 → 转写「热词」分组(与引擎选择同屏,Apple Speech 时提示「热词仅对 Whisper 生效」,录制中修改下次生效),「最近一次引擎决策」显示 hotwordsEffectNote。接入:SessionConfigurationSnapshot.hotwords 稳定排序;makeSessionManager 中 ASRConfig.hotwords 填词列表,ASRFactoryOptions 与 customWhisperBuilder 均填 weightedHotwords,builder 改为沿用 opts 的 maxPromptTokens / promptRepetitionSimilarityThreshold / enableScriptNormalization(修正此前丢弃选项的问题)。日志只记条数(privacy: .public),不记热词内容。App 102 测试通过(95 + 7,Agent 自报),Release build 通过,workspace 链接测试通过。只改 App/。**H-1 关闭。** 待手测:Whisper 下 3 个专有名词热词开关前后对比(未实测,可并入 0-4)。 |
| S-2 验收(实跑报告) | ASRDemo `--self-check`:负责人 2026-11-27 对 say 合成 3.9 s 中文 wav 运行 `--engine both`,18 项 pass 14 / fail 0 / skip 4(skip 均为未提供 --reference / --hotwords,原因如实)。AppleSpeech 与 Whisper 均显式采用、无回退;时间轴单调、无相邻重复、无繁体、volatile id 无孤儿;首 final 墙钟 0.24 s / 0.68 s(accelerated)。报告格式符合第八批统一约定,未写入转写文本(未加 --include-transcript)。只改 ScribeASR。**S-2 关闭。** 局限:样本仅 1 句,dedup / 跨窗口检查需在 S-4 的约 20 s 素材与 0-4 长音频上复核。 |
| S-1 审查(实跑,不通过) | CaptureDemo --self-check:权限已授权后 11 pass / 0 fail;两路 buffer 均正常(mic 941 / remote 506,约 10 s @16 kHz)、无 > 200 ms 间隙、wav 时长误差 ≤ 0.12 s。**不通过**:① --expect-remote 下 remote 全程静音(maxRMS=0)仍判 pass;② jitter 统计基于重采样后合成的 hostTime(锚点 + 产出帧数),恒为连续,不能校验原始回调抖动。本次 remote 静音更可能是 afplay 先于采集启动(build 3.6 s 已播完 3.9 s 音频),需重跑确认。修订见 agent-prompts.md「S-1 修订」。 |
| S-1 修订审查(实跑,仍不通过) | levels.* 静音判定已生效(未播放 + --expect-remote 判 fail,实测确认);抖动统计拆分为 callbackJitter / outputJitter,但 callbackJitter 取自 CMSampleBuffer 的 PTS(经 Task.detached 消费队列读出),而非回调线程 `SCStreamOutput.stream(_:didOutputSampleBuffer:of:)` 被调度唤醒的墙钟时刻。真机实跑 13 pass,callbackJitter 仍为 0.00/0.04 ms,未测出 capture-notes 原记录的约 44–48 ms 调度抖动,本次修订的核心目的未达成。二次修订见 agent-prompts.md「S-1 二次修订」:在回调线程内记录 mach_absolute_time(),新增 callbackSchedulingDelay(回调墙钟 − PTS 的相邻差)与原 PTS 相邻差分开上报。 |
| S-1 二次修订验收(实跑报告) | 在 `SCStreamOutput.stream(_:didOutputSampleBuffer:of:)` 回调函数体第一行记录 `mach_absolute_time()`,新增 callbackSchedulingDelay(回调墙钟 − PTS)与原 callbackPTSJitter 分开上报。2026-11-28 真机实跑(afplay 未与采集窗口对齐,remote 本次静音,`--expect-remote` 判 fail,判定逻辑符合预期):callbackPTSJitter 仍为 0(mic)/≤0.04ms(remote),证明 PTS 本身均匀;callbackSchedulingDelay 实测 mic 原始延迟 p50=11.92ms/max=14.30ms,remote 原始延迟 p50=78.56ms/max=111.96ms,remote 相邻差 p95=43.95ms/max=44.29ms,与 capture-notes 第 4 节原记录的「mic 最大约 44–48ms、remote 平均 79–82ms/最大 116–149ms」量级一致,确认 callbackJitter 之前测不出调度抖动是诊断点选错、不是环境问题。ScribeCapture 53 测试通过,workspace 链接测试通过。只改 ScribeCapture。**S-1 关闭。** levels.remote 本次 fail 是 afplay 时序未对齐导致的真实静音,非判定逻辑缺陷(判定本身符合「--expect-remote 且静音应 fail」的要求),建议下次重跑时在 afplay 后延迟 1–2 秒再开始采集,或采集窗口调长。 |
| S-3 审查(实跑,发现 2 项 fail) | Scribe.app --self-check:权限 pass、引擎决策 pass、音频文件可打开且时长差 ≤ 0.33s、crosstalk 丢弃数 0、delete.cascade pass。**persist.session fail**:endedAt=null,storedFinalCount(1) != inMemoryMergedFinalCount(2);已核对 AppSelfCheck.swift 的收尾顺序本身正确(先 stop() 再 waitForPendingPersistence() 才读库),问题待实查,疑似与本次 me 侧 finalCount=0(仅 remote 有语音)时某收尾分支相关。**audio.alignment fail**:remote.m4a 检测发声起点 1.900s 与首个 remote final start 0.210s 差 1.690s(阈值 0.30s),可能是自检环境本身的 afplay 延迟 2s 未被纳入容忍窗口,也可能是真实对齐问题,两者都未排除。两项均转 Agent-F 排查,见 agent-prompts.md「S-3 排查」。 |
| S-3 排查验收(实跑报告) | **persist.session 根因确认为真实回归**:AppModel.stop() 原实现把 .done 收尾(pendingEndScheduling 创建)完全托付给异步 stateTask,manager.stop() 返回后若 stateTask 尚未被主 Actor 调度,waitForPendingPersistence() 会在 pendingEndScheduling 仍为 nil 时提前返回,导致尾部冲刷的 final 片段与 recorder.end(endedAt:) 在会话已被 delete.cascade 删除后才执行,真机日志捕获到 FOREIGN KEY constraint failed。修复:stop() 中 manager.stop() 返回后,若 currentSessionManager 未被 stateTask 置空,立即同步调用 handleStateChange(.done);该函数入口加 `guard currentSessionManager != nil else return` 防止重复触发。排除了「以至少一路有 final 为前提才 end」的猜测(me 侧 0 条 final 时 recorder.end 仍正常执行)。**audio.alignment 根因确认为自检工具检测逻辑缺陷,非对齐回归**:D-6c 的 sessionOrigin 共享机制本身无竞态;差 1.69s 是因为 AppleSpeech 的流式识别将前导静音(SCStream 启动 0.165–0.21s)与尾部确认静音并入首条 final 的 [start, end] 区间(macOS 26 渐进式转写行为),而 WhisperEngine 有独立 VAD 会剥离前导静音、不受影响。修正为按引擎区分的几何校验(仅 appleSpeech 允许「流起点锚定 + 完整覆盖发声区间」的宽松通道,whisper 仍走严格 segmentStart,阈值 0.30s 未放宽,已读代码确认 allowsStreamAnchoredSpan 的引擎限制与覆盖/截断双重条件),并补了 sessionOrigin 真实偏移时仍判 fail 的反向测试。真机重跑:10 项全 pass,persist.session countsMatch=true,audio.alignment absDiffSec=0.165s(streamOriginAnchoredSpan)。App 109 测试通过,Release build 通过,依赖检查通过。只改 App/。**S-3 关闭。** 已知限制:AppleSpeech 引擎下历史详情页点击该片段时间戳会从流首包锚点(含约 0.17s 前导静音)开始播放,不丢字但体验上有轻微提前,可在后续迭代单独优化(非阻塞);命令行直跑 Scribe 二进制时 TCC 权限归属宿主终端,S-4 若要验证 Scribe.app 自身签名下的授权,需用 open -n -W 启动。 |
| 0-4 流程验证(临时清单) | 2026-11-30:负责人用仅含 meeting-01 的临时清单(Benchmarks/manifest-test.json)跑通 ASRBenchmark --engine both,确认:① 音频/参考文本相对路径按 manifest 自身所在目录解析,ASRBenchmark 不支持 --audio-root 参数(之前误传,已在 agent-prompts.md 记录备注);② 参考文本缺失时正确输出 status: "untested",不编造 CER。audio: true, ref: false,流程本身无阻塞问题。 |
| Scripts/bench-capture.sh(负责人工具,非 Agent 任务) | 2026-11-30~12-02 期间,Agent-0 为简化 0-4 素材采集的重复操作(查最新 session -> afconvert 转换 -> 核对格式/静音 -> 统计 me/remote 片段数)写的辅助脚本,只做机械操作,不判断内容场景是否符合预期、不判断串音是否可接受——这两项仍需负责人听音频 + 看转写文本人工确认。用法: `Scripts/bench-capture.sh <素材id> [me\|remote]`。 |
| Scripts/bench-synthetic-verify.sh(负责人工具,非 Agent 任务) | 2026-12-03,Agent-0 写的 0-4「第二/三层」自动化验证脚本:用 say 合成固定已知文本的中文语音(不依赖真实场景,不需要人工判断场景或校对文本),验证 ASRBenchmark 的引擎调用链路(--engine all)与热词参数传递(--engine whisper --enable-hotwords,核对 appliedHotwords 字段)是否正常工作。报告结构核对自 BenchmarkModels.swift:顶层 items 为扁平的 BenchmarkItemResult 数组,同一素材 id 测 N 个引擎对应 N 条记录,靠 engine 字段区分,不是嵌套结构。只验证管道通不通、参数传得到传不到,不验证识别准确率(合成语音发音规整,不代表真实效果);AppleSpeech 侧 appliedHotwords 为空是预期行为(B-5 已确认该引擎不支持热词),脚本不将其计入失败。 |
| Scripts/bench-synthetic-verify.sh 修订(--output 目录静默回退) | 2026-12-04:负责人首次实跑本脚本,实测证明引擎调用链路(Whisper tiny/base + AppleSpeech)与热词参数传递均工作正常(ASRBenchmark 输出「实测已完成」),但脚本误报「未生成报告 JSON」。根因:ASRBenchmark 的 --output 参数若指向不存在的目录,不会报错,而是静默回退到相对路径 `../../Benchmarks/results`,报告实际落进了仓库根目录而非脚本指定的 /tmp 工作目录。修复:脚本调用前显式 `mkdir -p` 输出目录,并加一道兜底检查(仍未命中时反查仓库 Benchmarks/results/ 是否有疑似本次产出的报告,提示人工核查而非误判为「完全未生成」)。此前已有 4 份测试产生的报告遗留在仓库本地 Benchmarks/results/ 下(该目录在 .gitignore 中,不会被提交),待确认具体产出时间后清理,避免和未来真实素材评测结果混淆。 |
| 0-4 第二/三层自动化验证(实跑通过) | 2026-12-04:负责人用修订后的 Scripts/bench-synthetic-verify.sh 完整跑通,0 项失败。第二层(引擎调用链路):合成语音在 Whisper(tiny 产出 3 条 final、base 产出 2 条)与 AppleSpeech(产出 1 条)下均正常跑通,无崩溃或卡死。第三层(热词参数化):appliedHotwords 精确等于 manifest 配置的 3 个词,证明 --enable-hotwords 从命令行到 WhisperEngine 的参数传递链路正确。**0-4 评测框架本身(命令行解析、manifest 加载、引擎调用、热词注入)验证通过,可以切换到真实素材的效果评估阶段。**合成语音本身不代表真实识别效果,仍需 Benchmarks/audio/ 下的真实素材 + 人工参考文本校对才能得出 CER 等效果结论。 |
| AI 后处理开关核查(负责人实查) | 2026-12-04:负责人确认打开「启用 AI 后处理」后,数据库 settings 表中 `ai.enabled=true` 已存入,但 `ai.baseURL`/`ai.model` 均未配置。核对 HistoryViewModel.isAIEnabled 只读 aiEnabled 一个值(控制菜单是否显示),而 confirmPendingAIAction 实际执行前调用 SettingsStore.makeLLMConfiguration(forceEnabled:false),该方法会校验 aiBaseURL 是否为含 scheme/host 的合法 URL,不满足则返回 nil 并提示「AI 服务配置无效或未启用」。**结论:菜单入口已显示,但未配置 Base URL/模型名前,任何 AI 后处理操作点击确认后都会报错,不会真正发送请求**,符合 PRIVACY.md 的「仅当配置了 Base URL 与模型名称后,历史窗口工具栏才会显示 AI 后处理菜单」描述的后半段行为(前半段「显示菜单」的判断口径比文档描述更宽松,只看 aiEnabled,不检查 URL 完整性,可记为后续待核对的文档/实现表述差异,非阻塞)。 |
| AI 后处理开关核查(续,负责人实查) | 2026-12-04 续:核对 SettingsStore 源码发现 `aiBaseURL`/`aiModel` 的默认值分别为 `https://api.openai.com/v1`/`gpt-4o-mini`(均为合法外观的占位值,非空字符串),`persist` 仅在 didSet 触发时异步写入 settings 表。负责人反馈界面上 Base URL/模型名/API Key 三项「看起来都已填写」,但数据库 settings 表实际只有 `ai.enabled=true` 一行,无 `ai.baseURL`/`ai.model`;Keychain 侧确认存在 com.scribe.app 的 genp 记录(API Key 路径正常,因其走 isAPIKeyDirty + persistAPIKeyToKeychain,不经过 settings 表)。**初步判断:设置页界面显示的 Base URL/模型名可能是尚未被用户修改触发 didSet 的默认占位值,而非真正保存成功的用户输入**;待确认:负责人是否记得自己手动改过这两个字段的内容(例如换成了别的服务地址/模型名,而非保留默认值),以判断是「从未真正写入」还是「写入了但读取/显示环节有问题」。 |
