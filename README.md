# Scribe

macOS 菜单栏实时语音转文字应用。同时采集并转写「系统声音（对方）」与「麦克风（我）」，以中文为主，**默认完全离线**。

## 产品简介

- **双路实时采集与转写**：通过 ScreenCaptureKit 同时捕获系统声音（或指定应用声音）与麦克风输入，自动区分「我 / 对方」并按同一时间轴合并。
- **双离线引擎**：支持 Apple Speech（macOS 26+ SpeechAnalyzer）与本地 Whisper（WhisperKit，macOS 15+ 可用），支持简繁统一（OpenCC 转为简体中文）。
- **菜单栏常驻与悬浮字幕窗**：菜单栏实时展示录制时长、两路音频电平与最近片段预览；悬浮字幕窗支持置顶、自由拖动、点击穿透（忽略鼠标）、透明度调节以及我/对方独立配色。
- **外放串音去重**：在扬声器外放场景下，自动检测并过滤麦克风拾取到的对方声音回声；佩戴耳机时可一键切换「我在戴耳机」关闭去重。
- **历史记录、中文全文检索与多格式导出**：基于 SQLite (GRDB) 实时落盘已定稿（final）片段，支持未正常结束会话的崩溃恢复、按字/词中文全文搜索（FTS5），以及导出为 TXT、Markdown、SRT、VTT、JSON。
- **可选 AI 后处理（默认关闭）**：支持配置 OpenAI 兼容接口（或本地 Ollama 等服务）生成会议摘要与待办事项、逐片段对照翻译、标点补全与口癖清理（提供无需联网的「本地规则」模式与「LLM」模式）。每次联网发送前均会弹出确认对话框，且**音频绝不上传**。

---

## 系统要求

| 项目 | 要求 |
|---|---|
| 操作系统 | **macOS 15.0** 及以上（**Apple Speech** 引擎需要 **macOS 26.0** 及以上） |
| 处理器 | Apple Silicon 推荐（Whisper 本地 CoreML / ANE 推理） |
| 系统权限 | 「屏幕与系统音频录制」与「麦克风」 |

---

## 安装

1. 下载最新版本的 `Scribe-<version>.dmg` 安装包。
2. 双击挂载 DMG，将 `Scribe.app` 拖入 `/Applications`（应用程序）目录。
3. 从「应用程序」或 Spotlight 启动 **Scribe**。启动后 Scribe 会常驻于屏幕右上角系统菜单栏。

> 软件更新：可在「设置… → 通用 → 软件更新」中开启「自动检查更新」，或点击菜单栏弹窗底部的「检查更新…」。

---

## 首次使用（两项权限）

首次启动或点击「开始录制」时，若权限未齐备，Scribe 会自动弹出「欢迎使用 Scribe」权限引导窗口。Scribe 需要以下两项系统权限：

1. **屏幕与系统音频录制**：用于通过 ScreenCaptureKit 捕获系统声音（对方发言）。Scribe 只在本地处理音频流，**不录制、不保存任何屏幕画面**。
2. **麦克风**：用于捕获你的说话声音。

授权步骤：
- 在引导窗口中分别点击「请求授权」或「打开系统设置」，在「系统设置 → 隐私与安全性」中为 **Scribe** 开启开关。
- **关于重启**：在系统设置中开启「屏幕与系统音频录制」后，macOS 通常需要重启应用才能对运行中的进程生效。引导窗口会自动提示并提供「重新启动 Scribe」按钮，点击即可完成重启。

详细说明与排障请参见 [Release/PERMISSIONS.md](Release/PERMISSIONS.md)。

---

## 引擎说明

在「设置… → 转写 → 转写引擎」中可配置「引擎选择」（修改将在下次开始录制时生效）：

- **自动（推荐）**：
  - 在 **macOS 26+** 上优先使用 **Apple Speech**（若当前环境不支持或对应语言离线包未就绪，会自动回退至 Whisper，并在「最近一次引擎决策」中显示实际选用的引擎与回退原因）。
  - 在 **macOS 15** 上自动使用 **Whisper**。
- **Apple Speech**（仅 macOS 26 及以上可选）：
  - 基于 macOS 26 原生 `SpeechAnalyzer`，无需额外下载模型权重，首字草稿延迟低、内存占用小。
- **Whisper**（macOS 15+ 均可用）：
  - 基于本地 WhisperKit (CoreML) 离线推理。
  - 在「Whisper 参数」中可配置「Whisper 模型名」（留空使用默认模型 `openai_whisper-base`，首次使用会自动下载约 140 MB 模型；也可从「预设」菜单选择 `openai_whisper-tiny`、`openai_whisper-base`、`openai_whisper-small`、`openai_whisper-large-v3-turbo`）。
  - 可选开启「启用中间推理（实时草稿）」（在说话过程中刷新草稿字幕，会增加 CPU/GPU 负载）。
