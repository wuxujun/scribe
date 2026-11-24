# Scribe

macOS 实时语音转文字应用。同时转写「系统声音(对方)」和「麦克风(我)」,以中文为主,默认完全离线。

> 状态:项目启动阶段(M0)。本文档中的命令与 API 均需在实际环境中验证,未验证项见文末「已知未验证项」。

## 功能目标

- 系统声音 + 麦克风双路采集,覆盖会议软件、本地播放器、Chrome 视频网站
- 实时转写,区分「我 / 对方」
- 双引擎:Apple SpeechAnalyzer(macOS 26+)与 WhisperKit(macOS 15+ 兜底)
- 悬浮字幕窗、菜单栏常驻
- 历史记录、中文全文搜索、导出(TXT / Markdown / SRT / VTT / JSON)
- 可选 LLM 后处理:摘要、待办、翻译、标点清理(默认关闭)
- 自行分发:Developer ID 签名、公证、DMG、Sparkle 自动更新

## 环境要求

| 项目 | 要求 |
|---|---|
| 运行系统 | macOS 15 及以上 |
| 开发工具 | Xcode 26 及以上(SpeechAnalyzer 需要 macOS 26 SDK) |
| 语言 | Swift(Swift 5 语言模式)、SwiftUI |
| 芯片 | Apple Silicon 推荐 |
| 发布 | Apple Developer 账号、Developer ID Application 证书 |

## 仓库结构

```
Scribe/
├─ AGENTS.md                开发规范(所有 Agent 必读)
├─ Package.swift            workspace
├─ Packages/
│  ├─ ScribeCore/           接口契约、模型、Mock
│  ├─ ScribeCapture/        采集(ScreenCaptureKit)
│  ├─ ScribeASR/            转写引擎
│  ├─ ScribeSession/        会话与合并
│  ├─ ScribeStorage/        存储与导出
│  └─ ScribeAI/             LLM 后处理
├─ App/                     SwiftUI 应用
├─ Scripts/                 构建、签名、公证、打包
├─ Release/                 entitlements 与发布配置
└─ Docs/                    架构、评测、实测记录
```

## 快速开始

### 1. 获取代码并构建

```bash
git clone <repo-url> Scribe
cd Scribe
swift build
swift test
```

### 2. 运行 M0 命令行验证

M0 目标是在终端同时转写两路声音,并比较两个引擎的中文表现。

```bash
swift build -c release
.build/release/M0              # 默认引擎
.build/release/M0 --whisper    # 强制 Whisper
```

首次运行时,在「系统设置 → 隐私与安全性」里给终端开启:
- 屏幕与系统音频录制
- 麦克风

授权后重启终端。然后用 Chrome 播放一段中文视频并对着麦克风说话,应当看到带 `[对方]` 和 `[我]` 标签的输出。

### 3. 权限说明

| 权限 | 用途 | 说明 |
|---|---|---|
| 屏幕与系统音频录制 | 采集系统声音 | 不录制画面;音频只在本机处理 |
| 麦克风 | 采集你的声音 | 需要 Info.plist 中的用途说明 |

M0 阶段权限属于终端;做成 .app 后权限属于 Scribe,更换签名或 Bundle ID 后可能需要重新授权(待实测)。

## 开发方式:多 Agent 协作

本项目按模块拆给多个 Agent 并行开发。分工详见 `Docs/Scribe-Agent分工文档.md`。

| Agent | 目录 | 职责 |
|---|---|---|
| 0 | ScribeCore、workspace | 接口契约、Mock、CI |
| A | ScribeCapture | 采集 |
| B | ScribeASR | 转写引擎与中文评测 |
| C | ScribeSession | 会话状态机、合并、串音去重 |
| D | ScribeStorage | 存储、全文检索、导出 |
| E | ScribeAI | LLM 后处理 |
| F | App/ | SwiftUI 应用 |
| G | Scripts/、Release/ | 签名、公证、发布 |

### 启动顺序

1. 让 Agent-0 完成任务 0-1:建立 workspace、冻结 ScribeCore 接口、提供 Mock。
2. 检查 Agent-0 的回复(接口问题、与 AGENTS.md 的差异),确认后冻结接口。
3. 并行启动 Agent-A、B、C、D、E、F,各自基于协议与 Mock 开发。
4. 先由 Agent-B 完成中文准确率对比(任务 0-4),再决定默认引擎。
5. 集成联调:真实权限、真实模型、真实会议场景。
6. Agent-G 在 M2 阶段预演一次完整公证,M4 阶段正式发布。

### 协作规则

- 接口只由 Agent-0 修改,其他 Agent 只能提变更请求。
- 每个 Agent 只改自己的目录。
- 未实测的内容必须写「未实测」,不得编造数据。
- 提交前必须 `swift build && swift test` 通过。
- 默认离线;只有用户配置并开启 LLM 后,文字才会发送出去,音频永不发送。

### 派发单个任务的模板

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

## 路线图

| 阶段 | 内容 | 周期 |
|---|---|---|
| M0 | 双路采集、两引擎、中文评测 | 1 周 |
| M1 | MVP:字幕窗、合并、去重、权限引导 | 2–3 周 |
| M2 | 历史搜索、导出、热词、快捷键、公证预演 | 2 周 |
| M3 | LLM 摘要翻译、崩溃恢复、保存音频 | 2 周 |
| M4 | 签名公证、DMG、自动更新、文档 | 1 周 |

## 启动前需要准备

- [ ] 10 段以上中文评测音频,含人工校对文本(会议、视频、背景音乐、中英混说、专有名词)
- [ ] 决定 Session 模型放在 ScribeCore 还是 ScribeStorage(建议 ScribeCore)
- [ ] 确认是否需要音频电平流接口(菜单栏电平条依赖它)
- [ ] Apple Developer 账号、Developer ID 证书、Team ID、公证凭据
- [ ] 更新源托管地址(Sparkle appcast)
- [ ] 可用于真实会议手测的环境

## 隐私

- 默认完全离线,音频和文字都不离开本机。
- LLM 后处理默认关闭;开启后,只发送文字到用户自己配置的端点,并提供发送前预览。
- 日志默认不记录转写全文与密钥。
- 录制他人声音可能涉及法律与合规要求,使用时请告知参会者。

## 已知未验证项

- M0 参考代码未经编译验证,API 以实际 SDK 为准。
- SpeechAnalyzer 的中文准确率与热词支持程度。
- WhisperKit 的模型名称与 DecodingOptions 字段,以所用版本为准。
- 串音去重阈值为暂定值,需真实数据校准。
- 重签名后屏幕录制授权是否失效。
- 受保护的流媒体(DRM)是否被静音。

## 文档索引

| 文档 | 内容 |
|---|---|
| AGENTS.md | 开发规范、接口契约、数据库模式、任务清单 |
| Docs/Scribe-Agent分工文档.md | 各 Agent 分工与依赖 |
| Docs/ARCHITECTURE.md | 模块依赖、线程模型(Agent-0 产出) |
| Docs/asr-benchmark.md | 中文准确率对比(Agent-B 产出) |
| Docs/capture-notes.md | 采集实测记录(Agent-A 产出) |
| Docs/release-checklist.md | 发布清单(Agent-G 产出) |

## 许可

待定。
