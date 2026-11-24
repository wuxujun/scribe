# Scribe 项目智能体分工文档

> 项目:Scribe — macOS 实时语音转文字应用(系统声音 + 麦克风,中文为主)
> 最低系统:macOS 15 | 语言:Swift 5 模式 + SwiftUI | 分发:自行分发(非沙盒、Hardened Runtime、Developer ID 签名 + 公证 + Sparkle)
> 默认完全离线;LLM 后处理为可选项,默认关闭。

---

## 1. 总览

共 8 个 Agent:Agent-0(架构)、Agent-A 到 Agent-G。执行顺序:

1. Agent-0 建立 workspace 并冻结 ScribeCore 接口。
2. Agent-A、B、C、D、E、F 并行开发(均基于协议与 Mock)。
3. 集成联调:真实权限、真实模型、真实会议场景。
4. Agent-G 在 M2 预演公证,M4 完成正式发布流程。

| Agent | 负责目录 | 核心职责 | 依赖 |
|---|---|---|---|
| 0 | 根 Package.swift、Tests/ScribeWorkspaceTests、Packages/ScribeCore、Docs/ARCHITECTURE.md、CI | 接口契约、Mock、工程骨架、接口变更仲裁 | 无 |
| A | Packages/ScribeCapture | ScreenCaptureKit 双路采集、热插拔、暂停恢复、权限检测 | ScribeCore |
| B | Packages/ScribeASR | SpeechAnalyzer + WhisperKit 双引擎、VAD、去重、简繁、中文评测 | ScribeCore、WhisperKit(argmax-oss-swift) |
| C | Packages/ScribeSession | 会话状态机、双路合并、串音去重 | ScribeCore |
| D | Packages/ScribeStorage | GRDB 存储、实时落盘、中文 FTS、导出 | ScribeCore、GRDB |
| E | Packages/ScribeAI | OpenAI 兼容客户端、摘要/待办/翻译、文本清理 | ScribeCore |
| F | App/ | 菜单栏、字幕窗、权限引导、历史搜索、设置、快捷键 | 全部包(经协议) |
| G | Scripts/、Release/ | 签名、公证、DMG、Sparkle、发布文档 | App 产物 |

## 2. 全局规则

1. 接口只由 Agent-0 修改;其他 Agent 只能提交变更请求并说明原因。
2. 每个 Agent 只修改自己负责的目录。
3. 不引入白名单之外的第三方依赖(允许:WhisperKit、GRDB、Sparkle、OpenCC 或等价轻量实现)。WhisperKit 自 v1.0.0 起由 `argmax-oss-swift` 仓库提供,使用其中的 `WhisperKit` product。
4. macOS 26 专属 API 必须包在 `#available` / `@available(macOS 26.0, *)` 内,macOS 15 必须可编译可运行。
5. 音频回调线程不得阻塞;重计算放入独立 Task,跨线程用有界 AsyncStream(生产实现须显式设置 `bufferingPolicy`,如 `.bufferingNewest(n)`,并在文档注释写明丢弃策略;`ScribeCoreTesting` 中的 Mock 为测试方便使用无界缓冲)。
6. 未实测的结论必须写「未实测」,不得编造数据(准确率、延迟、权限行为等)。
7. 不确定的 API 签名先查官方文档或依赖源码,不得凭记忆编造。
8. 日志使用 os.Logger,默认不打印转写全文,不打印密钥。
9. 提交前 `swift build` 与 `swift test` 必须通过;UI 任务另附截图或手测说明。
10. 默认离线;只有用户明确配置并开启 LLM 后,文字才可离开本机,且永不发送音频。

## 3. 核心接口(ScribeCore,由 Agent-0 冻结)

> 完整签名以 AGENTS.md 第 3 节与 `Packages/ScribeCore` 源码为准,此处只列概要。

- `Speaker`:me / remote
- `Segment`:id、speaker、start、end、text、isFinal、confidence;volatile 与 final 共享 id
- `Transcriber`:`segments`(AsyncThrowingStream,出错以 ScribeError 结束)、`start(sessionOrigin:)`、`feed(_ input: TimedBuffer)`、`finish()`
- `AudioCaptureService`:remoteAudio 流、micAudio 流、events 流、start(filter)、pause、resume、stop
- `TimedBuffer`(hostTime 为 mach ticks)、`CaptureEvent`(deviceChanged / permissionLost(PermissionStatus) / error(ScribeError))、`CaptureFilter`
- `AudioCaptureService.levels`:两路电平流(`AudioLevels`,RMS 0...1,10–20 Hz),供 F-1 电平表
- 补充类型:PermissionState、PermissionKind、PermissionStatus、SessionState、ASREngineKind、ASRConfig(含 speaker)、ScribeError、`SessionRecord`(对应 sessions 表)
- Mock:MockCaptureService、MockTranscriber、`TimedBuffer.silence`,位于独立 product `ScribeCoreTesting`,只允许 testTarget 依赖

