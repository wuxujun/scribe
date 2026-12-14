# AGENTS.md — Mac 语音转文字应用(代号 Scribe)开发规范

> 面向 AI 编码 Agent。开始任何任务前先完整阅读本文件。

## 0. 项目概要

- 产品:macOS 菜单栏应用,实时转写「系统声音(对方)」+「麦克风(我)」,中文为主。
- 最低系统:macOS 15。语言:Swift 5 模式(swiftLanguageModes [.v5]),SwiftUI。
- 分发:自行分发(Developer ID 签名 + 公证 + Sparkle),非沙盒,Hardened Runtime。
- 默认完全离线,不上传音频。LLM 后处理为可选项,默认关闭。
- 工具链:Xcode 26+(SpeechAnalyzer 需要 macOS 26 SDK)。

## 1. 全局约束(所有 Agent 必须遵守)

1. 不引入未在本文件列出的第三方依赖;需要新增时先在 PR 说明理由。
2. 允许依赖:WhisperKit(自 v1.0.0 起由 `https://github.com/argmaxinc/argmax-oss-swift` 提供,使用其中的 `WhisperKit` product)、GRDB、Sparkle、OpenCC 的 Swift 绑定(或等价轻量实现)。
3. 所有 macOS 26 专属 API 必须包在 `if #available(macOS 26.0, *)` / `@available(macOS 26.0, *)` 内。
4. 音频回调线程不得做重计算、不得阻塞;重活用 AsyncStream 转到独立 Task。
5. 每个模块只依赖协议,不直接依赖具体引擎。
6. 不得修改其他 Agent 负责的目录,除非任务明确授权。
7. 每个任务必须带单元测试或可复现的验证步骤。
8. 提交前执行 `swift build` 与 `swift test` 必须通过;UI 任务另需给出截图或手测说明。
9. 不确定的 API 签名先查 Apple 文档与依赖版本源码,不要凭记忆编造。
10. 不得在日志中输出转写全文以外的用户敏感信息;默认日志级别 info。
11. 测试用 Mock(`MockCaptureService`、`MockTranscriber`、`TimedBuffer.silence`)来自 `ScribeCoreTesting` product,只允许在 testTarget 中依赖;App 与各包的生产 target 不得依赖它。
12. 除 ScribeCore 外,各包只依赖 ScribeCore 与白名单第三方库,包之间不得互相依赖;具体实现由 App 层注入。
13. 所有生产代码中的 AsyncStream 必须显式设置 bufferingPolicy,并在文档注释写明上限与丢弃策略(不能丢的数据流可无界,但须写明理由)。
14. 测试隔离:App 单元测试以 Scribe.app 为宿主进程运行。新增的 `default…()` 工厂或任何触碰真实资源
    (数据库文件、全局快捷键、Keychain、UserDefaults、文件系统中的用户目录)的代码,必须在
    `RuntimeEnvironment.isRunningUnitTests` 为 true 时改用隔离实现(内存数据库、Mock 后端、隔离 suite)。
15. 签名:开发期签名身份放在不提交的 `App/Signing.local.xcconfig`(见 App/README.md);
    提交的 `App/Signing.xcconfig` 保持 ad-hoc,不得写入 Team ID 或个人证书信息。
    Hardened Runtime 下所需的 entitlements 只加在 `App/Resources/Scribe.entitlements`,新增项须说明理由。
16. 生命周期约定:`SessionManager`、采集与转写实例一次性使用(每次录制新建);`SessionRecorder` 可复用
    (begin → record* → end → begin …)。App 在会话 `.done` 且合并流消费完之后才调用 recorder.end。
17. 日志中的错误描述使用 `privacy: .public`(不含转写文本),便于现场诊断;丢弃类日志须限频或汇总。
18. 版本控制与防丢(KI-14,2026-12-10 事故后新增):
    - 开工前 `git status` 必须干净;有他人未提交改动时先停下说明,不得覆盖或丢弃。
    - 每个任务(含修订)验收通过后立即 `git add` 本任务文件并提交,提交信息以任务号开头(如 `R-C4: …`、`F-17: …`);不得多个任务攒到一起再提交。
    - 禁止在工作区不干净时执行任何改写历史或丢弃改动的命令:`git filter-repo`、`git filter-branch`、`git reset --hard`、`git checkout .` / `git restore .`、`git clean -fd`、`git stash drop` 等;确需执行时先提交或备份,并在回复中说明。
    - 构建 / 打包 / 自检输出只能放在已被 .gitignore 忽略的路径(`build/`、`DerivedData/`、`Release/internal/`、`Release/dist/`、`Release/build/`、`SelfCheck/`、`Packages/*/.build/`);新增输出目录必须先加入 .gitignore。提交前核对 `git status` 中无构建产物,不得对整个仓库盲目 `git add -A`。
    - 单个文件 > 5 MB 不得提交(GitHub 上限 100 MB);素材与模型放已忽略目录。