- **语言与文字**：
  - 「识别语言」当前支持 `简体中文 (zh-CN)`。
  - 「简繁统一（转为简体中文）」默认开启，通过 OpenCC 自动将识别结果中的繁体词字转换为简体中文。

---

## 快捷键

Scribe 基于 macOS 系统全局热键（Carbon EventHotKey）注册快捷键，**无需「辅助功能」权限**，应用在后台仅驻留菜单栏时同样生效。可在「设置… → 快捷键 → 全局快捷键」中点击按键框录制自定义组合键（按 `Esc` 取消，按 `Delete` 清除），或点击「恢复默认快捷键」：

| 动作 | 默认快捷键 | 说明 |
|---|---|---|
| **开始 / 停止录制** | `⌃⌥⌘R` | 空闲时开始录制，录制中或已暂停时停止录制 |
| **暂停 / 继续录制** | `⌃⌥⌘P` | 仅在录制中或已暂停时生效 |
| **显示 / 隐藏字幕窗** | `⌃⌥⌘S` | 随时呼出或隐藏置顶悬浮字幕窗 |
| **切换字幕窗点击穿透** | `⌃⌥⌘T` | 开启后鼠标将穿透字幕窗操作底层应用 |

---

## 导出

在菜单栏弹窗底部点击「历史」打开历史记录窗口，选中任意会话后点击右上角工具栏的「导出」按钮，支持以下 5 种格式与排版选项：

- **导出格式**：
  - **Markdown (`.md`)**：包含会话标题、时间信息、可选的会议摘要，支持选择「段落」或「无序列表」排版样式。
  - **纯文本 (`.txt`)**：简洁可读的对话文本。
  - **SRT 字幕 (`.srt`)**：标准 SubRip 字幕格式（`HH:MM:SS,mmm`），支持设置「单行最大字数」（10–60，默认 20）与「单条字幕最长时长」（2.0–15.0 秒，默认 7.0 秒）自动拆行。
  - **WebVTT 字幕 (`.vtt`)**：标准 WebVTT 字幕格式（`HH:MM:SS.mmm`），同样支持单行最大字数与最长时长拆行控制。
  - **JSON (`.json`)**：结构化导出会话元数据与全部片段明细（含起止时间、说话人、置信度等）。
- **通用导出选项**：
  - 「显示说话人」及自定义「我方标签」（默认 `我`）、「对方标签」（默认 `对方`）；
  - 「显示时间戳」（适用于 TXT / Markdown）；
  - 「合并相邻同说话人片段」。

---

## 开发者构建

### 环境要求

