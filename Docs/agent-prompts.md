# 各 Agent 任务提示词(0-1 完成后第一批)

> 维护者:Agent-0。基于 AGENTS.md(含 0-1.2 接口)与 Scribe-Agent分工文档.md 第 11 节模板生成,2026-11-23。
> 规范以本仓库为准,不要使用 Quick Space 中的任何副本。
> 每段直接复制给对应 Agent。

## 所有 Agent 通用补充(附在每段提示词末尾)

```
通用要求:
- 接口以 Packages/ScribeCore/Sources/ScribeCore 源码为准(AGENTS.md 第 3 节为摘要)。重点:
  Transcriber.start(sessionOrigin:) / feed(_ input: TimedBuffer) / segments: AsyncThrowingStream;
  AudioCaptureService 含 remoteAudio、micAudio、events、levels 四个流;hostTime 为 mach ticks。
- 测试用 Mock 来自 ScribeCoreTesting(MockCaptureService、MockTranscriber、TimedBuffer.silence),
  只能在 testTarget 中依赖;你的包的 testTarget 已预置该依赖。
  CI 会用 .github/scripts/check_testing_deps.py 检查;App 的 Preview 若需 Mock,只能写在
  Preview Content/ 或 *Previews.swift 中,并用 #if DEBUG 包裹 import。
- 你的包只能依赖 ScribeCore 与 AGENTS.md 白名单库,不得依赖其他 Scribe 包。
- 生产实现中的 AsyncStream 必须显式设置 bufferingPolicy,并在文档注释写明丢弃策略。
- 保留 Sources/<包名>/Placeholder.swift(其中的 <包名>Module.name 被根目录 WorkspaceLinkTests 引用,
  该测试属于 Agent-0 目录)。PlaceholderTests 可以删除或替换;如确需删除 Placeholder.swift,
  在回复中提出变更请求,由 Agent-0 同步修改 WorkspaceLinkTests。
- CI 不具备屏幕录制/麦克风权限、模型下载与网络;依赖这些的测试必须可跳过(XCTSkip)并给出手测步骤。
- 未实测的结论写「未实测」,不得编造数据。
- 完成后在包目录与仓库根目录分别运行 swift build && swift test,回复:变更文件、验证结果、已知限制、接口变更请求(如有)。
```

---

## 0-2 · Agent-A · 采集

```
你是 Scribe 项目的 Agent-A。
先阅读仓库根目录 AGENTS.md 与 Scribe-Agent分工文档.md 4.2 节。
任务:0-2 将 M0 的 Capture 迁移为 ScreenCaptureKitCapture: AudioCaptureService
范围:只修改 Packages/ScribeCapture/。
输入:ScribeCore 中的 AudioCaptureService、TimedBuffer、CaptureEvent、CaptureFilter、AudioLevels、ScribeError;M0 参考代码(未经编译验证,API 以实际 SDK 为准)。
输出:
- ScreenCaptureKitCapture(单个 SCStream 同时输出 .audio 与 .microphone;16 kHz 单声道;画面 2×2、1 fps;excludesCurrentProcessAudio)。
  注意:SCStream 的麦克风采集(captureMicrophone / .microphone 输出类型)需要 macOS 15,请查 Apple 文档确认可用性与签名。
- CMSampleBuffer → AVAudioPCMBuffer 转换;两路 hostTime 使用同一时钟(mach ticks)。
- levels 流:在独立 Task 中计算两路 RMS(0...1),10–20 Hz 输出;不得在音频回调线程计算。
- 可执行 target CaptureDemo:运行 10 秒,打印两路 buffer 数、累计时长、格式。
- Docs 归属:实测记录写入 Packages/ScribeCapture/README.md(或在回复中给出,待 Agent-0 合入 Docs/capture-notes.md)。
验收:CaptureDemo 能同时输出两路 buffer 计数;start 在未授权时抛 ScribeError.permissionDenied 而不崩溃;单元测试覆盖格式转换与 RMS 计算(用合成 buffer,不依赖权限)。
要求:遵守全局约束;完成后运行 swift build && swift test,并在回复中列出变更文件、验证结果、已知限制。
需要变更 ScribeCore 时,不要自行修改,提出变更请求并说明原因。
```

## 0-3 · Agent-B · 转写引擎

```
你是 Scribe 项目的 Agent-B。
先阅读仓库根目录 AGENTS.md 与 Scribe-Agent分工文档.md 4.3 节。
任务:0-3 迁移 AppleSpeechTranscriber(zh-CN)与 WhisperEngine
范围:只修改 Packages/ScribeASR/。
输入:ScribeCore 中的 Transcriber、TimedBuffer、Segment、ASRConfig(含 locale、hotwords、engine、speaker)、ScribeError;M0 参考代码。
依赖:WhisperKit 来自 argmax-oss-swift(Package.swift 已配置 from: "1.0.0",使用 WhisperKit product)。
输出:
- AppleSpeechTranscriber:基于 SpeechAnalyzer,整类标注 @available(macOS 26.0, *);含 isAvailable、locale 支持检查、AssetInventory 下载、bestAvailableAudioFormat、finalizeAndFinishThroughEndOfInput。所有签名以 macOS 26 SDK 为准,先查文档。
- WhisperEngine:中文、16 kHz Float32、模型名可配置(模型名以所用 WhisperKit 版本为准)。
- 两者都实现 Transcriber:feed 只入队、不阻塞;start(sessionOrigin:) 记录起点,输出 Segment.start/end 为相对秒数;speaker 取自 ASRConfig;运行期错误以 ScribeError 结束 segments 流;finish 输出剩余 final 并结束流。
- 可执行 target ASRDemo:读取一个中文 wav,分别用两个引擎输出文本(macOS 15 上只跑 Whisper)。
验收:给定中文 wav,两引擎都输出文本;单元测试覆盖时间换算(hostTime→秒)、speaker 填充、finish 后 feed 被忽略、start 失败抛错。需要模型或系统资源的测试用 XCTSkip。
要求:遵守全局约束;完成后运行 swift build && swift test,并在回复中列出变更文件、验证结果、已知限制。
需要变更 ScribeCore 时,不要自行修改,提出变更请求并说明原因。
```

## C-1 · Agent-C · 会话状态机

```
你是 Scribe 项目的 Agent-C。
先阅读仓库根目录 AGENTS.md 与 Scribe-Agent分工文档.md 4.4 节,再阅读 Docs/capture-notes.md(采集实测)。
任务:C-1 SessionManager 状态机
范围:只修改 Packages/ScribeSession/。
输入:ScribeCore 中的 SessionState、SessionRecord、AudioCaptureService、Transcriber、Segment、
AudioLevels、CaptureEvent、PermissionStatus、ScribeError;测试用 ScribeCoreTesting 的
MockCaptureService、MockTranscriber(含 startError / finishError / fail(_:))。
不得依赖 ScribeCapture、ScribeASR(具体实现由 App 层注入)。

输出:
- SessionManager(actor):idle→preparing→recording⇄paused→finishing→done;非法转换抛错
  (可在包内定义 SessionError,或使用 ScribeError.underlying,在回复中说明选择)。
- 构造器注入:一个 AudioCaptureService,以及两个 Transcriber 的工厂(me / remote)。
  每次会话新建采集与转写实例:三者都是一次性的(stop / finish 后不可重启)。
- 开始:取 sessionOrigin = mach_absolute_time(),先 start 两个转写器,再 start 采集;
  任一步失败 → 回滚已启动的部分(stop 采集、finish 转写器),状态回到 idle 并抛出原错误。
- 每路一个 Task:for await remoteAudio / micAudio → 对应 transcriber.feed(只转发,不做计算)。
- 对外暴露:状态流、两路 Segment 流(合并留给 C-2)、levels 透传、错误/事件流;
  当前会话的 SessionRecord(开始时生成,结束时填 endedAt)。
- 停止:stop 采集 → 等两路转发 Task 结束 → finish 两个转写器 → 等两路 segments 流结束 → done。
  保证停止前已送入的音频产生的 final 片段全部输出(尾句不丢)。
- 时间相关逻辑注入 Clock,测试不使用真实 sleep。

必须处理的异常路径(来自 0-2 / 0-3 实测与实现):
1. 采集运行中发出 .permissionLost(status) 后会自行 stop(),三个音频流结束,实例不可再用。
   SessionManager 收到后:finish 两个转写器、保留已产出的片段、SessionRecord 填 endedAt,
   状态进入 done,并通过错误流抛出 ScribeError.permissionDenied(对应权限)
   (屏幕录制未授权时 PermissionStatus 为 .notDetermined,统一视为屏幕录制权限缺失)。
   不要自动重试;新会话需新建采集实例,由 F-3 引导用户授权后再开始。
2. .deviceChanged 是采集已自动重建成功的通知,只转发给 UI,不改变状态。
   .error(ScribeError) 为非致命错误,转发即可;若随后音频流结束,按第 1 条的方式收尾。
3. 转写器 start 失败时,其 segments 流会以同一错误结束;按「开始失败回滚」处理。
4. 转写器运行期出错时 segments 流以 ScribeError 结束,之后 feed 被丢弃。
   该路停止产出,另一路继续;通过错误流报告,不中断会话(会话可继续录另一路,
   由 UI 决定是否停止)。在回复中说明这一选择。
5. pause:调用采集 pause(采集侧不再输出 buffer 与电平);转写器不 finish。
   resume 失败(权限或设备丢失)→ 按第 1 条收尾。
6. 采集上游 buffer 有界(remote 约 30 秒、mic 约 30 秒),转写器内部也有界;
   SessionManager 不再额外缓冲,转发 Task 不得阻塞。

验收:
- Mock 驱动完整生命周期:idle→preparing→recording→paused→recording→finishing→done。
- 非法状态转换抛错并有测试(至少:idle 时 pause、recording 时 start、done 后 resume)。
- 停止时,finish 之前推送的片段全部可收到。
- 上面异常路径 1、3、4、5 各至少一个测试(MockCaptureService 推送 .event(.permissionLost(...)) 后 stop;
  MockTranscriber(startError:) / fail(_:));没有任何测试会挂起(给 for-await 加超时保护)。
- cd Packages/ScribeSession && swift test 通过;仓库根目录 swift test 通过;
  python3 .github/scripts/check_testing_deps.py . 通过。
要求:遵守全局约束;回复中列出变更文件、验证结果、已知限制。
需要变更 ScribeCore 时(例如需要 MockCaptureService 支持模拟"流结束"),不要自行修改,提出变更请求并说明原因。
```

## D-1 · Agent-D · 存储

```
你是 Scribe 项目的 Agent-D。
先阅读仓库根目录 AGENTS.md(第 4 节数据库模式)与 Scribe-Agent分工文档.md 4.5 节。
任务:D-1 GRDB 迁移与 DAO
范围:只修改 Packages/ScribeStorage/。
输入:ScribeCore 中的 SessionRecord、Segment、Speaker、ASREngineKind;GRDB(Package.swift 已配置 from: "7.10.0")。
输出:
- DatabasePool(WAL),DatabaseMigrator,按 AGENTS.md 第 4 节建表:sessions、segments、segments_fts、hotwords、settings;外键开启,segments 级联删除。
- SessionRecord ↔ sessions、Segment ↔ segments 的映射(Date 存 REAL 秒;UUID 存 TEXT;speaker、engine 存 rawValue)。映射代码放在 ScribeStorage,不要修改 ScribeCore 类型。
- Repository 协议(会话与片段的增删改查),只保存 isFinal == true 的片段;ValueObservation 封装。
- FTS 表先建好并保持与 segments 同步(触发器或手动),中文分词留给 D-3。
验收:CRUD、级联删除、迁移(空库→最新)测试通过;非 final 片段被拒绝写入有测试;测试使用内存或临时目录数据库。
规则:迁移一经发布不可修改,只能追加。
要求:遵守全局约束;完成后运行 swift build && swift test,并在回复中列出变更文件、验证结果、已知限制。
需要变更 ScribeCore 时,不要自行修改,提出变更请求并说明原因。
```

## E-1 · Agent-E · LLM 客户端

```
你是 Scribe 项目的 Agent-E。
先阅读仓库根目录 AGENTS.md 与 Scribe-Agent分工文档.md 4.6 节。
任务:E-1 OpenAI 兼容客户端
范围:只修改 Packages/ScribeAI/。
输入:ScribeCore 中的 ScribeError;只用 Foundation(URLSession)与 os.Logger,不引入第三方库。

输出:
- LLMClient 协议 + OpenAICompatibleClient:可配置 baseURL / apiKey / model / 超时;
  complete(messages:) 与 stream(messages:) -> AsyncThrowingStream<String, Error> 两种调用;
  兼容 OpenAI、LiteLLM、Ollama 的 /v1/chat/completions。
- SSE 解析:按字节缓冲、按行切分后再解码 UTF-8(中文多字节可能被拆在两个 chunk 之间);
  支持多行 data、注释行、空 data、[DONE];流式输出的 AsyncThrowingStream 设 bufferingPolicy 并在注释写明。
- 错误分类:网络、超时、401/403、429、5xx、响应格式错误、取消;映射为包内 LLMError,
  对外可转换为 ScribeError.underlying(描述不含密钥与正文)。
- 429 / 5xx 指数退避重试(次数、基数可配置;尊重 Retry-After);流式请求只在收到首个 token 前重试。
- 取消:调用方 Task 取消即中断请求与流。
- 安全:默认拒绝非 HTTPS 的远程地址(localhost / 127.0.0.1 / ::1 例外);apiKey 不进日志、不进错误描述;
  日志用 os.Logger,不记录请求或响应正文(AGENTS.md 第 1 节第 10 条)。
- 默认关闭:提供 LLMConfiguration.isEnabled,未启用时任何调用立即抛出明确错误;只发送文字,不发送音频。
- MockLLMClient:放在本包内的公开类型(文档注释写明仅供测试与 Preview);
  若你认为应拆成独立的 ScribeAITesting product,提出变更请求说明理由。

验收:用 URLProtocol 子类拦截请求,构造本地假服务器测试(不访问真实网络):
- 正常补全;流式补全(多个 chunk);中文被拆包;多行 data 与 [DONE];
- 429 后重试成功;5xx 重试耗尽后抛错;401 不重试;
- 取消中断;非 HTTPS 远程地址被拒、localhost 放行;未启用时调用被拒;
- 日志与错误描述中不含 apiKey(断言字符串不包含)。
- cd Packages/ScribeAI && swift test 通过;仓库根目录 swift test 通过;
  python3 .github/scripts/check_testing_deps.py . 通过。
要求:遵守全局约束;回复中列出变更文件、验证结果、已知限制。
需要变更 ScribeCore 时,不要自行修改,提出变更请求并说明原因。
```

## F-1 · Agent-F · 菜单栏 App 骨架

```
你是 Scribe 项目的 Agent-F。
先阅读仓库根目录 AGENTS.md、Scribe-Agent分工文档.md 4.7 节、Docs/ARCHITECTURE.md(含 C-1 / C-2 约定)、
Docs/capture-notes.md。
任务:F-1 SwiftUI 菜单栏 App 骨架
范围:只修改 App/(目录尚不存在,由你创建)。不要修改根 Package.swift 与 Packages/。

已可用的依赖(都已验收):
- ScribeCapture.ScreenCaptureKitCapture(真实双路采集,含 levels、permissionStatus、
  SystemCapturePermissionChecker.openSystemSettings(for:))
- ScribeASR.WhisperEngine(macOS 15+)、AppleSpeechTranscriber(@available(macOS 26.0, *))
- ScribeSession.SessionManager(actor):states、levels、mergedSegments(MergedSegmentMutation)、
  errors、events、sessionRecord。约定:一个实例只服务一次会话,done 后不可再 start,每次录制新建实例;
  生产代码使用全工厂版 init(captureServiceFactory:meTranscriberFactory:remoteTranscriberFactory:)。
- 测试与 Preview 用 ScribeCoreTesting 的 MockCaptureService / MockTranscriber。

输出:
1. 工程:Xcode 工程(App/Scribe.xcodeproj)以本地包引用 Packages/ScribeCore、ScribeCapture、ScribeASR、
   ScribeSession(F-1 暂不需要 Storage / AI)。最低 macOS 15,Swift 5 模式;Info.plist:
   LSUIElement = YES、NSMicrophoneUsageDescription(中文用途说明);不开 App Sandbox;
   Hardened Runtime 开启(签名配置留给 G-1,开发期用自动签名或「Sign to Run Locally」,在回复中说明)。
   若你认为 SwiftPM 可执行 target 更合适,先说明理由再做;注意菜单栏 App 需要 Info.plist 与 bundle。
2. MenuBarExtra:开始 / 暂停 / 继续 / 停止;录制时长;两路电平条(订阅 SessionManager.levels,
   RMS 0...1,显示可换算 dBFS);状态图标随 SessionState 变化;最近几条合并片段的预览
   (按 id 原位更新 volatile,final 后锁定)。
3. AppModel(@Observable,@MainActor):持有当前 SessionManager;开始时新建实例,订阅各流,
   在主 actor 更新 UI;done 后释放。依赖注入一个 SessionManagerFactory,便于用 Mock 替换。
4. 引擎选择(F-1 先写死规则,B-1 完成后替换为 ASRFactory):macOS 26 用 AppleSpeechTranscriber,
   否则用 WhisperEngine(模型 openai_whisper-tiny)。两路各一个实例,ASRConfig.speaker 分别为 .me / .remote。
5. 错误与权限(F-3 再做完整引导页,F-1 只做最小处理):
   - start 抛 ScribeError.permissionDenied(.screenRecording) → 菜单中显示「需要屏幕录制权限」
     并提供「打开系统设置」;麦克风同理。
   - 运行中 errors 流收到 permissionDenied → 显示同样提示,状态回到可重新开始。
   - 单路转写出错(C-1 异常路径 4)→ 显示该路已停止,另一路继续。
6. 架构:MVVM + @Observable,主 actor 更新 UI;中文文案放 String Catalog(Localizable.xcstrings);
   每个界面有 Preview(Preview 中的 Mock 代码放在 Preview Content/ 或 *Previews.swift,
   并用 #if DEBUG 包裹 import ScribeCoreTesting;CI 会检查)。
7. 发布构建(Release)不得链接 ScribeCoreTesting。

验收:
- xcodebuild -project App/Scribe.xcodeproj -scheme Scribe -configuration Debug build 成功;
  Release 配置同样能 build。
- 单元测试 target(AppModel 用 Mock 驱动):开始 → 暂停 → 继续 → 停止状态正确;电平随 Mock 推送变化;
  volatile → final 原位更新;permissionDenied 时显示权限提示。
- 手测(附截图或说明):启动后菜单栏出现图标、无 Dock 图标;真实开始录制后两路电平都动、
  Chrome 播放中文视频时有 remote 片段出现;停止后可再次开始。
- python3 .github/scripts/check_testing_deps.py . 通过。
要求:遵守全局约束;回复中列出变更文件、验证结果(含 xcodebuild 命令与结果)、已知限制。
缺少接口(例如需要 SessionManager 暴露录制时长)时不要自造,提出变更请求并说明原因。
```

---

## 随时可开始(不依赖 0-1)

- **F-5 设置页**(Agent-F):建议在 F-1 骨架之后顺手做,避免两套工程结构。
- **G-5 文档**(Agent-G):README、隐私说明、权限说明;写入 Release/ 与 README.md,不改代码目录。

---

## 0-2 修订 · Agent-A · 缓冲策略(2026-11-23)

```
你是 Scribe 项目的 Agent-A。
任务:0-2 修订:为 ScreenCaptureKitCapture 的公开流设置有界缓冲
范围:只修改 Packages/ScribeCapture/。
背景:0-2 已通过验收(35 测试),但 remoteAudio、micAudio、events 使用 AsyncStream 默认的无界缓冲,
违反分工文档 §2 第 5 条。下游转写跟不上时内存会持续增长(2 小时录制有风险)。
修改:
1. remoteAudio:bufferingPolicy 改为 .bufferingNewest(1500)(每个 buffer 约 20 ms,约 30 秒)。
2. micAudio:.bufferingNewest(3000)(重采样后每个 buffer 约 10.7 ms,约 30 秒)。
3. events:.bufferingNewest(64)。
4. 上限做成 Configuration 中的可配置项(给出上述默认值),两个 init 共用一处构造逻辑,避免重复。
5. 在对应属性的文档注释里写明:上限、按时长换算的含义、溢出时丢弃最旧数据。
6. 丢弃发生时用 os.Logger 记录(限频,如首次及每 100 次一次),可通过 yield 的返回值
   AsyncStream.Continuation.YieldResult.dropped 判断;不得在音频回调线程做额外工作。
7. 单元测试:用小上限(如 4)注入配置,推送超过上限的数据且不消费,验证只保留最新的 N 个、
   最旧的被丢弃;另测 events 上限。
附带(可选,影响小):设备重建(performRebuildOnce)成功后对两路 normalizer 调用 reset(),
避免残留旧设备的几十毫秒音频;如实现需要跨 Task 通知,说明做法。
不要修改 Docs/ 与其他包。capture-notes.md 已由 Agent-0 收录,如需更新实测数据只追加到该文件。
验收:cd Packages/ScribeCapture && swift test 全部通过;仓库根目录 swift test 通过;
python3 .github/scripts/check_testing_deps.py . 通过。
回复:变更文件、验证结果、已知限制。
需要变更 ScribeCore 时,不要自行修改,提出变更请求并说明原因。
```

---

## 0-3 修订 · Agent-B · 转写引擎缺陷(2026-11-23)

```
你是 Scribe 项目的 Agent-B。
任务:0-3 修订:修复 WhisperEngine / AppleSpeechTranscriber 的缺陷
范围:只修改 Packages/ScribeASR/。
背景:0-3 主体完成,18 个测试通过(2 个按设计跳过)。ASRDemo 实测两个引擎都能输出中文:
- Whisper(tiny):"<|startoftranscript|><|zh|><|transcribe|><|0.00|>欢迎使用于音转文字应用<|2.40|><|endoftext|>"
- AppleSpeech:11 条 volatile 后 1 条 final,"欢迎使用语音拽文字应用",id 稳定
以下问题需要修复后才能验收。

必须修复:
1. Whisper 输出包含特殊 token。DecodingOptions 设置 skipSpecialTokens = true(字段名以所用
   WhisperKit 1.1.x 源码为准),并在写入 Segment.text 前兜底去除形如 <|...|> 的 token。
   加测试:后端返回含特殊 token 的文本时,Segment.text 只剩正文。
2. start 失败后流不会结束。两个引擎都先标记 isStarted,再做语言检查/模型加载;失败抛错后
   segments 流永不结束,finish() 也直接返回,消费者(C-1)会永久挂起。
   修复:start 抛错前以同一个 ScribeError 结束 segments 流(finish(throwing:)),并把状态置为已结束;
   之后 feed 被忽略、finish 立即返回。加测试:start 失败后 for try await segments 会抛出该错误。
3. Whisper 运行期错误后继续堆积。transcribeChunk 抛错后处理循环退出,但内部 buffer 流未关闭,
   之后 feed 进来的数据无限堆积。修复:出错时关闭 buffer 流并标记已结束,后续 feed 直接丢弃。
   加测试:出错后 feed 不再入队(可通过可观测计数或注入验证)。
4. 内部流无上限(违反分工文档 §2 第 5 条)。两个引擎内部的 TimedBuffer 流、Apple 的
   AnalyzerInput 流改为 .bufferingNewest(n),约 30 秒音频(上限可在 init 中配置,给出默认值),
   丢弃时用 os.Logger 限频记录。segments 输出流可以保持无界(数据量小且不能丢),
   但要在文档注释中写明理由。

建议修复:
5. WhisperKitConfig 的 verbose 改为 false、logLevel 降到 .error 或 .none,避免转写文本进入日志
   (AGENTS.md 第 1 节第 10 条)。
6. AudioConverter.convert 每个 buffer 新建 AVAudioConverter,输入非 16 kHz 时会在 buffer 边界
   丢失重采样状态。改为每个引擎实例复用一个转换器(按输入格式缓存,格式变化时重建)。
7. isLocaleSupported 只要语言码相同就算支持,zh-TW 会被当成 zh-CN。改为优先精确匹配
   (语言 + 地区/文字),必要时再按语言回退,并在文档注释写明规则。
8. 补齐所有 public 声明的文档注释(WhisperTranscribing、WhisperKitBackend、config、modelName、
   modelFolder、timeConverter、AppleSpeechRunnerProtocol 等)。

不在本次范围(后续任务处理,不要现在做):滑动窗口与重叠去重(B-2)、Whisper 的 volatile 输出(B-3)、
简繁统一(B-4)、热词(B-5)、识别准确率(0-4)。

验收:
- cd Packages/ScribeASR && swift test 全部通过(允许按设计跳过的 live 测试)
- swift run ASRDemo --whisper-only 输出的文本不含 <|...|>
- swift run ASRDemo --apple-only 仍有 volatile → final 且 id 稳定
- 仓库根目录 swift test 通过;python3 .github/scripts/check_testing_deps.py . 通过
回复:变更文件、验证结果(附两段 demo 输出)、已知限制。
需要变更 ScribeCore 时,不要自行修改,提出变更请求并说明原因。
```

---

## C-1 后续 · Agent-C · 小改进(可与 C-2 一起做,2026-11-24)

