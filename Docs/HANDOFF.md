# Agent-0 交接说明(新会话从这里开始)

> 更新:2026-11-26。新会话的 Agent-0 先读本文件,再按「必读文件」顺序阅读,不要依赖旧会话记忆。
> 规范与代码以本仓库为准,不使用 Quick Space。

## 1. 角色与工作方式

- 你是 Scribe 项目的 **Agent-0**(架构与工程骨架、接口变更仲裁、验收)。
- 其他 Agent(A–G)由项目负责人手动派发:Agent-0 写提示词 → 负责人转发 → 负责人把回复与命令输出贴回 → Agent-0 验收。
- 验收方式:读代码(仓库在负责人的 Mac 上,可直接读写)+ 请负责人在本机跑测试 / 手测并贴输出。
  Agent-0 的执行环境**无法调用 swift / xcodebuild / git**(xcode-select 被沙盒拦截),不要假装跑过。
- 负责人授权时 Agent-0 可直接修改其他 Agent 的目录,并在 `Docs/ARCHITECTURE.md` 变更记录中注明「Agent-0 代修」。
- 回复用中文;给命令时要可直接复制;只看汇总行(`grep -E "Executed|error:|TEST"`)。

## 2. 必读文件(按顺序)

1. `AGENTS.md`:全局约束(第 1 节 1–17 条)、目录归属、第 3 节接口摘要、第 9 节实测结论
2. `Docs/ARCHITECTURE.md`:依赖图、线程模型、**变更与验收记录**(每个任务的结论都在表格末尾)
3. `Docs/known-issues.md`:已知问题(KI-n)与待实测项
4. `Docs/agent-prompts.md`:已派发的全部提示词;末尾「第六批任务」是当前进行中的批次
5. `Docs/m1-manual-test.md`:真机手测清单(47 项:M1 T-1–T-27 + D-5 / A-4 / D-6 / 热词 / 更新入口 T-28–T-47,未开始填写)
6. `Docs/capture-notes.md`、`Release/CHECKLIST.md`、`Release/SPARKLE.md`、`App/README.md`(按需)

## 3. 当前状态

### 已完成并验收
- M0:0-1(含 0-1.1 ScribeCoreTesting、0-1.2 levels / SessionRecord、0-1.3 CI 依赖检查、0-1.4 `CaptureEvent.noTargetAppsRunning`)、0-2、0-3
- M1:A-1/2/3、B-1~B-4、C-1~C-3、F-0~F-3
- M2:D-1~D-4、F-4~F-6、A-4(含 App 接入)
- M3:E-1~E-3、D-5
- M4:G-1~G-4 脚本(dry-run 通过;真实发布需付费 Developer Program,未实测)
- 已修复:KI-1~KI-6、KI-8

### 最近一次测试结果(2026-11-26,负责人本机)
| 目标 | 测试数 |
|---|---|
| ScribeCore | 14 |
| ScribeCapture | 43 |
| ScribeASR | 144(2 个 live 测试按设计跳过,2026-12-08) |
| ScribeSession | 43 |
| ScribeStorage | 90 |
| ScribeAI | 86 |
| App(xcodebuild test) | 115(2026-12-08,Agent 自报) |
依赖检查 `python3 .github/scripts/check_testing_deps.py .` 通过。

### 进行中:第六批(见 agent-prompts.md「第六批任务」)
| 任务 | Agent | 状态 |
|---|---|---|
| Sparkle 接入 App | F | ✅ 2026-11-26 验收通过(App 87 测试本机确认;端到端待 G-2) |
| G-5 文档 + appcast.sh 修复(不得在全局 DerivedData 搜 generate_appcast) | G | ✅ 2026-11-26 验收通过(shellcheck 未安装未检查) |
| B-5 热词(Whisper prompt;Apple 引擎查 SDK,无则写明不支持) | B | ✅ 2026-11-26 验收通过(Apple 不支持;近音替换不做;KI-9 待实测) |
| D-6a 音频旁路 → D-6b 写入 m4a → D-6c 接入与播放 | C → D → F | ✅ 2026-11-27 全部验收通过(D-6c 修订后;回放对齐待手测) |

### 待办(未派发)
- 第七批 H-1:✅ 2026-11-27 验收通过(热词效果手测未实测,并入 0-4)
- 0-4 评测:等负责人按 `Benchmarks/README.md` 准备 ≥10 段素材;之后校准 B-1 默认引擎、Whisper 默认模型、B-2 / B-3 / C-2 / C-3 参数,并处理 KI-7
- 手测:M1 全部 27 项、D-5(录制中 `pkill -9` 后恢复)、A-4(只采集 Chrome)、D-6(开启保存录音,录制 3 秒后说话,点击时间戳播放误差 < 0.3 s;删除会话后音频目录消失)
- 负责人决定:是否加入付费 Apple Developer Program(G-1 export、G-2 公证、Sparkle 端到端)

### 第八批(待派发):命令行自检替代手测
| 任务 | Agent | 状态 |
|---|---|---|
| S-1 CaptureDemo --self-check(两路 wav、抖动统计、设备监听) | A | ✅ 2026-11-28 二次修订后实跑验收通过(callbackSchedulingDelay 实测与 capture-notes 原记录量级一致) |
| S-2 ASRDemo --self-check(时间轴、重复、繁体、CER、热词命中) | B | ✅ 2026-11-27 实跑通过(14 pass / 0 fail / 4 skip) |
| S-3 Scribe.app --self-check / --crash-after / --self-check-recover(隔离 work-dir,端到端含落盘、音频对齐、恢复) | F | ✅ 2026-11-29 排查后实跑验收通过(10 pass;persist.session 为真实回归已修复,audio.alignment 为自检工具检测逻辑缺陷已修正) |
| S-4 Scripts/selfcheck.sh 一键串联 + SelfCheck/ 汇总报告 | G | 已交付,未正式运行;疑需改用 open -n -W 启动 Scribe(TCC 责任进程) |
覆盖关系见 agent-prompts.md「第八批任务」末尾表格;首次授权、窗口 / 全屏、会议软件、长时间运行仍需人工。