## 2. 目录结构与归属

```
Scribe/
├─ Package.swift                    (workspace 级,Agent-0 维护)
├─ Packages/
│  ├─ ScribeCore/                   模型与协议(Agent-0)
│  │  ├─ Sources/ScribeCore/        生产代码
│  │  └─ Sources/ScribeCoreTesting/ 测试用 Mock(仅供 testTarget)
│  ├─ ScribeCapture/                采集(Agent-A)
│  ├─ ScribeASR/                    转写引擎(Agent-B)
│  ├─ ScribeSession/                会话与合并(Agent-C)
│  ├─ ScribeStorage/                SQLite 与导出(Agent-D)
│  └─ ScribeAI/                     LLM 后处理(Agent-E)
├─ App/                             SwiftUI 应用(Agent-F);工程由 XcodeGen 从 App/project.yml 生成,
│                                   只改 project.yml 后重新生成,不直接在 Xcode 中改工程设置
├─ Scripts/                         打包、签名、公证(Agent-G)
├─ Release/                         发布清单、变更日志、appcast 等发布产物(Agent-G)
├─ Tests/ScribeWorkspaceTests/      依赖图链接测试(Agent-0)
└─ Docs/                            ARCHITECTURE.md 等
```

## 3. 核心接口契约(ScribeCore,先于一切冻结)

> 以 `Packages/ScribeCore/Sources/ScribeCore` 源码为准;下面是摘要,完整文档注释与线程约束见源码与 `Docs/ARCHITECTURE.md`。

```swift
import AVFoundation

public enum Speaker: String, Codable, Sendable { case me, remote }

public struct Segment: Codable, Sendable, Identifiable, Equatable {
    public var id: UUID                // volatile 与对应 final 片段共享同一 id
    public var speaker: Speaker
    public var start: TimeInterval     // 相对会话起点(sessionOrigin),秒
    public var end: TimeInterval
    public var text: String
    public var isFinal: Bool
    public var confidence: Float?
    public init(id: UUID = UUID(), speaker: Speaker, start: TimeInterval, end: TimeInterval,
                text: String, isFinal: Bool = true, confidence: Float? = nil)
}

/// hostTime 为 mach absolute time ticks(与 AVAudioTime.hostTime 同一时基)。
/// buffer 发出后所有权转移,发送方不得再修改或复用。
public struct TimedBuffer: @unchecked Sendable {
    public let buffer: AVAudioPCMBuffer
    public let hostTime: UInt64
    public init(buffer: AVAudioPCMBuffer, hostTime: UInt64)
}

/// 每个实例只负责一路音频(Speaker 由 ASRConfig.speaker 决定)。实例不可重复使用。
public protocol Transcriber: AnyObject, Sendable {
    var segments: AsyncThrowingStream<Segment, Error> { get } // 单消费者;出错以 ScribeError 结束
    func start(sessionOrigin: UInt64) async throws            // 会话起点(mach ticks),用于换算秒
    func feed(_ input: TimedBuffer)                           // 任意线程调用,非阻塞,只入队
    func finish() async                                       // flush 剩余音频、输出 final、结束流
}

public protocol AudioCaptureService: AnyObject, Sendable {
    var remoteAudio: AsyncStream<TimedBuffer> { get }   // 系统声音(对方)
    var micAudio: AsyncStream<TimedBuffer> { get }      // 麦克风(我)
    var events: AsyncStream<CaptureEvent> { get }       // 设备变化、权限丢失、错误
    var levels: AsyncStream<AudioLevels> { get }        // 两路电平,10–20 Hz
    func start(filter: CaptureFilter) async throws
    func pause() async                                  // 流保持打开,不输出 buffer
    func resume() async throws
    func stop() async                                   // 结束所有流,实例不可再启动
}

public enum CaptureEvent: Sendable, Equatable {
    case deviceChanged, permissionLost(PermissionStatus), error(ScribeError)
    case noTargetAppsRunning(bundleIDs: [String])   // A-4:按应用过滤时无目标应用在运行(正常状态,非错误)
}
public enum CaptureFilter: Sendable, Equatable { case allSystemAudio, apps(bundleIDs: [String]) }

public enum PermissionState: String, Codable, Sendable { case notDetermined, granted, denied, restricted }
public enum PermissionKind: String, Codable, Sendable { case screenRecording, microphone }
public struct PermissionStatus: Codable, Sendable, Equatable {
    public var screenRecording: PermissionState
    public var microphone: PermissionState
    public var isFullyGranted: Bool { get }
}

public struct AudioLevels: Codable, Sendable, Equatable {
    public var remote: Float, mic: Float   // RMS,0...1
    public var hostTime: UInt64
}

/// 对应 sessions 表;D-1 与 F-4 共用。
public struct SessionRecord: Codable, Sendable, Identifiable, Equatable {
    public var id: UUID
    public var title: String
    public var startedAt: Date
    public var endedAt: Date?          // nil = 未正常结束(D-5)
    public var engine: ASREngineKind
    public var audioPath: String?
    public var summary: String?
}

public enum SessionState: String, Codable, Sendable { case idle, preparing, recording, paused, finishing, done }

public enum ASREngineKind: String, Codable, Sendable, CaseIterable { case appleSpeech, whisper, cloud }
public struct ASRConfig: Codable, Sendable, Equatable {
    public var locale: Locale          // 默认 zh-CN
    public var hotwords: [String]
    public var engine: ASREngineKind
    public var speaker: Speaker
}

public enum ScribeError: Error, Sendable, Equatable {
    case permissionDenied(PermissionKind)
    case deviceUnavailable(String)
    case engineUnavailable(ASREngineKind)
    case unsupportedLocale(String)
    case underlying(String)            // 错误描述;不得包含转写文本以外的敏感信息
}
```

