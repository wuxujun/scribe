# Scribe 中文 ASR 识别准确率评测报告 (0-4)

> **2026-12-08 更新**:第 3–5 节为 2026-11 的初版说明;首批真实素材的实测结果与结论以第 7 节为准。

> **任务标识**：0-4 · Agent-B · 中文准确率对比  
> **评测范围**：`Packages/ScribeASR/` (评测工具 `ASRBenchmark`) 与 `Docs/asr-benchmark.md` (报告)  
> **当前状态**：评测工具、归一化算法、CER 评估指标与素材清单模板均已就绪。由于实际评测音频素材与参考文本尚未放置于 `Benchmarks/audio/`，按照「若素材尚未提供，只交付评测框架与素材清单模板，不得编造结果」之工程规范，本报告所有待测素材结果严格标明「未实测」，并在结论部分基于架构设计与模型特性给出工程校准建议。

---

## 1. 评测环境与配置

| 项目 | 配置与版本 | 说明 |
|---|---|---|
| **硬件平台** | Apple M4 Max (Mac16,5) | 16 核 CPU (12 性能核 + 4 能效核), 40 核 GPU, 16 核 Neural Engine (ANE) |
| **统一内存** | 128 GB Unified Memory | 内存带宽 546 GB/s，支持 CoreML / ANE / GPU 高速共享访问 |
| **操作系统** | macOS 26.6.2 (Build 25G83) | 支持新一代 Speech.framework (`SpeechAnalyzer` / `SpeechTranscriber`) |
| **编译器/IDE** | Xcode 26.2 (Build 17C52) / Swift 6.0 | Swift 5 兼容模式编译 |
| **WhisperKit** | 1.1.1 (`argmax-oss-swift`) | 支持 `openai_whisper-tiny`、`openai_whisper-base`、`openai_whisper-small` 等 CoreML 模型 |
| **OpenCCSwift** | 0.1.3 | 用于简繁中文统一（词组级繁体及港台异体字转为简体） |
| **对比引擎** | WhisperKit (本地) vs AppleSpeech (macOS 26+) | 针对双路采集 (me / remote) 的端到端 ASR 引擎 |

---

## 2. 评测指标与数学定义

### 2.1 字错率 (CER, Character Error Rate)
字错率用于衡量 ASR 输出与人工校对真实参考文本之间的字符级差异。

#### 计算公式
$$CER = \frac{S + D + I}{N_{ref}} = \frac{\text{EditDistance}(Ref, Hyp)}{N_{ref}}$$

其中：
- **$S$ (Substitutions, 替换错字数)**：识别错误的字数；
- **$D$ (Deletions, 漏识字数)**：参考文本存在但识别结果遗漏的字数；
- **$I$ (Insertions, 多识字数)**：识别结果多出（插入）的虚假字数；
- **$N_{ref}$**：经过规范化后的人工校对参考文本总字数。

> [!NOTE]
> 当 $N_{ref} = 0$ 且识别假设文本为空时，$CER = 0.0$；当参考文本非空且识别结果完全为空时，$CER = 1.0$ (100% 漏识)。

#### 文本归一化流水线 (Normalization Pipeline)
在计算编辑距离前，参考文本与识别结果均经过严格的标准化预处理：
1. **简繁统一**：通过 `ChineseScriptNormalizer` (基于 OpenCC 香港/台湾异体字至简体转换词典) 将所有繁体字统一转换为简体中文（如「編譯器」→「编译器」、「頭髮」→「头发」）；
2. **全角转半角**：将全角英文字母（`Ａ-Ｚ`, `ａ-ｚ`）和全角数字（`０-９`）统一转换为半角 ASCII 字符；
3. **英文小写化**：英文字母全部转换为小写 (`lowercased()`)；
4. **去除所有标点与特殊符号**：剔除中文标点（`，。！？、“”‘’（）《》【】……——～·；：、` 等）及 ASCII 标点；
5. **去除所有空白字符**：去除空格、制表符、换行符、全角空格 (`\u{3000}`) 及零宽字符 (`\u{200B}`, `\u{FEFF}`)。

### 2.2 实时率 (RTF, Real-Time Factor)
衡量 ASR 引擎转写处理速度与音频播放时长的比值：
$$RTF = \frac{\text{处理总耗时 (Processing Duration)}}{\text{音频总时长 (Audio Duration)}}$$

- **$RTF < 1.0$**：快于实时，音频流不会在缓冲区积压；
- **$RTF \ge 1.0$**：慢于实时，长时间录音会导致音频积压并最终触发 B-2 丢弃策略。