```
你是 Scribe 项目的 Agent-C。范围:只修改 Packages/ScribeSession/。
C-1 已验收(12 测试)。以下改进不阻塞,建议在开始 C-2 前顺手完成:
1. 在 SessionManager 的文档注释写明:一个实例只服务一次会话;done 后所有对外流已结束,
   不能再 start;App 每次录制新建 SessionManager。工厂的作用是「启动失败回到 idle 后重试」时
   取得新的采集/转写实例。
2. init(captureService:meTranscriber:remoteTranscriber:) 与 init(captureService:...Factory:)
   传入的是固定实例:启动失败回滚会 stop/finish 它们,之后重试必然失败。在文档注释中注明
   「仅适合单次尝试与测试」,生产代码使用全工厂版 init。
3. clock 参数目前未使用。C-2 的乱序容忍窗口需要它;若 C-2 不在 SessionManager 内使用,
   删除该参数,避免误导。
4. meSegments / remoteSegments 使用 .unbounded:在文档注释写明理由(片段数据量小且不能丢,
   消费方为 UI 与存储,必须持续消费)。
5. errors 流的元素类型是 Error,其中混有 SessionError 与 ScribeError。在文档注释列出可能出现的
   错误类型;如希望统一为 ScribeError,提出变更请求而不是自行修改 ScribeCore。
验收:swift test 通过;不改变现有行为。
```

---

## C-2 · Agent-C · 双路片段合并(2026-11-24)

```
你是 Scribe 项目的 Agent-C。
先阅读仓库根目录 AGENTS.md、Scribe-Agent分工文档.md 4.4 节、Docs/capture-notes.md(采集延迟实测)、
Docs/ARCHITECTURE.md(线程模型与 C-1 约定)。
任务:C-2 SegmentMerger:把 me / remote 两路 Segment 合并为单一有序流
范围:只修改 Packages/ScribeSession/。
输入:ScribeCore 的 Segment、Speaker;C-1 的 SessionManager(meSegments / remoteSegments)。
不得依赖 ScribeCapture、ScribeASR。

已知事实(设计依据,来自 0-2 / 0-3 实测与实现):
- 两路转写器共用同一个 sessionOrigin,Segment.start/end 已在同一时间轴上,Merger 不做时间换算。
- 采集回调延迟:remote 平均约 80 ms、最大约 150 ms;mic 平均约 13 ms、最大约 48 ms。
- 转写延迟远大于采集延迟:WhisperEngine 每 3 秒切块后才推理,final 片段会晚到数秒,且没有 volatile;
  AppleSpeechTranscriber 持续输出 volatile,最终输出同 id 的 final。
- 因此「到达顺序」≠「时间顺序」,两路之间可能乱序数秒,同一路内部按 start 基本有序但不保证。

输出:
1. 合并结果类型(定义在 ScribeSession 内),至少能表达:
   - upsert(Segment):新增或按 id 原位替换(volatile 更新、volatile→final);
   - 可选 remove(id):volatile 被丢弃时通知 UI(如引擎放弃草稿)。
   在文档注释写明 UI 与存储各自应如何消费(存储只处理 isFinal == true)。
2. SegmentMerger(actor 或带锁的 final class,二选一并说明理由):
   - volatile:立即透传(upsert),不进入排序缓冲,便于 UI 实时显示草稿。
   - final:进入排序缓冲,按 (start, speaker, id) 排序后输出;同 id 的 final 替换之前的 volatile。
   - 输出时机(水位线):为每一路维护「已知进度」(该路收到的最大 end,含 volatile);
     水位线 = 仍活跃的各路进度的最小值;缓冲中 start ≤ 水位线 − toleranceWindow 的 final 可以输出。
   - 单路沉默:某一路超过 toleranceWindow 没有任何片段(按注入的 Clock 计时),不再阻塞水位线;
     重新出现片段后恢复参与。另设 maxHoldDuration(默认 5 秒,按 Clock 计时):缓冲中的 final
     停留超过该时长强制输出,保证有界延迟。
   - 迟到:某个 final 的 start 早于已输出的最后一个 final 时,不重排已输出内容,直接 upsert 输出,
     并记录 lateCount(可观测,用于调参)。
   - 去重:同 id 的 final 重复到达时只保留最后一次(upsert 语义天然满足,但要有测试)。
   - 结束冲刷:某一路的流结束(正常或出错)视为该路不再阻塞;两路都结束时按顺序冲刷全部缓冲后结束输出流。
   - 参数可配置:toleranceWindow 默认 1.5 秒、maxHoldDuration 默认 5 秒,文档注释标注「待实测」
     (B-2 滑动窗口与 0-4 评测后由 Agent-0 校准)。
   - 缓冲有界:排序缓冲上限(如 512 条),溢出时强制输出最旧的,并记录日志;不丢 final。
3. 接入 SessionManager:新增 mergedSegments 流(元素为第 1 条的结果类型),由内部 Task 消费
   meSegments / remoteSegments 驱动 Merger;保留原有两路流不变(C-3 和调试可能需要)。
   单路转写器出错时(C-1 异常路径 4),该路视为结束,另一路照常合并。
4. 为 C-3 预留扩展点:Merger 输出前经过一个可注入的过滤步骤(默认直通),C-3 的串音去重接在这里。
   本任务不实现去重。
5. 时间逻辑使用注入的 Clock(C-1 的 clock 参数在这里落地);测试中自行实现可手动推进的测试时钟,
   不得使用真实 sleep。

顺带完成「C-1 后续」中的 1、2、4、5 条(文档注释与便捷 init 说明);第 3 条(clock)由本任务落地。

验收(每条都要有测试,且没有任何测试会挂起):
- 乱序:remote 的 final 比 me 的 final 晚到 3 秒,但 start 更早 → 输出按 start 排序。
- 交叠:两路时间区间重叠的 final 都输出,顺序按 (start, speaker, id) 稳定。
- 单路沉默:只有一路有输出时,final 在 toleranceWindow 后按时输出,不会无限等待另一路。
- volatile → final:同 id 先 upsert volatile,再 upsert final;final 只输出一次。
- 迟到:超过窗口的迟到 final 仍会输出,lateCount 增加。
- maxHoldDuration:推进测试时钟超过该时长,缓冲中的 final 被强制输出。
- 结束冲刷:两路流结束后,缓冲全部按序输出,mergedSegments 正常结束。
- 单路出错:一路以错误结束,另一路继续合并,最终正常结束。
- SessionManager 集成:用 MockCaptureService + 两个 MockTranscriber 跑完整会话,mergedSegments 有序且完整。
- cd Packages/ScribeSession && swift test 通过;仓库根目录 swift test 通过;
  python3 .github/scripts/check_testing_deps.py . 通过。
要求:遵守全局约束;回复中列出变更文件、验证结果、已知限制,以及你对 toleranceWindow / maxHoldDuration
默认值的看法(可结合 Whisper 3 秒切块分析,未实测的写「未实测」)。
需要变更 ScribeCore 时(例如希望合并结果类型放进 Core 供 App/Storage 共用),不要自行修改,提出变更请求并说明原因。
```

---

## C-2 后续 · Agent-C · 调参与日志(可与 C-3 一起做,2026-11-24)

```
你是 Scribe 项目的 Agent-C。范围:只修改 Packages/ScribeSession/。
C-2 已验收(25 测试)。以下改进不阻塞,建议在 C-3 开始前完成:
1. 拆分沉默阈值:目前 toleranceWindow 同时用作「乱序容忍」和「单路沉默判定」。
   WhisperEngine 每 3 秒切块再推理,两次 final 之间常超过 1.5 秒且没有 volatile,
   会被判为沉默 → 另一路的 final 先输出 → Whisper 的 final 随后到达被记为迟到。
   新增 SegmentMergerConfiguration.silenceTimeout(默认 4.0 秒,文档注释标注「待实测,
   与 Whisper 切块时长 + 推理耗时相关」),单路沉默判定改用它;toleranceWindow 只用于水位线。
   加测试:一路每 3 秒才出一个 final(无 volatile)时,另一路的 final 不会被提前输出,lateCount 为 0。
2. 日志:SegmentMerger 中的 print 改为 os.Logger(分工文档 §2 第 8 条),溢出日志限频;
   只记录 id 与时间,不记录文本。
3. 输出流 output 为 .unbounded:Apple 引擎的 volatile 几乎逐字更新,在文档注释写明消费方必须持续消费;
   或改为 volatile 允许按 id 合并(同 id 未被消费的旧 volatile 可被新 volatile 覆盖),二选一并说明。
验收:swift test 通过;新增第 1 条的测试;现有测试行为不变。
```

---

# 第二批任务(2026-11-24)

> 并行方式:Agent-B(B-1 → B-2)、Agent-C(C-3)、Agent-D(D-2)、Agent-F(F-3 → F-2)四路并行。
> 同一 Agent 的两个任务按顺序做,先做的任务验收后再开始下一个。
> 每段末尾仍附「所有 Agent 通用补充」。

## B-1 · Agent-B · 引擎工厂

```
你是 Scribe 项目的 Agent-B。
先阅读 AGENTS.md、Scribe-Agent分工文档.md 4.3 节、Docs/ARCHITECTURE.md(0-3 验收记录)。
任务:B-1 ASRFactory
范围:只修改 Packages/ScribeASR/。

输出:
- ASRFactory.make(config: ASRConfig, options: ASRFactoryOptions = .init()) async -> any Transcriber
  (签名可调整,需在回复中说明;已在 AGENTS.md 第 5 节登记为 make(config:))。
  ASRFactoryOptions 放 ScribeASR 内:Whisper 模型名 / 模型目录、是否允许回退等。
- 选择规则:
  1. config.engine 显式指定时优先使用;
  2. 指定 .appleSpeech 但系统 < macOS 26、SpeechTranscriber 不可用或 locale 不支持 → 回退 Whisper,
     并通过返回值或日志说明回退原因(建议返回 (transcriber, decision) 或提供 lastDecision);
  3. 默认引擎:macOS 15 为 Whisper;macOS 26 暂定 AppleSpeech,文档注释标注「待 0-4 benchmark 确认」;
  4. .cloud 目前不可用:抛出或回退,行为写进文档注释。
  5. 初始化失败(模型加载失败等)发生在 start 时,工厂不负责重试;在文档注释说明调用方(SessionManager)
     的处理方式:start 失败会回滚(C-1 已实现)。
- 可测试:系统版本、Apple 引擎可用性、locale 支持检查都通过注入的协议提供,测试中替换。
- 两路(me / remote)各调用一次工厂得到独立实例,工厂本身无共享可变状态。

验收:
- 单元测试覆盖:macOS 15 / 26 的默认选择;显式指定;Apple 不可用回退;locale 不支持回退;cloud 的行为。
- 不触发真实模型下载(用注入替身);swift test 通过;依赖检查通过。
回复:变更文件、验证结果、已知限制。需要变更 ScribeCore 时提出变更请求。
完成后 Agent-F 会用它替换 App 中写死的引擎选择(F-1)。
```

## B-2 · Agent-B · Whisper 滑动窗口与去重

```
你是 Scribe 项目的 Agent-B。B-1 验收后开始。
先阅读 Scribe-Agent分工文档.md 4.3 节、Docs/ARCHITECTURE.md(C-2 验收记录)。
任务:B-2 WhisperEngine 滑动窗口 + 能量 VAD + 重叠去重 + 积压丢弃
范围:只修改 Packages/ScribeASR/。

背景:WhisperEngine 目前每 3 秒切块、块间不重叠,句子会被截断;块内只输出 final,
C-2 的 SegmentMerger 依赖每路的进度推进水位线(见 C-2 后续的 silenceTimeout)。

输出:
1. 滑动窗口:窗口约 5 秒、重叠约 1 秒(可配置,注释标注「待实测」);窗口起点 hostTime 精确换算,
   Segment.start/end 仍为相对 sessionOrigin 的秒数。
2. 能量 VAD:按帧(如 30 ms)计算 RMS,连续静音超过阈值(如 0.6 秒)时提前切窗并推理;
   整窗静音不送模型;阈值可配置,标注「待实测」。VAD 计算在处理 Task 中,不在 feed 中。
3. 重叠去重:相邻窗口的重叠区域会重复识别,按文本前后缀匹配(中文按字符,忽略标点与空白)
   去掉重复部分;时间戳优先使用 Whisper 的 segment 时间(换算到会话时间轴),
   与上一窗口已输出 final 的 end 比较,完全落在已输出区间内的片段丢弃。
4. 积压丢弃:推理跟不上时(待处理音频超过阈值,如 15 秒),丢弃最旧的未处理音频并用 os.Logger
   限频记录丢弃时长;不得阻塞 feed。
5. 每个 final 的 id 唯一且稳定;本任务不输出 volatile(B-3 负责),但保证进度可观测:
   在文档注释写明 final 的大致输出间隔,供 C-2 的 silenceTimeout 校准。

验收:
- 单元测试(注入 WhisperTranscribing 替身,按窗口返回带重叠的文本):
  构造 5 分钟音频的窗口序列,输出中相邻片段无重复句;句子跨窗口时不被截断成两半重复输出;
  静音窗口不调用后端;积压超过阈值时丢弃最旧音频且 feed 不阻塞;时间戳单调不减。
- 回归:0-3 的全部测试仍通过;swift run ASRDemo --whisper-only 输出正常。
- 手测(可选):用一段 1 分钟以上的中文 wav 运行 ASRDemo,附输出,检查无重复句。
回复:变更文件、验证结果、参数默认值与理由、final 输出间隔的实测或估算(未实测写「未实测」)、已知限制。
```

## C-3 · Agent-C · 串音去重(含 C-2 后续)

```
你是 Scribe 项目的 Agent-C。
先阅读 Scribe-Agent分工文档.md 4.4 节、Docs/ARCHITECTURE.md(C-2 验收)、本文件「C-2 后续」。
任务:先完成「C-2 后续」1–3 条(silenceTimeout、os.Logger、output 缓冲说明),再做 C-3。
范围:只修改 Packages/ScribeSession/。

C-3 背景:外放时麦克风会录到扬声器播放的对方声音,me 路会出现与 remote 内容相同的片段。
输出:
1. CrosstalkFilter: MergedSegmentFilter(接在 C-2 预留的扩展点)。规则:
   me 的 final 与某个 remote final 时间重叠(允许 ±偏移,默认 0.3 秒,可配置)
   且文本相似度 ≥ 阈值(默认 0.8,可配置,标注「待实测」)→ 丢弃该 me 片段。
2. 相似度:中文按字符比较,先归一化(去标点、空白,全角转半角,英文小写);
   用编辑距离或 LCS 比值,公式写进文档注释。简繁统一属于 B-4,本任务不处理。
3. 短句防误杀:归一化后长度小于 N(默认 4 个字符)的 me 片段不做判定(「好的」「嗯」等两路都可能说)。
4. 到达顺序:remote 片段可能比对应的 me 片段晚到。过滤器需要短暂持有待判定的 me final,
   直到 remote 的进度越过该片段 end + 偏移,或持有超过上限(默认 2 秒,按注入 Clock 计时)后放行。
   持有期间要有上限,不能无限等待;remote 路结束时立即放行全部。
5. volatile:me 的 volatile 直接透传;若对应的 me final 最终被判为串音丢弃,
   输出 .remove(id) 让 UI 移除先前显示的草稿。
6. 开关:CrosstalkFilterConfiguration.isEnabled(戴耳机时可关闭,F-5 设置页会接入);
   关闭时等价于直通。被丢弃数量可观测(droppedCount),便于调参。
7. 接入 SessionManager:提供配置入口(init 参数),默认开启。

验收(每条有测试,无挂起):
- 完全重复被丢弃;部分重复(相似度高于 / 低于阈值)行为正确;内容不同保留;
- 中英混杂文本的归一化与相似度正确;短句不误杀;
- remote 晚到 1 秒仍能正确丢弃 me;remote 一直不来时 me 在持有上限后放行;
- 丢弃 me final 时,先前的同 id volatile 收到 .remove;开关关闭时全部直通;
- C-2 后续第 1 条的测试:一路每 3 秒才出一个 final 时 lateCount 为 0;
- C-1 / C-2 全部测试仍通过;swift test 通过;依赖检查通过。
回复:变更文件、验证结果、参数默认值与理由、已知限制。需要变更 ScribeCore 时提出变更请求。
```

## D-2 · Agent-D · 会话实时落盘(含 D-1 遗留)

```
你是 Scribe 项目的 Agent-D。
先阅读 Scribe-Agent分工文档.md 4.5 节、Docs/ARCHITECTURE.md(C-2、D-1 验收记录)。
任务:D-2 SessionRecorder 批量落盘,并处理 D-1 遗留问题
范围:只修改 Packages/ScribeStorage/。不得依赖 ScribeSession(App 层负责把
MergedSegmentMutation 中 isFinal == true 的 Segment 交给你)。

先处理 D-1 遗留:
1. ScribeRepository 协议不暴露 GRDB 类型(AsyncValueObservation 移出协议,可留在 GRDB 实现上);
2. 两个观察流设 .bufferingNewest(1),出错时用 os.Logger 记录后结束;
3. StorageError 标记 Sendable;
4. 提供 async 接口或说明调用方式,保证写入不在主线程执行。

D-2 输出:
- SessionRecorder(actor):
  - begin(session: SessionRecord):立即插入会话(崩溃后可通过 endedAt == nil 识别,供 D-5);
  - record(_ segment: Segment):只接受 isFinal == true(其余忽略并计数);按 id upsert
    (C-2 的迟到片段可能以同 id 再次到达);
  - 批量写入:满 20 条或距上次写入 2 秒(可配置,注入 Clock)触发,单个事务写入;
  - end(endedAt:):冲刷剩余批次并更新 endedAt;
  - 写入失败:用 os.Logger 记录(不记录文本),保留失败批次在下次重试,超过上限(如 500 条)后
    丢弃最旧的并记录;任何失败都不得抛给转写链路或阻塞 record 调用方;
  - 可观测:已写入条数、待写入条数、失败次数。
- 强杀约束:进程被强杀时最多丢失一个批次(≤ 20 条或 ≤ 2 秒)。

验收:
- 单元测试(临时目录 DatabasePool):按条数触发、按时间触发(测试时钟)、end 冲刷、非 final 被忽略、
  同 id upsert、写入失败后重试成功、失败积压上限、begin 后 endedAt 为 nil;
- 强杀模拟:写入若干条后不调用 end、直接丢弃 recorder,重新打开数据库,丢失条数 ≤ 一个批次;
  另附一个可复现的手测步骤(例如小命令行 target 写入后用 kill -9 结束,再检查数据库)。
- D-1 全部测试仍通过;swift test 通过;依赖检查通过。
回复:变更文件、验证结果、已知限制。App 接入由 Agent-F 完成(见 F-2)。
```

## F-3 · Agent-F · 权限引导页

```
你是 Scribe 项目的 Agent-F。
先阅读 Scribe-Agent分工文档.md 4.7 节、Packages/ScribeCapture/README.md(权限部分)、Docs/capture-notes.md。
任务:F-3 权限引导
范围:只修改 App/(工程改动只改 App/project.yml 后重新生成)。

已知事实:
- 屏幕录制预检(CGPreflightScreenCaptureAccess)只能区分已授权 / 未授权,未授权统一为 .notDetermined;
  请求用 SystemCapturePermissionChecker 的 request 方法(会触发一次系统弹窗)。
- 麦克风有 notDetermined / granted / denied / restricted 四种状态。
- 打开系统设置:SystemCapturePermissionChecker.openSystemSettings(for:)。

输出:
1. 引导窗口(普通窗口,非菜单):两项权限各一行,显示状态、用途说明(中文,说明只用于本地转写、不上传)、
   操作按钮(请求授权 / 打开系统设置)。
2. 三种状态展示:已授权;未授权(含屏幕录制的 notDetermined、麦克风的 notDetermined / denied);
   受限(restricted,说明需管理员处理,不提供无效按钮)。
3. 自动刷新:窗口可见且 App 处于前台时定期刷新状态(如 1 秒),授权后自动更新,不需要手动重启窗口。
4. 屏幕录制授权后是否需要重启 App 才生效:实测后写进回复;如需要,提供「重新启动 Scribe」按钮。
   未实测写「未实测」。
5. 自动弹出:启动时或点击开始时缺少任一权限 → 打开引导窗口;运行中收到 permissionDenied →
   重新打开引导窗口(替换 F-1 的最小提示)。
6. 文案放 String Catalog;每个界面有 Preview(Mock 状态,不依赖 ScribeCoreTesting 也可以,
   直接注入假的权限检查器)。

验收:
- 单元测试:根据注入的权限状态,AppModel / 引导视图模型给出正确的展示状态与按钮;缺权限时开始录制会打开引导;
- xcodebuild Debug / Release build 成功,test 通过;依赖检查通过;
- 手测(附截图或说明):全新状态下首次启动的引导流程;在系统设置中关闭屏幕录制权限后,运行中的会话被正确收尾并重新引导。
回复:变更文件、验证结果、已知限制(包括重启是否需要的实测结论)。
```

## F-2 · Agent-F · 悬浮字幕窗(含 D-2、B-1 接入)

```
你是 Scribe 项目的 Agent-F。F-3 验收后开始。
先阅读 Scribe-Agent分工文档.md 4.7 节、ScribeSession 中 MergedSegmentMutation 的文档注释。
任务:F-2 悬浮字幕窗
范围:只修改 App/(工程改动只改 App/project.yml 后重新生成)。

输出:
1. 字幕窗:NSPanel(非激活、不抢焦点),置顶,跨所有 Space 并可出现在全屏 App 之上
   (collectionBehavior 设置以 Apple 文档为准);可拖动、可调整大小;透明度可调;
   点击穿透开关(穿透时如何恢复交互要有明确入口,例如菜单项)。
2. 内容:订阅 SessionManager.mergedSegments,按 id 原位更新(volatile 灰色或斜体,final 正常),
   收到 .remove(id) 时移除;我 / 对方用两种颜色区分并在设置中可改(F-5 再接入设置页,先给默认值);
   自动滚动到最新,只保留最近 N 条(默认 50,可配置)以控制内存。
3. 窗口位置、大小、透明度在下次启动时恢复(UserDefaults 即可,F-5 再统一)。
4. 修复 F-1 遗留:「录制中」Preview 不显示。做法二选一并说明:在 App 内提供轻量的预览桩,
   或给 Debug 配置单独链接 ScribeCoreTesting(Release 不得链接,依赖检查需通过)。
5. 接入已验收模块(依赖完成才做,未完成的在回复中标注):
   - B-1:用 ASRFactory 替换 F-1 中写死的引擎选择;
   - D-2:App 启动时打开数据库(Application Support/Scribe/scribe.sqlite),每次会话
     SessionRecorder.begin → 把 mergedSegments 中 isFinal == true 的 Segment 交给 record → 停止时 end;
     project.yml 增加 ScribeStorage 依赖。写入不得在主线程执行。

验收:
- 单元测试:mergedSegments 的 upsert / remove 在字幕视图模型中的效果;最近 N 条上限;
  会话结束时 recorder 收到 end(用 D-2 的接口或替身);
- xcodebuild Debug / Release build 成功,test 通过;依赖检查通过;
- 手测(附截图或录屏说明):全屏视频上方显示字幕;切换 Space 后字幕窗仍在;拖动、透明度、点击穿透可用;
  Chrome 播放中文视频时对方字幕实时出现;停止后数据库中有该会话的 final 片段。
回复:变更文件、验证结果、已知限制。缺少接口时提出变更请求,不要自造。
```

---

# 第三批任务(2026-11-24)

> 并行方式:Agent-B(B-3 → B-4 → 0-4)、Agent-D(D-3 → D-4)、Agent-E(E-2 → E-3)三路并行,
> 与 Agent-F 的 F-3 → F-2 同时进行。同一 Agent 按顺序做,前一个验收后再开始下一个。
> 每段末尾仍附「所有 Agent 通用补充」。

## B-3 · Agent-B · Whisper 输出 volatile 草稿

```
你是 Scribe 项目的 Agent-B。
先阅读 Scribe-Agent分工文档.md 4.3 节、Docs/ARCHITECTURE.md(B-2、C-2、C-3 验收记录)、
ScribeSession 中 MergedSegmentMutation 与 SegmentMerger 的文档注释。
任务:B-3 volatile 与 final 使用稳定 id
范围:只修改 Packages/ScribeASR/。

背景:AppleSpeechTranscriber 已经输出 volatile → final(同 id)。WhisperEngine(B-2 滑动窗口)
目前只输出 final,UI 在窗口推理完成前没有任何字幕。

输出:
1. WhisperEngine 在窗口尚未结束时,对「当前窗口已累积的音频」做中间推理并输出 volatile(isFinal = false);
   间隔可配置(默认约 1 秒,标注「待实测」);推理跟不上时跳过中间推理,不得影响 final 推理与积压策略。
2. id 规则:同一句话从第一个 volatile 到最终 final 使用同一个 id;窗口切换、重叠去重(B-2)之后
   id 仍然稳定。在文档注释写明 id 的分配与延续规则(例如按窗口内句子序号或与上次 volatile 的前缀匹配)。
3. 句子被 final 确认后,不再以该 id 输出 volatile;某个 volatile 草稿最终没有对应的 final
   (例如被去重丢弃),要么以同 id 输出最终 final,要么约定由下游清理,二选一并写明
   (若需要新增「撤销草稿」的表达方式,先提变更请求;ScribeCore 的 Segment 目前没有 remove 语义)。
4. volatile 不进入 B-2 的跨窗去重记录,只有 final 参与。
5. 新增配置项放在 WhisperEngineOptions 中;默认可以关闭中间推理(便于低配机器),
   默认值写明理由。

验收(注入 WhisperTranscribing 替身,不依赖模型):
- 同一句话的多个 volatile 与最终 final 共享 id;final 之后不再出现该 id 的 volatile;
- 跨窗口的同一句话 id 不变;去重丢弃后不会留下孤立的 volatile(或按第 3 条的约定处理,并有测试);
- 推理慢时中间推理被跳过、final 不延迟、feed 不阻塞;
- 与 C-2 SegmentMerger 联合测试(可在 ScribeASR 测试中只验证输出序列;集成测试由 Agent-C 后续补):
  volatile 立即可见,final 按时输出;
- B-1 / B-2 全部测试仍通过;swift run ASRDemo --whisper-only 能看到 volatile 与 final 两类输出。
回复:变更文件、验证结果、参数默认值与理由、已知限制。需要变更 ScribeCore 时提出变更请求。
```