## 4. 各 Agent 详细分工

### 4.1 Agent-0 架构与工程骨架

**任务 0-1**:建立 workspace 与 ScribeCore。

交付物:
- 根 Package.swift(swift-tools-version 6.0、swiftLanguageModes [.v5]、platforms macOS 15),聚合 6 个本地包
- ScribeCore 全部接口与文档注释,Mock 实现及其测试
- 其余包的空壳与占位测试
- Docs/ARCHITECTURE.md(依赖图、线程模型、接口变更流程)
- CI:swift build + swift test

验收:干净检出后 build/test 通过;无循环依赖;所有 public 声明有文档注释。(✅ 2026-11-23 完成)
特别要求:发现 AGENTS.md 接口设计问题时先提出,不得静默修改。

### 4.2 Agent-A 采集

| ID | 任务 | 验收 |
|---|---|---|
| 0-2 | ScreenCaptureKitCapture(含 `levels` 电平流,在独立 Task 中计算 RMS):单个 SCStream 同时输出 .audio 与 .microphone;16 kHz 单声道;画面 2×2、1 fps;excludesCurrentProcessAudio;CMSampleBuffer→AVAudioPCMBuffer 转换;hostTime 同一时钟 | CaptureDemo 运行 10 秒,打印两路 buffer 数、时长、格式 |
| A-1 | 设备热插拔:监听默认输入/输出变化,500 ms 防抖,自动重建 stream,发 deviceChanged | 插拔耳机 3 秒内恢复 |
| A-2 | pause / resume | 暂停期间无 buffer |
| A-3 | 权限检测与请求(屏幕录制、麦克风),返回 `PermissionStatus`;运行中丢失发 `permissionLost(PermissionStatus)`;打开系统设置的辅助方法。屏幕录制预检无法区分未询问与已拒绝,未授权统一返回 `notDetermined` | 未授权不崩溃 |
| A-4 | 按应用过滤(M2 再做,现在只预留设计) | — |

产出文档:Docs/capture-notes.md(时间戳偏差、buffer 格式、重建耗时、各会议软件实测、DRM 内容是否静音、重签名后授权是否失效,未测写「未测」)。

### 4.3 Agent-B 转写引擎

| ID | 任务 | 验收 |
|---|---|---|
| 0-3 | AppleSpeechTranscriber(zh-CN,含 isAvailable、locale、AssetInventory 下载、bestAvailableAudioFormat、finalizeAndFinishThroughEndOfInput)与 WhisperEngine(中文、16 kHz Float32、模型可配置) | ASRDemo 对中文 wav 输出文本 |
| 0-4 | 中文准确率对比:CER、实时率、首字延迟;至少 10 段音频(会议、视频、背景音乐、中英混说、专有名词) | Docs/asr-benchmark.md 含硬件与版本信息、默认引擎建议 |
| B-1 | ASRFactory:显式指定优先,否则按 benchmark;初始化失败自动回退 | 选择逻辑可注入测试 |
| B-2 | Whisper 滑动窗口(约 5 秒 + 1 秒重叠)、能量 VAD、重叠去重、积压丢弃 | 5 分钟音频无重复句 |
| B-3 | volatile 与 final 使用稳定 id | 测试 id 不变 |
| B-4 | 简繁统一为简体 | 繁入简出 |
| B-5 | 热词(M2 再做) | — |

注意:评测音频由项目负责人提供;没有素材时只交付评测框架与素材清单,不得编造结果。

### 4.4 Agent-C 会话与合并

| ID | 任务 | 验收 |
|---|---|---|
| C-1 | SessionManager(actor)状态机:idle→preparing→recording⇄paused→finishing→done;注入采集与两个转写器;停止时尾句不丢 | Mock 驱动完整生命周期,非法转换抛错 |
| C-2 | SegmentMerger:两路转写器使用同一 `sessionOrigin`,时间轴已统一;乱序容忍窗口(默认 1.5 秒);volatile 透传、final 替换;结束冲刷 | 乱序/交叠/单路沉默输入顺序正确 |
| C-3 | 串音去重:me 片段与 remote 片段时间重叠且字符相似度 ≥ 阈值(默认 0.8)则丢弃;短句防误杀;可开关 | 完全重复、部分重复、不同内容、中英混杂、短句均有测试 |