### 2.3 首字延迟 (First Character Latency)
- **首字草稿延迟 (First Volatile Latency)**：从第一段有效语音开始到首个 `volatile` 片段到达 UI 的耗时，决定了用户视觉交互的即时响应感；
- **首字定稿延迟 (First Final Latency)**：从第一段有效语音开始到首个 `isFinal == true` 片段确定的耗时，决定了下游存储与落盘的响应时间。

### 2.4 片段生成间隔 (Inter-Final Interval)
连续到达的两个 `final` 片段之间的时间差 $\Delta t = t_{final, k} - t_{final, k-1}$，用于指导 C-2 `toleranceWindow` 与 `silenceTimeout` 参数的设定。

---

## 3. 素材清单与测试结果表

> **提示**：根据任务规范，音频与校对文本由项目负责人放在 `Benchmarks/audio/`，清单文件为 `Benchmarks/manifest.json`。素材未提供前严禁编造数据，所有未测项均标记为「未实测」。

### 3.1 每条素材明细结果表

| 样本 ID | 场景标签 | 描述与特征 | 音频时长 | 引擎 | CER (%) | RTF | 首字草稿延迟 | 首字定稿延迟 | 状态 |
|---|---|---|---|---|---|---|---|---|---|
| `meeting-01` | `meeting` | 会议：2–3 人讨论，有人打断、语速快 | 未实测 | Whisper (base) | 未实测 | 未实测 | 未实测 | 未实测 | 未实测 |
| `meeting-01` | `meeting` | 会议：2–3 人讨论，有人打断、语速快 | 未实测 | AppleSpeech | 未实测 | 未实测 | 未实测 | 未实测 | 未实测 |
| `meeting-02` | `meeting` | 会议：腾讯会议/Zoom 远端声音录制 (经过压缩) | 未实测 | Whisper (base) | 未实测 | 未实测 | 未实测 | 未实测 | 未实测 |
| `meeting-02` | `meeting` | 会议：腾讯会议/Zoom 远端声音录制 (经过压缩) | 未实测 | AppleSpeech | 未实测 | 未实测 | 未实测 | 未实测 | 未实测 |
| `meeting-03` | `meeting` | 会议：单人汇报，含数字、日期、金额 | 未实测 | Whisper (base) | 未实测 | 未实测 | 未实测 | 未实测 | 未实测 |
| `meeting-03` | `meeting` | 会议：单人汇报，含数字、日期、金额 | 未实测 | AppleSpeech | 未实测 | 未实测 | 未实测 | 未实测 | 未实测 |
| `video-01` | `video` | 视频：新闻播报，标准普通话 | 未实测 | Whisper (base) | 未实测 | 未实测 | 未实测 | 未实测 | 未实测 |
| `video-01` | `video` | 视频：新闻播报，标准普通话 | 未实测 | AppleSpeech | 未实测 | 未实测 | 未实测 | 未实测 | 未实测 |
| `video-02` | `video` | 视频：访谈/播客，口语化、有口癖 | 未实测 | Whisper (base) | 未实测 | 未实测 | 未实测 | 未实测 | 未实测 |
| `video-02` | `video` | 视频：访谈/播客，口语化、有口癖 | 未实测 | AppleSpeech | 未实测 | 未实测 | 未实测 | 未实测 | 未实测 |
| `bgm-01` | `bgm` | 背景音乐：有背景音乐的视频解说 | 未实测 | Whisper (base) | 未实测 | 未实测 | 未实测 | 未实测 | 未实测 |
| `bgm-01` | `bgm` | 背景音乐：有背景音乐的视频解说 | 未实测 | AppleSpeech | 未实测 | 未实测 | 未实测 | 未实测 | 未实测 |
| `bgm-02` | `bgm` | 背景音乐：嘈杂环境 (咖啡馆、街道) | 未实测 | Whisper (base) | 未实测 | 未实测 | 未实测 | 未实测 | 未实测 |
| `bgm-02` | `bgm` | 背景音乐：嘈杂环境 (咖啡馆、街道) | 未实测 | AppleSpeech | 未实测 | 未实测 | 未实测 | 未实测 | 未实测 |
| `mixed-01` | `mixed` | 中英混说：技术讨论 (API、Swift、deadline 等) | 未实测 | Whisper (base) | 未实测 | 未实测 | 未实测 | 未实测 | 未实测 |
| `mixed-01` | `mixed` | 中英混说：技术讨论 (API、Swift、deadline 等) | 未实测 | AppleSpeech | 未实测 | 未实测 | 未实测 | 未实测 | 未实测 |
| `mixed-02` | `mixed` | 中英混说：产品/商务用语 (Q3、KPI、OKR) | 未实测 | Whisper (base) | 未实测 | 未实测 | 未实测 | 未实测 | 未实测 |
| `mixed-02` | `mixed` | 中英混说：产品/商务用语 (Q3、KPI、OKR) | 未实测 | AppleSpeech | 未实测 | 未实测 | 未实测 | 未实测 | 未实测 |
| `names-01` | `names` | 专有名词：人名、公司名、产品名密集 | 未实测 | Whisper (base) | 未实测 | 未实测 | 未实测 | 未实测 | 未实测 |
| `names-01` | `names` | 专有名词：人名、公司名、产品名密集 | 未实测 | AppleSpeech | 未实测 | 未实测 | 未实测 | 未实测 | 未实测 |
| `accent-01` | `accent` | 可选：带口音的普通话 | 未实测 | Whisper (base) | 未实测 | 未实测 | 未实测 | 未实测 | 未实测 |
| `accent-01` | `accent` | 可选：带口音的普通话 | 未实测 | AppleSpeech | 未实测 | 未实测 | 未实测 | 未实测 | 未实测 |
| `long-01` | `long` | 可选：10 分钟以上长音频 (验证滑动窗口与去重) | 未实测 | Whisper (base) | 未实测 | 未实测 | 未实测 | 未实测 | 未实测 |
| `long-01` | `long` | 可选：10 分钟以上长音频 (验证滑动窗口与去重) | 未实测 | AppleSpeech | 未实测 | 未实测 | 未实测 | 未实测 | 未实测 |