## B-4 · Agent-B · 简繁统一为简体

```
你是 Scribe 项目的 Agent-B。B-3 验收后开始。
任务:B-4 简繁统一
范围:只修改 Packages/ScribeASR/(若决定新增依赖,只改 ScribeASR 的 Package.swift)。

背景:Whisper 对中文可能输出繁体;B-2 的 TextOverlapDeduplicator 已在比对时做简繁归一化,
但不得改写输出文本(Docs/ARCHITECTURE.md B-2 待确认项)。本任务负责改写输出。

输出:
1. 依赖选择:AGENTS.md 第 1 节允许「OpenCC 的 Swift 绑定(或等价轻量实现)」。
   - 先查最新稳定版本与许可证(不要凭记忆写版本号),比较「引入 OpenCC 绑定」与
     「系统 API(如 CFStringTransform / StringTransform)」或「内置轻量字表」的准确度、包体积、
     词组级转换能力(如「乾隆」「頭髮」不应被错误转换),给出选择与理由;
   - 新增第三方依赖时在回复中写明版本、许可证、体积影响。
2. ChineseScriptNormalizer:输入任意文本,输出简体;非中文内容(英文、数字、标点)保持不变。
3. 接入:在 WhisperEngine 与 AppleSpeechTranscriber 写入 Segment.text 前统一转换
   (volatile 与 final 都转换,保证同 id 的草稿与最终文本一致);可通过 ASRConfig.locale 或
   引擎选项关闭(例如用户需要繁体输出时)。
4. 确认 B-2 的 TextOverlapDeduplicator 只在比对时归一化、不改写输出;如有改写,改为统一由本任务处理。
5. 性能:每个片段的转换耗时可接受(给出实测或估算),不得阻塞 feed。

验收:
- 测试:繁体输入输出简体;简体输入不变;中英混杂只改中文部分;常见词组转换正确(给出不少于 20 组样例,
  包含一对多易错字);关闭开关后原样输出;
- 两个引擎的输出路径都经过转换(用替身验证);
- 全部既有测试通过;依赖检查通过。
回复:变更文件、依赖选择与理由、验证结果、已知限制。
```

## 0-4 · Agent-B · 中文识别评测

```
你是 Scribe 项目的 Agent-B。B-4 验收后开始(评测需要包含简繁统一后的结果)。
任务:0-4 中文准确率对比
范围:Packages/ScribeASR/(评测工具)与 Docs/asr-benchmark.md(报告,本任务授权写入)。
评测音频与人工校对文本由项目负责人放在 Benchmarks/audio/(不提交到仓库,.gitignore 已忽略 wav / m4a),
清单文件 Benchmarks/manifest.json 由负责人提供。若素材尚未提供,只交付评测框架与素材清单模板,不得编造结果。

输出:
1. 评测工具(可执行 target ASRBenchmark):读取 manifest.json(每条:id、音频路径、参考文本、场景标签),
   用 ASRFactory 分别创建 Whisper(可指定多个模型,如 tiny / base / small / large-v3 系列,
   模型名以所用 WhisperKit 版本为准)与 AppleSpeech(macOS 26),以实时速率或加速方式喂入 TimedBuffer,
   收集 final 片段拼接成全文。
2. 指标:
   - CER(字错率):归一化后(去标点、空白,全角转半角,英文小写,简繁统一)按字符编辑距离计算,公式写进报告;
   - 实时率(RTF = 处理耗时 / 音频时长);
   - 首字延迟(第一个 volatile 与第一个 final 分别统计,相对该音频第一段语音开始时刻);
   - 可选:内存峰值。
3. 报告 Docs/asr-benchmark.md:硬件、系统版本、Xcode、WhisperKit 版本与模型、每条素材的结果表、
   按场景汇总(会议、视频、背景音乐、中英混说、专有名词)、结论:
   - B-1 在 macOS 26 的默认引擎建议;
   - 推荐的 Whisper 默认模型(准确率与速度的取舍);
   - 对 B-2 窗口 / VAD 参数、B-3 中间推理间隔、C-2 silenceTimeout 的校准建议(基于实测的 final 输出间隔)。
4. 可复现:报告附运行命令;结果同时输出 JSON(Benchmarks/results/,不提交),报告由 JSON 生成或手工整理均可。

验收:至少 10 段中文素材(含会议、视频、中英混说);两个引擎都有结果;报告结论有数据支撑;
未测的项写「未实测」。swift build 通过;评测工具有最小单元测试(CER 计算、归一化、manifest 解析)。
回复:变更文件、报告摘要、已知限制。
```

## D-3 · Agent-D · 中文全文检索

```
你是 Scribe 项目的 Agent-D。
先阅读 AGENTS.md 第 4 节、Scribe-Agent分工文档.md 4.5 节、Docs/ARCHITECTURE.md(D-1、D-2 验收记录)。
任务:D-3 中文全文检索
范围:只修改 Packages/ScribeStorage/。规则:迁移一经发布不可修改,只能追加。

背景:v1 迁移已创建 segments_fts(fts5,默认分词器,content 表模式)与同步触发器。
默认分词器对中文按整段切分,搜「会议纪要」无法命中句中的词。

输出:
1. 新增迁移(如 v2_cjk_fts):重建 FTS,使中文可检索。方案二选一并说明理由:
   - A:fts5 + unicode61 分词,写入时把中文按字切分(字间插空格)或生成 bigram,存入 FTS 的独立列;
     查询时对关键词做同样处理并用短语查询;
   - B:fts5 trigram 分词器(需确认所用 SQLite 版本支持,GRDB 自带 SQLite 或系统 SQLite 均需核实;
     注意 trigram 对 1–2 个字的查询无效,需要回退策略)。
   迁移要处理已有数据(重建索引),并更新触发器。
2. SearchService(async):search(query:, sessionId: nil, limit:, offset:) 返回结果列表:
   片段 id、会话 id、speaker、start / end、文本、命中高亮范围(Range 或 UTF-16 偏移,写明);
   按相关度或时间排序(给出选项);支持分页。
3. 查询处理:去首尾空白;中英混合;英文大小写不敏感;单字查询有结果上限(如 200 条)与性能说明;
   转义 FTS 特殊字符,不得因用户输入「"」「*」「-」等导致 SQL 错误。
4. 简繁:若 B-4 已完成,存储的是简体;查询时也对关键词做简繁统一(可依赖本包内的轻量实现,
   或接受调用方传入已归一化的关键词,二选一并写明;不得依赖 ScribeASR)。

验收:
- 搜「会议纪要」命中包含该词的片段;搜单字有结果且受上限约束;中英混合「Q3 预算」命中;
- 高亮范围正确(多处命中、中英混合);特殊字符不报错;分页正确;
- 迁移测试:v1 数据库(含数据)迁移到最新后搜索可用;
- 性能:插入 1 万条片段后,常见查询耗时记录在回复中(实测);
- 全部既有测试通过;依赖检查通过。
回复:变更文件、方案选择与理由、验证结果(含耗时)、已知限制。
```

## D-4 · Agent-D · 导出

```
你是 Scribe 项目的 Agent-D。D-3 验收后开始。
任务:D-4 导出 TXT / Markdown / SRT / VTT / JSON
范围:只修改 Packages/ScribeStorage/(导出器放在本包,输入为 SessionRecord + [Segment],不依赖 UI)。

输出:
1. Exporter 协议与 5 个实现;统一入口 export(session:, segments:, format:, options:) -> Data(UTF-8)。
2. 选项:是否显示说话人(默认「我」/「对方」,文案可传入)、是否显示时间戳、相邻同说话人片段是否合并。
3. 格式要求:
   - TXT / Markdown:标题、开始时间(本地时区,传入 TimeZone 与 Locale)、时长;Markdown 用列表或段落,
     特殊字符转义;
   - SRT:序号从 1 开始,时间格式 HH:MM:SS,mmm,块之间空行;
   - VTT:WEBVTT 头,时间格式 HH:MM:SS.mmm;
   - 字幕拆行:单行最长字数(默认 20 个中文字符,可配置),单条字幕最长时长(默认 7 秒),
     长片段按标点优先拆分,时间按字数比例分配;
   - JSON:含 schemaVersion、session、segments(字段与 Segment 一致,时间为秒),键名稳定。
4. 只导出 isFinal == true 的片段,按 start 排序;空会话导出合法的空文件(各格式的最小合法内容)。
5. 写文件由调用方负责(App 用 NSSavePanel),本包不做 UI。

验收:
- 每种格式的快照测试(固定输入,输出与预期文件逐字节一致,预期文件放 Tests 资源);
- SRT / VTT 时间格式反向解析校验(解析回秒,与原值误差 ≤ 1 ms);超过 1 小时、跨 0 点不出错;
- 拆行规则测试(长句、无标点、中英混合);空会话;特殊字符转义;
- 全部既有测试通过;依赖检查通过。
回复:变更文件、验证结果、已知限制。
```

## E-2 · Agent-E · 摘要 / 待办 / 翻译

```
你是 Scribe 项目的 Agent-E。
先阅读 Scribe-Agent分工文档.md 4.6 节、Docs/ARCHITECTURE.md(E-1、D-1、D-2 验收记录)。
任务:E-2 摘要、待办、翻译;长会议分块汇总
范围:只修改 Packages/ScribeAI/。不得依赖 ScribeStorage(输入为 [Segment] 与可选的 SessionRecord,
摘要的保存由 App 层调用 Storage 完成)。

输出:
1. TranscriptFormatter:把 [Segment] 格式化为带说话人与时间的文本(如「[00:12:30] 对方:……」),
   只使用 isFinal == true 的片段;估算 token 数(中文可按字符近似,方法写进注释)。
2. 分块:按 token 预算切块(默认值可配置,考虑模型上下文与输出预留),块边界对齐片段、不切断句子,
   相邻块可有少量重叠。
3. 功能(都用 E-1 的 LLMClient,可注入 MockLLMClient):
   - summarize:map-reduce,每块生成要点,再汇总为最终摘要(标题、要点、结论);
   - extractActionItems:待办列表,每条含内容、负责人(若能识别)、截止时间(若提到)、
     来源时间戳(对应片段的 start,可跳转);
   - translate(segments:, to:):逐片段翻译,结果保持与原片段 id 一一对应;分批请求,缺失或错位时重试或标记。
4. 输出格式:要求模型返回 JSON;实现容错解析(去除 ```json 包裹、尾随文本、单引号等常见问题);
   解析失败重试一次(附错误提示),仍失败返回明确错误,不得静默丢弃。
5. 提示词:集中放在 Prompts 中,带版本号(如 summary.v1),结果中记录所用提示词版本。
6. 取消与进度:长会议处理可取消;通过 AsyncStream 报告进度(第 n / 总 m 块)。
7. 隐私:只发送文字;日志不记录正文;未启用 LLM 时直接报错(E-1 的 isEnabled)。

验收(MockLLMClient,不访问网络):
- 2 小时会议(构造约 1.5 万条或等量文本)能分块并汇总,块数与边界正确;
- 待办的来源时间戳对应正确片段;翻译 id 对应、缺失重试;
- JSON 容错:包裹、尾随文本、字段缺失、完全无效(重试一次后报错);
- 取消中途停止;进度事件有序;
- E-1 测试仍通过;swift test 通过;依赖检查通过。
回复:变更文件、验证结果、提示词版本、已知限制。
```

## E-3 · Agent-E · 标点补全与口癖清理

```
你是 Scribe 项目的 Agent-E。E-2 验收后开始。
任务:E-3 文本清理(可选功能,默认关闭)
范围:只修改 Packages/ScribeAI/。

输出:
1. TranscriptCleaner:对 final 片段做标点补全与口癖清理(「嗯」「那个」「就是说」等),
   可选本地规则(不调用 LLM)与 LLM 两种模式;LLM 模式复用 E-1 / E-2 的客户端与 JSON 容错。
2. 回退保护:清理后与原文差异过大(编辑距离比例 > 30%,可配置)、数字或英文内容发生变化、
   长度变化异常时,回退为原文并记录原因。
3. 保留原文:结果同时包含 originalText 与 cleanedText、片段 id、是否回退及原因;不修改 Segment 本身
   (如需在 ScribeCore 中增加字段,提出变更请求)。
4. 批量处理与取消;只发送文字;日志不记录正文;默认关闭。

验收:
- 对照样例集(不少于 20 组,覆盖口癖、缺标点、中英混合、数字):清理后不改变语义(以样例期望为准);
- 回退保护各条件都有测试;LLM 返回异常时回退原文;
- 全部既有测试通过;依赖检查通过。
回复:变更文件、验证结果(附样例对照摘要)、已知限制。
```

---

## E-3 后续 · Agent-E · 本地规则修正(不阻塞,2026-11-25)

```
你是 Scribe 项目的 Agent-E。范围:只修改 Packages/ScribeAI/。
E-3 已验收。LocalDisfluencyCleaner.completeSentencePunctuation 的疑问句判定过宽:
只要句中任意位置出现「谁」「怎么」「什么时候」「多少」「如何」等就补「？」,会把陈述句改成问句,
而安全保护(编辑距离 / 数字 / 英文 / 长度)检测不到这种语气变化。
例:「我不知道谁负责这块」「不管怎么样我们先上线」「等什么时候有空再说」「这个方案如何落地已经定了」
都会被错误补成「？」。
修改:
1. 疑问判定只看句末:以「吗 / 呢 / 吧」结尾,或以疑问短语结尾(如「怎么样」「是不是」「对不对」
   「能不能」「可不可以」「会不会」「多少」「几点」);其余一律补「。」。
2. 无法确定时补「。」而不是「？」(保守原则),在文档注释写明。
3. 新增不少于 8 组反例测试(上面 4 句 + 自行补充),以及原有疑问句样例仍补「？」。
验收:swift test 通过;CleaningSampleDatasetTests 不回退。
```

---

## B-2 后续 · Agent-B · 跨窗口重复修复(2026-11-25)

```
你是 Scribe 项目的 Agent-B。范围:只修改 Packages/ScribeASR/。
实测(9.4 s 合成中文,openai_whisper-tiny,swift run ASRDemo /tmp/long.wav --whisper-only):
  [7.44s - 9.04s] (final: Y) 然后我们主相去
  [9.04s - 9.40s] (final: Y) 我们主相确认
「我们主相」在相邻窗口中重复输出;前一窗口末尾的「去」是被截断的词的错误识别。
原因:重叠区在两个窗口中的识别结果不同,TextOverlapDeduplicator 的精确前后缀匹配失效;
而重叠区的识别结果不同正是常态,不能依赖逐字一致。

修改(按优先级):
1. 窗口末尾不定稿:每个窗口只把 end ≤ 窗口结束 − overlapDuration 的片段输出为 final;
   落在尾部重叠区内的内容不定稿,留给下一个窗口(下一窗口从该位置起识别,并沿用同一 id 继续输出 volatile)。
   会话结束(finish)时最后一个窗口整窗定稿。
2. 时间戳裁剪:若 WhisperKit 1.1.x 支持词级时间戳(DecodingOptions 中的 wordTimestamps,字段名以源码为准),
   下一窗口中 start < 上一个已定稿 final 的 end 的词直接丢弃;不支持或耗时不可接受时说明并跳过此条。
3. 文本兜底改为模糊对齐:在上一 final 的尾部(最多 N 个字符)与新片段的头部之间找最佳重叠,
   允许少量替换(例如每 4 个字允许 1 处不同,或归一化后编辑距离比例 ≤ 0.25),只裁掉对齐成功的部分;
   对齐长度 < 2 个字时不裁剪。阈值可配置,标注「待实测」。

验收:
- 新增测试复现上面的实测序列(替身后端按窗口返回「然后我们主相去」/「我们主相确认」),输出中「我们主相」只出现一次;
- 重叠区识别不同(同音字替换、末字截断、多一个字 / 少一个字)各一组测试;
- 不误删:相邻窗口内容确实不同(无重叠)时不裁剪;
- 第 1 条:尾部重叠区内容不会出现在本窗口的 final 中,会出现在下一窗口;finish 时最后一窗整窗定稿;
- B-3 的 id 稳定性测试仍通过;全部既有测试通过;
- 实测:用同一段 /tmp/long.wav 重跑 ASRDemo,附输出,无重复片段。
回复:变更文件、采用了哪几条及原因、验证结果、已知限制。
```

---

# 第四批任务 · Agent-F · M2 界面(2026-11-25)

> 顺序:F-0 → F-5 → F-4 → F-6(F-0 修复 KI-3,影响手测,优先)(F-4 的摘要与清理入口、F-6 的快捷键都需要 F-5 的设置项)。
> 只修改 App/;工程改动只改 App/project.yml 后重新生成。每段末尾仍附「所有 Agent 通用补充」。
> 与 Agent-B 的「B-2 后续」并行,互不影响;M1 手测(Docs/m1-manual-test.md)中发现的 App 问题会另行派发。

## F-0 · Agent-F · 开发期固定签名 + 授权后重启提示(插在 F-5 之前,2026-11-25)

```
你是 Scribe 项目的 Agent-F。本任务优先于 F-5。
先阅读 Docs/known-issues.md(KI-3)、Packages/ScribeCapture/README.md(权限部分)。
任务:修复 KI-3,并补全 F-3 的「授权后需重启」提示
范围:只修改 App/ 与仓库根 .gitignore(仅追加一行)。工程改动只改 App/project.yml 后重新生成。

背景(已实测):`codesign -dv` 显示 Signature=adhoc、TeamIdentifier=not set。
ad-hoc 签名的 App 由 cdhash 识别,每次重新构建 cdhash 变化,系统把它当成新 App,
屏幕录制授权失效(系统设置里显示已开启,CGPreflightScreenCaptureAccess 仍返回未授权)。

输出:
1. 本地签名配置(不提交个人信息):
   - 新增 App/Signing.xcconfig(提交):默认 CODE_SIGN_IDENTITY = - 、CODE_SIGN_STYLE = Manual、
     DEVELOPMENT_TEAM 为空;末尾 #include? "Signing.local.xcconfig"(可选包含,文件不存在不报错;
     语法以 Xcode 文档为准)。
   - 新增 App/Signing.local.xcconfig.example(提交):示例两种写法——
     A. Apple Development:CODE_SIGN_IDENTITY = Apple Development、CODE_SIGN_STYLE = Automatic、
        DEVELOPMENT_TEAM = <你的 Team ID>;
     B. 自签名证书:CODE_SIGN_IDENTITY = Scribe Dev、CODE_SIGN_STYLE = Manual。
   - .gitignore 追加 App/Signing.local.xcconfig。
   - project.yml:Scribe 与 ScribeTests 两个 target 的 Debug / Release 都使用 Signing.xcconfig
     (configFiles),删除 settings 中写死的 CODE_SIGN_IDENTITY / CODE_SIGN_STYLE。
   - CI 没有本地文件时仍以 ad-hoc 构建;CI 中的 CODE_SIGNING_ALLOWED=NO 保持不变。
   - App/README.md(新增):开发期签名的设置步骤(两种方案各几步)、为什么需要固定签名、
     改签名后需要 tccutil reset ScreenCapture com.scribe.app 并重新授权一次。
2. F-3 引导窗口补全:
   - 屏幕录制在系统设置中开启后,运行中的进程通常仍检测为未授权。引导窗口在用户点击过
     「请求授权」或「打开系统设置」之后,如果 App 重新回到前台而状态仍为未授权,
     显示说明「在系统设置中开启后,需要重新启动 Scribe 才能生效」和「重新启动 Scribe」按钮。
   - 重新启动:启动自身的新实例后退出当前进程(例如用 NSWorkspace.openApplication 配合
     createsNewApplicationInstance,或 /usr/bin/open -n 当前 bundle 路径;以 Apple 文档为准),
     录制中时先确认并正常停止会话(走 AppModel 现有的 stop 路径,保证 D-2 落盘)。
   - 若检测到签名为 ad-hoc(可用 SecCodeCopySigningInformation 读取,失败时忽略),
     在 Debug 构建的引导窗口底部显示一行开发提示:「当前为 ad-hoc 签名,每次重新构建都需要重新授权,
     见 App/README.md」。Release 构建不显示。
   - 文案放 String Catalog。

验收:
- 单元测试:引导视图模型在「已请求过授权 + 回到前台 + 仍未授权」时给出重启提示;未请求过时不提示;
  录制中点击重启会先调用 stop(注入替身,不真正重启进程);ad-hoc 提示只在 DEBUG 编译条件下出现。
- 没有 Signing.local.xcconfig 时:xcodebuild Debug / Release build 成功,test 通过(与 CI 一致)。
- 有 Signing.local.xcconfig 时(由项目负责人手测):codesign -dv 显示非 adhoc 的 Authority;
  授权一次后重新构建并启动,屏幕录制仍为已授权。
- python3 .github/scripts/check_testing_deps.py . 通过。
回复:变更文件、验证结果、已知限制。不要把任何 Team ID、证书名以外的个人信息写进提交的文件。
```

## F-5 · Agent-F · 设置页

```
你是 Scribe 项目的 Agent-F。
先阅读 Scribe-Agent分工文档.md 4.7 节、Docs/ARCHITECTURE.md(B-1、B-4、C-2、C-3、D-1、E-1、E-3 验收记录)。
任务:F-5 设置页
范围:只修改 App/。

输出:
1. SettingsStore(@Observable,@MainActor):所有设置的唯一入口,持久化到 ScribeStorage 的 settings 表
   (D-1 已提供 settingValue / setSettingValue,写入不在主线程);值类型安全(Codable 编码为字符串),
   提供默认值与迁移说明(新增 key 不影响旧库)。F-2 里存在 UserDefaults 的字幕窗设置迁移到这里,
   或说明保留 UserDefaults 的理由(窗口位置这类纯界面状态可以保留)。
2. 设置窗口(SwiftUI Settings 场景),分页:
   - 转写:引擎(自动 / Whisper / AppleSpeech,AppleSpeech 只在 macOS 26 可选;显示 ASRFactory 的
     最近一次 decision 与回退原因);Whisper 模型名;中间推理开关(B-3 enableInterimResults);
     简繁统一开关(B-4);语言(先只提供 zh-CN,结构上允许扩展)。
   - 音频:麦克风设备选择(AVCaptureDevice 列表,对应 ScreenCaptureKitCapture.Configuration.microphoneDeviceID;
     设备拔出时回退系统默认并提示);串音去重开关与相似度阈值(C-3,标注「高级」);
     「我在戴耳机」快捷开关(关闭串音去重)。
   - 字幕:我 / 对方颜色、字号、透明度、保留条数(F-2 的配置项接入)。
   - AI(默认关闭):启用开关、base URL、model、API key、文本清理模式(关闭 / 本地规则 / LLM);
     API key 存 Keychain(Security 框架,kSecClassGenericPassword,service 用 bundle id),
     不写入 settings 表、不进日志;开启前显示说明「开启后文字会发送到你配置的服务,音频不会上传」;
     提供「测试连接」(E-1 complete 一条极短消息),结果显示在原位。
   - 存储:数据库位置(只读显示 + 在 Finder 中显示);保存天数(先只存设置,清理逻辑留给后续任务,
     界面标注「即将支持」不要做假按钮——如未实现则不显示该项)。
   - 快捷键:先只占位结构,F-6 实现。
3. 生效时机:引擎、模型、麦克风等在下一次开始录制时生效(录制中修改时提示);字幕样式立即生效。
4. project.yml 增加 ScribeAI 依赖(AI 页需要)。

验收:
- 单元测试:SettingsStore 读写、默认值、类型错误的旧值回退默认;API key 只进 Keychain(用可注入的
  KeychainStoring 替身验证 settings 表中不含 key);AppleSpeech 在 macOS 15 不可选(注入系统版本);
  修改后下一次 SessionManager 工厂取到新配置。