线程约束要点:
- 音频回调线程只做 `continuation.yield`;`Transcriber.feed(_:)` 不得加锁等待、推理或 I/O。
- 每个 AsyncStream 只允许一个消费者。
- 两路转写器使用同一个 `sessionOrigin`,输出时间轴可直接合并(C-2)。
- 屏幕录制预检只能区分已授权/未授权;未授权时 A-3 返回 `notDetermined`,由引导页统一处理(F-3)。

规则:接口变更必须由 Agent-0 统一修改并通知所有 Agent,流程见 `Docs/ARCHITECTURE.md` 第 3 节。

## 4. 数据库模式(ScribeStorage)

```sql
CREATE TABLE sessions(
  id TEXT PRIMARY KEY, title TEXT, started_at REAL, ended_at REAL,
  engine TEXT, audio_path TEXT, summary TEXT
);
CREATE TABLE segments(
  id TEXT PRIMARY KEY, session_id TEXT REFERENCES sessions(id) ON DELETE CASCADE,
  speaker TEXT, start REAL, end REAL, text TEXT, is_final INTEGER, confidence REAL
);
CREATE VIRTUAL TABLE segments_fts USING fts5(text, content='segments', content_rowid='rowid');
CREATE TABLE hotwords(id INTEGER PRIMARY KEY, word TEXT UNIQUE, weight REAL DEFAULT 1.0);
CREATE TABLE settings(key TEXT PRIMARY KEY, value TEXT);
```

只保存 `isFinal == true` 的片段。中文 FTS 需要分词策略,先用 `unicode61` + 按字切分,见任务 D-3。

## 5. 任务清单

格式:ID | 负责 | 依赖 | 输入 | 输出 | 验收标准

### M0(已有参考实现,需整理)

| ID | 负责 | 依赖 | 任务 | 验收 |
|---|---|---|---|---|
| 0-1 | Agent-0 | — | 建立 workspace 与 ScribeCore,落地第 3 节接口 | `swift build` 通过,接口含文档注释(✅ 2026-11-23 完成) |
| 0-2 | Agent-A | 0-1 | 将 M0 的 Capture 迁移为 `ScreenCaptureKitCapture: AudioCaptureService` | 命令行 demo 可同时输出两路 buffer 计数 |
| 0-3 | Agent-B | 0-1 | 迁移 `AppleSpeechTranscriber`(zh-CN)与 `WhisperEngine` | 给定中文 wav,两引擎都输出文本 |
| 0-4 | Agent-B | 0-3 | 编写对比脚本:同一音频集输出 CER(字错率)报告到 `Docs/asr-benchmark.md` | 至少 10 段中文音频,含会议、视频、中英混说 |