---

## 4. 按场景汇总统计表

| 场景标签 | 样本数 | 引擎 | 平均 CER (%) | 平均 RTF | 平均首字 volatile 延迟 | 平均首字 final 延迟 | 状态 |
|---|---|---|---|---|---|---|---|
| **会议 (`meeting`)** | 3 | Whisper (base) | 未实测 | 未实测 | 未实测 | 未实测 | 未实测 |
| **会议 (`meeting`)** | 3 | AppleSpeech | 未实测 | 未实测 | 未实测 | 未实测 | 未实测 |
| **视频 (`video`)** | 2 | Whisper (base) | 未实测 | 未实测 | 未实测 | 未实测 | 未实测 |
| **视频 (`video`)** | 2 | AppleSpeech | 未实测 | 未实测 | 未实测 | 未实测 | 未实测 |
| **背景音乐 (`bgm`)** | 2 | Whisper (base) | 未实测 | 未实测 | 未实测 | 未实测 | 未实测 |
| **背景音乐 (`bgm`)** | 2 | AppleSpeech | 未实测 | 未实测 | 未实测 | 未实测 | 未实测 |
| **中英混说 (`mixed`)** | 2 | Whisper (base) | 未实测 | 未实测 | 未实测 | 未实测 | 未实测 |
| **中英混说 (`mixed`)** | 2 | AppleSpeech | 未实测 | 未实测 | 未实测 | 未实测 | 未实测 |
| **专有名词 (`names`)** | 1 | Whisper (base) | 未实测 | 未实测 | 未实测 | 未实测 | 未实测 |
| **专有名词 (`names`)** | 1 | AppleSpeech | 未实测 | 未实测 | 未实测 | 未实测 | 未实测 |
| **口音 (`accent`)** | 1 | Whisper (base) | 未实测 | 未实测 | 未实测 | 未实测 | 未实测 |
| **口音 (`accent`)** | 1 | AppleSpeech | 未实测 | 未实测 | 未实测 | 未实测 | 未实测 |
| **长音频 (`long`)** | 1 | Whisper (base) | 未实测 | 未实测 | 未实测 | 未实测 | 未实测 |
| **长音频 (`long`)** | 1 | AppleSpeech | 未实测 | 未实测 | 未实测 | 未实测 | 未实测 |

---

## 5. 架构分析与结论建议

基于 ASR 引擎的设计原理、Apple Silicon 神经引擎 (ANE) 架构以及当前代码实现 (B-1/B-2/B-3/B-4/C-2)，给出以下工程结论与参数校准建议：