- xcodebuild Debug / Release build 成功,test 通过;依赖检查通过。
- 手测:设置重启后保留;切换麦克风后新会话使用新设备;AI 测试连接成功与失败两种结果显示。
回复:变更文件、验证结果、已知限制。缺少接口时提出变更请求。
```

## F-4 · Agent-F · 历史、搜索、详情(含摘要 / 清理 / 导出入口)

```
你是 Scribe 项目的 Agent-F。F-5 验收后开始。
先阅读 Docs/ARCHITECTURE.md(D-2、D-3、D-4、E-2、E-3 验收记录),以及 ScribeStorage 中 SearchService、
导出入口、ScribeRepository,ScribeAI 中 MeetingPostProcessor、TranscriptCleaner 的文档注释。
任务:F-4 历史列表、搜索、会话详情
范围:只修改 App/。

输出:
1. 主窗口(从菜单栏「历史」打开,普通窗口,NavigationSplitView):
   - 左栏:会话列表(observeSessionsStream,按开始时间倒序;标题、日期、时长、引擎);
     未正常结束的会话(endedAt == nil)标记「未完成」(D-5 恢复逻辑之后再做,这里只显示);
     重命名、删除(删除可撤销:先从列表移除,5 秒内可撤销,超时再真正删除)。
   - 搜索框:300 ms 防抖调用 SearchService;结果按会话分组,显示命中片段与高亮(D-3 返回的范围,
     注意 UTF-16 偏移与 SwiftUI AttributedString 的转换);点击结果打开对应会话并滚动到该片段。
   - 右栏:会话详情,片段列表(我 / 对方颜色与字幕设置一致,显示时间戳);点击时间戳高亮该片段
     (D-6 保存音频之前不做播放,不要做假的播放按钮)。
2. 性能:1 万条片段的会话滚动流畅(LazyVStack / List,按需加载;给出实测或 Instruments 说明)。
3. 导出:详情页工具栏「导出」→ 选择格式与选项(D-4 的 ExportOptions)→ NSSavePanel 保存;
   导出在后台执行,失败原位提示。
4. 摘要与清理(只在 F-5 中启用 AI 后显示):
   - 「生成摘要」:调用 MeetingPostProcessor.summarize,显示进度(第 n / m 块)、可取消;
     完成后写回 SessionRecord.summary(Repository.saveSession),详情页顶部展示摘要与待办,
     待办的来源时间戳可点击跳转到对应片段;
   - 「翻译」:选择目标语言,结果按片段 id 并排显示,不写库(先只做展示);
   - 「清理文本」:按 F-5 的清理模式调用 TranscriptCleaner,并排显示原文与清理结果,
     回退的片段标注原因;不修改数据库中的原始片段。
   - 发送前确认对话框:说明将发送的文字范围与目标服务(base URL 的 host),用户确认后才发送。
5. 空状态与错误:无会话、无搜索结果、数据库打开失败都有明确文案;文案放 String Catalog。

验收:
- 单元测试(视图模型层,注入 Repository / SearchService / MeetingPostProcessor 替身或内存数据库):
  列表随数据库变化更新;搜索防抖(测试时钟)与高亮范围转换;删除与撤销;
  导出调用参数正确;摘要进度、取消、写回 summary;AI 未启用时不显示入口;发送前必须确认。
- xcodebuild Debug / Release build 成功,test 通过;依赖检查通过。
- 手测:插入 1 万条片段的测试会话(可提供 Debug 菜单项生成)滚动流畅;搜「会议纪要」能定位;
  导出 SRT 在播放器中可加载;配置本地 Ollama 或其他兼容服务后摘要可生成(没有服务时写「未实测」)。
回复:变更文件、验证结果(含性能结论)、已知限制。
```

## F-6 · Agent-F · 全局快捷键

```
你是 Scribe 项目的 Agent-F。F-4 验收后开始。
任务:F-6 全局快捷键
范围:只修改 App/。不得引入第三方快捷键库(AGENTS.md 第 1 节白名单)。

输出:
1. 动作:开始 / 停止录制、暂停 / 继续、显示 / 隐藏字幕窗、切换字幕窗点击穿透。
2. 实现:优先使用不需要辅助功能权限的系统机制(例如 Carbon 的 RegisterEventHotKey;
   先查 Apple 文档与头文件确认在 macOS 15 / 26 的可用性与签名,不要凭记忆);
   若改用 NSEvent 全局监听,说明为何需要辅助功能权限并接入 F-3 的引导窗口。
   在回复中写明所选方案与理由。
3. 默认组合键:选择不与系统和常见应用冲突的组合(给出列表与理由);在 F-5 的快捷键页可自定义
   (录制按键的输入控件)、清除、恢复默认;注册失败(被占用)时原位提示,不静默失败。
4. 持久化到 SettingsStore;App 在后台(无前台窗口、仅菜单栏)时快捷键可用。
5. 快捷键触发的动作与菜单栏按钮走同一条 AppModel 路径(状态检查、权限检查一致)。

验收:
- 单元测试:按键组合编码 / 解码与持久化;冲突检测;动作分发到 AppModel(注入替身,不注册真实热键)。
- xcodebuild Debug / Release build 成功,test 通过;依赖检查通过。
- 手测:其他 App 在前台时快捷键能开始 / 停止录制、显示 / 隐藏字幕窗;自定义后重启仍生效;
  设置与已有系统快捷键相同的组合时有提示。
回复:变更文件、方案与理由、验证结果、已知限制。
```

---

## KI-5 修复 · Agent-B · AppleSpeechTranscriber 输入停滞(优先,2026-11-25)

```
你是 Scribe 项目的 Agent-B。本任务优先于其他未开始的任务。
先阅读 Docs/known-issues.md(KI-5)。范围:只修改 Packages/ScribeASR/。

实测(macOS 26,AppleSpeech,App 内录制):
- 18:28:08 起,DefaultAppleSpeechRunner 每 2 秒记录一次
  "AnalyzerInput buffer dropped due to backpressure"(日志限频,实际是持续丢弃),持续约 77 秒;
- 随后 AppModel 记录 "Remote track stopped: <private>",该路本次会话不再出字。
用户看到的现象:语速稍快时识别变差,有时没有文字。

分析:
1. AnalyzerInput 流(上限 1000)被持续写满,说明 SpeechAnalyzer 已停止或几乎停止消费输入。
2. 输入循环(for await timedBuffer in bufferStream)不检查 analyzerTask / resultTask 的状态,
   分析器失败后仍持续 yield,错误要等输入流结束才通过 `try await analyzerTask.value` 上报。
3. 每个 buffer 都按采集 hostTime 设置 bufferStartTime。音频经过采集端重采样和引擎内转换,
   帧数有舍入误差,mic 回调抖动最大约 48 ms(Docs/capture-notes.md),相邻 buffer 可能重叠或倒退。
   SpeechAnalyzer 要求输入不得与之前的输入重叠或早于它,这是分析器失败的最可能原因。

修改:
1. 时间轴:新增纯值类型 AnalyzerTimeline(可单元测试),负责计算每个 buffer 的起始时间:
   - 第一个 buffer 使用相对 sessionOrigin 的时间;之后默认连续(按已送入的样本数累加,
     不传 bufferStartTime 或传累加值,以 SDK 行为为准并在注释写明);
   - 只有当采集 hostTime 比累加时间晚出超过阈值(默认 0.2 s,例如暂停恢复或上游丢弃)时才重新定位,
     且重新定位的时间必须 ≥ 当前累加的结束时间(只允许出现间隙,绝不重叠或倒退);
   - 记录重新定位次数(可观测)。
2. 失败立即可见:analyzerTask 或 resultTask 结束(正常或出错)时,立即停止输入循环、
   关闭输入流,并以 ScribeError 结束 segments(保留错误原因)。不得出现「分析器已停、输入仍在写」。
3. 自动恢复(该路不再永久停止):分析器运行期失败时,在同一个 AppleSpeechTranscriber 实例内
   重建 SpeechAnalyzer 与 SpeechTranscriber 模块后继续(最多重试 3 次,间隔递增,可配置);
   重建期间到达的音频按上限缓冲,超出时丢弃最旧的;重试耗尽后才以错误结束 segments。
   每次重建用 os.Logger 记录原因;segment id 不复用旧 id。
4. 日志:错误描述以 privacy: .public 记录(只含错误类型 / 描述,不含转写文本,符合 AGENTS.md §1-10),
   便于定位;丢弃日志改为汇总(每 2 秒:丢弃条数、对应音频时长)。
5. 性能核查:确认 analyzer 的结果消费不被下游阻塞(segmentSink 只做 yield);
   确认 AudioConverter 每个 buffer 的转换不在热路径上做重分配(必要时复用输出缓冲)。
   在回复中说明实测单路 RTF 或每秒处理的 buffer 数(未实测写「未实测」)。

验收:
- AnalyzerTimeline 单元测试:连续输入时间严格单调且无重叠;带抖动(±50 ms)的 hostTime 不导致重叠;
  长间隙(暂停 3 秒)正确重新定位;上游丢弃造成的间隙只产生间隙不产生重叠;累计 1 小时误差有界。
- 用注入的 AppleSpeechRunnerProtocol 替身:分析器中途失败 → 输入立即停止写入、自动重建并继续输出;
  连续失败 3 次 → segments 以 ScribeError 结束,消费者不挂起。
- 全部既有测试通过;依赖检查通过。
- 手测(项目负责人):App 内用 AppleSpeech 连续录制 5 分钟(含语速较快的段落),
  日志中不再持续出现 backpressure;两路都不中途停止。手测命令:
  log show --last 10m --info --predicate 'subsystem BEGINSWITH "com.scribe"' | grep -Ei "dropped|error|rebuild|reanchor|stopped"
回复:变更文件、验证结果、SDK 中 bufferStartTime 的实际行为结论、已知限制。
```

---

## KI-6 修复 · Agent-D + Agent-F · 第二次录制起片段不落盘(优先,2026-11-25)

> 两个 Agent 各做一段,Agent-D 先做,Agent-F 在其验收后接入。

### Agent-D(只修改 Packages/ScribeStorage/)

```
你是 Scribe 项目的 Agent-D。先阅读 Docs/known-issues.md(KI-6)。
实测日志(App 内同一次启动、多次录制):
  [com.scribe.storage:SessionRecorder] Attempted to record segment after session has ended. Ignored.
反复出现,第二次起的会话 final 片段全部没有写入数据库。
原因:SessionRecorder 的 isEnded 在 end() 后永远为 true;activeSession 在 end() 后也不清空,
因此同一个实例无法开始第二个会话,begin() 会抛「already has an active session」。

修改:
1. 明确生命周期,二选一并写进文档注释:
   A. 可复用:end() 冲刷完成后清空 activeSession、pendingSegments、失败积压,重置 isEnded;
      再次 begin() 开始新会话;指标(metrics)按会话重置或提供累计 + 本次两套;
   B. 一次性:保持一个实例只服务一个会话,end() 后任何 begin() 都抛出明确错误,
      并提供 SessionRecorderFactory / 便捷静态方法供 App 每次录制新建实例。
   推荐 A(与 SessionManager 的一次性约定不同是因为 Recorder 持有数据库连接,复用更自然),
   若选 B 说明理由。
2. record() 在没有活跃会话时(未 begin 或已 end)的行为:忽略并计数,日志限频(例如每个会话只记一次 + 汇总条数),
   不再每条片段打一行。
3. begin() 在已有活跃会话时:若该会话已 end 但尚未清理,自动完成清理后开始新会话(方案 A);
   否则抛出错误,错误描述 privacy: .public。

验收(临时目录数据库):
- 同一个 recorder 连续 begin → record × N → end 三次,三个会话的片段都完整落盘、endedAt 都正确;
- end 正在冲刷时立即 begin 新会话:新旧会话的片段不串;
- 未 begin 时 record 被忽略且只产生一条日志;
- 既有测试全部通过;依赖检查通过。
回复:变更文件、选择的方案与理由、验证结果。
```

### Agent-F(只修改 App/,Agent-D 验收后)

```
你是 Scribe 项目的 Agent-F。先阅读 Docs/known-issues.md(KI-6)与 Agent-D 本次修改的 SessionRecorder 文档注释。
修改:
1. 按 Agent-D 选定的生命周期接入:方案 A 则继续复用同一个实例;方案 B 则每次开始录制时新建 recorder。
2. AppModel 中 recorder.begin 的错误不得静默吞掉:用 os.Logger(privacy: .public)记录,
   并在菜单中提示「本次录制未能保存到历史」(不中断转写)。
3. 开始录制前等待上一次会话的 end 落盘完成(已有 enqueuePersistence 串行队列,确认 begin 排在上一次 end 之后),
   并有测试覆盖「停止后立即开始」。
验收:
- 单元测试:同一个 AppModel 连续三次 开始 → 推送 final → 停止,替身 recorder 收到三组完整的 begin / record / end;
  begin 失败时出现提示且转写继续;
- xcodebuild Debug / Release build 成功,test 通过;依赖检查通过;
- 手测(项目负责人):同一次启动录制三次,数据库中三个会话都有片段:
  sqlite3 ~/Library/Application\ Support/Scribe/scribe.sqlite \
    "select s.title, count(g.id) from sessions s left join segments g on g.session_id = s.id group by s.id order by s.started_at desc limit 5;"
回复:变更文件、验证结果、已知限制。
```

---

# 第五批任务(2026-11-25)

> 并行:Agent-B(KI-1)、Agent-E(KI-2,即「E-3 后续」)、Agent-D(D-5 存储部分 → Agent-F 接入)、
> Agent-A(A-4)、Agent-G(G-1 → G-2 → G-3 → G-4)。AGENTS.md 第 1 节已新增第 13–17 条,开工前必读。
> 每段末尾仍附「所有 Agent 通用补充」。

## KI-1 · Agent-B · Whisper 窗口尾部不定稿

```
你是 Scribe 项目的 Agent-B。先阅读 Docs/known-issues.md(KI-1)与本文件「B-2 后续」。
范围:只修改 Packages/ScribeASR/。
现状:B-2 后续已实现模糊对齐与词级时间戳裁剪,但「窗口尾部重叠区不定稿」(B-2 后续第 1 条)未实现,
相邻窗口在交界处仍可能重复或截断(语速越快越明显)。
修改:实现 B-2 后续第 1 条——每个窗口只把 end ≤ 窗口结束 − overlapDuration 的片段定稿为 final;
尾部重叠区内容留给下一窗口,并以同一 id 继续输出 volatile(若启用中间推理);finish 时最后一窗整窗定稿。
与已有的模糊对齐、词级时间戳裁剪共存:先按时间不定稿,再做文本兜底。
验收:B-2 后续中列出的全部测试(含实测序列「然后我们主相去 / 我们主相确认」)通过;
新增:尾部内容不出现在本窗口 final、出现在下一窗口;finish 整窗定稿;B-3 id 稳定性测试仍通过。
实测:say 生成的 /tmp/long.wav 与一段 1 分钟以上中文音频各跑一次 ASRDemo --whisper-only,附输出,无重复句。
回复:变更文件、验证结果(附 ASRDemo 输出)、已知限制。
```

## KI-2 · Agent-E · 句末疑问判定

见本文件「E-3 后续」一节,原样执行。

## D-5 · Agent-D → Agent-F · 崩溃恢复

### Agent-D(只修改 Packages/ScribeStorage/)

```
你是 Scribe 项目的 Agent-D。先阅读 Docs/ARCHITECTURE.md(D-2、KI-6 记录)与 SessionRecorder 文档注释。
任务:D-5 崩溃恢复(存储部分)
背景:SessionRecorder.begin 立即插入 endedAt == nil 的会话;进程被强杀后该会话保持 endedAt == nil。
输出:
1. Repository 增加 async 查询 fetchUnfinishedSessions(excluding activeSessionId: UUID?):
   返回 endedAt == nil 的会话及其片段数、最后一个片段的 end(用于估算时长)。
2. 恢复操作(async,单事务):
   - recover(sessionId:):把 endedAt 设为「startedAt + 最后片段 end」(无片段时为 startedAt),标题追加「(已恢复)」;
   - discard(sessionId:):删除会话(级联删除片段);
   - 无片段的未完成会话提供 cleanupEmptyUnfinishedSessions():直接删除,返回删除条数。
3. 迁移:如需索引(ended_at)以加速查询,追加新迁移,不修改已有迁移。
4. 注意:正在录制的会话也是 endedAt == nil,查询必须能排除当前活跃会话。
验收:临时目录数据库测试——模拟强杀(begin + 若干 record 后丢弃 recorder,重新打开数据库)后能查到该会话及片段数;
recover 后 endedAt 正确、片段保留;discard 级联删除;排除活跃会话;空会话清理;全部既有测试通过;依赖检查通过。
回复:变更文件、验证结果、已知限制。
```

### Agent-F(只修改 App/,Agent-D 验收后)

```
你是 Scribe 项目的 Agent-F。先阅读 AGENTS.md 第 1 节第 14、16 条与 Agent-D 本次新增的接口。
任务:D-5 崩溃恢复(界面部分)
输出:
1. App 启动后(权限检查之后、开始任何录制之前)在后台调用 cleanupEmptyUnfinishedSessions 与
   fetchUnfinishedSessions;有结果时显示恢复提示(菜单栏横幅 + 历史窗口顶部提示条):
   「发现 N 个未正常结束的会话」,操作:恢复全部 / 逐个查看 / 删除。
2. 逐个查看:在历史窗口中打开该会话详情(F-4 已支持),提供「恢复」「删除」按钮;
   F-4 中「未完成」标记的会话同样提供这两个操作。删除可撤销(沿用 F-4 的 5 秒撤销)。
3. 正在录制时不得把当前会话当作未完成会话(传入 activeSessionId)。
4. 测试宿主中不得触碰真实数据库(AGENTS.md 第 14 条,已有 RuntimeEnvironment)。
验收:视图模型单元测试——有 / 无未完成会话时的提示状态;恢复、删除调用正确的接口;录制中排除当前会话;
xcodebuild Debug / Release build 与 test 通过;依赖检查通过。
手测(项目负责人):录制中 pkill -9 Scribe → 重新打开出现恢复提示 → 恢复后历史中可见且有片段。
回复:变更文件、验证结果、已知限制。
```

## A-4 · Agent-A · 按应用过滤

```
你是 Scribe 项目的 Agent-A。先阅读 Packages/ScribeCapture/README.md 与 Docs/capture-notes.md。
任务:A-4 CaptureFilter.apps(bundleIDs:) 正式实现
范围:只修改 Packages/ScribeCapture/。
现状:makeDefaultStreamFactory 已有按 bundle ID 选取应用的雏形(标注「未实测」),
所选应用未运行时直接抛 deviceUnavailable。
输出:
1. 过滤:使用 SCContentFilter 只包含指定应用的音频(API 以 SDK 头文件为准);
   系统声音只来自这些应用,麦克风不受影响。
2. 应用列表:提供 async 方法列出当前可共享的应用(名称、bundle ID、图标可选),供设置页选择;
   内置常见会议软件的 bundle ID 预设(腾讯会议、Zoom、Teams、飞书、钉钉、Google Chrome / Safari 用于网页会议),
   bundle ID 须查证后填写,无法确认的标注「待确认」。
3. 动态变化:录制中目标应用启动 / 退出 / 重启时,复用 A-1 的重建流程自动更新过滤,发 deviceChanged;
   一个目标应用都没在运行时不抛错,采集保持运行(系统声音一路为静音),并通过 events 发出可识别的状态
   (若需要新增 CaptureEvent case,先提变更请求)。
4. 实测记录:各会议软件的 remote 声音是否只来自该应用、切换应用后的行为,写入 Docs/capture-notes.md(只追加)。
验收:单元测试(注入 streamFactory 与应用列表替身):过滤参数正确;目标应用启动 / 退出触发重建;无目标应用时不抛错;
既有 39 测试通过;依赖检查通过。手测:CaptureDemo 增加 --apps 参数,播放 Chrome 视频同时运行另一个发声应用,只有目标应用的声音被采集。
回复:变更文件、验证结果、bundle ID 查证来源、已知限制。App 设置页的接入由 Agent-F 另行完成。
```

## G-1 ~ G-4 · Agent-G · 发布脚本(证书配置留空)

```
你是 Scribe 项目的 Agent-G。先阅读 AGENTS.md(第 1 节第 15 条、第 2 节)、App/README.md、
App/Signing.xcconfig、App/Resources/Scribe.entitlements、Scribe-Agent分工文档.md 4.8 节。
范围:只修改 Scripts/ 与 Release/(两个目录由你创建)。不得修改 App/ 与 Packages/;需要改工程设置时提出变更请求。

重要前提:Developer ID Application 证书与 notarytool 公证需要付费 Apple Developer Program 会员;
项目负责人目前只有 Apple Development 证书。所有凭据相关配置留空,由本地不提交的配置文件提供;
无法实测的步骤标注「未实测」,不得编造输出。

输出:
1. Scripts/release.env.example(提交)+ Scripts/release.env(不提交,加入 .gitignore 的申请写在回复中):
   DEVELOPER_ID_APPLICATION、TEAM_ID、NOTARY_PROFILE(xcrun notarytool store-credentials 保存的钥匙串配置名)、
   SPARKLE_KEY_ACCOUNT、APPCAST_URL、DOWNLOAD_URL_PREFIX 等,全部为空占位。
2. G-1 Scripts/build.sh:xcodebuild archive(Release)→ exportArchive(developer-id,ExportOptions.plist 由脚本生成)
   → 校验 Hardened Runtime、entitlements(只应有 audio-input)、codesign --verify --deep --strict;
   未配置证书时给出明确提示并退出,不静默降级为 ad-hoc。
3. G-2 Scripts/notarize.sh:notarytool submit --wait,失败自动拉取 notarytool log;stapler staple / validate;
   spctl --assess --type execute -vv;全部输出存 Release/logs/。
4. G-3 Scripts/make-dmg.sh:只用系统工具(hdiutil),含 /Applications 快捷方式;DMG 签名、公证、staple。
5. G-4 Sparkle 2:Sparkle 是白名单依赖,但集成需改 App/(SPUStandardUpdaterController、Info.plist 的
   SUFeedURL / SUPublicEDKey)——这部分写成变更请求与补丁说明交给 Agent-F,本任务只做:
   Scripts/appcast.sh(调用 Sparkle 的 generate_appcast,工具路径可配置)、EdDSA 密钥生成与备份说明
   (私钥只在钥匙串,绝不进仓库)、Release/appcast 模板。Sparkle 版本先查最新稳定版,不要凭记忆。
6. Release/CHECKLIST.md:从零发布一版的步骤清单(版本号更新、构建、公证、DMG、appcast、上传、回滚)。
7. 所有脚本:set -euo pipefail;--dry-run 打印将执行的命令;shellcheck 无警告(若本机无 shellcheck,注明)。

验收:在未配置证书的机器上,每个脚本 --dry-run 能正确打印步骤,真实运行时给出清晰的缺少配置提示并以非零退出;
build.sh 在只有 Apple Development 证书时能完成 archive 与本地校验步骤(export 为 developer-id 会失败,
需明确提示原因);提供 Release/CHECKLIST.md。
回复:变更文件、每个脚本的 dry-run 输出摘要、未实测项、需要 Agent-F / Agent-0 处理的变更请求(.gitignore、Sparkle 集成)。
```

---

## A-4 接入 · Agent-F · 按应用过滤设置与提示(2026-11-26)

```
你是 Scribe 项目的 Agent-F。先阅读 AGENTS.md 第 3 节(CaptureEvent.noTargetAppsRunning)、
Packages/ScribeCapture/Sources/ScribeCapture/ShareableApplications.swift、Docs/capture-notes.md(A-4)。
范围:只修改 App/。
输出:
1. 设置 → 音频:「采集范围」——全部系统声音(默认)/ 只采集指定应用。
   指定应用时:列出 AppFilterPreset.meetingPresets(勾选)与 ScreenCaptureKitCapture.availableApplications()
   返回的运行中应用(名称 + 图标,可搜索);选择结果存 SettingsStore(bundle ID 列表),下一次录制生效
   (CaptureFilter.apps(bundleIDs:))。预设中标注「待确认」的 bundle ID 原样显示其备注。
2. 录制中收到 SessionManager.events 的 .noTargetAppsRunning(bundleIDs:):菜单栏与字幕窗显示非错误提示
   「等待目标应用启动:腾讯会议、Zoom…」(按预设名或应用名显示,找不到名称时显示 bundle ID);
   收到 .deviceChanged 且系统声音恢复后提示消失。不得显示为错误、不得结束会话。
3. 测试宿主隔离(AGENTS.md 第 1 节第 14 条):列出运行中应用的调用在测试中用替身。
验收:视图模型单元测试——设置持久化与快照;noTargetAppsRunning 显示提示且会话状态不变;deviceChanged 后提示消失;
xcodebuild Debug / Release build 与 test 通过;依赖检查通过。
手测:只选 Chrome → 开始录制(Chrome 未运行)出现等待提示 → 打开 Chrome 播放视频 → 提示消失并出现对方字幕。
回复:变更文件、验证结果、已知限制。
```

---

# 第六批任务(2026-11-26)

> 并行:Agent-F(Sparkle 接入)、Agent-G(G-5 + appcast 修复)、Agent-B(B-5)、
> D-6 按顺序:Agent-C(音频旁路)→ Agent-D(写文件)→ Agent-F(接入与播放)。
> Agent-F 的两项按顺序做:Sparkle 接入 → D-6 接入。AGENTS.md 第 1 节 13–17 条必读。

## Sparkle 接入 · Agent-F

```
你是 Scribe 项目的 Agent-F。先阅读 Release/SPARKLE.md、Release/CHECKLIST.md、AGENTS.md 第 1 节第 14、15 条。
范围:只修改 App/(工程改动只改 App/project.yml 后重新生成)。
输出:
1. project.yml 增加 Sparkle SwiftPM 依赖(from: "2.10.1",以 SPARKLE.md 为准),只链接到 Scribe target。
2. Info.plist 增加 SUFeedURL、SUPublicEDKey,值为空占位;SUEnableAutomaticChecks 等按 SPARKLE.md 设定。
   公钥与 feed 地址由项目负责人在 G-2 之后填写,不得写入任何临时值。
