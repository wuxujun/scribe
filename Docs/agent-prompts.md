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
先阅读仓库根目录 AGENTS.md 与 Scribe-Agent分工文档.md 4.4 节。
任务:C-1 SessionManager 状态机
范围:只修改 Packages/ScribeSession/。
输入:ScribeCore 中的 SessionState、AudioCaptureService、Transcriber、Segment、ScribeError;测试用 ScribeCoreTesting 的 MockCaptureService、MockTranscriber。
输出:
- SessionManager(actor):idle→preparing→recording⇄paused→finishing→done;非法转换抛 ScribeError(或包内定义的转换错误,需在回复中说明)。
- 通过构造器注入一个 AudioCaptureService 与两个 Transcriber(me / remote),不得引用具体引擎类型。
- 开始时取一个 sessionOrigin(mach ticks),传给两个转写器的 start(sessionOrigin:)。
- 每路一个 Task:for await remoteAudio/micAudio → 对应 transcriber.feed;停止时先 stop 采集,再 finish 两个转写器,保证尾句不丢。
- 对外暴露状态流与两路(或合并前的)Segment 流;合并留给 C-2。
- 时间相关逻辑注入 Clock,测试不使用真实 sleep。
验收:用 Mock 驱动完整生命周期;非法状态转换抛错并有测试;停止时 finish 之前推送的片段全部可收到;转写器运行期出错时状态与错误可观察。
要求:遵守全局约束;完成后运行 swift build && swift test,并在回复中列出变更文件、验证结果、已知限制。
需要变更 ScribeCore 时,不要自行修改,提出变更请求并说明原因。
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
输入:ScribeCore 中的 ScribeError;只用 Foundation(URLSession),不引入第三方库。
输出:
- LLMClient 协议 + OpenAICompatibleClient:可配置 base URL / API key / model;complete 与 stream(SSE)两种调用;兼容 LiteLLM、Ollama。
- SSE 解析需处理中文 UTF-8 被拆包、多行 data、[DONE]。
- 错误分类;429/5xx 指数退避重试;支持取消(Task 取消即中断请求)。
- 默认拒绝非 HTTPS 的远程地址(localhost / 127.0.0.1 例外);API key 不进日志。
- MockLLMClient,供 E-2/E-3 与 App 测试使用(放在本包内的公开类型,或提出变更请求放入独立 testing product)。
- 默认关闭:客户端只在显式配置后可用;只发送文字,不发送音频。
验收:用 URLProtocol 拦截实现的本地假服务器测试:正常补全、流式、拆包中文、429 重试、5xx 重试耗尽、取消、非 HTTPS 被拒;测试不访问真实网络。
要求:遵守全局约束;完成后运行 swift build && swift test,并在回复中列出变更文件、验证结果、已知限制。
需要变更 ScribeCore 时,不要自行修改,提出变更请求并说明原因。
```

## F-1 · Agent-F · 菜单栏 App 骨架

```
你是 Scribe 项目的 Agent-F。
先阅读仓库根目录 AGENTS.md 与 Scribe-Agent分工文档.md 4.7 节。
任务:F-1 SwiftUI 菜单栏 App 骨架
范围:只修改 App/(目录尚不存在,由你创建)。
输入:ScribeCore 中的 SessionState、AudioLevels、AudioCaptureService、Transcriber;测试与 Preview 使用 ScribeCoreTesting 的 Mock。
输出:
- App 工程:Xcode 工程或 SwiftPM 可执行 target 二选一,在回复中说明理由;最低 macOS 15,Swift 5 模式;LSUIElement(无 Dock 图标)。
  若新建 Package/工程需要引用根 Package.swift 之外的配置,不要修改根 Package.swift,提出变更请求。
- MenuBarExtra:开始 / 停止 / 暂停;录制时长;两路电平(订阅 AudioCaptureService.levels);状态图标随 SessionState 变化。
- 架构:MVVM + @Observable,依赖注入,主 actor 更新 UI;中文文案放 String Catalog;每个界面有 Preview。
- 在 C-1 完成前,用 Mock 驱动一个最小的状态流转(不要自己实现 SessionManager);缺少的接口提变更请求,不得自造。
- 发布产物(.app)不得链接 ScribeCoreTesting;Mock 只用于 Preview 与测试 target。
验收:能启动并显示菜单;Mock 驱动下开始→暂停→恢复→停止流程正确,电平条随 Mock 推送变化;附截图或手测说明。
要求:遵守全局约束;完成后运行 swift build && swift test(以及 xcodebuild,如使用 Xcode 工程),并在回复中列出变更文件、验证结果、已知限制。
需要变更 ScribeCore 时,不要自行修改,提出变更请求并说明原因。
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