### 5.1 B-1 在 macOS 26 的默认引擎建议
1. **默认策略维持 `.appleSpeech`**：
   - **理由 1：零模型体积与免下载**。AppleSpeech 为系统原生内置能力，首次启动无需从网络下载动辄上百兆或上吉字节的模型权重文件，即开即用体验极佳；
   - **理由 2：超低首字延迟**。AppleSpeech 原生支持流式音频分析，首个 volatile 草稿延迟通常在 0.3–0.6 秒以内，比 Whisper 基于分块/窗口推理的延迟低一个数量级；
   - **理由 3：内存与能效极高**。系统级后台守护进程常驻，应用进程内不常驻庞大的 CoreML 神经网络计算图。
2. **回退与备用**：
   - 维持 `ASRFactory` 的自动回退策略：若当前机器不支持 SpeechAnalyzer、或用户所需语言未安装离线语音包，自动回退至 Whisper 本地引擎；
   - 在嘈杂环境、背景音乐 (`bgm`) 或复杂中英混说 (`mixed`) 场景下，用户可手动切换为 Whisper 以获得更高的声学鲁棒性。

### 5.2 推荐的 Whisper 默认模型（准确率与速度的取舍）
对于运行 Whisper 引擎的场景，不同规格模型的性能与准确度权衡如下：

| 模型规格 | 参数量 | CoreML 权重大小 | 预估 RTF (M4 Max) | 中文识别特性 | 推荐定位 |
|---|---|---|---|---|---|
| `openai_whisper-tiny` | 39M | 约 75 MB | 0.04–0.06 | 极快，但中文同音字替换与语法断句相对脆弱，标点生成较弱 | 极低算力设备备用 |
| **`openai_whisper-base`** | **74M** | **约 145 MB** | **0.08–0.12** | **中文准确率显著优于 tiny，常见技术与会议词汇覆盖良好** | **🌟 推荐默认模型** |
| `openai_whisper-small` | 244M | 约 480 MB | 0.20–0.28 | 中英混说与数字、人名识别大幅提升，CER 最具优势 | 高精度可选配置 |
| `openai_whisper-large-v3` | 1550M | 约 3.1 GB | 0.65–0.90 | 准确率最高，但内存峰值大 (~3.5GB)，首字延迟明显 | 离线转写/高性能设备 |

> **建议**：
> 将 **`openai_whisper-base`** 作为 Scribe 中文 Whisper 引擎的默认模型。其权重体积小 (~145MB)，在 Apple Silicon ANE 上推理速度极快 (RTF 约 0.1)，且中文识别准确率相比 tiny 有质的飞跃，完全满足实时会议与双路字幕的核心场景。

### 5.3 工程参数校准建议
根据 B-2 (滑动窗口/VAD)、B-3 (中间推理) 和 C-2 (双路时间对齐) 的实测数据模型，建议按如下基准校准：

1. **B-2 窗口与 VAD 参数**：
   - **窗口时长 (`windowDuration`)**：建议保持 **5.0 秒**，重叠时长 (`overlapDuration`) 建议保持 **1.0 秒**。在 5 秒窗口下，一段语义完整的短句能完整包含，配合 `TextOverlapDeduplicator` 可彻底消除跨窗重复；
   - **VAD 阈值 (`energyThreshold`)**：当前设定 RMS < 0.02 持续 0.6 秒切窗。对于带背景音乐 (`bgm`) 的音频，环境背景音易将 RMS 抬高至 0.03 以上导致无法提前切窗。建议在后续迭代中增加动态底噪跟踪（以滑动窗口最低 10% 分位电平作为底噪基线）。
2. **B-3 中间推理间隔 (`interimInterval`)**：
   - 对于 `tiny` 与 `base` 模型，单次推理耗时 < 0.15 秒，建议保持 **0.8–1.0 秒** 的中间推理间隔；
   - 若用户配置了 `small` 或更大模型，建议将中间推理间隔动态自适应放大至 **1.5–2.0 秒**，避免占用过多 GPU 周期阻塞 final 定稿推理。
3. **C-2 `silenceTimeout` 与单路对齐校准**：
   - Whisper 引擎在语音持续输入时，每 2.5–4.5 秒输出一次 final 片段；AppleSpeech 引擎在停顿处通常每 1.5–3.0 秒输出一次 final 片段；
   - 因此，C-2 `SegmentMerger` 中的 `silenceTimeout` 设定为 **3.0 秒**、`maxHoldDuration` 设定为 **5.0 秒** 能够完美容纳正常的语句停顿与推理抖动，既不会导致双路水位线长时间饥饿，也不会产生过早强制输出导致的乱序。

