# 已知问题

> 维护者:Agent-0。来源:单元测试与代码审查之外的实测发现、AGENTS.md 第 8 / 9 节的实测结论。
> 状态:待修 / 修复中 / 已修复 / 不修(说明原因)。

| ID | 发现日期 | 模块 | 现象 | 复现 | 状态 | 负责 |
|---|---|---|---|---|---|---|
| KI-1 | 2026-11-25 | ScribeASR(B-2) | Whisper 相邻窗口重复输出:「然后我们主相去」之后又出「我们主相确认」 | `/tmp/long.wav`(9.4 s 合成中文),`swift run ASRDemo /tmp/long.wav --whisper-only` | 已修复(2026-11-26:ASRDemo /tmp/long.wav 输出 4 条 final,「我们主相」只出现一次,无跨窗口重复;ScribeASR 106 测试通过) | Agent-B |
| KI-2 | 2026-11-25 | ScribeAI(E-3) | 本地清理规则把含「谁 / 怎么 / 什么时候」的陈述句补成问号 | 代码审查 | 已修复(2026-11-26:只按句末语气词 / 疑问短语或句首「请问」判定;ScribeAI 86 测试通过) | Agent-E |
| KI-3 | 2026-11-25 | App 签名(F-1 / G-1) | 系统设置中已开启屏幕录制,引导窗口仍显示「未授权」 | M1 手测 T-3;`codesign -dv` 显示 `Signature=adhoc`、`TeamIdentifier=not set` | 已修复(开发机,2026-11-25):`App/Signing.xcconfig` 默认 ad-hoc 并 `#include?` 不提交的 `App/Signing.local.xcconfig`(Apple Development,Team NFRY5KY5YV),本机重新构建后授权保持。没有本地签名配置的机器 / CI 仍为 ad-hoc,每次构建授权失效(AGENTS.md 第 15 条,预期行为)。发布签名待 G-2(Developer ID + 公证) | Agent-F |
| KI-4 | 2026-11-25 | App 签名(Hardened Runtime) | 改为固定签名并开启 Hardened Runtime 后,麦克风无声 / 授权请求不出现(缺 `com.apple.security.device.audio-input`) | KI-3 修复后真机录制,「我」路无电平 | 已修复(2026-11-25:`App/Resources/Scribe.entitlements` 加入 audio-input,为唯一 entitlement,见 HANDOFF §4) | Agent-F |
| KI-5 | 2026-11-25 | ScribeASR(AppleSpeechTranscriber) | Apple 语音引擎:语速稍快时识别差 / 有时没有文字输出 | 用户实测(macOS 26);日志:18:28:08 起每 2 秒一条 `AnalyzerInput buffer dropped due to backpressure`(日志限频,实际为持续丢弃)持续约 77 秒,随后 `Remote track stopped` | 已修复(Agent-B:AnalyzerTimeline + TaskGroup 协调 + 自动重建;2026-11-25 Release 手测 3 次录制无 backpressure、无 track stopped) | Agent-B |
| KI-6 | 2026-11-25 | App(F-2)+ ScribeStorage(D-2) | 第二次及之后的录制,final 片段全部不落盘:日志反复出现「Attempted to record segment after session has ended. Ignored.」 | 同一次启动 App 内录制两次以上;第二次起的片段在数据库中缺失 | 已修复(2026-11-25 手测:同一次启动连续 3 次录制,片段数 12 / 11 / 6,日志无异常) | Agent-0 |
| KI-8 | 2026-11-25 | App(测试隔离) | App 单元测试在真实进程中写入真实数据库(产生空会话)、注册真实全局快捷键(OSStatus -9878 冲突) | 运行 xcodebuild test 后数据库出现 0 片段会话 | 已修复(Agent-0 代修;2026-11-25 验证:75 测试全过,测试前后真实库会话数均为 22):新增 RuntimeEnvironment 检测 XCTest 宿主;测试中共享数据库改为内存库、热键后端改为 MockHotKeyBackend、SettingsStore 使用 InMemoryKeychainStore 与隔离的 UserDefaults suite、字幕窗状态写入隔离 suite、App 入口不自动弹权限引导与注册热键;新增 RuntimeIsolationTests 3 项 | Agent-0 |
| KI-9 | 2026-11-26 | ScribeASR(B-5) | AppleSpeech 引擎不支持热词的结论来自 SDK 文档推断(contextualStrings 仅在 DictationTranscriber 文档声明),未实测 SpeechTranscriber 下是否生效 | 0-4 评测时用含专有名词素材对照:SpeechAnalyzer 设置 AnalysisContext.contextualStrings 前后 CER | 已关闭(2026-12-08 B-10 实测 contextualStrings 开 / 关转写逐字相同,AppleSpeech 不支持热词) | Agent-B |
| KI-10 | 2026-11-27 | ScribeStorage(D-6b)/ App(D-6c) | 录制中进程被强杀时 m4a 未写入 moov,D-5 恢复的会话录音无法播放(详情页提示不可用,转写不受影响) | 开启保存录音录制 1 分钟后 pkill -9 Scribe,重启恢复会话后打开详情 | 已修复(2026-12-10 D-7 / D-7b;2026-12-13 R-D7 / R-F 重做,recover.audio.playable PASS Δ 0.34 s) | Agent-D |
| KI-11 | 2026-12-08 | ScribeASR(WhisperEngine,B-2 / KI-1) | 窗口按 finalCutoff 把尾部重叠区的词延后给下一窗;下一窗解码返回空串(如触发 noSpeech / logProb 回退)时,延后内容丢失,表现为中段整句漏字 | B-8 日志:meeting-03 第 5 窗(12.58–17.58 s,cutoff 16.58 s)延后内容在第 6 窗空输出时丢失约 19 字 | 已修复(2026-12-08,B-8 修订:延后候选在下一窗未覆盖时定稿输出;deterministic 下 meeting-01 删除 126 -> 109) | Agent-B |
| KI-7 | 2026-11-25 | ScribeASR(WhisperEngine) | Whisper 中间推理一次超时即永久关闭 | — | 已修复(2026-12-10 B-13;2026-12-13 R-B13 重做并提交) | Agent-B |
| KI-12 | 2026-12-08 | ScribeSession / App | 串音事后撤回真机未确认触发;混合片段整段保留 | 外放大音量少说话录 3 分钟,查 reason=retracted | 待观察;**代码待 R-C5 / R-F 重做** | Agent-C / Agent-F |
| KI-13 | 2026-12-09 | ScribeCapture(VPIO)/ App | 扬声器防回声 macOS 强制 ducking,.min 仍降 8–10 dB,无法关闭;外放大时仍可能漏音 | 开启防回声外放录 40 s | 已知限制(开关默认关闭);**代码待 R-A7 / R-F 重做** | Agent-A / Agent-F |
| KI-14 | 2026-12-13 | 仓库 | 12-10 17:05 git filter-repo 结束时 reset --hard,12-08 ~ 12-10 未提交的已跟踪文件修改全部丢失(未跟踪新文件保留) | — | 已关闭(2026-12-13 重做批次 R 全部完成并提交;App 158、ScribeCapture 65 测试;全量自检 SelfCheck/20261213-172308 77 pass / 0 fail,与丢失前一致)。规则保留:每任务验收后立即提交,改写历史前 git status 必须干净,构建输出只放已忽略路径 | Agent-0 |

## 待实测项(AGENTS.md 第 8 / 9 节)

| 项 | 结论 | 来源 |
|---|---|---|
| 受保护流媒体(DRM)是否被静音 | 未实测 | §8-6 |
| 重签名后屏幕录制授权是否失效 | ad-hoc 签名:每次重新构建都会失效(KI-3,已实测);固定签名身份下待验证 | §9 |
| 屏幕录制授权后是否需要重启 App 才生效 | 未实测(M1 手测 T-3) | F-3 |
| SpeechAnalyzer 中文准确率、热词支持 | 未实测(等 0-4 素材) | §9 |
| 各会议软件的 remote 采集 | 未实测(M1 手测 T-14) | §8-2 |