### M1 MVP

| ID | 负责 | 依赖 | 任务 | 验收 |
|---|---|---|---|---|
| A-1 | A | 0-2 | 设备热插拔:监听默认输入/输出变化,自动重建 SCStream,发 `deviceChanged` | 拔插耳机后 3 秒内恢复出音 |
| A-2 | A | 0-2 | pause/resume,不释放权限 | 暂停期间无 buffer 输出 |
| A-3 | A | 0-2 | 权限检测:`CGPreflightScreenCaptureAccess` 与麦克风授权状态,暴露 `PermissionStatus` | 未授权时返回明确状态,不崩溃 |
| B-1 | B | 0-3 | 引擎工厂 `ASRFactory.make(config: ASRConfig)`,按系统版本和设置选择 | macOS 15 默认 Whisper,26 默认按 benchmark 结论 |
| B-2 | B | 0-3 | Whisper 滑动窗口 + 能量 VAD + 重叠去重(前后缀匹配) | 对 5 分钟音频,相邻片段无重复句 |
| B-3 | B | 0-3 | 输出 volatile(isFinal=false)与 final 两种 Segment,保证 id 稳定可替换 | UI 可原位更新草稿 |
| B-4 | B | B-2 | 简繁统一为简体(OpenCC) | 输入繁体输出简体,有测试 |
| C-1 | C | 0-1 | `SessionManager` 状态机:idle→preparing→recording→paused→finishing→done | 非法状态转换抛错并有测试 |
| C-2 | C | C-1,B-3 | 双路 Segment 按时间戳合并为单一有序流 | 乱序输入输出有序,有测试 |
| C-3 | C | C-2 | 串音去重:me 片段与 remote 片段时间重叠且相似度≥阈值则丢弃 me 片段(阈值可配置) | 构造用例通过 |
| F-1 | F | 0-1 | SwiftUI 菜单栏 App 骨架,开始/停止,录制时长,两路电平 | 能启动并显示菜单 |
| F-2 | F | F-1,C-2 | 悬浮字幕窗:置顶、可拖动、透明度、我/对方颜色 | 手测录屏 |
| F-3 | F | A-3 | 权限引导页,含跳转系统设置 | 未授权时自动弹出 |

### M2 完整版

| ID | 负责 | 依赖 | 任务 | 验收 |
|---|---|---|---|---|
| D-1 | D | 0-1 | GRDB 迁移与 DAO,按第 4 节建表 | 增删改查测试通过 |
| D-2 | D | D-1,C-1 | 会话落盘:final 片段实时写入 | 强杀进程后数据不丢(最多丢最近 10 秒) |
| D-3 | D | D-1 | 中文 FTS 搜索(按字切分或 bigram) | 搜“会议纪要”能命中含该词的片段 |
| D-4 | D | D-1 | 导出 TXT/MD/SRT/VTT/JSON | 各格式有快照测试,SRT 时间格式正确 |
| F-4 | F | D-3 | 历史列表、搜索、详情(点击文字高亮时间) | 手测 |
| F-5 | F | — | 设置页:引擎、麦克风、快捷键、存储位置 | 设置持久化 |
| F-6 | F | F-1 | 全局快捷键(开始/停止、显示字幕窗) | 后台可触发 |
| B-5 | B | 0-3 | 热词:Whisper 通过 prompt 注入;SpeechAnalyzer 视 API 能力实现 | 热词用例识别率提升有记录 |
| A-4 | A | 0-2 | 按应用过滤 `CaptureFilter.apps` | 只转写指定会议软件 |

### M3 智能化

