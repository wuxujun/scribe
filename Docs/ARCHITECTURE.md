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
| Sparkle 接入验收(代码审查) | App:project.yml 新增 Sparkle(from 2.10.1,仅 Scribe target);Info.plist SUFeedURL / SUPublicEDKey 为空占位、SUEnableAutomaticChecks = true;entitlements 不变(仍只有 audio-input);UpdaterController 经 SparkleUpdaterControlling 协议隔离,配置为空或无效时不启动、菜单「检查更新…(未配置更新源)」禁用,测试宿主不创建 updater,「自动检查更新」存 SettingsStore 并与 Sparkle 同步;设置新增「通用」Tab。SessionRecording 适配 ScribeStorage 新签名 end(endedAt:audioPath:)(audioPath 暂传 nil,D-6c 接入)。codesign -dv:Sparkle.framework 为 Apple Development 签名、flags=runtime;build.sh 的 --deep --strict 校验覆盖内嵌 Updater.app / XPC / Autoupdate,无需变更。Debug / Release BUILD SUCCEEDED,App 测试 87 项通过(Agent 自报,回复中另有「80 项」为中途数字,待负责人本机确认)。**Sparkle 接入关闭(端到端更新待 G-2,未实测)。** 后续小改:updater 启动失败时文案应为「更新组件启动失败」而非「未配置更新源」。 |
| D-6b 审查(不通过,待修订) | AudioArchiveWriter / AudioArchiveTimeline(只改 ScribeStorage,包内独立时间轴,不依赖 ScribeASR):入队只读拷贝 + `.bufferingNewest(1500)` 丢最旧计数、写入与 audioPath 更新错误不外抛、删除 / discard / 空会话清理联动删除音频目录、XCTest 下用临时目录、AAC 32 kbps(双轨约 28.8 MB/小时),Agent 自报 ScribeStorage 88 测试通过。**不通过原因**:每个 buffer 都按 hostTime 判定,gap / jitter 阈值 20 ms 小于 mic 回调抖动(约 48 ms,capture-notes),正常音频会被反复裁剪真实样本并插入静音(断字 / 咔哒声)。修订:首包定位后按样本数连续拼接,仅晚出 > 0.2 s 重新定位,偏早不裁剪(漂移 > 0.5 s 兜底),见 agent-prompts.md「D-6b 修订」。流程:D-6b 先于 D-6a 验收开工,接口未变,不返工。 |
| D-6b 修订验收(代码审查) | AudioArchiveTimeline 改为 KI-5 策略:首包按 hostTime 定位(早于 origin 裁剪、晚于 origin 补静音);之后按 writtenFrames 连续拼接;仅晚出 > reanchorThreshold(0.2 s)重新定位补静音;偏早不裁剪,仅超过 driftLimit(0.5 s)兜底裁剪并限频日志;新增 reanchorCount / 最大正负偏差 / driftTrimCount 指标。新增 ±50 ms 抖动 10 分钟零补零丢、上游丢弃 0.5 s 补静音测试。ScribeStorage 90 测试通过,workspace 链接测试通过。只改 ScribeStorage。**D-6b 关闭。** 已知:单次 < 0.2 s 的上游丢弃不补静音,其后音频整体提前至多 0.2 s(累计超阈值时重新定位),对点击跳转可接受;Configuration 中 gapThreshold / jitterTolerance 兼容别名(语义已变)建议在 D-6c 前删除,非阻塞。 |
| D-6a 验收(代码审查) | ScribeSession:`SessionManager.AudioTap = @Sendable (TimedBuffer, Speaker) -> Void`,三个 init 可选注入(默认 nil);两路转发 Task 在 feed 之后同步调用,文档注释写明调用线程(协作线程池、两路可并发)、只读所有权、非阻塞、停止时最后一次调用早于采集流结束。新增 3 测试(同 buffer 同序同 speaker 且暂停期间不收到 / nil 行为不变 / 慢旁路不影响转写与 stop)。ScribeSession 43 测试通过(40 + 3)。只改 ScribeSession。**D-6a 关闭。** 注意:旁路同步调用,实现若阻塞会拖慢该路转发,契约要求消费方只入队(AudioArchiveWriter 已满足);SessionManager 不等待旁路后续落盘,由消费方在 stop 后 finish。 |
| B-5 验收(代码审查) | ScribeASR:`WhisperHotwordPromptBuilder`(去重、按 weight 稳定降序、tokenizer 编码为 DecodingOptions.promptTokens、过滤特殊 token、按 maxPromptTokens 默认 64 截断,WhisperKit 上限 111)、复读提示检测丢弃(阈值 0.75,计数);空热词时 promptTokens == nil 行为不变。AppleSpeech:SDK 核查(SpeechTranscriber 初始化器无词汇入口,TranscriptionOption 仅 etiquetteReplacements;AnalysisContext.contextualStrings 文档仅声明用于 DictationTranscriber)→ 不支持,`supportsHotwords = false`,日志与 ASRFactoryDecision.hotwordsEffectNote 注明。近音替换兜底:评估为风险过高不做(中文无分词边界、同音碰撞密集,CleaningSafetyGuard 拦不住单处同音误替),认可。ASRBenchmark 增加热词开关,无素材时 untested,不编造数据。ScribeASR 113 测试通过(106 + 7),workspace 链接测试通过。只改 ScribeASR。**B-5 关闭。** 待实测:SpeechTranscriber + AnalysisContext.contextualStrings 是否实际生效(KI-9,0-4 时对照)。 |