依赖提示:C-2、C-3 的参数需等 A、B 的实测数据后校准,先做成可配置项并标注「待实测」。时间逻辑注入 Clock,测试不用真实 sleep。

### 4.5 Agent-D 存储与导出

| ID | 任务 | 验收 |
|---|---|---|
| D-1 | GRDB DatabasePool(WAL)、迁移、表:sessions/segments/segments_fts/hotwords/settings;Repository 协议;ValueObservation 封装 | CRUD、级联删除、迁移测试 |
| D-2 | SessionRecorder 批量落盘(默认 20 条 / 2 秒);失败不影响实时转写 | 强杀后最多丢一个批次 |
| D-3 | 中文全文检索:按字 + bigram 预处理;SearchService 含高亮范围与分页 | 搜「会议纪要」命中;单字查询有上限;记录实测耗时 |
| D-4 | 导出 TXT / Markdown / SRT / VTT / JSON;字幕拆行;JSON 含 schemaVersion | 快照测试、时间格式反向校验 |
| D-5 | 崩溃恢复(M3 再做,预留 listUnfinished) | — |
| D-6 | 保存音频(M3 再做,保留 audio_path) | — |

规则:迁移一经发布不可修改,只能追加。

### 4.6 Agent-E LLM 后处理

| ID | 任务 | 验收 |
|---|---|---|
| E-1 | OpenAI 兼容客户端(兼容 LiteLLM、Ollama):complete / stream;SSE 解析(含中文被拆包);错误分类、429/5xx 退避重试、取消;默认拒绝非 HTTPS 远程地址;密钥不入日志;MockLLMClient | 本地假服务器测试各类场景 |
| E-2 | 摘要、待办(带来源时间戳)、翻译(保持 id 对应);长会议 map-reduce 分块汇总;JSON 容错解析与一次重试;提示词有版本号 | 分块边界与 JSON 容错测试 |
| E-3 | 标点补全与口癖清理;差异 >30% 或数字/英文变化则回退原文;保留原文;默认关闭 | 回退保护测试 |

隐私:提供「发送前预览」接口与调用统计(不记录正文);只发送文字,不发送音频。

### 4.7 Agent-F SwiftUI 应用

| ID | 任务 | 验收 |
|---|---|---|
| F-1 | 菜单栏骨架(LSUIElement、开始/停止/暂停、时长、两路电平、状态图标) | Mock 驱动生命周期 |
| F-2 | 悬浮字幕窗(NSPanel 置顶、跨 Space、可拖动缩放、透明度、点击穿透、按 id 原位更新草稿) | 全屏与多 Space 手测 |
| F-3 | 权限引导(两项权限、用途说明、自动刷新、运行中丢失重新引导) | 已授权 / 未授权 / 受限三种状态展示正确(屏幕录制的未授权统一引导去系统设置) |
| F-4 | 历史、搜索(300 ms 防抖、高亮)、详情、重命名/删除/导出、摘要入口 | 1 万条片段滚动流畅 |
| F-5 | 设置页(引擎、语言、简繁、麦克风、耳机关闭去重、AI 配置、存储);API Key 存 Keychain | 设置持久化,密钥不入日志 |
| F-6 | 全局快捷键 | 后台可用,可自定义 |

架构:MVVM + @Observable,依赖注入,主 actor 更新 UI,中文文案放 String Catalog,每个界面有 Preview。缺接口(如音频电平流、Session 模型)时提变更请求,不得自造。

### 4.8 Agent-G 签名与发布

| ID | 任务 | 验收 |
|---|---|---|
| G-1 | build.sh:Developer ID 签名、Hardened Runtime、安全时间戳、由内到外签名;entitlements 最小化并说明理由 | codesign 校验通过 |
| G-2 | notarize.sh:notarytool 提交、失败自动拉日志、staple、validate、spctl;凭据不入脚本;M2 预演 | 留存成功日志 |
| G-3 | make-dmg.sh:App 公证后打 DMG,再签名、公证、staple | 干净 Mac 直接打开无拦截 |
| G-4 | Sparkle 2 集成:密钥管理与备份、SUPublicEDKey、SUFeedURL、generate_appcast;封装更新控制器 | 本地端到端升级;篡改包校验失败 |
| G-5 | 发布清单、变更日志模板、README 权限与隐私说明、常见问题 | 按清单从零发一版 |

