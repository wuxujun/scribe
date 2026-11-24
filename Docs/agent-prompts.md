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