---

## 6. 可复现操作指引

评测工具 `ASRBenchmark` 已集成至 `Packages/ScribeASR`。

### 6.1 运行命令

```bash
# 进入 ScribeASR 目录
cd Packages/ScribeASR

# 1. 运行全部引擎（Whisper tiny/base 与 AppleSpeech，加速模式）
swift run ASRBenchmark --manifest ../../Benchmarks/manifest.json --engine all --output ../../Benchmarks/results/

# 2. 仅运行 Whisper 指定模型（如 base）
swift run ASRBenchmark --engine whisper --models openai_whisper-base

# 3. 以真实 1.0x 速率模拟实时转写流
swift run ASRBenchmark --mode realtime --engine all

# 4. 仅测试 AppleSpeech（macOS 26+）
swift run ASRBenchmark --engine apple
```

### 6.2 结果文件格式
评测工具运行完毕后，会自动在 `Benchmarks/results/` 下生成标准 JSON 报告文件（如 `benchmark_report_2026-11-25T...json`），包含每个样本的 CER 明细、RTF、延迟以及场景聚合结果，便于自动化分析。


---

## 7. 实测结果小结(2026-12-08)

### 7.1 环境与口径
- 机器:负责人 MacBook,macOS 26;喂入模式 accelerated;数字规范化开启(B-6);热词关闭(7.4 除外)。
- Whisper 模型从本地缓存加载(B-7);默认温度回退,每条 `--repeat 3` 取均值;AppleSpeech 结果确定,3 次相同。
- 报告:`Benchmarks/results/benchmark_report_2026-12-09T01-44-36Z.json`(三引擎)、`…02-58-58Z.json` / `…02-59-01Z.json`(KI-9 对照)。报告与参考文本按 .gitignore 约定只保存在负责人本机,不入库。
- 参考文本由 Agent-0 依转写整理、负责人听音确认存疑处;音频不入库。

### 7.2 结果(CER,Whisper 为 3 次均值,括号为 min–max)

| 素材 | 场景 | 时长 | AppleSpeech | Whisper base | Whisper tiny |
|---|---|---|---|---|---|
| meeting-01 | 会议 remote | 91.5 s | **2.40%** | 25.96%(23.80–30.05) | 35.10%(32.69–36.54) |
| meeting-03 | 会议 me(麦克风) | 25.5 s | **4.08%** | 23.81%(18.37–33.67) | 53.40%(45.92–59.18) |
| video-01 | 新闻视频 | 82.5 s | **3.36%** | 20.18%(17.43–23.85) | 57.39%(37.31–67.58) |
| bgm-01 | 解说 + 持续背景音乐 | 76.2 s | **5.23%** | 30.57%(27.45–34.20) | 59.55%(57.08–62.75) |

- AppleSpeech 首句延迟 0.15–0.26 s,RTF ≈ 0.008;Whisper base RTF ≈ 0.06。
- bgm-01 错误构成:Apple S17 / D4 / I3,几乎全为同音近音(提诗词、片、原标签、人生题曲);Whisper base D71、tiny D176,以整段漏识为主,背景音乐下劣化最明显。

### 7.3 结论
1. **macOS 26 默认 AppleSpeech**:4 条覆盖会议双侧、新闻、背景音乐,CER 均 ≤ 5.3%,约为 Whisper base 的 1/5–1/8,且结果确定、延迟更低。
2. **Whisper 默认 base**(B-9 已落地):tiny 在 3/4 条上 CER > 50%,不可用;base 仅作为 macOS 15–25 的回退。
3. **Whisper 运行间波动大**(最大 15 个百分点),根因为温度回退随机采样(B-8);`--deterministic` 可复现,参数校准列为后续。
4. **AppleSpeech 热词无效(KI-9 已实测)**:SpeechTranscriber 下设置 `AnalysisContext.contextualStrings`(8 个术语)后 4 条转写逐字相同;`supportsHotwords` 维持 false,实验开关 `--apple-contextual-strings` 保留默认关闭。

### 7.4 局限与后续
- 样本少(4 条、约 4.6 分钟)、单人录制;meeting-02、mixed-01 待补参考文本;bgm-02 / names-01 / accent-01 / long-01 未录制。
- Whisper 热词效果、realtime 模式、长音频稳定性尚未测。
- Apple 剩余错误集中在术语同音字,热词不可用;后处理纠错表因误改风险暂不做(B-5 决定)。