3. UpdaterController(包装 SPUStandardUpdaterController):
   - SUFeedURL 或 SUPublicEDKey 为空时不启动 updater,菜单中「检查更新」隐藏或禁用并注明「未配置更新源」;
   - 测试宿主中(RuntimeEnvironment.isRunningUnitTests)不创建 updater;
   - 菜单栏增加「检查更新…」;设置 → 通用增加「自动检查更新」开关(存 SettingsStore)。
4. Hardened Runtime / entitlements:先查 Sparkle 2.10.x 文档,确认非沙盒应用是否需要额外 entitlement
   (预期不需要);如需新增,写明理由(AGENTS.md 第 1 节第 15 条)。
5. Sparkle 框架内的 XPC / Autoupdate 等组件的签名由 Scripts/build.sh 校验:确认 build.sh 的
   codesign --verify --deep --strict 能覆盖嵌入的 Sparkle.framework;若 build.sh 需要调整,写成变更请求给 Agent-G。
验收:单元测试——配置为空时 updater 不启动、菜单状态正确;测试宿主不创建 updater;
xcodebuild Debug / Release build 与 test 通过;依赖检查通过;
codesign -dv --verbose=2 build/Build/Products/Release/Scribe.app/Contents/Frameworks/Sparkle.framework 输出正常。
回复:变更文件、验证结果、已知限制(真实更新流程需 G-2 完成后才能端到端验证,写「未实测」)。
```

## G-5 + appcast 修复 · Agent-G

```
你是 Scribe 项目的 Agent-G。范围:Scripts/、Release/、仓库根 README.md(本任务授权)。
1. appcast.sh 修复:SPARKLE_BIN_DIR 为空时不得在整个 DerivedData 中任意搜索(实测选中了其他项目 Maccy 的 Sparkle)。
   - 正式运行:SPARKLE_BIN_DIR 必须显式配置,否则报错退出;
   - 仅 --dry-run 时允许自动查找,且只在 Scribe 自己的构建目录(-derivedDataPath build 或 Scribe-* 的 DerivedData)中查找;
   - 运行前核对 generate_appcast 所属 Sparkle 版本与 App 依赖版本(Package.resolved 中的 Sparkle 版本)一致,不一致报错。
2. G-5 文档:
   - README.md:产品简介、系统要求(macOS 15+;AppleSpeech 需 macOS 26)、安装、首次使用(两项权限)、
     引擎说明、快捷键、导出、开发者构建(指向 App/README.md 与 AGENTS.md);
   - Release/PRIVACY.md:默认完全离线,音频不上传;本地存储位置(数据库、可选音频);
     开启 AI 后哪些文字会发送到用户配置的服务;API key 存 Keychain;日志不含转写文本以外的敏感信息;
   - Release/PERMISSIONS.md:屏幕与系统音频录制、麦克风各自用途;授权后需要重启的说明;
     如何在系统设置中撤销;开发期签名与授权的关系(KI-3);
   - Release/FAQ.md:没有字幕(权限、引擎、采集范围)、对方声音进入「我」(外放与串音去重)、
     繁体输出、Whisper 慢(模型选择)、如何恢复未正常结束的会话。
   所有描述以仓库现有实现为准,未实现的功能不写;引用的设置项名称与 App 界面一致。
验收:appcast.sh 在 SPARKLE_BIN_DIR 为空时正式运行报错、dry-run 只在 Scribe 构建目录中查找;
shellcheck 通过(或注明未安装);文档无未实现功能。
回复:变更文件、验证结果。
```

## B-5 · Agent-B · 热词

```
你是 Scribe 项目的 Agent-B。先阅读 AGENTS.md 第 9 节(SpeechAnalyzer 暂无自定义词汇接口)、
ScribeStorage 的 hotwords 表(word、weight)、ASRConfig.hotwords。范围:只修改 Packages/ScribeASR/。
输出:
1. WhisperEngine:把 ASRConfig.hotwords 作为解码提示(prompt)注入。具体字段以 WhisperKit 1.1.x 源码为准
   (例如 DecodingOptions 的 promptTokens,需用 tokenizer 编码);控制提示长度上限(token 数可配置),
   按 weight 排序截断;热词为空时行为与现在完全一致。注意:提示可能导致模型复读提示内容,
   需要检测并丢弃「输出与提示高度重合」的片段(有测试)。
2. AppleSpeechTranscriber:先查 macOS 26 SDK 头文件,确认 SpeechAnalyzer / SpeechTranscriber 是否有
   上下文词汇能力(例如 AnalysisContext 一类的 API);
   - 有:接入并说明 API 与限制;
   - 没有:不要编造;在文档注释与回复中写明「不支持」,ASRFactoryDecision 或日志中说明热词对该引擎无效。
3. 可选的后处理兜底(默认关闭):对 final 文本做热词近音替换(例如拼音相同或编辑距离 1 的词组替换为热词),
   必须保守:只替换整词、有回退保护(与 E-3 的安全规则一致),并计数可观测。若认为风险过高,说明后不做。
4. 评测:在 0-4 的 ASRBenchmark 中增加热词开关;素材未提供时只交付开关与最小单元测试,不得编造效果数据。
验收:Whisper 提示注入的单元测试(替身后端收到正确的提示参数;空热词无提示;超长截断;复读检测);
Apple 引擎的结论有 SDK 依据;全部既有测试通过;依赖检查通过。
回复:变更文件、Apple 引擎结论与依据、验证结果、已知限制。App 设置页的热词管理由 Agent-F 另行接入。
```

## D-6 · 可选保存音频(三段,按顺序)

### D-6a · Agent-C · 音频旁路(只修改 Packages/ScribeSession/)

```
你是 Scribe 项目的 Agent-C。
背景:AudioCaptureService 的 remoteAudio / micAudio 只允许一个消费者,目前由 SessionManager 的转发 Task 消费,
保存音频需要在不增加消费者的前提下取得两路 buffer。
修改:SessionManager 增加可选的音频旁路(构造器注入),例如
  audioTap: (@Sendable (TimedBuffer, Speaker) -> Void)?
在两路转发 Task 中 feed 之后调用;旁路实现必须非阻塞(只入队),SessionManager 不等待它。
暂停期间采集不输出 buffer,旁路自然收不到;停止流程中旁路的最后调用发生在采集流结束之前。
在文档注释写明:调用线程、所有权(buffer 只读,不得修改)、不得阻塞。
验收:单元测试——旁路收到与转写器相同的 buffer(顺序与 speaker 正确);未注入时行为不变;
旁路实现慢(替身中 sleep)不影响转写与停止;全部既有测试通过。
```

### D-6b · Agent-D · 音频写入(只修改 Packages/ScribeStorage/)

```
你是 Scribe 项目的 Agent-D。D-6a 验收后开始。
输出:AudioArchiveWriter(actor):
1. 每个会话一个目录(Application Support/Scribe/Audio/<sessionId>/),me.m4a 与 remote.m4a 两个单声道 AAC 文件
   (AVAudioFile + AAC 设置,比特率可配置,默认 32–48 kbps 适合语音,给出依据)。
2. 时间轴对齐:两个文件都以 sessionOrigin 为 0 秒;根据 TimedBuffer.hostTime 计算写入位置,
   出现间隙(暂停、上游丢弃、单路晚启动)时补静音,出现重叠时丢弃重叠部分;累计误差有界(参考 ScribeASR 的
   AnalyzerTimeline 思路,但不得依赖 ScribeASR,在本包内实现)。
3. 写入在独立队列 / Task,有界缓冲(积压超过上限丢弃最旧并计数);任何写入失败不影响转写与片段落盘。
4. finish():冲刷并关闭文件,返回目录路径,写入 SessionRecord.audioPath(相对 Application Support 的路径)。
5. 删除会话(discard / F-4 删除)时一并删除音频目录;提供 deleteAudio(sessionId:)。
6. 测试隔离:测试使用临时目录(AGENTS.md 第 1 节第 14 条)。
验收:单元测试——合成 buffer 写入后读回时长正确;两路起始时间不同(remote 晚 0.15 s)时读回对齐误差 ≤ 10 ms;
暂停 3 秒补静音;写入失败不抛给调用方;删除会话删除目录;全部既有测试通过。
```

### D-6c · Agent-F · 接入与播放(只修改 App/,D-6b 验收后)

```
你是 Scribe 项目的 Agent-F。
1. 设置 → 存储:「保存录音」开关(默认关闭),说明「音频只保存在本机」与占用估算(按比特率每小时约多少 MB);
   显示音频目录并可在 Finder 中显示。
2. 开启时:每次录制创建 AudioArchiveWriter,经 SessionManager 的 audioTap 写入;会话结束时 finish 并更新 audioPath;
   关闭时不创建 writer、不产生文件。
3. 历史详情:有音频的会话显示播放控件(AVAudioPlayer 或 AVPlayer,两路可切换或混合播放,说明选择);
   点击片段时间戳跳转到对应位置播放;正在播放的片段高亮。无音频的会话不显示播放控件(不做假按钮)。
4. 删除会话时一并删除音频;D-5 恢复的会话若音频文件不完整,能播放已有部分或提示不可用。
5. 测试宿主隔离。
验收:视图模型单元测试——开关关闭不创建 writer;开启时 audioPath 写回;时间戳跳转计算正确;删除联动;
xcodebuild Debug / Release build 与 test 通过;依赖检查通过。
手测:开启保存录音录制 1 分钟 → 详情页播放,点击片段时间戳跳到对应语句;删除会话后音频目录消失。
```

## D-6b 修订 · Agent-D · 音频归档时间轴(2026-11-26,Agent-0 验收不通过后追加)

```
你是 Scribe 项目的 Agent-D。任务:D-6b 修订(只修改 Packages/ScribeStorage/)。
问题:AudioArchiveTimeline 对每个 buffer 都按 hostTime 判定,gapThreshold / jitterTolerance 默认 20 ms;
Docs/capture-notes.md 记录 mic 回调抖动最大约 48 ms,正常连续音频会被反复「裁剪真实样本 + 插入静音」,
导致 m4a 断字与咔哒声(对齐指标正常但内容受损)。
修改(对齐 ScribeASR AnalyzerTimeline / KI-5 的做法,在本包内实现):
1. 首个 buffer 按 hostTime 相对 sessionOrigin 定位(早于 origin 的部分裁掉,晚于 origin 则补静音,保证晚启动对齐);
2. 之后默认按已写入样本数连续拼接,不看 hostTime;
3. 只有 hostTime 比累加末尾晚出超过 reanchorThreshold(默认 0.2 s,可配置)时才重新定位并补静音(暂停、上游丢弃);
4. 偏早(hostTime < 累加末尾)一律不裁剪真实样本、不倒退,只记录偏差统计;仅当累计偏早超过 driftLimit(默认 0.5 s,可配置)
   时才裁剪,并记日志(privacy: .public,限频)。这是对时钟漂移的兜底,正常情况下不应触发;
5. 指标增加:重新定位次数、最大正 / 负偏差。
验收(新增测试,保留原 6 项):
- hostTime 带 ±50 ms 随机抖动的 10 分钟连续输入:不补静音、不丢样本,写入帧数 == 输入帧数;
- remote 晚 0.15 s 启动:对齐误差 ≤ 10 ms(仍通过);
- 暂停 3 s:补静音且误差 ≤ 10 ms;
- 上游丢弃 0.5 s:补静音;
- 2 小时累计误差有界;全部既有测试通过;依赖检查通过。
回复:变更文件、验证结果(swift test 汇总行)、已知限制。
```

## D-6c 补充(2026-11-26,随 D-6c 一并转发给 Agent-F)

```
在原 D-6c 提示词基础上补充:
6. 接口:使用 ScribeStorage 的 AudioArchiveWriter(audioTap 属性可直接传给 SessionManager(audioTap:));
   会话结束用 finish(updating:in:) 写回 audioPath;SessionRecording 的 end 改为传入真实 audioPath(当前固定为 nil)。
7. 设置页占用估算以 AudioArchiveConfiguration 默认 32 kbps 为准:两路合计约 28.8 MB / 小时。
8. 文档(本任务授权修改):Release/PRIVACY.md 第 2 节「当前版本不保存录音」改为按开关如实说明(默认关闭、
   目录 ~/Library/Application Support/Scribe/Audio/<sessionId>/、me.m4a / remote.m4a、删除会话一并删除);
   Release/FAQ.md 如涉及同步更新。
9. 生命周期:AudioArchiveWriter.audioTap 内部弱引用 writer,AppModel 必须在整个会话期间强持有 writer;
   顺序为 SessionManager.stop() 完成 → writer.finish(updating:in:) → recorder.end(endedAt:audioPath:),有测试覆盖。
```

## D-6c 修订 · Agent-F · 音频起点竞态(2026-11-27,Agent-0 验收不通过后追加)

```
你是 Scribe 项目的 Agent-F。任务:D-6c 修订(只修改 App/)。
问题:AppModel 在 `try await manager.start(...)` 返回后才调用 `archiveWriter?.setSessionOrigin(origin)`;
但 SessionManager.start 内部已启动音频转发 Task,audioTap 可能先于 setSessionOrigin 送达 buffer。
AudioArchiveWriter 写入 Task 处理首块时若 origin 仍为 nil,会用 `resolveOrInitializeOrigin(fallbackHostTime:)`
把首块 hostTime 当作起点(两路共享),导致 m4a 的 0 秒比转写片段的 0 秒晚「采集启动延迟」(通常 0.1–0.5 s),
点击时间戳跳转会整体偏移。现有测试用 Mock 时序,发现不了。
修改:在创建 writer 与 SessionManager 之前确定 origin,保证 writer 在任何 buffer 到达前已有起点:
1. AppModel.start() 中先取 `let origin = mach_absolute_time()`(经可注入的时间提供者,便于测试);
2. 用 AudioArchiveWriter 支持初始 origin 的构造方式创建 writer(若工厂签名不支持,扩展 audioArchiveWriterFactory 为 (UUID, UInt64));
3. 构造 SessionManager 时传入 `machTimeProvider: { origin }`,使转写器与 writer 使用同一起点
   (SessionManager.start 只调用一次 machTimeProvider,见源码);tapAwareSessionManagerFactory 需能透传该参数;
4. 删除 start 之后的 setSessionOrigin 调用(或保留为断言:与 manager.sessionOrigin 相等,不等则记日志 privacy: .public)。
验收:
- 单元测试:writer 替身在收到第一个 audioTap 回调时 sessionOrigin 已非 nil,且等于 manager.sessionOrigin;
- 单元测试:模拟采集在 start 返回前即送出 buffer(MockCaptureService 脚本),writer 的 origin 仍等于会话起点;
- 既有 93 项测试通过;xcodebuild Debug / Release build 与 test 通过;依赖检查通过。
手测(负责人):开启保存录音,开始录制后等 3 秒再说话「一二三」,停止后在详情页点击该片段时间戳,
播放应从「一」开始(误差 < 0.3 s)。
回复:变更文件、验证结果(Executed 汇总行)、已知限制。
```

---

# 第七批任务(2026-11-27)

> 只有一项:Agent-F 热词管理设置页(B-5 验收后续)。AGENTS.md 第 1 节 13–17 条必读。

## H-1 · Agent-F · 热词管理设置页与接入

```
你是 Scribe 项目的 Agent-F。先阅读 AGENTS.md 第 1 节第 14 条、
Packages/ScribeStorage/Sources/ScribeStorage/Records/HotwordRecord.swift 与 ScribeRepository 的 Hotwords 方法、
Packages/ScribeASR/Sources/ScribeASR/WhisperHotwordPromptBuilder.swift(WeightedHotword)、
WhisperEngineOptions(weightedHotwords / maxPromptTokens)、ASRFactoryDecision.hotwordsEffectNote。
范围:只修改 App/。不得修改 Packages/;需要接口时提变更请求。

背景(Agent-0 审查发现):
- 现有接口:fetchHotwords / saveHotword / deleteHotword(id:) / deleteHotword(word:),均为同步 throws;
  hotwords 表 word 为 UNIQUE(区分大小写),weight 默认 1.0。
- AppModel.makeSessionManager 中两路 ASRConfig 的 hotwords 固定为 [];
  customWhisperBuilder 内部新建 `WhisperEngineOptions()`,只设置了 enableInterimResults / enableScriptNormalization,
  即使 ASRFactoryOptions 透传了 weightedHotwords / maxPromptTokens,也会在这里被丢掉。本任务必须修正。

输出:
1. 设置 → 转写 新增「热词」分组(或独立「热词」Tab,二选一并说明理由):
   - 列表:词、权重(0.5–3.0,步长 0.5,默认 1.0)、删除;支持添加、编辑权重、批量粘贴(按换行 / 逗号 / 顿号拆分);
   - 校验:去首尾空白、拒绝空串;与已有词按大小写不敏感比较视为重复(提示「已存在」,不写库);
     单词长度上限 32 字符;总数上限 200(超出提示);
   - 说明文字:「热词作为 Whisper 解码提示,最多约 64 个 token 生效,按权重优先保留」;
     当「引擎选择」为 Apple Speech,或自动模式在 macOS 26 选用 Apple Speech 时,显示提示
     「当前引擎为 Apple Speech,热词仅对 Whisper 生效」(以 ASRFactory.defaultEngine 判断,不要自行猜测);
   - 录制中修改时显示「下次开始录制时生效」(沿用 D-6c 的横幅样式)。
2. 数据:新增 HotwordStore(或并入 SettingsStore,说明理由),数据库操作放后台执行,不阻塞主线程;
   测试宿主中使用内存数据库(AGENTS.md §1-14,已有 RuntimeEnvironment)。
3. 接入:
   - SessionConfigurationSnapshot 增加 hotwords: [WeightedHotword](按 weight 降序、同权重按字母序,保证稳定);
   - makeSessionManager:ASRConfig.hotwords 填入词列表;customWhisperBuilder 中
     `whisperOptions.weightedHotwords = snapshot.hotwords`,其余参数沿用 opts 的值(不要再丢掉 ASRFactory 透传的选项);
   - 启动后把 lastASRDecision.hotwordsEffectNote(非 nil 时)显示在「最近一次引擎决策」处。
4. 日志:只记录热词条数与截断条数(privacy: .public),不记录热词内容(热词可能含人名 / 公司名,按敏感信息处理)。

验收:
- 单元测试:增删改与持久化(内存库);大小写不敏感去重;长度 / 数量上限;批量粘贴拆分;
  快照排序稳定;makeSessionManager 生成的 WhisperEngine options.weightedHotwords 与快照一致(可用替身 builder 或检查
  options);热词为空时 ASRConfig.hotwords 为 [] 且 weightedHotwords 为空;Apple 引擎时提示可见;
- xcodebuild Debug / Release build 与 test 通过(当前基线 95 项);依赖检查通过;
- 手测(负责人):Whisper 引擎下添加 3 个专有名词热词,对一段含这些词的录音对比开关前后识别结果(记录在回复,
  无素材写「未实测」);Apple 引擎下提示可见。
回复:变更文件、方案选择理由、验证结果(Executed 汇总行)、已知限制。
```

---

# 第八批任务(2026-11-27):命令行自检,替代大部分手测

> 目标:负责人只跑一条命令 `Scripts/selfcheck.sh`,产出 `SelfCheck/<时间戳>/report.json`,Agent-0 直接读报告验收。
> 顺序:S-1(A)、S-2(B)并行 → S-3(F)→ S-4(G)。AGENTS.md 第 1 节 13–17 条必读。
> 统一约定(所有 S 任务):
> - 报告为 JSON,UTF-8;每个检查项 `{"id": "...", "status": "pass|fail|skip", "value": ..., "threshold": ..., "detail": "..."}`;
>   顶层 `{"tool": "...", "version": 1, "startedAt": "...", "durationSec": ..., "checks": [...]}`;
> - 任一 `fail` 时进程退出码为 1;`skip` 必须写明原因(例如无权限、无素材),不得把未执行写成 pass;
> - 报告与日志不得包含转写全文以外的敏感信息;转写文本只写入报告的 `transcript` 字段,且仅在 `--include-transcript` 时写;
> - 自检不得触碰真实用户数据:数据库、音频目录、UserDefaults 一律使用 `--work-dir` 下的隔离路径(默认 `/tmp/scribe-selfcheck-<pid>`)。
> - `SelfCheck/` 加入 .gitignore(由 Agent-G 在 S-4 中处理)。

## S-1 · Agent-A · CaptureDemo 自检模式(只修改 Packages/ScribeCapture/)

```
你是 Scribe 项目的 Agent-A。先阅读 Docs/agent-prompts.md「第八批任务」顶部统一约定、Docs/capture-notes.md。
任务:S-1 CaptureDemo 增加 `--self-check`。只修改 Packages/ScribeCapture/(CaptureDemo 为主,必要时为库加只读诊断接口)。
参数:--self-check --duration <秒,默认 15> --out-dir <目录> [--apps <bundleID,...>] [--expect-remote] [--expect-mic]
输出:<out-dir>/me.wav、remote.wav(16 kHz 单声道 PCM16,原样写入采集输出,不做时间轴补齐)、capture-report.json。
检查项:
- permission.screenRecording / permission.microphone:实际状态(未授权时其余检查 skip 并写原因);
- stream.mic.buffers / stream.remote.buffers:buffer 数、总帧数、实际采样率;--expect-* 时为 0 判 fail;
- timing.mic.jitter / timing.remote.jitter:相邻 buffer「hostTime 差 − 帧时长」的 p50 / p95 / max(ms)(用于校验 capture-notes 中 48 ms 的结论);
- timing.gaps:超过 200 ms 的间隙次数与最大值;
- levels.mic / levels.remote:RMS 的 max 与非零比例;
- events:期间收到的 CaptureEvent 列表(含 deviceChanged、noTargetAppsRunning 及相对时间);
- duration.wav:写出文件时长与 --duration 的差(±0.5 s 内 pass)。
附加 `--watch-devices <秒>`:只做设备监听,打印每次 deviceChanged 与之后首个 buffer 的恢复耗时(热插拔时负责人只需拔插,结论看报告)。
验收:单元测试覆盖报告生成与抖动统计(用合成 hostTime);既有测试通过;依赖检查通过。
回复:变更文件、在本机运行 `swift run -c release CaptureDemo --self-check --duration 10 --out-dir /tmp/s1 --expect-mic` 的报告摘要、已知限制。
```

## S-2 · Agent-B · ASRDemo 自检模式(只修改 Packages/ScribeASR/)

```
你是 Scribe 项目的 Agent-B。先阅读 Docs/agent-prompts.md「第八批任务」顶部统一约定。
任务:S-2 ASRDemo 增加 `--self-check`。只修改 Packages/ScribeASR/。
参数:--self-check <wav> [--reference <txt>] [--engine apple|whisper|both] [--model <名>] [--hotwords a,b,c] --report <json>
检查项(每个引擎一组):
- engine.decision:ASRFactoryDecision(实际引擎、是否回退、hotwordsEffectNote);
- output.finalCount、output.firstFinalLatencySec(按喂入音频时间计,accelerated 模式下另记墙钟);
- timeline.monotonic:final 片段 start 非递减、start < end、不超出音频时长;
- dedup.adjacentRepeat:相邻 final 的最长公共子串 ≥ 4 字视为重复(KI-1 回归检查),>0 判 fail;
- script.traditional:输出中繁体字数(经 OpenCC 反查),>0 判 fail(B-4 回归);
- volatile.idStable:同 id 的 volatile 最终被 final 替换或撤回,无孤儿;
- accuracy.cer:有 --reference 时用 ASRBenchmark 的 CER 归一化计算,只记录数值不判 fail(阈值待 0-4);
- hotwords.hitRate:有 --hotwords 时统计各热词在输出中出现次数,只记录。
验收:单元测试(替身后端)覆盖各检查项判定;既有测试通过;依赖检查通过。
回复:变更文件、对 /tmp/long.wav 运行 `--engine both` 的报告摘要、已知限制。
```

## S-3 · Agent-F · Scribe.app 无界面自检(只修改 App/,S-1/S-2 无依赖,可并行开工)

```
你是 Scribe 项目的 Agent-F。先阅读 Docs/agent-prompts.md「第八批任务」顶部统一约定、AGENTS.md 第 1 节第 14、16 条。
任务:S-3 Scribe.app 支持启动参数 `--self-check`,走与正式录制**完全相同**的 AppModel 路径(真实 ScreenCaptureKitCapture、
ASRFactory、SessionManager、SessionRecorder、AudioArchiveWriter),验证真实签名与 TCC 下的端到端行为。只修改 App/。
参数:--self-check --work-dir <目录> --duration <秒,默认 20> [--save-audio] [--engine auto|apple|whisper]
      [--apps <bundleID,...>] [--expected-text <txt>] [--include-transcript] [--crash-after <秒>]
      --self-check-recover --work-dir <目录>(强杀后的第二阶段)