### 第九批(待派发)
| 任务 | Agent | 状态 |
|---|---|---|
| B-6 ASRBenchmark CER 数字归一化(万/千分位/中文数字/小数与百分号) | B | ✅ 2026-12-07 验收通过;原始音频重跑 AppleSpeech CER 4.1%(15.6% 已保留) |
| B-7 Whisper 加载失败记录真实错误 + 优先本地缓存 + ASRBenchmark --whisper-model-dir | B | ✅ 2026-12-08 验收通过(真实错误为联网下载被拒;本地缓存优先加载;ScribeASR 134 测试) |
| B-8 Whisper 评测结果不稳定与大段漏字排查(疑似 accelerated 喂入触发积压丢弃;KI-7) | B | ✅ 2026-12-08 修订后验收通过(回退可配置且默认不变;--repeat / --deterministic;KI-11 已修) |
| B-9 Whisper 默认模型 tiny -> base(ScribeASR 单一常量 + README / FAQ) | B | ✅ 2026-12-08 验收通过(默认 base,单一常量;README / FAQ 已同步) |
| F-7 设置页 Whisper 默认模型文案同步(「默认轻量模型」-> 引用 WhisperEngine.defaultModelName) | F | ✅ 2026-12-08 验收通过(文案取自 WhisperEngine.defaultModelName;App 110 测试) |

### 未关闭的已知问题
- KI-7:Whisper 中间推理 1–2 s 超过 1 s 间隔后被永久关闭 → 放到 0-4 处理(改为自适应间隔)

## 4. 关键约定(踩过的坑)

- **签名**:`App/Signing.xcconfig` 保持 ad-hoc;个人签名在不提交的 `App/Signing.local.xcconfig`
  (Apple Development,Team ID 在该文件中)。ad-hoc 每次重新构建都会丢失屏幕录制授权(KI-3)。
- **工程**:XcodeGen,只改 `App/project.yml`,新增文件后要 `cd App && xcodegen generate`;YAML 不能用 Tab。
- **entitlements**:只有 `com.apple.security.device.audio-input`(Hardened Runtime 下麦克风必需,KI-4)。
- **AppleSpeech 时间轴**:只在首个 buffer / 间隙重新定位时设置 `bufferStartTime`(KI-5)。
- **生命周期**:SessionManager 一次性;SessionRecorder 可复用;App 在 `.done` 且合并流消费完后才 `recorder.end`(KI-6)。
- **测试隔离**:App 测试以 Scribe.app 为宿主;`RuntimeEnvironment.isRunningUnitTests` 下用内存库、Mock 热键、内存 Keychain、隔离 UserDefaults(KI-8)。
- **区分日志来源**:`debug.dylib` 或进程 `xctest` 的日志来自测试;手测看 Release 构建并 `grep -v debug.dylib`。
- **手测前**:`pkill -x Scribe` 并确认已退出,否则会跑旧进程。
- 引擎:macOS 26 默认 AppleSpeech(主力,0-4 三条样本 CER 2.4–4.1%);Whisper 默认 base(2026-12-08 由 tiny 改为 base,CER 均值 18.9–28.8%),仅作 macOS 15 备用。

- 2026-12-08 B-10(Agent-B,AppleSpeech contextualStrings 实验开关,验证 KI-9):✅ 验收通过(ScribeASR 148 测试);真机对照:开关开/关 4 条素材转写逐字相同,KI-9 结论为 contextualStrings 对 SpeechTranscriber 无效。
- 2026-12-08 0-4 评测阶段小结写入 Docs/asr-benchmark.md 第 7 节(4 条素材;macOS 26 默认 AppleSpeech、Whisper 默认 base、KI-9 实测无效)。
- 2026-12-08 第十批小改:F-8(Agent-F)✅ 已验收(App 112 测试);B-11(Agent-B)✅ 已验收(上限 111 取自 WhisperKit 常量;ScribeASR 150 测试)。第十批关闭。
- 2026-12-08 m1-manual-test.md 第二版:47 项拆为 A 人工必测 33 项 / B 自检已覆盖 14 项(ID 不变);准备节签名说明按是否有 Signing.local.xcconfig 区分(KI-3)。
- 2026-12-08 known-issues:KI-3 改为已修复(本机固定签名,ad-hoc 为无本地配置时的预期行为),补 KI-4(Hardened Runtime 麦克风 entitlement,已修复)。
- 2026-12-08 自检 SelfCheck/20261208-194552:29 pass / 5 fail。A-6(Agent-A)✅ 已验收(实机不再崩溃,报告生成;ScribeCapture 54 测试);7.recover 失败已查明为自检时序问题(8 s 时 Apple 尚无 final,空会话被正常清理;真实库未受影响),F-9(Agent-F)✅ 已验收。2026-12-08 21:01 重跑 Scripts/selfcheck.sh 全绿:50 pass / 0 fail / 3 skip(热词命中 2 项、外放串音按默认跳过)。