- macOS 15+（运行环境），**Xcode 26+**（构建环境，`SpeechAnalyzer` 编译需要 macOS 26 SDK）
- Swift 5 语言模式（`swiftLanguageModes: [.v5]`）
- [XcodeGen](https://github.com/yonaskolb/XcodeGen)（用于从 `App/project.yml` 生成 `App/Scribe.xcodeproj`）

### 命令行构建与测试

```bash
# 1. 构建并测试全部 Swift Package 模块
swift build
swift test

# 2. 生成并构建 macOS App 工程（只改 App/project.yml 后重新生成，不直接手改 .xcodeproj）
cd App && xcodegen generate && cd ..
xcodebuild -project App/Scribe.xcodeproj -scheme Scribe -configuration Debug -derivedDataPath build build
xcodebuild -project App/Scribe.xcodeproj -scheme Scribe -configuration Debug -derivedDataPath build test
```

- **开发期签名与 TCC 权限保持**：默认 `App/Signing.xcconfig` 使用 ad-hoc 签名，每次重新构建会导致「屏幕与系统音频录制」授权失效（KI-3）。本地开发请按 **[App/README.md](App/README.md)** 配置 `App/Signing.local.xcconfig`（Apple Development 证书或本机自签名证书）。
- **架构与开发规范**：模块划分、核心接口契约（`ScribeCore`）、线程约束与全局开发规范请阅读 **[AGENTS.md](AGENTS.md)** 与 **[Docs/ARCHITECTURE.md](Docs/ARCHITECTURE.md)**。
- **发布打包与公证**：Developer ID 归档签名、公证、DMG 打包与 Sparkle Appcast 生成流程请参见 **[Release/CHECKLIST.md](Release/CHECKLIST.md)** 与 **[Release/SPARKLE.md](Release/SPARKLE.md)**。

### 内部分发（无付费 Developer ID 账号）

在未加入付费 Apple Developer Program 时，可使用 `Scripts/package-internal.sh` 生成带 Hardened Runtime 与最小化 entitlements 的通用二进制 DMG（输出到 `Release/internal/`，不影响 `build/` 与 `Release/build/`）：

```bash
# 预览全部执行命令
Scripts/package-internal.sh --dry-run

# 默认通用二进制构建（arm64 + x86_64），优先沿用 App/Signing.local.xcconfig 签名
Scripts/package-internal.sh

# 若仅需 Apple Silicon 或某个架构失败时回退
Scripts/package-internal.sh --arch arm64

# 强制使用由内而外 ad-hoc 签名（不依赖本地证书）
Scripts/package-internal.sh --adhoc

# 指定自定义 SwiftPM 依赖缓存目录（默认复用仓库 build/SourcePackages）
Scripts/package-internal.sh --source-packages /path/to/SourcePackages

# 清空并使用 Release/internal/SourcePackages 全新拉取依赖
Scripts/package-internal.sh --fresh-packages

# 离线模式（传递 -disableAutomaticPackageResolution，缓存缺失时直接报错而非联网）
Scripts/package-internal.sh --offline

# 递增 build 号、离线构建并在校验后清理中间产物（仅保留 dmg / sha256 / txt，不删 build/SourcePackages）
Scripts/package-internal.sh --bump-build --offline --clean

# 指定版本号并清理，同时保留 Scribe.xcarchive（保留 dSYM 便于符号化崩溃日志）
Scripts/package-internal.sh --version 1.0.1 --bump-build --clean --keep-archive

# 同名 DMG 已存在时强制覆盖
Scripts/package-internal.sh --force --offline --clean
```

- **版本号与防重名**：
  - `--bump-build`：打包前将 `App/Resources/Info.plist` 的 `CFBundleVersion` 加 1（仅接受纯整数），不自动提交 git；结束时提示单独提交并输出 `git diff --stat App/Resources/Info.plist`。
  - `--version <x.y.z>`：可选，同时设置 `CFBundleShortVersionString`。
  - 开始构建前会检查 `Release/internal/` 是否已存在同名 `Scribe-<version>-<build>-internal.dmg`，存在则报错退出，需使用 `--bump-build` 或 `--force` 覆盖。
- **依赖缓存与离线说明**：
  - 脚本默认通过 `-clonedSourcePackagesDirPath` 复用仓库 `build/SourcePackages`（不存在时自动创建并拉取），避免每次在 `Release/internal/DerivedData` 重新下载全部依赖。
  - 若需验证从零拉取，可加 `--fresh-packages`（使用 `Release/internal/SourcePackages`）。
  - 若使用 `--offline` 且 `Package.resolved` 记录的版本与本地缓存不一致，`xcodebuild` 会直接报依赖解析失败，而不会自动联网更新；此时需在联网环境下去掉 `--offline`（或使用 `--fresh-packages`）重新拉取，或通过 `--source-packages <dir>` 指向已匹配的缓存。
  - 若依赖拉取失败，请检查 `git config --get http.proxy` 及环境变量 `http_proxy`、`https_proxy`、`all_proxy`（脚本不会自动修改你的 git/代理配置）。

- **产物**（位于 `Release/internal/`）：
  - `Scribe-<version>-<build>-internal.dmg`（卷名 `Scribe`，内含 `Scribe.app`、`/Applications` 快捷方式与中英文 `安装说明.txt`）
  - `Scribe-<version>-<build>-internal.dmg.sha256`
  - `Scribe-<version>-<build>-internal.txt`（记录版本、build、git commit hash、构建时间与 sha256；工作区不干净时 commit 追加 `-dirty` 并警告）
  - 默认保留 `DerivedData`、`Scribe.xcarchive`、`Scribe.app`；加上 `--clean` 在 DMG 与 sha256 生成并校验后删除上述中间产物并打印释放空间（`--keep-archive` 可保留 `Scribe.xcarchive`；构建失败不清理以保留现场；`build/SourcePackages` 不会被删除）
- **另一台 Mac 安装步骤**：
  1. 双击挂载 DMG，将 `Scribe.app` 拖入 `/Applications`。
  2. 首次打开因未公证会被 Gatekeeper 拦截：打开「系统设置 → 隐私与安全性」点击「仍要打开」，或在终端执行 `xattr -dr com.apple.quarantine /Applications/Scribe.app`。
  3. 在引导页开启「麦克风」与「屏幕与系统音频录制」权限后，点击「重新启动 Scribe」使权限生效。
  4. macOS 15 首次使用 Whisper 转写需联网下载约 140 MB 的 `base` 模型，之后可完全离线。
- **已知限制**：
  - 未经 Apple 公证；不支持自动更新（`SUFeedURL` / `SUPublicEDKey` 为空时「检查更新…」保持禁用不报错）。
  - TCC 权限需在每台目标 Mac 上单独授权；若使用 `--adhoc` 签名，每次重新打包覆盖安装后需重新授权「屏幕与系统音频录制」。

---

## 相关文档

- [隐私说明 (Release/PRIVACY.md)](Release/PRIVACY.md)
- [权限说明 (Release/PERMISSIONS.md)](Release/PERMISSIONS.md)
- [常见问题 (Release/FAQ.md)](Release/FAQ.md)
- [App 工程与开发期签名说明 (App/README.md)](App/README.md)
- [开发规范 (AGENTS.md)](AGENTS.md)