行为:
- 隔离:数据库、音频目录、UserDefaults suite、Keychain 全部指向 work-dir / 内存实现;不弹引导窗口、不注册全局热键、
  不显示字幕窗(或在 work-dir 记录其状态);RuntimeEnvironment 新增 isSelfCheck,与 isRunningUnitTests 同等隔离;
- 录制 duration 秒后走正常 stop 流程,等待落盘完成,写 work-dir/app-report.json 后退出(退出码按统一约定);
- --crash-after N:录制 N 秒后自身 `kill(getpid(), SIGKILL)`(模拟强杀,不走任何清理);
- --self-check-recover:启动后执行与正式启动相同的未完成会话检测(D-5),再 recover,写报告后退出。
检查项:
- permission.*:实际状态;未授权直接 fail 并说明(这正是需要人工授权的唯一环节);
- engine.decision:实际引擎与回退原因;
- segments.me.final / segments.remote.final:最终入库的 final 数;--expected-text 时 remote 侧计算 CER(只记录);
- persist.session:sessions 表中该会话存在、ended_at 非空、片段数与内存合并流 final 数一致;
- crosstalk.droppedCount:CrosstalkFilter 丢弃数(外放场景参考);
- audio.files(--save-audio):me.m4a / remote.m4a 存在、可用 AVAudioFile 打开、时长与录制时长差 ≤ 0.5 s;
- audio.alignment(--save-audio):在 remote.m4a 中用能量检测找到首个发声起点,与首个 remote final 片段 start 的差 ≤ 0.3 s;
- recover.*(第二阶段):检测到 1 个未完成会话、片段数 ≥ 1、recover 后 ended_at 非空、(有音频时)audio.playable 记录实际结果(KI-10,只记录);
- delete.cascade:自检末尾删除该会话,验证音频目录被删除。
验收:单元测试覆盖参数解析、隔离路径(绝不落到 ~/Library/Application Support/Scribe)、报告生成;
既有 102 项通过;xcodebuild Debug / Release build 通过;依赖检查通过。
回复:变更文件、本机运行一次 `build/Build/Products/Release/Scribe.app/Contents/MacOS/Scribe --self-check --work-dir /tmp/s3 --duration 15 --save-audio`
(期间用 afplay 播放任意中文音频)的报告摘要、已知限制。
```

## S-4 · Agent-G · 一键自检脚本(只修改 Scripts/ 与 .gitignore,S-1~S-3 验收后)

```
你是 Scribe 项目的 Agent-G。先阅读 Docs/agent-prompts.md「第八批任务」与 S-1~S-3 的参数说明。
任务:S-4 Scripts/selfcheck.sh(本任务授权修改 .gitignore,加入 SelfCheck/)。
流程(set -euo pipefail;每步失败继续执行后续可独立的步骤,最后汇总):
1. 环境:sw_vers、xcodebuild -version、codesign -dv Scribe.app 的 Authority / TeamIdentifier(记录,不含证书私密信息);
2. 构建:Release build(可用 --skip-build 跳过);pkill -x Scribe 并确认退出;
3. 素材:用 `say -v Tingting -o` 生成约 20 秒中文 wav 与对应文本(--sample 可指定自有 wav + txt);
4. 采集:CaptureDemo --self-check(期间后台 afplay 播放素材);
5. 转写:ASRDemo --self-check 素材 --reference 文本 --engine both;
6. App:Scribe --self-check --save-audio --expected-text(期间 afplay 播放素材);
7. 强杀恢复:Scribe --self-check --crash-after 8,确认进程已被杀,再 --self-check-recover;
8. 可选 --speaker-test:不戴耳机外放素材,记录 crosstalk.droppedCount 与 me 侧 final(供 T-16 参考);
9. 汇总:SelfCheck/<时间戳>/ 下保存各报告与 summary.json(各检查 pass/fail/skip 计数)与 summary.txt(一屏可读),
   终端只打印汇总表;退出码:有 fail 为 1。
同时:--dry-run 打印将执行的命令;shellcheck(未安装注明);不在任何位置写入真实用户数据目录。
验收:--dry-run 输出正确;在负责人机器上完整运行一次(负责人执行),summary 无 fail 或 fail 有明确原因。
回复:变更文件、dry-run 输出、已知限制。
```

### 自检覆盖与仍需人工的项目(Agent-0 维护)

| 手测项 | 自检替代 |
|---|---|
| T-1–T-4 权限 | 只能检查「是否已授权」;首次授权弹窗、是否需重启 App 仍需人工一次 |
| T-5–T-8、T-13、T-23、T-37–T-39、T-41 | S-1 / S-2 / S-3 覆盖 |
| T-24–T-26、T-28–T-30 | S-3 --crash-after / --self-check-recover 覆盖 |
| T-16–T-18 外放串音 | S-4 --speaker-test 部分覆盖(需外放环境) |
| T-19–T-20 热插拔 | S-1 --watch-devices 记录恢复耗时,拔插仍需人手 |
| T-33–T-36 按应用过滤 | S-1 / S-3 --apps 部分覆盖(以 afplay 为目标进程) |
| T-9–T-12 窗口 / Space / 全屏、T-14–T-15 会议软件、T-21–T-22 运行中撤权、T-27 长时间、T-40 声道切换、T-43–T-47 设置界面 | 仍需人工,发布前执行 |

## S-1 修订 · Agent-A · 自检判定(2026-11-27,Agent-0 实跑审查后追加)

```
你是 Scribe 项目的 Agent-A。任务:S-1 修订(只修改 Packages/ScribeCapture/)。
负责人实跑 `CaptureDemo --self-check --duration 10 --expect-mic --expect-remote` 得到 11 pass / 0 fail,但有两处判定失真:
1. levels.remote:maxRMS=0、nonZeroRatio=0,却判 pass。--expect-mic / --expect-remote 时,该路
   nonZeroRatio < 0.05 或 maxRMS < 0.001(阈值可配置,写入 threshold)必须 fail,detail 提示「该路全程静音」;
   未指定 --expect-* 时保持只记录。
2. timing.*.jitter 全为 0:统计用的是 TimedBuffer.hostTime,而 SampleBufferConversion 在重采样后按
   「锚点 + 已产出帧数」合成 hostTime,天然连续,无法反映真实回调抖动(capture-notes 中约 48 ms 的结论无法用它校验)。
   改为同时统计两组:
   - timing.*.callbackJitter:SCStream / 麦克风回调收到的原始 CMSampleBuffer 呈现时间(转换前)相邻差 − 帧时长;
   - timing.*.outputJitter:现有输出 hostTime 统计(保留,用于证明下游时间戳连续);
   只读诊断:原始时间戳通过仅在自检时启用的诊断回调取得,不得改变生产路径行为与性能(音频回调线程只做 yield)。
3. 文档:在 Docs/capture-notes.md 追加实测结论(原始回调抖动 p50 / p95 / max、输出时间戳连续性),只追加不改旧内容。
验收:单元测试覆盖「expect 且静音 → fail」「未 expect 静音 → pass 仅记录」;两组抖动统计用合成数据覆盖;
既有测试通过;依赖检查通过。负责人重跑(先 build,播放在采集开始后):
  swift build -c release --product CaptureDemo && ((sleep 2; afplay /tmp/s2.wav) &) && swift run -c release CaptureDemo --self-check --duration 10 --out-dir /tmp/s1 --expect-mic --expect-remote
回复:变更文件、重跑报告摘要、capture-notes 追加内容、已知限制。
```

## S-1 二次修订 · Agent-A · callbackJitter 诊断点选错(2026-11-28,Agent-0 实跑审查后追加)

```
你是 Scribe 项目的 Agent-A。任务:S-1 二次修订(只修改 Packages/ScribeCapture/)。
负责人真机重跑 S-1 修订版,13 pass / 0 fail,但 timing.mic.callbackJitter / timing.remote.callbackJitter
仍为 p50=0.00ms, max=0.00ms(mic)和 max=0.04ms(remote),与 capture-notes 第 4 节记录的「mic 最大约 44–48 ms」
量级不符,本次修订的核心验收点未达成。

根因(已核对源码,ScreenCaptureKitCapture.swift):
- `feedRawSample(_:of:)` 确实由 `SCStreamOutput.stream(_:didOutputSampleBuffer:of:)` 回调队列同步调用,位置正确;
- 但诊断回调 rawHandler 挂在 `makePumpTask` 的后台 `Task.detached` 里,在 `for await sample in raw` 消费之后才触发,
  且取的时间戳是 `SampleBufferConversion.hostTime(of: sample.sampleBuffer)`,即 CMSampleBuffer 自带的 PTS
  (音频驱动按采样时钟连续推算的理论时间戳)。PTS 本身天然均匀,不反映回调被系统调度器实际唤醒的时刻,
  因此无论调度延迟多大,callbackJitter 恒趋近于 0,这正是 capture-notes 第 4 节「mic 最大约 44–48 ms」的来源
  (当时记录的是 `mach_absolute_time() − PTS` 的墙钟到达延迟,不是 PTS 本身的相邻差)。

修改:
1. 在 `SCStreamOutput.stream(_:didOutputSampleBuffer:of:)` 回调函数体内(回调线程,早于 feedRawSample 转发到
   AsyncStream 之前),调用 `mach_absolute_time()` 记录「回调被调用的墙钟时刻」`callbackWallClock`,
   与该 sample 的 PTS 一并通过只读诊断回调上报(新增字段,不改变现有 `feedRawSample` 转发路径与生产性能:
   诊断回调为 nil 时只多一次 `mach_absolute_time()` 调用,开销可忽略;仅 `--self-check` 时非 nil)。
2. CaptureSelfCheck 的 callbackJitter 改为统计两套指标,均写入报告(不要只保留一套):
   - `timing.*.callbackPTSJitter`:相邻 PTS 差 − 帧时长(即本次已有实现,反映驱动打时间戳的均匀性);
   - `timing.*.callbackSchedulingDelay`:`callbackWallClock − PTS` 的相邻差的绝对值分布(p50/p95/max),
     这才是 capture-notes 第 4 节「mic 回调抖动约 48 ms」的量级来源;另给出该值本身(非差值)的 p50/p95/max,
     因为「回调晚于 PTS 多久」比「晚的幅度是否稳定」更直接说明调度抖动。
3. capture-notes.md 第 8 节(S-1 修订追加的内容)不删,但在其后补一段更正说明「callbackJitter 当时统计的是 PTS
   相邻差,未捕捉调度延迟本身;本次(S-1 二次修订)补充 callbackSchedulingDelay 字段」,写明两次结论的区别。
4. 单元测试:合成「PTS 均匀但 wallClock 到达时刻带 48 ms 抖动」的序列,验证 callbackPTSJitter 仍为 0 而
   callbackSchedulingDelay 的 max 能测出约 48 ms,证明两个指标确实区分开。
验收:既有测试 + 新增测试通过;依赖检查通过。
负责人重跑同一条命令,报告中 timing.mic.callbackSchedulingDelay 的 p95/max 应能看到非零、且量级与
capture-notes 原记录的「约 44–48 ms」相近(不要求完全相等,给出实测区间即可;若远小于该量级,说明本机当前
负载较轻,在回复中如实写明「本次实测偏低,原因可能是当前系统负载较低」,不得编造数字凑近 48 ms)。
回复:变更文件、重跑报告摘要(含 callbackSchedulingDelay 实测值)、与原 capture-notes 第 4 节的对比、已知限制。
```

## S-3 排查 · Agent-F · 落盘状态异常与录音对齐超差(2026-11-28,Agent-0 实跑审查后追加)

```
你是 Scribe 项目的 Agent-F。任务:排查并修复(只修改 App/,若需改 Packages/ 先提变更请求)。
负责人真机运行 Scribe --self-check --work-dir /tmp/s3 --duration 15 --save-audio --expected-text <合成文本>
(afplay 延迟 2 秒播放 /tmp/s2.wav,约 3.9 秒中文语音),/tmp/s3/app-report.json 中两项 fail:

1. persist.session fail:endedAtNonNil=false,storedFinalCount=1,inMemoryFinalCount=2。
   已核对 AppSelfCheck.swift 的 runRecordMode:确认是先 `await model.stop()` 再 `await
   model.waitForPendingPersistence()`,之后才读库对比,顺序本身没问题,所以 endedAt 仍为 null 需要查:
   - model.stop() 是否真的等到了 SessionManager 转入 .done 且 endSessionRecording() 执行完;
   - segments.me.final 显示 finalCount=0(本次用 appleSpeech 引擎,只放了系统声音,无麦克风人声输入),
     若 me 侧全程无 segment,是否存在某个收尾分支以“至少一路有 final”为前提、me 侧为空时被跳过的问题;
   - inMemoryMergedFinalCount(2)与 storedFinalCount(1)的差具体是哪一条片段(me 还是 remote)在哪个阶段丢失/未落盘,
     不要停留在用途层面的猜测,实际加日志复现(临时诊断,确认后可保留为限频日志)。
2. audio.alignment fail:remote.m4a 检测到的首个发声起点 1.900s,首个 remote final 的 start 却是 0.210s,
   差 1.690s(阈值 0.30s)。先确认是否为 S-3 自检本身的测试环境问题(afplay 延迟 2s 才开始播放,而 Scribe
   进入 .recording 状态也需要几百 ms,这两个延迟是否被正确纳入了「预期静音前导」,若自检工具没有为这段
   启动延迟做任何容忍,可能是检测逻辑本身的问题而非对齐 bug);若排除自检环境因素后仍有偏差,按 D-6c
   的时间轴约定(AppModel.start 中 writer 与 SessionManager 共用同一 origin)排查真实对齐问题。
两项务必先查清是「自检工具的检测逻辑/环境时序问题」还是「App 真实的回归缺陷」,如判定为自检工具问题,
需说明依据并提出 AppSelfCheck.swift 的修正方案(不得仅靠放宽阈值掩盖)。
验收:单元测试覆盖判定出的根因对应场景;既有测试通过;依赖检查通过。
回复:根因结论(自检问题 or App 回归,附证据)、变更文件、重跑报告摘要(需含 persist.session 与
audio.alignment 的真实数值)、已知限制。
```

## 备注 · ASRBenchmark 实际支持的命令行参数(2026-11-30,Agent-0 核实)

```
ASRBenchmark 不支持 --audio-root 参数(此前误传);audio / reference 相对路径永远相对于
--manifest 指定文件所在的目录解析(main.swift: manifestDir = resolvedManifestURL.deletingLastPathComponent())。
实际支持的参数:--manifest --engine --models --mode --output --enable-hotwords --no-hotwords
--hotwords --hotwords-file --max-prompt-tokens --verbose --help。
因此正式评测与任何验证性运行都应使用仓库内 Benchmarks/manifest.json(或其副本),不要把 manifest
放在 Benchmarks/ 之外的任意目录,否则音频/参考文本路径会按错误的基准解析为「找不到素材」。
```

## 备注 · ASRBenchmark --engine 参数纠正(2026-12-03,Agent-0 核实)

```
之前多次指令中误用 `--engine both`，实际不存在该取值。main.swift 中 --engine 的合法取值为：
whisper / apple / all，默认值为 all(即省略该参数等价于同时跑两个引擎)。
之后的验证命令统一改用 `--engine all` 或直接省略。
```

---

# 第九批任务(2026-12-07):0-4 评测数字归一化

> 来源:2026-12-07 meeting-03 首条真实实测(见 ARCHITECTURE.md「0-4 首条真实素材实测」)。只有一项,Agent-B。

## B-6 · Agent-B · CER 数字归一化(只修改 Packages/ScribeASR/)

```
你是 Scribe 项目的 Agent-B。先阅读 Packages/ScribeASR/Sources/ScribeASR/Benchmark/BenchmarkNormalizer.swift、
CERCalculator.swift 与 Tests/ScribeASRTests/BenchmarkTests.swift。范围:只修改 Packages/ScribeASR/。

背景(Agent-0 实测发现):meeting-03 参考文本为「本季度销售额达到328万元,同比增长15.6%…第二笔35万元」,
AppleSpeech 输出「3280000…350000」等阿拉伯数字,数值正确,但 CER 被算成 27.9%;同时现有归一化
因「去除所有标点符号」把「15.6%」压成「156」,小数点与百分号的识别错误无法被发现。
现状:BenchmarkNormalizer.normalize 只做简繁、全角半角、小写、去标点、去空白,不处理数字。

修改:新增「数字规范化」步骤(BenchmarkNumberNormalizer 或同等纯函数,可单元测试),在去标点之前执行,
把参考文本与识别文本中等价的数值写法统一为同一种规范形式(建议:阿拉伯数字,不带千分位):
1. 千分位:3,280,000 / 3280,000 -> 3280000;
2. 中文量级单位与阿拉伯数字组合:328万 -> 3280000、95万 -> 950000、1.5亿 -> 150000000、3千 -> 3000;
3. 纯中文数字:三十 -> 30、十一 -> 11、二零二六 -> 2026(年份逐位读法)、一百零五 -> 105;
   「三次」「第一笔」这类序数 / 量词中的数字是否转换由你判断,但参考与识别两侧必须用同一规则,并在文档注释写明;
4. 小数与百分号保留语义:15.6% -> 统一为一个不会被去标点步骤删掉的形式(例如「15.6百分号」或保留「.」「%」),
   要求「15.6%」与「156」归一化后不相等;「百分之十五点六」与「15.6%」归一化后相等;
5. 货币符号:¥35万、35万元、350000元 -> 数值部分一致(「元」「¥」的处理两侧一致即可);
6. 不得改变非数字文本;无法确定的写法保持原样,不猜测;
7. 是否启用由 CERCalculator / BenchmarkRunner 的参数控制,默认启用;报告 JSON 中记录 numberNormalization: true/false,
   以便新旧报告可区分(不得静默改变历史报告的含义)。

验收:
- 单元测试至少覆盖:328万元 == 3280000、3,280,000 == 3280000、二零二六年 == 2026年、十一月三十日 == 11月30日、
  15.6% != 156、百分之十五点六 == 15.6%、第二笔35万元 == 第二笔350000、非数字文本不变、空串;
- 用 meeting-03 的真实三组文本做回归测试(参考与 AppleSpeech / Whisper base / tiny 的 normalizedHypothesis,
  见 Benchmarks/results/benchmark_report_2026-12-08T05-19-47Z.json,素材不提交仓库,测试中直接内嵌这几段字符串),
  断言 AppleSpeech 的 CER 明显下降且 Whisper tiny 丢失的后半段仍被计为删除;
- 既有 113 项测试全部通过;依赖检查通过。
回复:变更文件、规范化规则表、meeting-03 三个引擎新旧 CER 对比、已知限制。
```

## B-7 · Agent-B · Whisper 模型加载失败可诊断 + 离线加载(只修改 Packages/ScribeASR/,2026-12-07)

```
你是 Scribe 项目的 Agent-B。范围:只修改 Packages/ScribeASR/。
现象(负责人实测):ASRBenchmark --engine whisper 在 meeting-03 上两次报「转写器启动失败: engineUnavailable(whisper)」,
--verbose 无任何原因;同一台机器上:本地已缓存 ~/Documents/huggingface/models/argmaxinc/whisperkit-coreml/
openai_whisper-base 与 -tiny,终端 curl huggingface.co 返回 200;ASRDemo --whisper-folder <本地 base 目录> 正常出字。
结论:模型本身可用,失败发生在 WhisperKit 按 model 名联网解析/下载的路径(很可能是该进程走系统代理时网络不通)。
根因之一:WhisperEngine.swift 约 243–246 行 `catch { throw ScribeError.engineUnavailable(.whisper) }` 丢弃了真实错误,
违反 AGENTS.md 第 1 节第 17 条。

修改:
1. 可诊断:WhisperKit 初始化失败时用 os.Logger 记录 error 的类型与描述(privacy: .public,不含转写文本),
   并把描述带入 ScribeError(例如 engineUnavailable 之外使用 .underlying("WhisperKit init failed: …")
   或在 ASRFactoryDecision / Benchmark notes 中携带),让 ASRBenchmark 报告的 notes 能看到真实原因;
   不改变 ScribeCore 接口(如需新增 case 先提变更请求)。
2. 优先本地缓存:按 model 名加载时,若默认缓存目录
   (~/Documents/huggingface/models/argmaxinc/whisperkit-coreml/<model>)已存在完整模型,直接以 modelFolder 加载,
   不联网;不存在时再走原下载路径。缓存根目录可配置(WhisperEngineOptions / ASRFactoryOptions),路径解析写成可单元测试的纯函数。
3. ASRBenchmark 新增 --whisper-model-dir <dir>(指向包含 openai_whisper-* 子目录的根目录),与 --models 组合使用;
   帮助文本补充说明。ASRDemo 现有 --whisper-folder 行为不变。
4. App 侧不在本任务范围,但在回复中说明 App 使用 Whisper 时是否同样受益(预期:受益于第 2 条)。
验收:单元测试覆盖缓存路径解析(存在 / 不存在 / 自定义根目录)、初始化失败时错误描述被保留(替身后端抛错);
既有 127 项测试通过;依赖检查通过。
负责人复测:断网(或关闭代理)后运行
  swift run -c release ASRBenchmark --manifest <仓库>/Benchmarks/manifest.json --engine whisper \
    --models openai_whisper-tiny,openai_whisper-base --output <仓库>/Benchmarks/results
meeting-03 两个模型均为 tested。
回复:变更文件、真实错误原因(复现时日志中看到的内容)、验证结果(Executed 汇总行)、已知限制。
```

## B-8 · Agent-B · Whisper 评测结果不稳定与大段漏字排查(只修改 Packages/ScribeASR/,2026-12-08)

```
你是 Scribe 项目的 Agent-B。范围:只修改 Packages/ScribeASR/。先阅读 Docs/ARCHITECTURE.md 中
「0-4 三条样本实测」一行、WhisperEngine.swift(滑动窗口、积压丢弃、中间推理)与 Benchmark/BenchmarkRunner.swift。

现象(负责人实测,数字规范化开启,本地模型):同一音频多次运行 CER 差异大,误差以大段删除为主。
- meeting-03(25.5 s):Whisper base 5 次 CER 15.3%–34.7%(删除 5–26 字),tiny 49.0%–58.2%;
- meeting-01 / video-01:base 删除 43–78 字,tiny 70–82 字;同一音频 AppleSpeech 稳定在 2.4%–4.1%、删除 0–2 字。
Agent-0 读代码的疑点(未证实,需你验证):
1. BenchmarkRunner accelerated 模式每 0.5 s 音频块只 sleep 2 ms 就 feed 下一块,喂入速度远快于推理;
   WhisperEngine 积压超过 backlogDropThreshold(默认 15 s)时丢弃最旧音频(约 529–536 行)。
   82 s 素材在数秒内喂完,很可能触发积压丢弃 → 大段删除;推理快慢不同(首次加载、系统负载)→ 每次丢弃量不同 → 结果不稳定。
   若成立,则评测测出的是「加速喂入下的丢弃」而非识别准确率,对 Whisper 不公平;
2. 中间推理一次超过 interimInterval 后永久关闭(KI-7,约 682–688 行),是否影响定稿时机;
3. finish() 时尾部窗口是否全部定稿。

要求:
1. 先定位:为 WhisperEngine 增加只读诊断(积压丢弃总时长、丢弃次数、窗口推理次数与耗时、中间推理是否被关闭),
   在 BenchmarkItemResult 中记录(新增字段,旧报告解码缺省为 0 / false,与 B-6 的做法一致);
   用 meeting-03 / video-01 在 accelerated 与 realtime 两种模式下各跑 3 次,回复中给出每次的 CER、删除数、丢弃时长,
   用数据证实或否定疑点 1–3。素材只在本机,不提交。
2. 修复评测(若疑点 1 成立):accelerated 模式改为背压喂入——WhisperEngine 提供可观测的待处理音频量
   (或 BenchmarkRunner 在积压接近阈值时等待),保证评测期间不发生积压丢弃;产品路径(App 实时录制)的积压丢弃
   行为不变。报告中记录本次是否发生丢弃,发生时该条 notes 明确标注「结果受积压丢弃影响」。
3. 若确认 KI-7 影响定稿:按 KI-7 原定方向改为自适应间隔(按实测耗时调整 interimInterval,而非一次超时永久关闭),
   并在 known-issues 状态说明中提供依据;若不影响,写明数据并保持现状。
4. 不改 ScribeCore;不改 App/;不调整 B-2/B-3 的窗口、重叠、VAD 参数(参数校准在本任务之后、基于稳定结果再做)。
验收:
- 单元测试:背压喂入下给定慢速替身后端不发生丢弃;诊断字段正确累计并写入报告 JSON;旧报告可解码;
- 修复后负责人复测:同一命令对 meeting-01 / meeting-03 / video-01 连跑 3 次,Whisper base 同一条目 CER 极差 ≤ 3 个百分点,
  且报告中积压丢弃时长为 0;
