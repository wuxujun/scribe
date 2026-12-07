#!/usr/bin/env bash
# Scripts/bench-synthetic-verify.sh
#
# 0-4 评测「第二层 + 第三层」自动化验证：用 say 生成内容已知、固定的合成中文语音，
# 验证 ASRBenchmark 的引擎调用链路(Whisper / AppleSpeech)与热词参数化能力是否工作正常。
#
# 本脚本不替代真实素材评测——合成语音发音规整、不含真实场景的口语化/噪声/口音特征，
# 测的是「代码管道通不通」，不是「识别准不准」。真实效果仍需 Benchmarks/audio/ 下的
# 真实录制素材，并走人工场景核对 + 人工参考文本校对(见 Benchmarks/README.md)。
#
# 报告结构(对应 BenchmarkModels.swift)：
#   顶层 BenchmarkReport.items: [BenchmarkItemResult]
#   每个 BenchmarkItemResult 是扁平结构(id/engine/model/status/appliedHotwords/cerResult 等
#   都是直接字段，不是嵌套数组)；同一个素材 id 测 N 个引擎就在 items 里出现 N 条记录，
#   彼此靠 engine 字段区分，不是靠某个 "engines" 子数组。
#
# 用法：
#   Scripts/bench-synthetic-verify.sh
#
# 退出码：0 表示全部检查通过；非 0 表示至少一项失败，详见输出。
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
WORK_DIR="/tmp/scribe-bench-synthetic-$$"
mkdir -p "${WORK_DIR}/audio"

FAIL_COUNT=0
note_fail() {
  echo "    [FAIL] $1" >&2
  FAIL_COUNT=$((FAIL_COUNT + 1))
}
note_pass() {
  echo "    [PASS] $1"
}

echo "==> 生成合成素材(say，内容固定已知，不含热词词汇)..."
PLAIN_TEXT="今天天气晴朗，我们准备去公园散步。下午三点开会，讨论项目进度。"
PLAIN_WAV="${WORK_DIR}/audio/plain.wav"
echo "${PLAIN_TEXT}" > "${WORK_DIR}/audio/plain.txt"
say -v Tingting -o "${PLAIN_WAV}" --data-format=LEI16@16000 "${PLAIN_TEXT}"

echo "==> 生成含热词素材(say，固定插入已知专有名词)..."
HOTWORD_TEXT="我们和星环科技的张伟经理约好了下周三开会，讨论远图系统的接入方案。"
HOTWORD_WAV="${WORK_DIR}/audio/hotword.wav"
echo "${HOTWORD_TEXT}" > "${WORK_DIR}/audio/hotword.txt"
say -v Tingting -o "${HOTWORD_WAV}" --data-format=LEI16@16000 "${HOTWORD_TEXT}"

cat > "${WORK_DIR}/manifest.json" <<EOF
{
  "version": 1,
  "description": "0-4 第二/三层自动化验证(合成语音，不作为真实效果依据)",
  "items": [
    {
      "id": "plain",
      "audio": "audio/plain.wav",
      "reference": "audio/plain.txt",
      "scene": "synthetic",
      "notes": "say 合成，固定文本，用于验证引擎调用链路"
    },
    {
      "id": "hotword",
      "audio": "audio/hotword.wav",
      "reference": "audio/hotword.txt",
      "scene": "synthetic",
      "notes": "say 合成，固定文本，含预埋专有名词，用于验证热词参数化",
      "hotwords": ["星环科技", "张伟", "远图系统"]
    }
  ]
}
EOF

cd "${REPO_ROOT}/Packages/ScribeASR"
echo "==> 构建 ASRBenchmark (release)..."
swift build -c release --product ASRBenchmark

BENCH_BIN=".build/release/ASRBenchmark"

echo ""
echo "==================================================================="
echo "第二层：引擎调用链路验证(--engine all，不开热词)"
echo "==================================================================="
OUT2="${WORK_DIR}/results-layer2"
mkdir -p "${OUT2}"
# 注意: ASRBenchmark 若发现 --output 指定的目录不存在会静默回退到相对路径
# ../../Benchmarks/results(即仓库根目录下的 Benchmarks/results/)，而不是报错退出，
# 2026-12-04 实测踩过这个坑(报告写进了仓库而不是本脚本的临时目录)。必须提前 mkdir -p。
"${BENCH_BIN}" --manifest "${WORK_DIR}/manifest.json" --engine all --output "${OUT2}" \
  | tee "${WORK_DIR}/layer2.log"

REPORT2="$(ls -t "${OUT2}"/*.json 2>/dev/null | head -n1 || true)"
if [[ -z "${REPORT2}" ]]; then
  STRAY2="$(ls -t "${REPO_ROOT}/Benchmarks/results"/*.json 2>/dev/null | head -n1 || true)"
  if [[ -n "${STRAY2}" ]]; then
    note_fail "未在 ${OUT2} 找到报告，但发现仓库 Benchmarks/results/ 下有疑似本次产出的报告: ${STRAY2}（--output 目录可能又被静默回退，需人工核查并手动清理）"
  else
    note_fail "未生成第二层报告 JSON（${OUT2} 与仓库 Benchmarks/results/ 下均未找到）"
  fi
