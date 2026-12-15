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
- 2026-12-10 派发 G-7(Agent-G,只改 Scripts / 文档):内部分发打包(无 Developer ID):通用二进制 Release 构建、Apple Development 或 ad-hoc 由内而外签名并校验 Hardened Runtime / entitlements、DMG 含应用程序快捷方式与中英文安装说明、sha256;现有公证流程不变。待回复。
- 2026-12-10 G-7(Agent-G)代码审查通过:新增 Scripts/package-internal.sh(build.sh / make-dmg.sh 未改);xcodebuild archive 通用二进制,失败提示 --arch arm64;--adhoc 时 CODE_SIGNING_ALLOWED=NO 后由内而外签 Sparkle 组件与 App;校验 Hardened Runtime、entitlements 仅 audio-input、lipo;DMG 含 Applications 链接与中英文安装说明 + sha256;Sparkle 未配置时检查更新保持禁用(只读核对)。风险待实跑:Apple Development 自动签名若嵌入 provisioning profile,entitlements 可能多出 application-identifier / team-identifier 导致严格校验失败(届时用 --adhoc 或放宽校验)。待负责人实跑并在另一台 Mac 安装验证。
- 2026-12-10 应用图标:由 Docs/scribe.png(2048×2048 RGBA,透明圆角,主体约占 85%)生成 App/Resources/Assets.xcassets/AppIcon.appiconset(16–512 @1x/@2x 共 10 张),project.yml 增加 ASSETCATALOG_COMPILER_APPICON_NAME: AppIcon。需 `cd App && xcodegen generate` 后构建验证;Info.plist 未手工加 CFBundleIconName(由 actool 合并)。
- 2026-12-10 应用图标 ✅:xcodegen generate + Release 构建 BUILD SUCCEEDED,产物含 AppIcon.icns / Assets.car,CFBundleIconName=AppIcon。构建另有 4 条 Swift 6 并发警告(AppModel.swift:451/819、UpdaterController.swift:175、HotwordStore.swift:458),与图标无关,Swift 5 模式下不影响,待后续统一清理。
- 2026-12-11 G-7 实跑:Scripts/package-internal.sh 成功(默认 Apple Development 签名),codesign --verify --deep --strict 通过、Hardened Runtime、entitlements 仅 audio-input、通用二进制 x86_64 arm64;产物 Release/internal/Scribe-1.0.0-1-internal.dmg(12 MB,sha256 3c1d2238…a7fd,含新应用图标)。待另一台 Mac 安装验证后关闭 G-7。另:首次实跑因全新 DerivedData 拉取 GRDB 子模块失败(代理 127.0.0.1:8889 不可用),复制 build/SourcePackages 后解决,建议后续给脚本加复用 SourcePackages 选项。
- 2026-12-12 G-7 ✅ 验收关闭:负责人在另一台 Mac / 新用户账户安装 Scribe-1.0.0-1-internal.dmg,首次打开放行、麦克风与录屏与系统录音授权、两路转写、新图标、检查更新禁用均正常。
- 2026-12-12 派发 G-7 修订(Agent-G,package-internal.sh 默认 -clonedSourcePackagesDirPath 复用 build/SourcePackages,--fresh-packages / --offline / 依赖失败提示)与 F-16(Agent-F,清理 4 条 Swift 6 并发警告并扫描同类模式,不改语言模式与行为),待回复。
- 2026-12-13 G-7 修订(Agent-G)代码审查通过:package-internal.sh 默认 -clonedSourcePackagesDirPath build/SourcePackages(已含 workspace-state.json 与完整 GRDB SQLiteLib 子模块),新增 --source-packages / --fresh-packages / --offline(互斥校验;--offline 缺缓存直接报错并加 -disableAutomaticPackageResolution),失败时只读提示代理排查;bash -n 通过,build.sh / make-dmg.sh / App / Packages 未改。待负责人断开代理实跑。
- 2026-12-13 G-7 修订 ✅ 验收关闭:删除 Release/internal/DerivedData 后 `Scripts/package-internal.sh --offline` 成功(复用 build/SourcePackages,不联网),签名 / Hardened Runtime / entitlements / x86_64 arm64 校验通过;产物 Scribe-1.0.0-1-internal.dmg 12 MB,sha256 f7a816f9…2b71。F-16 待回复。