- 既有 134 项测试通过;依赖检查通过。
回复:变更文件、诊断数据表(含修复前后)、根因结论、KI-7 结论、已知限制。
```

## B-8 修订 · Agent-B · 温度回退不得在产品路径硬关闭 + 延后内容丢失(只修改 Packages/ScribeASR/,2026-12-08)

```
你是 Scribe 项目的 Agent-B。任务:B-8 修订(只修改 Packages/ScribeASR/)。
B-8 的诊断被采纳:积压丢弃(疑点 1)、尾窗定稿(疑点 3)、KI-7(疑点 2)均已用数据否定;不稳定的根因是
WhisperKit 温度回退的随机采样。背压喂入与诊断字段保留。
不通过的部分:WhisperEngine.swift 第 507 行把 `temperatureFallbackCount = 0` 硬写进了所有路径,App 实时录制也受影响。
结果变得确定,但 CER 从「随机、最佳 15–23%」变成「确定地 33–41%」(meeting-01 删除 126 字),
这是产品识别质量的回退,且超出了「只修评测」的范围(第 4 条要求不改解码相关行为,应先单独评估)。

修改:
1. 温度回退可配置:WhisperEngineOptions 新增 temperatureFallbackCount(默认保持 WhisperKit 默认值,即修改前的行为),
   App / ASRFactory 默认路径行为与 B-8 之前完全一致;ASRBenchmark 新增 --deterministic(设为 0)用于需要可复现的场合。
2. 评测给出稳定的统计量,而不是只靠关闭随机性:ASRBenchmark 新增 --repeat N(默认 1),同一条目同一引擎跑 N 次,
   报告每条目的 CER 均值、最小、最大与每次结果;sceneSummaries 使用均值。
3. 延后内容丢失(新问题,记为 KI-11):你的日志显示第 5 窗按 finalCutoff 把重叠区的词延后给第 6 窗,
   第 6 窗返回空串时这段内容就丢了。这是产品路径的真实漏字风险,与温度无关。修复:
   延后给下一窗的候选内容,若下一窗在对应时间区间没有产出任何覆盖它的词,则按原候选定稿输出(保持 B-3 id 稳定、
   不与 KI-1 的重叠去重冲突);写单元测试复现「下一窗为空」场景。
4. 不调整窗口长度、重叠、VAD、noSpeechThreshold / logProbThreshold(参数校准在本任务之后)。
验收:
- 单元测试:默认 options 下 temperatureFallbackCount 与修改前一致;--deterministic 生效;--repeat 统计正确;
  「下一窗为空」时延后内容被定稿输出;既有 136 项通过;依赖检查通过;
- 负责人复测(你在回复里给出实测数据,素材只在本机):
  ① 默认(回退开启)--repeat 5:meeting-01 / meeting-03 / video-01 的 Whisper base CER 均值、最小、最大;
  ② --deterministic:三条各 1 次;
  对比 B-8 修复前后,说明 KI-11 修复带来的删除数变化。
回复:变更文件、数据表、已知限制。
```

## B-9 · Agent-B · Whisper 默认模型 tiny -> base(只修改 Packages/ScribeASR/,另授权 README.md 与 Release/FAQ.md,2026-12-08)

```
你是 Scribe 项目的 Agent-B。范围:Packages/ScribeASR/;本任务另授权修改仓库根 README.md 与 Release/FAQ.md 中关于默认模型的描述。
依据(0-4 实测,见 Docs/ARCHITECTURE.md「B-8 修订验收」):Whisper base 在 meeting-01 / meeting-03 / video-01 上
--repeat 5 均值 25.4% / 28.8% / 18.9%,tiny 为 38.0% / 49.0–58.2% / 41.2–42.2% 且大段漏识;base 首个 final 与 RTF 与 tiny 同量级
(0.4–0.5 s,RTF 0.04–0.07)。结论:Whisper 回退路径的默认模型改为 openai_whisper-base;small / large 未实测,本次不考虑。

现状(Agent-0 已核对):默认值由 ScribeASR 决定。App 的「Whisper 模型名」留空时 SettingsStore 传 nil
(App/Sources/Models/SettingsStore.swift defaultWhisperModelName = ""),最终落到 WhisperEngine.swift 约 341 行
`resolvedModelName = "openai_whisper-tiny"`。

修改:
1. 新增一个公开常量作为唯一默认值来源(例如 WhisperEngine.defaultModelName = "openai_whisper-base"),
   WhisperEngine 模型解析、ASRSelfCheck(约 229、1091 行)、ASRDemo(约 32、169、259 行)全部引用该常量,
   不再在多处硬编码字符串;相关文档注释中的「默认 tiny」同步改正。
2. ASRBenchmark 的 --models 默认列表保持 tiny,base(用于对比),不改。
3. 不改 App/(App 留空即走新默认;用户已显式选择 tiny 的设置保持不变,这是预期行为)。
4. 文档:README.md「引擎说明」与 Release/FAQ.md 第 4 节中「留空使用默认轻量模型 openai_whisper-tiny」改为 base,
   并说明首次使用会下载约 140 MB 模型(以实际文件大小为准,自行核实,不要编造);FAQ 的「出字慢时切到 tiny」建议保留,
   但注明 tiny 中文准确率明显较低。
验收:单元测试断言 modelName 为 nil 时解析到 openai_whisper-base(含本地缓存命中与未命中两种路径);
既有 142 项通过;依赖检查通过;grep 确认 Sources/ 下除 ASRBenchmark 默认对比列表外不再出现硬编码的 "openai_whisper-tiny" 默认值。
回复:变更文件、base 模型实际大小、验证结果(Executed 汇总行)、已知限制。
```

## F-7 · Agent-F · Whisper 默认模型文案同步(只修改 App/,2026-12-08)

```
你是 Scribe 项目的 Agent-F。范围:只修改 App/。
背景:B-9 已把 Whisper 默认模型由 openai_whisper-tiny 改为 openai_whisper-base,唯一来源是
ScribeASR 的公开常量 WhisperEngine.defaultModelName;README.md 与 Release/FAQ.md 已改为「默认模型」。
App 内仍写着「轻量」,与实际不符(Agent-0 已 grep 确认,共 4 处):
- App/Sources/Views/Settings/TranscriptionSettingsTab.swift 第 63 行 prompt「留空使用默认轻量模型」;
- 同文件第 66 行预设菜单项「默认轻量模型」;
- App/Sources/Models/SettingsStore.swift 第 142 行、App/Sources/Models/SettingsTypes.swift 第 169 行文档注释。
修改:
1. 两处界面文案改为显示实际默认模型名,模型名取自 WhisperEngine.defaultModelName(不要再硬编码字符串),例如
   prompt「留空使用默认模型(openai_whisper-base)」、菜单项「默认模型(openai_whisper-base)」;
   NSLocalizedString 用带占位符的格式串,不要把模型名拼进本地化 key。
2. 两处注释改为「使用默认模型(WhisperEngine.defaultModelName)」。
3. 行为不变:选择该菜单项仍把 whisperModelName 置为空字符串;已显式保存 tiny 的用户设置保持不变。
验收:xcodebuild Debug / Release build 与 test 通过(当前基线 109 项,无需新增测试,若加一项断言文案包含默认模型名更好);
依赖检查通过;grep App/ 不再出现「轻量模型」。
回复:变更文件、验证结果(Executed 汇总行)、截图或文案说明。
```


---

## B-10 · Agent-B · AppleSpeech 热词实测开关(KI-9)

```
你是 Scribe 项目 Agent-B。只改 Packages/ScribeASR/。先读 AGENTS.md、Docs/known-issues.md 的 KI-9。

背景:AppleSpeechTranscriber.supportsHotwords = false 是按 SDK 文档推断的,代码直接忽略 config.hotwords,无法实测。0-4 评测 bgm-01 的 Apple 错误集中在术语(提示词→提诗词、元标签→原标签、人声提取→人生题曲、Suno/Udio),正好用于验证。

要做:
1. AppleSpeechTranscriber 加实验开关(如 experimentalContextualStrings: Bool,默认 false)。开启且 config.hotwords 非空时,在 SpeechAnalyzer 开始分析前通过 AnalysisContext 设置 contextualStrings(按 SDK 真实 API;按权重排序、去空去重,上限 100 条)。设置抛错时记日志并继续,不得中断转写。
2. 默认行为完全不变:开关关闭时仍忽略热词并打日志;supportsHotwords 仍为 false(实测出结论前不改)。
3. ASRBenchmark 新增 --apple-contextual-strings,开启后对 appleSpeech 打开该开关;报告每条结果加字段 appleContextualStrings: Bool(旧报告缺省 false);启动概览打印该开关状态。
4. 单测:开关默认关;构造 contextualStrings 列表的逻辑抽成纯函数,测排序、去空、截断。

验收:swift build、swift test(ScribeASR,现 144 个)全过。负责人会执行以下两条对照命令:
swift run -c release ASRBenchmark --manifest <Benchmarks/manifest.json> --engine apple --hotwords 提示词,元标签,人声提取,Suno,Udio,进阶篇,基础篇,零基础 --output <Benchmarks/results>
swift run -c release ASRBenchmark --manifest <Benchmarks/manifest.json> --engine apple --hotwords 提示词,元标签,人声提取,Suno,Udio,进阶篇,基础篇,零基础 --apple-contextual-strings --output <Benchmarks/results>
回复:改动文件与行号、所用 SDK API 原名、测试数、是否出现设置失败日志。不要改 AGENTS.md / App/。
```


---

## F-8 · Agent-F · App 小改(Sparkle 文案 / 重复删除录音 / 旧工厂丢 audioTap)

```
你是 Scribe 项目 Agent-F。只改 App/。先读 AGENTS.md。

1. UpdaterController.unconfiguredStatusReason:已配置但 updater 启动失败(!isUpdaterStarted)时现在也返回「未配置更新源」,改为「更新组件启动失败」(NSLocalizedString,同步 Localizable.xcstrings)。未配置时仍为「未配置更新源」。补单测覆盖三种状态(未配置 / 启动失败 / 正常 nil)。
2. HistoryViewModel 删除会话(约 L443、L540):deleteSessionAsync 内部已调用 deleteAudio,外层又调一次。确认 discard(sessionId:) 是否也删除录音:若两条路径都已在仓库层删除,去掉外层重复调用;若 discard 不删,只在 discard 分支保留。删除行为必须不变(会话删除后录音文件不存在),补/改单测断言。
3. AppModel.init 的 configuredSessionManagerFactory / sessionManagerFactory 两个旧注入路径忽略 audioTap(约 L190-L197),走这两条路径时「保存录音」静默失效。查清它们的调用方:若仅测试/自检使用,在注释写明「不支持录音存档」并在开启保存录音时记一条 warning 日志;若有生产路径使用,改为透传 audioTap。不要重构工厂体系。

验收:xcodebuild Debug build 与 test 通过(基线 110);依赖检查通过。回复:每项的结论(含第 2、3 项的调查结果)、改动文件与行号、Executed 汇总行。
```

---

## B-11 · Agent-B · maxPromptTokens 上限

```
你是 Scribe 项目 Agent-B。只改 Packages/ScribeASR/。

WhisperEngineOptions / ASRFactoryOptions 的 maxPromptTokens 目前只做 max(0, x),无上限。Whisper 解码提示上限为 n_text_ctx/2 - 1(= 223)且 WhisperKit 实际可用值更小;B-5 审查时确认合理上限为 111。
1. 在 WhisperHotwordPromptBuilder(或 WhisperEngineOptions)定义单一常量 maxAllowedPromptTokens = 111(先查 WhisperKit 源码确认真实上限,若不同以源码为准并在回复说明依据),两处 init 改为 clamp 到 0...该常量。
2. ASRBenchmark --max-prompt-tokens 超上限时打印提示并按上限执行。
3. 单测:负数→0、超上限→上限、默认 64 不变。
验收:swift build、swift test 全过(基线 148)。回复:上限取值依据、改动文件与行号、测试数。
```


---

## A-6 · Agent-A · CaptureDemo --self-check 结束时栈溢出崩溃(Bus error 138)

```
你是 Scribe 项目 Agent-A。只改 Packages/ScribeCapture/。先读 AGENTS.md。

现象(2026-12-08 真机 macOS 26.6.2,稳定复现 2/2):
CaptureDemo --self-check --duration 15 --out-dir /tmp/cap-test --expect-remote 录完后崩溃,退出码 138(Bus error);me.wav / remote.wav 已写出,capture-report.json 未生成。S-1 验收时(11 月)正常。
崩溃报告 ~/Library/Logs/DiagnosticReports/CaptureDemo-2026-12-08-194711.ips:
- 触发线程:CaptureDemo.swift:258 capture.setRawSampleTimingHandler(nil) → ScreenCaptureKitCapture.swift:199 OSAllocatedUnfairLock.withLock → _swift_release_dealloc / doDecrementSlow 递归,recursionInfo depth=3348;异常 Data Abort byte write Translation fault,far 紧贴 sp 下方 = 栈溢出。
- 递归帧中本模块偏移 imageOffset 205768(0x323C8),请用 Debug 构建或 atos 定位是哪个类型的 deinit。
即:释放旧 handler 闭包时,其捕获对象引发几千层链式释放(典型:节点逐个强持有下一个)。

要做:
1. 定位递归释放的类型与持有链,说明旧 handler 为何持有它,以及 11 月为何不崩(哪次改动引入)。
2. 修复:链式结构改为迭代释放(deinit 循环断链)或消除不必要的捕获;不要在锁内释放大对象(先取出旧值,出锁后再释放)。
3. 回归单测:构造 >= 100000 个样本 / 节点后置 nil 不崩。
4. 检查 App 正式录制路径是否存在同一结构(长时间录制同样会栈溢出),在回复中给结论。

验收:swift build、swift test(ScribeCapture)全过;负责人重跑上面命令 exit=0 且生成报告。回复:根因(类型、持有链、引入提交)、改动文件与行号、测试数、第 4 点结论。
```


---

## F-9 · Agent-F · 自检 --crash-after 在首个 final 落盘前强杀(7.recover 误报)

```
你是 Scribe 项目 Agent-F。只改 App/(必要时 Scripts/selfcheck.sh 的注释)。先读 AGENTS.md。

现象(2026-12-08 真机,复现 2/2):Scripts/selfcheck.sh 第 7 步 4 项 fail:recover.unfinishedDetected=0、segmentCount=0、endedAt 空、delete.cascade。
排查结论(Agent-0):
- 强杀前会话已入库:单独运行 `Scribe --self-check --work-dir /tmp/sc-crash --duration 20 --save-audio --crash-after 8` 后,库中 sessions=1、segments=0;真实库未被写入。
- 片段为 0 的原因:say 合成素材约 20 s 无明显停顿,AppleSpeech 只在 19.9 s 输出唯一 final(asr-report:apple.output.finalCount=1,firstFinalLatency=19.922s),8 s 时还没有任何 final。
- --self-check-recover 走正式 checkUnfinishedSessions,先 cleanupEmptyUnfinishedSessions 删除无片段的未完成会话(正确的产品行为),所以检测到 0 个。
即:产品逻辑正确,是自检时序设计问题(S-3 时素材 / 引擎行为不同才碰巧通过)。

要做:
1. --crash-after N 语义改为:录制至少 N 秒,且等到至少 1 条 final 已落盘(查询隔离库 segments 数 >= 1)再强杀;等待上限 = N + 30 s,超时仍无 final 时不强杀,报告记 fail「强杀前无 final 片段,无法验证恢复」并正常退出(不要伪装 pass)。
2. 报告新增记录:强杀时刻(秒)与当时已落盘片段数。
3. 不得改 cleanupEmptyUnfinishedSessions 及恢复逻辑本身。
4. 单测:注入 sleeper / 片段计数,覆盖「N 秒内已有 final」「N 秒后才有 final」「超时无 final」三种。

验收:xcodebuild Debug build 与 test 通过(基线 112);负责人重跑 Scripts/selfcheck.sh,第 7 步 pass。回复:改动文件与行号、测试数。
```


---

## G-7 · Agent-G · 内部分发打包模式(无 Developer ID,可在其他 Mac 安装)

```
你是 Scribe 项目 Agent-G。只改 Scripts/(build.sh、make-dmg.sh,可新增 Scripts/package-internal.sh)及 Docs / README 中的发布说明。先读 AGENTS.md。不改 App/ 与 Packages/。

背景(2026-12-10):负责人需要可在其他 Mac 上运行的安装包,但未加入付费 Developer Program。Scripts/release.env 中 DEVELOPER_ID_APPLICATION / TEAM_ID / NOTARY_PROFILE 等全部为空,build.sh(developer-id 导出)与 make-dmg.sh(强制 DEVELOPER_ID_APPLICATION + 公证)无法运行。现有签名:App/Signing.local.xcconfig 使用 Apple Development(TeamIdentifier NFRY5KY5YV,Automatic);无本地配置时为 ad-hoc。部署目标 macOS 15.0;含 Sparkle.framework。

要做:
1. 新增一键脚本 Scripts/package-internal.sh(或 build.sh / make-dmg.sh 增加 --internal 模式,二选一并说明):
   a. Release 构建,默认通用二进制 ARCHS="arm64 x86_64" ONLY_ACTIVE_ARCH=NO;任一架构失败时报错并提示 --arch arm64 回退,不静默降级。输出到 Release/internal/(不污染 build/ 与 Release/build/)。
   b. 签名:优先沿用工程签名(Apple Development);--adhoc 时对 Sparkle.framework 内各组件与 App 由内而外 codesign --force --options runtime --sign -(不得用 --deep 签名);签名后 codesign --verify --deep --strict,检查 Hardened Runtime 与 entitlements 仅含 com.apple.security.device.audio-input。
   c. lipo -archs 校验,输出架构列表。
   d. 生成 DMG:卷名 Scribe,含 Scribe.app、/Applications 快捷方式、「安装说明.txt」(中英文:系统要求 macOS 15+;拖入应用程序;首次打开在「系统设置 → 隐私与安全性」点「仍要打开」或 xattr -dr com.apple.quarantine;授权麦克风与录屏与系统录音后需重启 Scribe;macOS 15 首次使用 Whisper 需联网下载 base 模型;未公证、不支持自动更新)。文件名 Scribe-<版本>-<build>-internal.dmg,并输出 sha256。
   e. --dry-run 打印全部命令。
2. Sparkle:内部包未配置 SUFeedURL / SUPublicEDKey,确认「检查更新」保持禁用不报错(只读核对 App 现有行为,不改 App);如需在 Info.plist 层面处理,说明并交给 Agent-F。
3. 不影响现有 developer-id + 公证流程;build.sh / make-dmg.sh 原行为不变(如改动,dry-run 对比说明)。
4. 文档:Docs 或 README 增加「内部分发」小节:命令、产物、在另一台 Mac 的安装步骤、限制(未公证、TCC 每台机器单独授权、ad-hoc 每次重新打包后需重新授权屏幕录制)。

验收:bash -n 通过(shellcheck 若已安装须无新增警告);负责人执行 `Scripts/package-internal.sh` 生成 DMG,另一台 Mac(或新用户账户)安装后能启动、授权并录制。回复:用法、改动文件与行号、dry-run 输出、产物清单示例。
```


---

## G-7 修订 · Agent-G · 打包复用已下载的 Swift 包依赖

```
你是 Scribe 项目 Agent-G。只改 Scripts/package-internal.sh 及 README / Release/CHECKLIST.md 内部分发小节。不改 App/ 与 Packages/。

现象(2026-12-10 负责人实跑):package-internal.sh 使用全新 DerivedData(Release/internal/DerivedData,约 L73),每次重新拉取全部依赖;GRDB 子模块 SQLiteLib 下载中断(curl 18),重试时本地代理 127.0.0.1:8889 不可用,构建失败。手工把 build/SourcePackages 复制到 Release/internal/DerivedData/ 后成功。

要做:
1. xcodebuild 增加 -clonedSourcePackagesDirPath,默认指向仓库 build/SourcePackages(与日常 Release 构建共用;不存在时自动创建并正常拉取)。新增 --source-packages <dir> 覆盖;--fresh-packages 时使用 Release/internal/SourcePackages 全新拉取。
2. 依赖解析失败时给出明确提示:检查 git 代理(git config --get http.proxy / 环境变量 http_proxy、https_proxy、all_proxy)、可用 --source-packages 指向已有缓存;不要自动修改用户的 git / 代理配置。
3. 可选 --offline:传 -disableAutomaticPackageResolution(或等价参数),缓存缺失时直接报错而非联网。说明 Package.resolved 版本与缓存不一致时的行为。
4. --dry-run 打印新增参数;--help 与文档同步。

验收:bash -n 通过;负责人断开代理后执行 `Scripts/package-internal.sh` 成功(复用 build/SourcePackages),产物与校验结果同 2026-12-11 实跑。回复:改动行号、dry-run 输出。
```

---

## F-16 · Agent-F · 清理 Swift 6 并发警告

```
你是 Scribe 项目 Agent-F。只改 App/。不切换 Swift 语言模式(仍为 Swift 5),不改行为。

现象(2026-12-10 Release 构建):
- AppModel.swift(约 L451、L819,行号随近期修改可能偏移):`Task.detached` / `enqueuePersistence` 闭包中 `await MainActor.run { guard let self ... }` 引用捕获的 `var self` → "reference to captured var 'self' in concurrently-executing code"。
- HotwordStore.swift(约 L458):`enqueueDBOperation { [weak self, logger] in ... await MainActor.run { guard let self ... } }` 同类警告。
- UpdaterController.swift(约 L175):init 默认参数 `SettingsStore.defaultAutomaticallyChecksForUpdates` 是 main actor 隔离的 static,在 nonisolated 上下文引用。

要做:
1. 捕获 self 的警告:在进入并发闭包前用不可变绑定(如 `[weak self]` 后在 MainActor 闭包内重新 `[weak self]` 捕获,或先 `let weakSelf = self` 等不可变捕获),确保不再捕获 `var`;不得改为强引用延长生命周期。
2. UpdaterController:把默认值改为字面常量或把 `defaultAutomaticallyChecksForUpdates` 标为 `nonisolated static let`(值类型常量可安全 nonisolated),二选一并说明。
3. 全量扫描 App/Sources 同类模式(MainActor.run 内 guard let self 且外层为 weak var 捕获),一并修正,列清单。
4. 构建零并发警告:`xcodebuild ... -configuration Release build 2>&1 | grep -c "Swift 6 language mode"` 为 0;可选在 Debug 开启 SWIFT_STRICT_CONCURRENCY=complete 试编并列出剩余项(不要求本次清零,只记录)。