else
  echo "    报告路径: ${REPORT2}"
  python3 - "${REPORT2}" <<'PYEOF'
import json, sys

report = json.load(open(sys.argv[1]))
items = report.get("items", [])
plain_items = [it for it in items if it.get("id") == "plain"]

if not plain_items:
    print("    [结构异常] 报告 items 中未找到 id=plain 的记录，请人工查看报告文件")
    sys.exit(1)

exit_code = 0
for it in plain_items:
    engine = it.get("engine")
    status = it.get("status")
    final_count = it.get("finalSegmentsCount")
    print(f"    engine={engine:12s} status={status:12s} finalSegmentsCount={final_count}")
    if status == "tested" and (final_count or 0) > 0:
        print(f"      -> 该引擎已跑通并产出转写片段")
    elif status == "untested":
        notes = it.get("notes")
        print(f"      -> untested，notes: {notes}")
    else:
        print(f"      -> 异常状态，需人工核查")
        exit_code = 1
sys.exit(exit_code)
PYEOF
  PY_EXIT=$?
  if [[ ${PY_EXIT} -eq 0 ]]; then
    note_pass "第二层：report.items 中 id=plain 的各引擎记录结构正常(逐条状态见上方打印)"
  else
    note_fail "第二层：id=plain 的记录中出现异常状态或缺失，需人工打开 ${REPORT2} 查看"
  fi
fi

echo ""
echo "==================================================================="
echo "第三层：热词参数化验证(--engine whisper --enable-hotwords)"
echo "==================================================================="
OUT3="${WORK_DIR}/results-layer3"
mkdir -p "${OUT3}"
"${BENCH_BIN}" --manifest "${WORK_DIR}/manifest.json" --engine whisper --enable-hotwords --output "${OUT3}" \
  | tee "${WORK_DIR}/layer3.log"

REPORT3="$(ls -t "${OUT3}"/*.json 2>/dev/null | head -n1 || true)"
if [[ -z "${REPORT3}" ]]; then
  STRAY3="$(ls -t "${REPO_ROOT}/Benchmarks/results"/*.json 2>/dev/null | head -n1 || true)"
  if [[ -n "${STRAY3}" ]]; then
    note_fail "未在 ${OUT3} 找到报告，但发现仓库 Benchmarks/results/ 下有疑似本次产出的报告: ${STRAY3}（--output 目录可能又被静默回退，需人工核查并手动清理）"
  else
    note_fail "未生成第三层报告 JSON（${OUT3} 与仓库 Benchmarks/results/ 下均未找到）"
  fi
else
  echo "    报告路径: ${REPORT3}"
  python3 - "${REPORT3}" <<'PYEOF'
import json, sys

report = json.load(open(sys.argv[1]))
items = report.get("items", [])
hotword_items = [it for it in items if it.get("id") == "hotword"]

if not hotword_items:
    print("    [结构异常] 报告 items 中未找到 id=hotword 的记录，请人工查看报告文件")
    sys.exit(1)

expected = {"星环科技", "张伟", "远图系统"}
exit_code = 0
for it in hotword_items:
    engine = it.get("engine")
    applied = set(it.get("appliedHotwords") or [])
    hotwords_enabled = it.get("hotwordsEnabled")
    status = it.get("status")
    print(f"    engine={engine:12s} status={status:12s} hotwordsEnabled={hotwords_enabled}")
    print(f"      appliedHotwords={sorted(applied)}")
    if applied == expected:
        print(f"      -> appliedHotwords 与 manifest 中配置的热词完全一致(参数传递正确)")
    elif applied:
        print(f"      -> appliedHotwords 非空但与配置不完全一致，差集: {expected ^ applied}，需人工核查")
        exit_code = 1
    else:
        print(f"      -> appliedHotwords 为空，需人工核查是否该引擎不支持热词(如 appleSpeech)或参数未生效")
        if engine == "whisper":
            exit_code = 1
sys.exit(exit_code)
PYEOF
  PY_EXIT=$?
  echo ""
  echo "    注意：appliedHotwords 字段只能证明「配置的热词参数被传递到了该引擎」，"
  echo "    不能证明「热词真的提升了识别准确率」——后者仍需真实素材 + 真人判断转写文本质量。"
  if [[ ${PY_EXIT} -eq 0 ]]; then
    note_pass "第三层：hotword 条目的 appliedHotwords 字段符合预期"
  else
    note_fail "第三层：hotword 条目的 appliedHotwords 与预期不符或为空，需人工打开 ${REPORT3} 查看"
  fi
fi

echo ""
echo "==================================================================="
echo "汇总"
echo "==================================================================="
echo "工作目录(含完整报告与日志): ${WORK_DIR}"
if [[ ${FAIL_COUNT} -eq 0 ]]; then
  echo "脚本层面检查全部通过(0 项失败)。"
  echo "注意：这只验证了引擎调用链路与参数传递没有报错，不代表识别效果达标——"
  echo "      效果判断仍需打开报告 JSON 或 ${WORK_DIR}/layer2.log / layer3.log 人工查看转写文本。"
else
  echo "共 ${FAIL_COUNT} 项检查未通过，请查看上方 [FAIL] 行与 ${WORK_DIR} 下的日志。"
fi
exit "${FAIL_COUNT}"