注意:
- 签名和公证需要真实凭据,Agent 无法独立验证,未实测步骤须标注。
- Sparkle 的 EdDSA 签名与 Apple 公证是两套机制,需同时使用。
- 命令行参数以所用版本的 --help 与官方文档为准。
- 屏幕与系统音频录制是 TCC 权限,不由 entitlement 授予,需核实。

## 5. 依赖关系

```
0-1 ─┬─ 0-2(A) ─ A-1,A-2,A-3 ─ A-4
     ├─ 0-3(B) ─ 0-4, B-1..B-5
     ├─ C-1 ─ C-2 ─ C-3
     ├─ D-1 ─ D-2,D-3,D-4 ─ D-5,D-6
     ├─ E-1 ─ E-2,E-3
     └─ F-1 ─ F-2,F-3 ─ F-4,F-5,F-6 ─ G-*
```

跨 Agent 依赖:
- C-2、C-3 的参数依赖 A、B 的实测数据。
- D-2 依赖 C-1 的会话输出。
- F-3 依赖 A-3 的权限接口;F-4 依赖 D-1、D-3。
- E-2 与 D-1 联调后才能写回 sessions.summary。
- B-1 的默认引擎依赖 0-4 的结论。
- G 依赖 F 的可运行 App。

## 6. 里程碑

| 阶段 | 内容 | 主要参与 | 周期 |
|---|---|---|---|
| M0 | 双路采集 + 两引擎 + 中文评测 | 0、A、B | 1 周 |
| M1 | MVP:字幕窗、合并、去重、权限引导 | A、B、C、F | 2–3 周 |
| M2 | 历史搜索、导出、热词、快捷键、公证预演 | D、F、B、A、G | 2 周 |
| M3 | LLM 摘要翻译、崩溃恢复、保存音频 | E、D | 2 周 |
| M4 | 签名公证、DMG、自动更新、文档 | G、F | 1 周 |

## 7. 通用验收标准(DoD)

- 编译无警告(第三方除外)。
- 有测试,覆盖正常路径与至少一个异常路径;CI 上不依赖权限、模型下载与网络。
- 公共 API 有文档注释。
- 音频线程无阻塞。
- PR 描述包含:做了什么、怎么验证、已知限制。

## 8. 集成手测场景

1. Chrome 播放中文视频,对方通道有文字。
2. 腾讯会议 / Zoom / Teams 会议,对方声音进入 remote。
3. 外放 vs 耳机,观察串音去重。
4. 连续录制 2 小时,观察内存、CPU、延迟。
5. 休眠唤醒、切换输出设备后能恢复。
6. 受保护流媒体是否被静音(待实测)。

## 9. 需要项目负责人提供或决策

| 事项 | 影响 |
|---|---|
| 中文评测音频(10 段以上,含人工校对文本) | Agent-B |
| ~~Session 模型放在哪里~~ 已决定:ScribeCore `SessionRecord`(2026-11-23) | D、F |
| ~~音频电平流接口~~ 已决定:`AudioCaptureService.levels`(2026-11-23) | 0、A、F |
| 两路时间戳实测偏差 | A、C |
| Apple 开发者账号、Developer ID 证书、Team ID、公证凭据 | G |
| 更新源托管地址 | G |
| 真实会议环境手测 | A、B、C、F |

## 10. 已知风险与未验证项

- M0 参考代码未经编译验证,API 以实际 SDK 为准。
- SpeechAnalyzer 中文准确率、热词支持程度未知。
- WhisperKit 模型名与 DecodingOptions 字段以所用版本为准。
- 串音去重阈值为暂定值,需真实数据校准。
- 重签名后屏幕录制授权是否失效未测。
- 受保护流媒体是否被静音未测。

## 11. 单任务派发模板

```
你是 Scribe 项目的 Agent-{X}。
先阅读仓库根目录 AGENTS.md。
任务:{ID} {标题}
范围:只修改 {目录}。
输入:{依赖产物}
输出:{文件/类型}
验收:{验收标准}
要求:遵守全局约束;完成后运行 swift build && swift test,并在回复中列出变更文件、验证结果、已知限制。
需要变更 ScribeCore 时,不要自行修改,提出变更请求并说明原因。
```