## 5. 2026-12-13 代码丢失与恢复(KI-14)

- 事故:2026-12-10 17:05 运行 git filter-repo(清理 build 产物,提交 5a0a699 已推送 origin)结束时 reset --hard;12-08 ~ 12-10 所有**未提交**的已跟踪文件修改丢失。reflog / fsck / stash / Agent 工具历史 / Time Machine 均无可恢复内容。保留:未跟踪新文件(ASRErrorClassifier、VPIOMicCapture、LeakageAnalyzer、AudioArchiveRecovery、PackageLocalization 及对应测试)与 17:05 之后的修改(应用图标 Assets.xcassets + project.yml、Scripts/package-internal.sh 含 G-7 修订、F-16 三处修改)。
- 丢失前已验收的工作(重做时以 agent-prompts.md「重做批次 R」为准):C-4 / C-5 / C-6、F-10 ~ F-15(含修订)、B-12、B-13(KI-7)、A-7(含修订 1–3)、F-14 修订 2、D-7 / D-7b(KI-10)、G-6;最后一次全量自检(丢失前)77 pass / 0 fail(SelfCheck/20261210-045732、20261210-164933 报告仍在)。
- 12-11 / 12-13 打包的 Scribe-1.0.0-1-internal.dmg 基于回退后代码,不含上述功能,**不要分发**;重做完成后重新打包。
- 规则(写入 AGENTS.md 前先在此记录):每个任务验收后立即 `git add -A && git commit`;任何改写历史 / 丢弃工作区的命令执行前 `git status` 必须干净。
- 进度:
| 批次 | 内容 | 状态 |
|---|---|---|
| R-C | C-4 → C-5 → C-6 | ✅ 2026-12-13 已提交并推送(ScribeSession 53 测试) |
| R-B | B-12 → B-13 | ✅ 2026-12-13 已提交并推送(ScribeASR 164 测试;realtime CER 不变) |
| R-A | A-7 合集 | ✅ 2026-12-13 已提交(ScribeCapture 64 测试;真机 vpio 待全量回归) |
| R-D | deleteSegment → D-7 | ✅ 2026-12-13 已提交(ScribeStorage 98 测试) |
| R-F | F-10 → F-11 → F-12 → F-13 → F-14 → F-15 → D-7b → F-16 复核 | ✅ 2026-12-13 8 个提交 + R-F-tests(884039f),App 157 测试恢复至丢失前水平 |
| R-G | G-6 | ✅ 2026-12-13 已提交(c9bf4c7) |
| 回归 | selfcheck.sh --speaker-test --speaker-aec | ✅ 2026-12-13 77 pass / 0 fail(SelfCheck/20261213-172308) |
- 2026-12-13 推送事故:手动打包目录 Release/dist/dd(非 DerivedData 名)未被忽略,被 git add -A 提交,含 226 MB 包文件被 GitHub 拒绝。已 reset --soft origin/main 重排提交,.gitignore 增加 Release/dist/ 与 Release/internal/,推送成功(HEAD = origin/main)。规则:打包 / 构建输出目录必须位于已忽略路径;提交前 `git status` 核对无产物。
- 2026-12-13 派发 R-F-tests(Agent-F,补回 App 回归测试至 ≥ 157)与 R-G6(Agent-G,selfcheck.sh 外放对照),可并行;完成后全量回归。
- 2026-12-13 R-F-tests ✅(Agent-F,884039f):补回 23 个回归测试,App 157 测试全过;附带改动:handleSegmentMutation 改 internal(可测性)、scheduleAudioRecoveryIfNeeded 在刷新播放器前移除 recovering 标记(修复完成后详情立即可播放)。待 R-G6 后全量回归。
- 2026-12-13 R-G6 ✅(Agent-G,c9bf4c7):selfcheck.sh 第 8 步 --save-audio,--speaker-aec 跑 8b(vpio),summary 并列 scstream / vpio 与 quiet_me 差值(KI-13),--include-transcript 截断 me ≤ 80 字。重做批次代码全部完成,待全量回归。
- 2026-12-13 重做后全量回归 ✅ 功能全 PASS(SelfCheck/20261213-065449,73 pass / 0 fail / 2 skip):capture levels.remote maxRMS 0.194;app audio.files 通过;recover.audio.playable Δ 0.34 s;8 / 8b quiet_me -56.6 / -74.0(Δ -17.4 dB),remote -18.0 / -26.4(KI-13)。与丢失前 77 项相比缺 4 项报告(app / speaker / speaker-aec 的 mic_source_fallback、capture 的 mic_remote_leakage)及 audio.files 启停耗时 detail,已派 R-fix;补齐后关闭 KI-14 并重新打包。
- 2026-12-13 R-fix ✅(R-fix-A 14b0b05、R-fix-F 630924d):CaptureDemo 自检默认输出 mic_remote_leakage;App 补 mic_source_fallback 与 audio.files 实际录制 / 启停耗时 detail(App 158、ScribeCapture 65 测试)。全量自检 77 pass / 0 fail,恢复至丢失前水平,**KI-14 关闭**。待重新打内部包。
- 2026-12-13 重做后内部包 ✅:Scripts/package-internal.sh --offline,签名 / Hardened Runtime / entitlements 仅 audio-input / x86_64 arm64 校验通过;Release/internal/Scribe-1.0.0-1-internal.dmg 12 MB,sha256 21918bfd…e322(含 12-08 ~ 12-10 全部功能)。注意:与 12-11 / 12-13 早先作废包同名同版本(1.0.0 build 1),分发时以 sha256 区分;建议后续发布前递增 CFBundleVersion。
- 2026-12-13 Info.plist CFBundleVersion 1 → 2(Agent-0),下次内部包为 Scribe-1.0.0-2-internal.dmg;派发 G-8(Agent-G,--bump-build / --version / 同名检查 / --clean / --keep-archive / 构建信息 txt),待回复。
- 2026-12-13 G-8 ✅ 验收关闭(b0de86e):`--offline --clean` 生成 Scribe-1.0.0-2-internal.dmg(sha256 0bbebff0…4096,Commit 8a6f350 无 -dirty,释放 1.26 GB,Release/internal 仅剩 dmg / sha256 / txt);同名重复打包报错 exit=1。**build 2 为当前可分发内部包**(含 12-08 ~ 12-10 全部功能)。
- 2026-12-14 新问题:历史窗口点选带摘要会话后侧栏空白(无空态)、详情不能滚动,数据库完好。疑为 SessionDetailView 摘要卡片 DisclosureGroup 内嵌 ScrollView + maxHeight 与片段 ScrollView 嵌套导致布局失效。派发 F-17(Agent-F),待回复。
- 2026-12-14 F-17(Agent-F,c700871)代码审查通过:根因经 GeometryReader 实测确认(长摘要时 detail.root 被撑到 3219pt、sidebar 3211pt,超出可视区);修复为摘要卡片去掉内嵌 ScrollView(6 行预览 +「展开全文」sheet),摘要与片段合并为唯一纵向 ScrollView,sidebar / detail 根视图 minHeight 0;App 160 测试。待 build 3 在出问题的机器上复测后关闭。
- 2026-12-14 F-17 ✅ 验收关闭:负责人在出问题的机器上用 build 3 复测,点选带摘要 / 无摘要会话侧栏始终正常、详情可滚动到底、「展开全文」可用、缩放正常。**build 3 为当前可分发内部包**。
