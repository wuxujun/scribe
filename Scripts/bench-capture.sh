#!/usr/bin/env bash
# Scripts/bench-capture.sh
#
# 0-4 评测素材采集辅助脚本：自动完成「查最新会话 -> 转换 remote/me.m4a -> 核对格式与静音」，
# 省去在 Agent-0 与负责人之间反复贴 SQL 查询结果、手敲 afconvert 命令的来回。
#
# 本脚本不判断内容是否符合场景描述(新闻/会议/技术讨论等)、不判断串音是否严重——
# 这两项必须由负责人听音频 + 看转写文本人工判断，脚本只负责机械的查询/转换/格式检测。
#
# 用法：
#   Scripts/bench-capture.sh <素材id> [me|remote]
#
# 示例：
#   Scripts/bench-capture.sh video-01            # 默认取 remote(系统声音)
#   Scripts/bench-capture.sh meeting-03 me        # 取 me(麦克风)，如单人汇报场景
#
# 行为：
#   1. 查询 scribe.sqlite 中最新一条会话的 id / started_at / ended_at / audio_path；
#   2. 若 audio_path 为空(未开启保存录音)，报错退出，不生成任何文件；
#   3. 用 afconvert 将对应的 me.m4a 或 remote.m4a 转换为 Benchmarks/audio/<素材id>.wav
#      (16kHz / 单声道 / 16-bit PCM，与 manifest 要求一致)；
#   4. 解析生成的 wav 头部，输出声道数/采样率/位深/时长；
#   5. 按 5 秒步长扫描全file RMS，输出能量曲线，用于人工判断是否存在静音头/异常静音段
#      (脚本只打印数值，不自动判定「是否可用」——阈值因场景而异，由负责人决定)；
#   6. 打印这次会话 me / remote 两侧的转写片段数(speaker, count)，提示负责人去看具体文本
#      核对是否存在串音或场景不符的问题(脚本不做语义判断)。
#
# 退出码：0 表示脚本执行成功(不代表素材可用)；非 0 表示脚本执行失败(如未找到会话、
# audio_path 为空、afconvert 失败等)。
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
DB_PATH="${HOME}/Library/Application Support/Scribe/scribe.sqlite"
AUDIO_BASE="${HOME}/Library/Application Support/Scribe/Audio"
OUT_DIR="${REPO_ROOT}/Benchmarks/audio"

if [[ $# -lt 1 ]]; then
  echo "用法: $0 <素材id> [me|remote]" >&2
  echo "示例: $0 video-01" >&2
  echo "      $0 meeting-03 me" >&2
  exit 1
fi

ITEM_ID="$1"
TRACK="${2:-remote}"
if [[ "${TRACK}" != "me" && "${TRACK}" != "remote" ]]; then
  echo "错误: 第二个参数必须是 me 或 remote，收到: ${TRACK}" >&2
  exit 1
fi

if [[ ! -f "${DB_PATH}" ]]; then
  echo "错误: 未找到数据库: ${DB_PATH}" >&2
  exit 1
fi

echo "==> 查询最新会话..."
ROW="$(sqlite3 -separator '|' "${DB_PATH}" \
  "select id, started_at, ended_at, audio_path from sessions order by started_at desc limit 1;")"

if [[ -z "${ROW}" ]]; then
  echo "错误: sessions 表为空" >&2
  exit 1
fi

SESSION_ID="$(echo "${ROW}" | cut -d'|' -f1)"
STARTED_AT="$(echo "${ROW}" | cut -d'|' -f2)"
ENDED_AT="$(echo "${ROW}" | cut -d'|' -f3)"
AUDIO_PATH="$(echo "${ROW}" | cut -d'|' -f4)"

echo "    session_id: ${SESSION_ID}"
if [[ -z "${ENDED_AT}" ]]; then
  echo "警告: 该会话 ended_at 为空，可能仍在录制中或异常未结束，请确认后再继续" >&2
fi
if [[ -z "${AUDIO_PATH}" ]]; then
  echo "错误: 该会话 audio_path 为空(本次录制未开启「保存录音」)，无音频可转换" >&2
  exit 1
fi

DURATION_SEC="$(python3 -c "print(round(${ENDED_AT} - ${STARTED_AT}, 1))" 2>/dev/null || echo "未知")"
echo "    录制时长: ${DURATION_SEC}s"

SRC_M4A="${AUDIO_BASE}/${SESSION_ID}/${TRACK}.m4a"
if [[ ! -f "${SRC_M4A}" ]]; then
  echo "错误: 未找到音频文件: ${SRC_M4A}" >&2
  exit 1
fi

mkdir -p "${OUT_DIR}"
DST_WAV="${OUT_DIR}/${ITEM_ID}.wav"

echo "==> 转换 ${TRACK}.m4a -> ${ITEM_ID}.wav ..."
if [[ -f "${DST_WAV}" ]]; then
  echo "警告: ${DST_WAV} 已存在，将被覆盖" >&2
fi
afconvert -f WAVE -d LEI16@16000 -c 1 "${SRC_M4A}" "${DST_WAV}"
echo "    已生成: ${DST_WAV}"

echo "==> 核对格式与能量曲线..."
python3 - "${DST_WAV}" <<'PYEOF'
import struct
import sys
import math

path = sys.argv[1]
with open(path, 'rb') as f:
    riff = f.read(12)
    assert riff[:4] == b'RIFF' and riff[8:12] == b'WAVE', '不是合法的 WAV 文件'
    channels = sample_rate = bits = None
    data_offset = data_size = None
    while True:
        header = f.read(8)
        if len(header) < 8:
            break
        cid = header[:4]
        size = struct.unpack('<I', header[4:8])[0]
        if cid == b'fmt ':
            fmt = f.read(size)
            _, channels, sample_rate, _, _, bits = struct.unpack('<HHIIHH', fmt[:16])
        elif cid == b'data':
            data_offset = f.tell()
            data_size = size
            f.seek(size, 1)
        else:
            f.seek(size, 1)

    frames = data_size // ((bits // 8) * channels)
    duration = frames / sample_rate
    print(f"    channels={channels} sample_rate={sample_rate} bits={bits} duration_sec={duration:.2f}")

    bytes_per_sample = bits // 8
    step = 5
    print(f"    --- RMS 能量曲线(每 {step}s，用于人工判断静音头/异常段，脚本不做可用性判定) ---")
    t = 0
    while t < duration:
        f.seek(data_offset + int(t * sample_rate) * bytes_per_sample)
        chunk = f.read(sample_rate * bytes_per_sample)
        if len(chunk) < 2:
            break
        n = len(chunk) // 2
        vals = struct.unpack(f'<{n}h', chunk[:n * 2])
        rms = math.sqrt(sum(v * v for v in vals) / n)
        print(f"    t={t:>4d}s rms={rms:8.1f}")
        t += step
PYEOF

echo "==> 该会话转写片段统计(speaker, count)，请核对具体文本判断场景是否符合预期、是否存在串音..."
sqlite3 -separator '|' "${DB_PATH}" \
  "select speaker, count(*) from segments where session_id='${SESSION_ID}' group by speaker;" \
  | sed 's/^/    /'

echo ""
echo "==> 下一步：请人工核对以下两点，脚本无法代为判断："
echo "    1. 查看该会话的具体转写文本，确认内容场景与 ${ITEM_ID} 的预期描述相符"
echo "       (sqlite3 \"\$DB\" \"select speaker, round(start,1), text from segments where session_id='${SESSION_ID}' order by start;\")"
echo "    2. 若 me 侧片段数 > 0，对照 remote 侧内容，判断是否为真实人声还是串音残留"