验收:xcodebuild Debug test 通过(基线 157);Release 构建无上述警告。回复:改动文件与行号、清单、strict 模式剩余项。
```


---

# 重做批次 R(2026-12-13)

背景:2026-12-10 17:05 运行 git filter-repo(清理 build 产物)结束时执行了 reset --hard,12-08 ~ 12-10 期间**未提交**的已跟踪文件修改全部丢失;未跟踪的新文件保留。以下任务按原验收结果合并修订,重做时**直接按最终版实现**,无需重复踩坑。

通用规则(所有 R 任务):
- 开工前 `git status` 必须干净;完成并验收后**立即提交**(提交信息含任务号,如 `R-C4: ...`)。
- 仓库中已存在的未跟踪文件(列在各任务「已存在」中)先读取复用,只补齐缺失的接线,不要重写。
- 不得运行 git filter-repo / reset --hard / checkout . 等改写或丢弃工作区的命令。

## 依赖顺序
1. R-C(ScribeSession):C-4 → C-5 → C-6
2. R-B(ScribeASR):B-12 → B-13
3. R-A(ScribeCapture):A-7(excludesCurrentProcessAudio、rawCallbackPeak、micSource / VPIO、LeakageAnalyzer、vpioDucking、vpioChannelPeaks 缓存)
4. R-D(ScribeStorage):F-10 存储部分(SessionRecorder.deleteSegment)→ D-7
5. R-F(App):F-10 → F-11(含修订 1–3)→ F-12 → F-13 → F-14(含修订 1–2)→ F-15 → D-7b(含修订 1–2)→ F-16 复核
6. R-G(Scripts):G-6
7. 全量回归:`Scripts/selfcheck.sh --speaker-test --speaker-aec --include-transcript` 全 PASS 后合并

---

## R-C4 · Agent-C · 串音片段包含匹配(原 C-4)
只改 Packages/ScribeSession/。CrosstalkFilter:
1. 常规片段(归一化 ≥ minimumLength=4):时间重叠时先算整段相似度(≥ similarityThreshold 0.8 判串音);未命中且 me 短于 remote 时用半全局编辑距离 TextNormalizer.partialSimilarity(_:in:),新配置 partialSimilarityThreshold 默认 0.55。
2. 短片段(归一化 2–3 字):remote 归一化 ≥ 4、me 时间完全落入 remote 区间(含 timeOffset)、在 remote 按时间比例取 ±25%(至少 ±4 字)窗口内 me 字符按序紧凑出现(isCompactSubsequence,跨度 ≤ 2×me.count)才判串音;同时比对 remoteFinalsHistory 与 remoteVolatiles;长度 ≤ 1 放行。
3. maxHoldDuration 默认 5.0 s;remoteProgress 只由 remote final 推进。
4. Logger(subsystem com.scribe.session, category CrosstalkFilter)记录丢弃 / 超时 / 溢出,文本 .private,数值与 reason .public。
5. 回归样本(必须全部成为用例):
   - 会话 A:remote 3.7–17.4「等政治格局的重要力量可以说他们是时代催生的政治新生代未必有元老和红二代的背景或者说背景并不明显」;me 3.9–7.7「政治局」丢弃;me 7.7–16.9「据说他们是时代行的政治新生未必则原」丢弃;me 21.6–29.9「那个工作流程一些转到 EXR以后的话都要到你这里就是」保留。
   - 会话 B:remote 6.1–15.9「专门卖坦克呀 ，大炮呀 ，这个朋友们应该知道在现在的东北再辽宁。」vs me 6.2–15.0「专门买坦克呀大炮呀这个我们应该知道在现在的东北大赛」丢弃;remote 27.9–42.1「现在基地在黑龙江 ，他动不动原来都是什么上万人的大型兵工厂专门生产炮弹的子弹的是吧很多起名叫和平厂对不对是吧那么这个改制后」vs me 27.6–39.7「黑人动不动原来都是上万人的发型电动场专门是有点炮弹的其他是吧都起比较和平对不对」(partial 0.558)与 me 39.7–44.6「这个改制后」均丢弃;me「喂喂」「好的你好。」保留。
验收:ScribeSession swift test 全过(原结果 48)。

## R-C5 · Agent-C · 串音事后撤回(原 C-5 + 修订)
1. 超时 / buffer_overflow 放行的 me final 进 releasedMeFinals 缓存,配置 retractionWindow 默认 40 s;remote final 到达时与缓存 evaluateCrosstalk,命中 → droppedCount+1、输出 .remove(id)、日志 reason=retracted;retractedIDs 去重,同 id 只撤回一次;.remove 与 flushAllPending 同步清理缓存。
2. 超时放行前与时间重叠的 remoteVolatiles 预判(仅 ≥ 4 字),volatilePartialSimilarityThreshold 默认 0.6,命中丢弃,reason=volatile_partial。
3. MergedSegmentMutation 文档注明:.remove 可能指向已输出的 final,下游须同时撤回 UI 与持久化。
4. 回归用例用**实测原文**(禁止「…」省略或自拟补全):
   - remote1 59.2–80.1:人你都有一个基本常识不管配哪个行业比比方说呃可能在这个古代的某一个时候你知道地球绕着太阳转这基本上是你作为一个公民应该基本如果不知道你就会很很可笑对吧我为什么觉得这个量子力学这事儿可以一聊呢
   - remote2 95.2–130.3:曹老师一般会说第一句是什么不是这样。就是你可以想起来像我们这个知识结构 ，我们已经形成了大量的谬有物也好或者叫那种偏见。嗯。就是我们自以为的那种东西其实都是错掉的。其实是这样的 ，就这个设及到我们国家的基础教育就是从小学到初中到高中其实我们看一下到我们高中毕业的时候。我们基础教育就是刚好讲到 19世纪末 20世纪初那一会儿的这个科学发现然后把之前的后有这个 200多年的断代对 200多年
   - me 113.7–124.6「从小学到高毕业的时候基础教育刚好讲到 19世纪」超时放行后撤回(原得分 0.654);me 67.3–76.0「你地着这几位呢是一个应该我觉得对不对」(0.222)、93.6–100.7「有点乱。好的 ，我知道不起。」(0.200)、「喂喂喂喂」「你好」保留。
   另覆盖:晚 20 s 到达仍可撤回、超出窗口不撤回、同 id 不重复 remove、volatile 预判命中。
验收:ScribeSession 全过(原结果 53)。

## R-C6 · Agent-C · 丢弃 / 撤回日志 .notice(原 C-6)
logDropped 与 logRetracted 改 Logger.notice(默认落盘);timeout / buffer_overflow 保持 info;格式不变。

---

## R-B12 · Agent-B · 取消正常结束流(原 B-12)
已存在:Packages/ScribeASR/Sources/ScribeASR/ASRErrorClassifier.swift、Tests/ASRErrorClassifierTests.swift(先读取复用)。
1. 统一 ASRErrorClassifier.isCancellation(CancellationError、URLError.cancelled、CocoaError.userCancelled、NSError Swift.CancellationError / NSUserCancelledError / NSURLErrorCancelled / POSIX ECANCELED,递归 NSUnderlyingErrorKey ≤ 4 层;ScribeError 返回 false);wrapAsScribeError / safeErrorDescription 移入 classifier。
2. AppleSpeechTranscriber(DefaultAppleSpeechRunner.run 两处 catch、coordinateAnalyzerTasks 任务组、processingTask catch、start 外层 catch)与 WhisperEngine(start 两处、processAudioStream)遇取消:info 日志,segments 流 finish() 不 throw、不触发重建;start 阶段透传原始取消错误。任务组子任务真实失败时只上报原始错误一次。
验收:ScribeASR 全过(原结果 158)。

## R-B13 · Agent-B · Whisper 自适应中间推理(原 B-13 + 修订,KI-7)
1. WhisperEngineOptions 新增 interimAdaptiveFactor 1.5、maxInterimInterval 4.0、interimEMAAlpha 0.3;effectiveInterimInterval = clamp(EMA(interim 耗时)×k, interimInterval, maxInterimInterval);EMA×k > max 才暂停,暂停中每 maxInterimInterval 音频探测一次,EMA ≤ max/k 自动恢复(不依赖 final)。
2. interim 改独立 Task:isInterimInFlight 门控单在途;WhisperInferenceGate actor 串行化 backend.transcribe,final 优先唤醒;syncPostProcessAndEmit 统一 postProcessLock;流结束前取消并等待在途 interim。
3. 防晚到覆盖:windowGeneration(间隙刷新、积压丢弃、VAD 切窗、滑窗、收尾、final 定稿处 +1);interim 结果 generation 不符或 chunkEnd ≤ lastFinalEnd 丢弃;段级(非 wordTimestamps)按 lastFinalEnd 过滤 volatile;syncEmitSegment 记录 emittedFinalIds,拦截同 id final→volatile 回退;计数 staleInterimDropped。锁序:postProcessLock 内短暂持 stateLock,不得反向。
4. 统计 interimCallCount、averageInterimInferenceSec、averageEffectiveInterimIntervalSec、interimPauseCount、staleInterimDropped;ASRBenchmark --mode realtime 输出;ASRFactoryOptions 可选 whisperEnableInterimResults。
5. 单测:0.5 s / 1.5 s / 3.0 s→0.6 s 恢复 / final 优先 / interim 晚于 final(wordTimestamps 开 / 关)。
验收:ScribeASR 全过(原结果 164);4 条素材 `ASRBenchmark --engine whisper --mode realtime --deterministic` CER 不变(原 36.54 / 30.61 / 27.22 / 40.74%)。

---

## R-A7 · Agent-A · ScribeCapture 采集改造合集(原 A-7 修订 1–3)
已存在:Sources/ScribeCapture/VPIOMicCapture.swift、LeakageAnalyzer.swift、Tests/LeakageAnalyzerTests.swift(先读取,补齐接线)。
1. Configuration 新增 excludesCurrentProcessAudio(默认 true,CaptureDemo 传 false)、captureMicrophone、micSource: MicSource(.scstream 默认 / .vpio)、vpioDucking: VPIODuckingConfiguration(默认 adv=false, .min)。
2. .vpio:SCStream captureMicrophone=false,micAudio 由 VPIOMicCapture 产出(静音 AVAudioSourceNode → mainMixer(0) → output;多声道→单声道 channelMap=[0];同 mach 时基);启动失败回退 scstream 并 emitEvent(.error(.deviceUnavailable("VPIO mic capture failed, falling back to scstream: …")));只读 activeMicSource、vpioChannelPeaks(stop 时与 pump 结束时缓存最终峰值,stop 后仍可读)。
3. 处理 Task 中记录原始 CMSampleBuffer 峰值 rawPeakLevels;CaptureSelfCheck levels.* 在 maxRMS==0 时写 rawCallbackPeak 与说明。
4. CaptureLeakageAnalyzer(analyze 样本 / PCMBuffer / wav·m4a URL 三个重载,toDBFS 下限 -120)与 CaptureLeakageMetrics.toCheckItem();CaptureDemo --mic-source、--vpio-ducking 等实验参数改调库实现。
5. 实验结论保留于文档:ducking 只有 Default/Min/Mid/Max,DuckNonVoiceAudio 在 macOS 返回 -10879,.min 仍降 8–10 dB(KI-13)。
验收:ScribeCapture 全过(原结果 64);CaptureDemo 默认行为不变。

---

## R-D10 · Agent-D · SessionRecorder.deleteSegment(原 F-10 存储部分 + 修订)
deleteSegment(id:) async:用 flushWaiters(CheckedContinuation)等待在途 flush(不得忙等 Task.yield),清除 pendingSegments 中该 id,再 repository.deleteSegmentAsync;失败只记 error 日志。performEnd 同样用 waitForFlushIfNeeded。单测含「flush 进行中 delete」。

## R-D7 · Agent-D · 崩溃安全录音(原 D-7,KI-10)
已存在:Sources/ScribeStorage/Audio/AudioArchiveRecovery.swift、Tests/AudioArchiveRecoveryTests.swift(先读取,补齐 AudioArchiveWriter 接线)。
AudioArchiveWriter 录制期写 me.caf / remote.caf(LPCM 16-bit mono);finish 在 Task.detached(.utility) 转 m4a(.tmp 原子替换)后删 CAF,失败保留 CAF 且仍返回 audioPath;AudioTrackTranscoder 可注入;recoverIfNeeded 幂等(CAF 头 -1 / 脏长度按文件大小帧对齐修复)。
验收:ScribeStorage 全过(原结果 97)。

---

## R-F · Agent-F · App 合集(按顺序,每项完成即提交)
已存在:App/Sources/Models/PackageLocalization.swift、App/Tests/PackageLocalizationTests.swift(后者引用 SupportedLanguage.allSupported(in:),F-11 修订 2 恢复后才能编译)。
- F-10:handleSegmentMutation 收到 .remove 且 mergedFinalSegmentsByID 命中时,经同一 enqueuePersistence 调用 recorder.deleteSegment;SessionRecording 协议、MockSessionRecorder 同步;testSegmentVolatileToFinalInPlaceUpdate 显式 crosstalkConfiguration(isEnabled: false)。
- F-11:general.appLanguage(system / zh-Hans / en,默认 system);AppLanguageBootstrap 在 ScribeApp.init 首行同步 AppleLanguages(system 时 remove);设置 → 通用 Picker + 「重启 Scribe 后生效」+「立即重启」;project.yml developmentLanguage en、knownRegions zh-Hans/en;xcstrings 全部 key 补 en;术语表:串音去重 Crosstalk Suppression、我在戴耳机 I'm wearing headphones、对方 / 我 Remote / Me、点击穿透 Click-Through、热词 Hotwords。修订 1:包内字符串在 App 映射(引擎决策 Reason、热词提示、AI 进度 PostProcessingProgress / CleaningProgress、包内错误 AppErrorLocalization)。修订 2:SupportedLanguage.allSupported 计算属性 + allSupported(in:),en「Chinese, Simplified (zh-CN)」;会议预设名本地化。修订 3:AppFilterPreset 按 id 映射 localizedName / isVerificationPending / localizedVerificationNote,不再 contains("待确认");AppModel 等待提示用 localizedName。
- F-12:isCancellation 兜底(含 .underlying 文本以 CancellationError 开头);start / pause / resume 取消不提示;handleTrackError 在用户停止 / 暂停及 finishing/done/idle/paused 时忽略;presentedErrorKeys 会话级去重。
- F-13:SettingsStore.isSelectedAppsScopeEmpty + 设置页橙色警告;空列表开始录制持续提示「未选择应用,仅录制麦克风」;等待提示「系统声音:等待 %@…(麦克风仍在录制)」。
- F-14:--self-check --mic-source scstream|vpio;--save-audio 时 mic_remote_leakage(含 vpio_channel_peaks,dBFS 用库值);isMicSourceFallback 前缀判定,handleCaptureEvent 与 handleRuntimeError 共用,回退不提示;修订 2:TimingAudioCaptureService 包装记录 capture 启停,audio.files 仅 vpio 时目标时长加启停耗时。
- F-15:audio.speakerEchoSuppression(默认 false,快照 = 开关 && !isWearingHeadphones);resolveMicSource(自检覆盖优先);设置页说明(降 8–10 dB)、全部系统声音 / 已选应用橙色提示、戴耳机禁用、回退灰色提示;菜单栏「防回声 / Echo Guard」标签。
- D-7b:恢复流程与详情页加载时 scheduleAudioRecoveryIfNeeded(幂等去重);「正在修复录音…」;恢复会话判定改用数据库字段 + 恢复结果(兼容旧标题后缀);自检 recover.audio.playable 正式判定 ±0.5 s;修订 2:AppModel.finishingAudioSessionIDs(入队前加入、writer.finish 后移除)同步 HistoryViewModel,保存中会话跳过修复并显示「正在保存录音…」;离开会话清除失败记录可重试一次。
- F-16:复核 [weak self] 内层捕获与 nonisolated static let 是否仍在(12-13 已修改,保留)。
验收:App xcodebuild Debug test 全过(原结果 157);Release 无 "Swift 6 language mode" 警告。

## R-G6 · Agent-G · selfcheck.sh 外放对照(原 G-6)
第 8 步加 --save-audio;--speaker-aec 跑 8b(--mic-source vpio,同素材,间隔 ensure_scribe_stopped);summary 并列 scstream / vpio(me_dbfs、remote_dbfs、quiet_me、ncc_peak、quiet_me 差值,注明 KI-13);--include-transcript 时取 transcript.me 截断 ≤ 80 字。


---

## R-F-tests · Agent-F · 补回 App 回归测试(134 → ≥ 157)

```
你是 Scribe 项目 Agent-F。只改 App/Tests/(必要时为可测性在 App/Sources 增加 internal 注入点,不改行为)。先读本文件「重做批次 R」通用规则。

背景:R-F 已恢复全部功能代码(8 个提交),但 App 测试 134 个,丢失前 157 个。以下为丢失前各任务验收要求的回归场景,逐条补回;已被现有用例覆盖的,在回复对照表中写明「已覆盖于 <文件>:<测试名>」。

F-10 撤回同步删库
- record 后 .remove → 库中不存在
- remove 早于 record 的 save 完成 → 最终不存在
- remove 命中 SessionRecorder 未冲刷缓冲(batchSize > 1)→ end() 后不存在
- volatile 撤回 / 未知 id → deleteSegmentAsync 调用 0 次
- 删除抛错不影响后续片段落盘
F-11 界面语言
- appLanguage 默认 .system;写入 zh-Hans / en / system 时隔离 UserDefaults 的 AppleLanguages 正确(system 为移除)
- Localizable.xcstrings 每个 key 同时含 zh-Hans 与 en(缺失即 fail)
- ASRFactoryDecision.Reason 6 个 case 英文无 CJK;热词提示、AI 进度、包内错误英文无 CJK
- SupportedLanguage.allSupported(in: enBundle) 无 CJK,zh-CN 为 "Chinese, Simplified (zh-CN)"
- meetingPresets 英文 localizedName / localizedVerificationNote 无 CJK;已知预设 isVerificationPending=false,未映射预设为 true
F-12 取消与去重
- 取消不产生 meTrackErrorMessage / remoteTrackErrorMessage / errorMessage
- 用户停止时单路以普通错误结束也不提示
- 真实错误同一会话只提示一次(单路 + 运行期同根因),新会话重新提示
- isCancellation 覆盖 CancellationError、NSError 各取消码、.underlying 文本前缀;deduplicationKey 同根因相同、异根因不同
F-13 空选 / 等待提示
- isSelectedAppsScopeEmpty:allSystemAudio / selectedApps 空 / 勾选后
- selectedApps 空列表开始录制 → 持续提示「未选择应用,仅录制麦克风」,deviceChanged 不清除
- 已选未运行 → 等待提示含麦克风说明;allSystemAudio 无提示;deviceChanged 清除
F-14 自检 micSource
- --mic-source 解析:默认 / scstream / vpio / 大小写 / 非法值 / 缺值
- --save-audio 时报告含 mic_remote_leakage(含 vpio_channel_peaks);未开时 skip
- VPIO 回退事件:不弹 errorMessage / permissionAlertKind / 等待提示 / 单路错误;按前缀匹配,其他 deviceUnavailable 仍提示
- audio.files:vpio 启停 0.70 s 时通过、偏离有效目标 > 0.50 s 失败;scstream 超 0.50 s 仍失败
- TimingAudioCaptureService 记录 start / stop 时刻与耗时
F-15 扬声器防回声
- speakerEchoSuppression 默认 false、持久化、重载、损坏 JSON 回退 false
- 戴耳机时快照为 false 但原值不变
- resolveMicSource:开启 → .vpio,关闭 → .scstream,自检覆盖优先
- 回退时 didFallbackFromVPIOInLastSession 为 true 且不提示
D-7b 录音修复
- 崩溃恢复时 recoverIfNeeded 只调用一次,不阻塞启动检测;恢复中 isSelectedSessionRecoveringAudio,完成后详情可播放
- 修复失败仅记录,不影响会话恢复,详情 .unavailable
- 正常结束只有 .caf → 打开详情触发一次修复并变为可播放;已有 m4a 不触发;hasPlayableAudio=false 保持不可用
- finish 进行中打开详情 → 不调用修复、显示保存中,finish 后刷新可播放;finish 后仍只有 CAF → 再打开才触发
- 失败后离开再进入详情可重试一次
- 无「(已恢复)」标题后缀时按数据库字段 + recoveryResult 识别恢复会话
- AppModel 在 writer.finish 前后正确增删 finishingAudioSessionIDs
- recover.audio.playable:可播放且时长误差 ≤ 0.5 s 通过,超差或不可播放失败

要求:每组场景至少一个独立测试方法;测试不得依赖真实 TCC / 网络 / 真实 UserDefaults(KI-8)。
验收:xcodebuild Debug test 全部通过且测试数 ≥ 157。单独提交 `R-F-tests: ...`。回复:新增测试清单(文件:测试名 → 对应场景)与「已覆盖」对照表、最终测试数。
```


---

## R-fix · Agent-F / Agent-A · 自检报告缺项(重做后 73 项 vs 丢失前 77 项)

```
对比 SelfCheck/20261210-045732(丢失前)与 SelfCheck/20261213-065449(重做后)全量回归,功能全 PASS,但报告少 4 项、1 处信息:
1.(Agent-F,App/)app / speaker / speaker-aec 报告缺 check「mic_source_fallback」(丢失前 F-14:记录 requested_mic_source、实际 mic_source、fallback_reason;未回退时 pass 且说明)。补回该 check 与单测。
2.(Agent-F,App/)audio.files 的 detail 缺「[实际录制=…s, 启停耗时=<micSource> …s (start=…, stop=…, 计入/不计入目标)]」(F-14 修订 2 要求)。value 中字段若已在,补 detail;补单测断言 detail 含实际录制时长。
3.(Agent-A,Packages/ScribeCapture/)CaptureDemo --self-check 报告缺「mic_remote_leakage」(丢失前默认输出,用 CaptureLeakageAnalyzer 分析 me.wav / remote.wav)。默认 --self-check 即输出(或说明需 --leakage 并改 selfcheck.sh 第 4 步传入,二选一)。
验收:App 与 ScribeCapture 测试全过;重跑 `Scripts/selfcheck.sh --speaker-test --speaker-aec --skip-build` 检查项 ≥ 77,含上述 4 项。各自单独提交 `R-fix-F: ...` / `R-fix-A: ...`。
```


---

## G-8 · Agent-G · 打包版本号递增与中间产物清理

```
你是 Scribe 项目 Agent-G。只改 Scripts/package-internal.sh 及 README / Release/CHECKLIST.md 内部分发小节。先读 AGENTS.md(第 1 节第 18 条)。不改 App/ 与 Packages/。

背景(2026-12-13):三次内部包均为 Scribe-1.0.0-1-internal.dmg(1.0.0 build 1),前两次基于丢失代码已作废,只能靠 sha256 区分。Agent-0 已把 App/Resources/Info.plist 的 CFBundleVersion 由 1 改为 2(本任务提交时一并纳入,或由负责人单独提交)。Release/internal/ 打包后约 1.4 GB(DerivedData 1.2 GB、xcarchive 144 MB、Scribe.app 26 MB),实际分发只需 DMG 与 sha256。

要做:
1. 版本号:
   a. 新增 --bump-build:打包前把 App/Resources/Info.plist 的 CFBundleVersion 加 1(PlistBuddy,只接受纯整数,否则报错退出),并打印旧 → 新;不加此参数时不改 Info.plist。
   b. 新增 --version <x.y.z>:可选,同时设置 CFBundleShortVersionString(校验格式)。
   c. 打包开始时检查 Release/internal/ 下是否已存在同名 Scribe-<版本>-<build>-internal.dmg,存在则报错退出并提示使用 --bump-build 或 --force 覆盖(新增 --force)。
   d. 版本修改不自动 git 提交;结束时提示「Info.plist 版本已改,请单独提交」并显示 git diff --stat App/Resources/Info.plist。
2. 清理:
   a. 新增 --clean:DMG 与 sha256 生成并校验后删除 Release/internal/DerivedData、Scribe.xcarchive、Scribe.app,只保留 *.dmg 与 *.sha256;打印释放空间。
   b. 新增 --keep-archive:与 --clean 同用时保留 xcarchive(保留 dSYM 便于符号化崩溃日志)。
   c. 打包失败时不清理(保留现场)。
   d. 依赖缓存在 build/SourcePackages,--clean 不得删除。
3. 产物附带 Release/internal/Scribe-<版本>-<build>-internal.txt:版本、build、git commit hash(git rev-parse --short HEAD,工作区不干净时追加 -dirty 并警告)、构建时间、sha256。
4. --dry-run 覆盖新增参数;--help 与文档同步。

验收:bash -n 通过;负责人执行 `Scripts/package-internal.sh --offline --clean` 生成 Scribe-1.0.0-2-internal.dmg,Release/internal/ 只剩 dmg / sha256 / txt;再次执行(不加 --bump-build)应因同名报错;`--bump-build --offline --clean` 生成 build 3。单独提交 `G-8: …`,回复 commit hash、改动行号、dry-run 输出。
```


---

## F-17 · Agent-F · 打开带摘要的会话后历史窗口布局失效(侧栏空白、详情不能滚动)

```
你是 Scribe 项目 Agent-F。只改 App/Sources/Views/History/(必要时 HistoryViewModel 只读辅助)。先读 AGENTS.md(第 1 节第 18 条)。

现象(2026-12-14 负责人实测,另一台 Mac / 新装 build 2):历史窗口点选带摘要的会话(summary 2213 / 4032 字)后,左侧栏仍在但完全空白(连「暂无历史会话」空态都不显示);右侧详情只显示固定一部分,无法上下滚动、片段不再加载;缩放窗口不恢复。点选无摘要会话正常。数据库 5 条会话完好,无崩溃、无 Failed observing 日志。

Agent-0 分析:差异只在 SessionDetailView 顶部的 summaryCard(约 L324–):DisclosureGroup(默认展开)内嵌 ScrollView + .frame(maxHeight: 160),与下方 segmentsBody 的 ScrollView / LazyVStack(.frame(maxHeight: .infinity))同处一个无固定高度的 VStack,位于 NavigationSplitView detail 列。疑似嵌套滚动容器 + maxHeight 不确定高度导致布局循环 / 高度协商失败,详情吃掉整窗高度,侧栏 List 得到 0 高度(故空白且无空态)。

要做:
1. 先复现并确认:写 Preview 或 UI 测试数据(会话含 ≥ 4000 字中文摘要 + 10 条待办 + 200 片段),确认能复现;用 Xcode View Debugger 或在 sidebar / detail 加 GeometryReader 日志(仅 DEBUG)记录各列实际高度,回复中给出复现前后数值。若确认不是布局原因,停止修改并回报证据。
2. 修复(按确认的原因选择,推荐):
   - 摘要卡片不再内嵌 ScrollView:摘要正文默认最多显示若干行(lineLimit 约 6)+「展开全文」按钮,全文用 sheet 或 popover 展示(自带滚动);卡片高度由内容决定且有上限,用 .fixedSize(horizontal: false, vertical: true) 保证可计算。
   - 或把摘要卡片作为 segments 滚动区的首个 section(放进同一个 ScrollView / LazyVStack 头部),整个详情只有一个纵向滚动容器。
   - 待办 ForEach 同理不得引入第二个滚动容器。
   - 侧栏 List 不受详情影响:sidebar 列 .frame(minHeight: 0, maxHeight: .infinity),detail 根视图 .frame(maxWidth: .infinity, maxHeight: .infinity);不改 navigationSplitViewColumnWidth 规则。
3. 长文本安全:摘要中超长无空格行(URL、表格)可换行,不撑宽详情列。
4. 回归:无摘要会话、短摘要、长摘要(4000 字)、长摘要 + 30 条待办、切换会话、窗口缩放、English 界面均正常;侧栏始终显示列表或空态;详情可滚动到最后一个片段。
5. 单测 / 快照:若无 UI 测试框架,至少为摘要截断与「展开全文」状态写 ViewModel 级单测;回复附手测截图说明。

验收:xcodebuild Debug test 全过(基线 158);负责人在出问题的机器上用新包复测:点选两条带摘要会话,侧栏正常、详情可滚动到底。单独提交 `F-17: …`,回复 commit hash、原因结论与证据、改动行号。
```