| ID | 负责 | 依赖 | 任务 | 验收 |
|---|---|---|---|---|
| E-1 | E | 0-1 | OpenAI 兼容客户端(可配 base URL/key/model),支持流式 | 对 mock 服务器测试通过 |
| E-2 | E | E-1,D-1 | 摘要/待办/翻译;长会议分块再汇总 | 2 小时转写可生成摘要 |
| E-3 | E | E-1 | 标点补全与口癖清理(可选开关) | 不改变语义,有对照样例 |
| D-5 | D | D-2 | 崩溃恢复:启动检测未完成会话并提示恢复 | 强杀后能恢复 |
| D-6 | D | A-* | 可选保存 m4a | 音频与时间轴对齐 |

### M4 发布

| ID | 负责 | 依赖 | 任务 | 验收 |
|---|---|---|---|---|
| G-1 | G | F-* | `Scripts/build.sh`:archive、Developer ID 签名、Hardened Runtime | 脚本一键生成 .app |
| G-2 | G | G-1 | `Scripts/notarize.sh`:notarytool 提交、staple | 在干净 Mac 上无警告打开 |
| G-3 | G | G-2 | DMG 打包 | 拖拽安装可用 |
| G-4 | G | G-3 | Sparkle 集成、appcast 生成脚本 | 旧版本可更新到新版本 |
| G-5 | G | — | 文档:README、隐私说明、权限说明 | 评审通过 |

## 6. 并行与依赖

```
0-1 ─┬─ 0-2(A) ─ A-1,A-2,A-3 ─ A-4
     ├─ 0-3(B) ─ 0-4, B-1..B-5
     ├─ C-1 ─ C-2 ─ C-3
     ├─ D-1 ─ D-2,D-3,D-4 ─ D-5,D-6
     ├─ E-1 ─ E-2,E-3
     └─ F-1 ─ F-2,F-3 ─ F-4,F-5,F-6 ─ G-*
```

0-1 完成后,A、B、C、D、E、F 可完全并行。

## 7. 验收通用标准(DoD)

- 编译无警告(第三方警告除外)。
- 有测试,覆盖正常路径与至少一个异常路径。
- 公共 API 有文档注释。
- 无音频线程阻塞(用 Instruments 或日志耗时验证)。
- PR 描述包含:做了什么、怎么验证、已知限制。
- 已按第 1 节第 18 条单独提交(回复中给出 commit hash),`git status` 干净,无构建产物入库。

## 8. 手测场景(集成阶段)

1. Chrome 播放中文视频,对方通道有文字。
2. 腾讯会议/Zoom/Teams 会议,对方声音进入 remote。
3. 外放 vs 耳机,观察串音去重。
4. 连续录制 2 小时,观察内存、CPU、延迟。
5. 休眠唤醒、切换输出设备后能恢复。
6. 受保护流媒体是否被静音(待实测,结果写入 Docs/known-issues.md)。

## 9. 已知未验证项(Agent 必须实测后更新)

- M0 参考代码未经编译验证,API 签名以实际 SDK 为准。
- SpeechAnalyzer 中文准确率、热词支持程度。
- WhisperKit 模型名称与 DecodingOptions 字段,以所用版本为准。
- 屏幕录制授权在重签名后是否需要重新授权:**已实测**——ad-hoc 签名每次重新构建都会失效(KI-3);
  固定 Apple Development 签名后重新构建保持授权。Developer ID 签名(G-1)下待验证。
- 屏幕录制授权后是否需要重启 App 才生效:待 M1 手测 T-3 确认(F-0 已提供重启提示)。
- SpeechAnalyzer 输入时间轴:`AnalyzerInput.bufferStartTime` 只在首个 buffer 与间隙重新定位时设置,
  其余传 nil 按样本连续(KI-5 修复后实测稳定)。SpeechAnalyzer 暂无自定义词汇接口,影响 B-5。
- 已知问题与实测结论统一记录在 `Docs/known-issues.md`。

## 10. 单任务提示词模板(分发给 Agent 时使用)

```
你是 Scribe 项目的 Agent-{X}。
先阅读仓库根目录 AGENTS.md。
任务:{ID} {标题}
范围:只修改 {目录}。
输入:{依赖产物}
输出:{文件/类型}
验收:{验收标准}
要求:遵守第 1 节全局约束(尤其第 18 条:开工前 git status 干净、验收后立即单独提交、构建输出只放已忽略路径);完成后运行 swift build && swift test,并在回复中列出变更文件、验证结果、已知限制与 commit hash。
遇到接口不符合需要变更 ScribeCore 时,不要自行修改,提出变更请求说明原因。
```
