#!/usr/bin/env bash
# S-4: Scribe 命令行一键自检脚本 (Agent-G)
# 流程:
#   1. 环境: sw_vers、xcodebuild -version、codesign -dv Scribe.app 的 Authority / TeamIdentifier(脱敏)
#   2. 构建: Release build (可用 --skip-build 跳过); pkill -x Scribe 并确认退出
#   3. 素材: say -v Tingting -o 生成约 20 秒中文 wav 与对应文本 (--sample 可指定自有 wav + txt)
#   4. 采集: CaptureDemo --self-check (期间后台 afplay 播放素材)
#   5. 转写: ASRDemo --self-check 素材 --reference 文本 --engine both
#   6. App: Scribe --self-check --save-audio --expected-text (期间 afplay 播放素材)
#   7. 强杀恢复: Scribe --self-check --crash-after 8 (至少 8s 且 >= 1 条 final 落盘后再强杀, 上限 38s), 确认进程已被杀, 再 --self-check-recover
#   8. 可选 --speaker-test: 不戴耳机外放素材 (--save-audio), 记录 leakage 与 crosstalk.droppedCount / me 侧 final (供 T-16 参考)
#   8b. 可选 --speaker-aec: 同素材以 --mic-source vpio 再跑一次外放对照 (两次之间 ensure_scribe_stopped), 汇总并列 scstream / vpio (KI-13)
#   9. 汇总: SelfCheck/<时间戳>/ 下保存各报告与 summary.json 与 summary.txt, 终端只打印汇总表; 有 fail 退出码为 1
# 约束:
#   - 不在任何位置写入真实用户数据目录 (~/Library/Application Support/Scribe 等)
#   - 每步失败继续执行后续可独立的步骤，最后统一汇总
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

DRY_RUN=false
SKIP_BUILD=false
SPEAKER_TEST=false
SPEAKER_AEC=false
INCLUDE_TRANSCRIPT=false
SAMPLE_WAV=""
SAMPLE_TXT=""
TIMESTAMP="$(date +%Y%m%d-%H%M%S)"
OUT_DIR=""

usage() {
  cat <<'EOF'
用法: Scripts/selfcheck.sh [选项]

选项:
  --dry-run                    仅打印将执行的命令与流程，不实际执行构建或自检
  --skip-build                 跳过 Release 构建（复用已构建的 CaptureDemo / ASRDemo / Scribe.app）
  --sample <wav> [txt]         指定自有测试音频 wav 与参考文本 txt（若仅传 wav，则自动查找同名 .txt）
  --reference <txt>            配合 --sample <wav> 显式指定参考文本 txt 路径
  --speaker-test               追加执行第 8 步外放串音测试（--save-audio，不戴耳机外放素材，记录 leakage 与 crosstalk.droppedCount / me 侧 final）
  --speaker-aec                追加执行第 8b 步 VPIO 防回声对照（--mic-source vpio，同素材，与第 8 步并列汇总，注明 KI-13）
  --include-transcript         在子工具报告中写入转写文本（默认关闭，保护隐私）
  --out-dir <dir>              指定输出目录（默认: SelfCheck/<时间戳>）
  -h, --help                   显示帮助说明
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run)
      DRY_RUN=true
      shift
      ;;
    --skip-build)
      SKIP_BUILD=true
      shift
      ;;
    --speaker-test)
      SPEAKER_TEST=true
      shift
      ;;
    --speaker-aec)
      SPEAKER_AEC=true
      shift
      ;;
    --include-transcript)
      INCLUDE_TRANSCRIPT=true
      shift
      ;;
    --sample)
      if [[ $# -lt 2 ]]; then
        printf '错误: --sample 需要提供 <wav> 路径\n' >&2
        exit 1
      fi
      SAMPLE_WAV="$2"
      shift 2
      if [[ $# -gt 0 && "$1" != --* ]]; then
        SAMPLE_TXT="$1"
        shift
      fi
      ;;
    --reference)
      if [[ $# -lt 2 ]]; then
        printf '错误: --reference 需要提供 <txt> 路径\n' >&2
        exit 1
      fi
      SAMPLE_TXT="$2"
      shift 2
      ;;
    --out-dir)
      if [[ $# -lt 2 ]]; then
        printf '错误: --out-dir 需要提供目录路径\n' >&2
        exit 1
      fi
      OUT_DIR="$2"
      shift 2
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      printf '未知参数: %s\n' "$1" >&2
      usage >&2
      exit 1
      ;;
  esac
done

if [[ -n "${SAMPLE_WAV}" && -z "${SAMPLE_TXT}" ]]; then
  CANDIDATE_TXT="${SAMPLE_WAV%.*}.txt"
  if [[ -f "${CANDIDATE_TXT}" ]]; then
    SAMPLE_TXT="${CANDIDATE_TXT}"
  fi
fi

if [[ -z "${OUT_DIR}" ]]; then
  OUT_DIR="${REPO_ROOT}/SelfCheck/${TIMESTAMP}"
fi

# 全部工作目录与临时数据严格限定在 OUT_DIR 或 /tmp 下，绝不触碰 ~/Library/Application Support/Scribe
LOG_DIR="${OUT_DIR}/logs"
ENV_INFO_TXT="${OUT_DIR}/env-info.txt"
STEP_STATUS_TSV="${OUT_DIR}/steps.tsv"
SUMMARY_JSON="${OUT_DIR}/summary.json"
SUMMARY_TXT="${OUT_DIR}/summary.txt"

CAPTURE_OUT_DIR="${OUT_DIR}/capture"
CAPTURE_REPORT_JSON="${CAPTURE_OUT_DIR}/capture-report.json"

ASR_WORK_DIR="${OUT_DIR}/work-asr"
ASR_REPORT_JSON="${OUT_DIR}/asr-report.json"

APP_WORK_DIR="${OUT_DIR}/work-app"
APP_REPORT_JSON="${OUT_DIR}/app-report.json"

CRASH_WORK_DIR="${OUT_DIR}/work-crash"
RECOVER_REPORT_JSON="${OUT_DIR}/recover-report.json"

SPEAKER_WORK_DIR="${OUT_DIR}/work-speaker"
SPEAKER_REPORT_JSON="${OUT_DIR}/speaker-report.json"

SPEAKER_AEC_WORK_DIR="${OUT_DIR}/work-speaker-aec"
SPEAKER_AEC_REPORT_JSON="${OUT_DIR}/speaker-aec-report.json"

DERIVED_DATA_DIR="${REPO_ROOT}/build"
APP_BUNDLE="${DERIVED_DATA_DIR}/Build/Products/Release/Scribe.app"
APP_BIN="${APP_BUNDLE}/Contents/MacOS/Scribe"
CAPTURE_DEMO_BIN="${REPO_ROOT}/Packages/ScribeCapture/.build/release/CaptureDemo"
ASR_DEMO_BIN="${REPO_ROOT}/Packages/ScribeASR/.build/release/ASRDemo"

# 约 20 秒的标准中文合成文本（实测 say -v Tingting 约 19.9 秒）
DEFAULT_SAMPLE_TEXT="欢迎使用语音转文字应用。今天我们进行系统音频与麦克风双通道实时采集和离线语音识别的自动化自检测试。请保持安静，观察各引擎的时间轴对齐、去重和断电崩溃恢复能力是否全部正常通过。"

if [[ -n "${SAMPLE_WAV}" ]]; then
  ACTIVE_WAV="${SAMPLE_WAV}"
else
  ACTIVE_WAV="${OUT_DIR}/sample.wav"
fi

if [[ -n "${SAMPLE_TXT}" ]]; then
  ACTIVE_TXT="${SAMPLE_TXT}"
else
  ACTIVE_TXT="${OUT_DIR}/sample.txt"
fi

TRANSCRIPT_FLAGS=()
if [[ "${INCLUDE_TRANSCRIPT}" == "true" ]]; then
  TRANSCRIPT_FLAGS+=(--include-transcript)
fi

AFPLAY_PID=""
cleanup() {
  if [[ -n "${AFPLAY_PID}" ]]; then
    kill "${AFPLAY_PID}" 2>/dev/null || true
    wait "${AFPLAY_PID}" 2>/dev/null || true
    AFPLAY_PID=""
  fi
}
trap cleanup EXIT

print_dry_run_plan() {
  printf '[dry-run] mkdir -p %q %q %q %q %q %q\n' \
    "${OUT_DIR}" "${LOG_DIR}" "${CAPTURE_OUT_DIR}" "${ASR_WORK_DIR}" "${APP_WORK_DIR}" "${CRASH_WORK_DIR}"
  if [[ "${SPEAKER_TEST}" == "true" ]]; then
    printf '[dry-run] mkdir -p %q\n' "${SPEAKER_WORK_DIR}"
  fi
  if [[ "${SPEAKER_AEC}" == "true" ]]; then
    printf '[dry-run] mkdir -p %q\n' "${SPEAKER_AEC_WORK_DIR}"
  fi

  printf '[dry-run] # Step 1: 环境信息记录 (脱敏 Authority, 不含个人证书私密信息)\n'
  printf '[dry-run] sw_vers\n'
  printf '[dry-run] xcodebuild -version\n'

  printf '[dry-run] # Step 2: Release 构建与清理残留 Scribe 进程\n'
  if [[ "${SKIP_BUILD}" == "true" ]]; then
    printf '[dry-run] (--skip-build) 跳过 swift build 与 xcodebuild\n'
  else
    printf '[dry-run] swift build -c release --package-path %q --product CaptureDemo\n' "${REPO_ROOT}/Packages/ScribeCapture"
    printf '[dry-run] swift build -c release --package-path %q --product ASRDemo\n' "${REPO_ROOT}/Packages/ScribeASR"
    printf '[dry-run] xcodebuild -project %q -scheme Scribe -configuration Release -derivedDataPath %q build\n' \
      "${REPO_ROOT}/App/Scribe.xcodeproj" "${DERIVED_DATA_DIR}"
  fi
  printf '[dry-run] codesign -dv --verbose=4 %q (仅提取签名类型 Authority 与 TeamIdentifier，脱敏个人标识)\n' "${APP_BUNDLE}"
  printf '[dry-run] pkill -x Scribe || true (并轮询 pgrep -x Scribe 确认进程已退出)\n'

  printf '[dry-run] # Step 3: 准备测试音频素材与参考文本\n'
  if [[ -n "${SAMPLE_WAV}" ]]; then
    printf '[dry-run] 使用自有素材 wav=%q txt=%q\n' "${ACTIVE_WAV}" "${ACTIVE_TXT}"
  else
    printf '[dry-run] 写入参考文本 -> %q\n' "${ACTIVE_TXT}"
    printf '[dry-run] say -v Tingting -f %q -o %q --data-format=LEI16@16000\n' "${ACTIVE_TXT}" "${ACTIVE_WAV}"
  fi

  printf '[dry-run] # Step 4: 采集自检 (CaptureDemo --self-check, 后台 afplay 播放素材)\n'
  printf '[dry-run] afplay %q &\n' "${ACTIVE_WAV}"
  printf '[dry-run] %q --self-check --duration 15 --out-dir %q --expect-remote\n' \
    "${CAPTURE_DEMO_BIN}" "${CAPTURE_OUT_DIR}"

  printf '[dry-run] # Step 5: 转写引擎自检 (ASRDemo --self-check --engine both)\n'
  printf '[dry-run] %q --self-check %q --reference %q --engine both --work-dir %q --report %q' \
    "${ASR_DEMO_BIN}" "${ACTIVE_WAV}" "${ACTIVE_TXT}" "${ASR_WORK_DIR}" "${ASR_REPORT_JSON}"
  if [[ ${#TRANSCRIPT_FLAGS[@]} -gt 0 ]]; then
    printf ' %q' "${TRANSCRIPT_FLAGS[@]}"
  fi
  printf '\n'

  printf '[dry-run] # Step 6: App 端到端自检 (Scribe --self-check --save-audio --expected-text, 后台 afplay 播放素材)\n'
  printf '[dry-run] afplay %q &\n' "${ACTIVE_WAV}"
  printf '[dry-run] %q --self-check --work-dir %q --duration 15 --save-audio --expected-text %q' \
    "${APP_BIN}" "${APP_WORK_DIR}" "${ACTIVE_TXT}"
  if [[ ${#TRANSCRIPT_FLAGS[@]} -gt 0 ]]; then
    printf ' %q' "${TRANSCRIPT_FLAGS[@]}"
  fi
  printf '\n'
  printf '[dry-run] cp %q %q\n' "${APP_WORK_DIR}/app-report.json" "${APP_REPORT_JSON}"

  printf '[dry-run] # Step 7: 强杀与崩溃恢复自检 (--crash-after 8 -> --self-check-recover)\n'
  printf '[dry-run] afplay %q &\n' "${ACTIVE_WAV}"
  printf '[dry-run] %q --self-check --work-dir %q --duration 20 --save-audio --crash-after 8\n' \
    "${APP_BIN}" "${CRASH_WORK_DIR}"
  printf '[dry-run] 确认 Scribe 进程已被 SIGKILL 终止 (exit=137 且 pgrep -x Scribe 为空)\n'
  printf '[dry-run] %q --self-check-recover --work-dir %q' \
    "${APP_BIN}" "${CRASH_WORK_DIR}"
  if [[ ${#TRANSCRIPT_FLAGS[@]} -gt 0 ]]; then
    printf ' %q' "${TRANSCRIPT_FLAGS[@]}"
  fi
  printf '\n'
  printf '[dry-run] cp %q %q\n' "${CRASH_WORK_DIR}/app-report.json" "${RECOVER_REPORT_JSON}"

  if [[ "${SPEAKER_TEST}" == "true" ]]; then
    printf '[dry-run] # Step 8: 外放串音自检 (--speaker-test, --save-audio, 不戴耳机外放素材)\n'
    printf '[dry-run] ensure_scribe_stopped\n'
    printf '[dry-run] afplay %q &\n' "${ACTIVE_WAV}"
    printf '[dry-run] %q --self-check --work-dir %q --duration 15 --save-audio --expected-text %q' \
      "${APP_BIN}" "${SPEAKER_WORK_DIR}" "${ACTIVE_TXT}"
    if [[ ${#TRANSCRIPT_FLAGS[@]} -gt 0 ]]; then
      printf ' %q' "${TRANSCRIPT_FLAGS[@]}"
    fi
    printf '\n'
    printf '[dry-run] cp %q %q\n' "${SPEAKER_WORK_DIR}/app-report.json" "${SPEAKER_REPORT_JSON}"
  else
    printf '[dry-run] # Step 8: 外放串音自检 (未传 --speaker-test, 记为 skip)\n'
  fi

  if [[ "${SPEAKER_AEC}" == "true" ]]; then
    printf '[dry-run] # Step 8b: 外放 VPIO 防回声对照 (--speaker-aec, --mic-source vpio, 同素材)\n'
    printf '[dry-run] ensure_scribe_stopped\n'
    printf '[dry-run] afplay %q &\n' "${ACTIVE_WAV}"
    printf '[dry-run] %q --self-check --work-dir %q --duration 15 --save-audio --mic-source vpio --expected-text %q' \
      "${APP_BIN}" "${SPEAKER_AEC_WORK_DIR}" "${ACTIVE_TXT}"
    if [[ ${#TRANSCRIPT_FLAGS[@]} -gt 0 ]]; then
      printf ' %q' "${TRANSCRIPT_FLAGS[@]}"
    fi
    printf '\n'
    printf '[dry-run] cp %q %q\n' "${SPEAKER_AEC_WORK_DIR}/app-report.json" "${SPEAKER_AEC_REPORT_JSON}"
  else
    printf '[dry-run] # Step 8b: 外放 VPIO 防回声对照 (未传 --speaker-aec, 记为 skip)\n'
  fi

  printf '[dry-run] # Step 9: 汇总生成 %q 与 %q, 终端只打印汇总表\n' "${SUMMARY_JSON}" "${SUMMARY_TXT}"
}

if [[ "${DRY_RUN}" == "true" ]]; then
  print_dry_run_plan
  exit 0
fi

mkdir -p "${OUT_DIR}" "${LOG_DIR}" "${CAPTURE_OUT_DIR}" "${ASR_WORK_DIR}" "${APP_WORK_DIR}" "${CRASH_WORK_DIR}"
if [[ "${SPEAKER_TEST}" == "true" ]]; then
  mkdir -p "${SPEAKER_WORK_DIR}"
fi
if [[ "${SPEAKER_AEC}" == "true" ]]; then
  mkdir -p "${SPEAKER_AEC_WORK_DIR}"
fi
: > "${STEP_STATUS_TSV}"

record_step_status() {
  local step_id="$1"
  local status="$2"
  local exit_code="$3"
  local report_file="$4"
  local note="$5"
  printf '%s\t%s\t%s\t%s\t%s\n' "${step_id}" "${status}" "${exit_code}" "${report_file}" "${note}" >> "${STEP_STATUS_TSV}"
}

start_background_afplay() {
  local wav_file="$1"
  stop_background_afplay
  if [[ -f "${wav_file}" ]]; then
    (
      sleep 0.5
      afplay "${wav_file}" >/dev/null 2>&1 || true
    ) &
    AFPLAY_PID=$!
  fi
}

stop_background_afplay() {
  if [[ -n "${AFPLAY_PID}" ]]; then
    kill "${AFPLAY_PID}" 2>/dev/null || true
    wait "${AFPLAY_PID}" 2>/dev/null || true
    AFPLAY_PID=""
  fi
  pkill -x afplay 2>/dev/null || true
}

ensure_scribe_stopped() {
  pkill -x Scribe 2>/dev/null || true
  local waited=0
  while pgrep -x Scribe >/dev/null 2>&1; do
    sleep 0.2
    waited=$((waited + 1))
    if [[ "${waited}" -ge 15 ]]; then
      pkill -9 -x Scribe 2>/dev/null || true
      sleep 0.2
      break
    fi
  done
  if pgrep -x Scribe >/dev/null 2>&1; then
    return 1
  fi
  return 0
}

extract_sanitized_codesign_info() {
  local app_path="$1"
  if [[ ! -d "${app_path}" ]]; then
    printf 'Authority=unavailable (app bundle not found)\nTeamIdentifier=unavailable\n'
    return 0
  fi
  local raw_info=""
  raw_info="$(codesign -dv --verbose=4 "${app_path}" 2>&1 || true)"
  python3 - "${raw_info}" <<'PY'
import re, sys

raw = sys.argv[1]
authorities = []
team_id = "not set"
signature_type = ""

for line in raw.splitlines():
    if line.startswith("Authority="):
        val = line.split("=", 1)[1].strip()
        # 脱敏：仅保留证书类别（Apple Development / Developer ID Application / Apple Distribution 等），剥离个人姓名与括号内标识
        if ":" in val:
            kind = val.split(":", 1)[0].strip()
            authorities.append(f"{kind}: <REDACTED>")
        else:
            authorities.append(val)
    elif line.startswith("TeamIdentifier="):
        team_id = line.split("=", 1)[1].strip()
    elif line.startswith("Signature="):
        signature_type = line.split("=", 1)[1].strip()

if authorities:
    auth_summary = authorities[0]
elif signature_type:
    auth_summary = f"({signature_type})"
else:
    auth_summary = "(unavailable)"

print(f"Authority={auth_summary}")
print(f"TeamIdentifier={team_id}")
PY
}

# ==============================================================================
# 1. 环境收集 (sw_vers, xcodebuild -version, codesign 签名摘要将于构建后补充)
# ==============================================================================
{
  printf '=== SelfCheck Timestamp ===\n%s\n\n' "${TIMESTAMP}"
  printf '=== sw_vers ===\n'
  sw_vers 2>&1 || true
  printf '\n=== xcodebuild -version ===\n'
  xcodebuild -version 2>&1 || true
} > "${ENV_INFO_TXT}"

# ==============================================================================
# 2. 构建 (Release build, 可用 --skip-build 跳过) & pkill -x Scribe 并确认退出
# ==============================================================================
BUILD_OK=true
BUILD_LOG="${LOG_DIR}/02-build.log"
: > "${BUILD_LOG}"

if [[ "${SKIP_BUILD}" == "true" ]]; then
  printf 'Skipped build via --skip-build\n' >> "${BUILD_LOG}"
  if [[ ! -x "${CAPTURE_DEMO_BIN}" || ! -x "${ASR_DEMO_BIN}" || ! -x "${APP_BIN}" ]]; then
    printf '错误: --skip-build 模式下缺少已编译产物:\n  CaptureDemo: %s\n  ASRDemo: %s\n  Scribe: %s\n' \
      "${CAPTURE_DEMO_BIN}" "${ASR_DEMO_BIN}" "${APP_BIN}" >> "${BUILD_LOG}"
    BUILD_OK=false
  fi
else
  if ! swift build -c release --package-path "${REPO_ROOT}/Packages/ScribeCapture" --product CaptureDemo >> "${BUILD_LOG}" 2>&1; then
    BUILD_OK=false
  fi
  if ! swift build -c release --package-path "${REPO_ROOT}/Packages/ScribeASR" --product ASRDemo >> "${BUILD_LOG}" 2>&1; then
    BUILD_OK=false
  fi
  if ! xcodebuild -project "${REPO_ROOT}/App/Scribe.xcodeproj" -scheme Scribe -configuration Release -derivedDataPath "${DERIVED_DATA_DIR}" build >> "${BUILD_LOG}" 2>&1; then
    BUILD_OK=false
  fi
fi

{
  printf '\n=== codesign -dv Scribe.app (Sanitized) ===\n'
  extract_sanitized_codesign_info "${APP_BUNDLE}"
} >> "${ENV_INFO_TXT}"

record_step_status "1.env" "pass" "0" "${ENV_INFO_TXT}" "已记录 sw_vers / xcodebuild / codesign(脱敏)"

if ! ensure_scribe_stopped >> "${BUILD_LOG}" 2>&1; then
  BUILD_OK=false
fi

if [[ "${BUILD_OK}" == "true" ]]; then
  if [[ "${SKIP_BUILD}" == "true" ]]; then
    record_step_status "2.build" "pass" "0" "${BUILD_LOG}" "--skip-build (复用已有 Release 产物，已确认无残留 Scribe 进程)"
  else
    record_step_status "2.build" "pass" "0" "${BUILD_LOG}" "Release 构建成功，已确认无残留 Scribe 进程"
  fi
else
  record_step_status "2.build" "fail" "1" "${BUILD_LOG}" "Release 构建失败或无法终止残留 Scribe 进程 (详见 02-build.log)"
fi

# ==============================================================================
# 3. 素材准备 (say -v Tingting 生成约 20s 中文 wav + 文本，或校验 --sample)
# ==============================================================================
SAMPLE_LOG="${LOG_DIR}/03-sample.log"
: > "${SAMPLE_LOG}"
SAMPLE_OK=true

if [[ -n "${SAMPLE_WAV}" ]]; then
  if [[ ! -f "${ACTIVE_WAV}" ]]; then
    printf '指定的 --sample 音频文件不存在: %s\n' "${ACTIVE_WAV}" >> "${SAMPLE_LOG}"
    SAMPLE_OK=false
  fi
  if [[ -n "${SAMPLE_TXT}" ]]; then
    if [[ ! -f "${ACTIVE_TXT}" ]]; then
      printf '指定的参考文本文件不存在: %s\n' "${ACTIVE_TXT}" >> "${SAMPLE_LOG}"
      SAMPLE_OK=false
    fi
  else
    # 未提供参考文本时写出默认提示或空文件，并在日志说明
    printf '%s\n' "${DEFAULT_SAMPLE_TEXT}" > "${ACTIVE_TXT}"
    printf '提示: --sample 未附带 txt，已写入默认参考文本至 %s\n' "${ACTIVE_TXT}" >> "${SAMPLE_LOG}"
  fi
else
  printf '%s\n' "${DEFAULT_SAMPLE_TEXT}" > "${ACTIVE_TXT}"
  if ! say -v Tingting -f "${ACTIVE_TXT}" -o "${ACTIVE_WAV}" --data-format=LEI16@16000 >> "${SAMPLE_LOG}" 2>&1; then
    SAMPLE_OK=false
  fi
  # 校验生成的 WAV 文件非空（沙盒受限环境中 say 可能写出 0 音频帧的空头）
  if [[ "${SAMPLE_OK}" == "true" ]]; then
    WAV_BYTES="$(wc -c < "${ACTIVE_WAV}" | tr -d ' ')"
    if [[ "${WAV_BYTES}" -le 8192 ]]; then
      printf 'say 生成的 WAV 文件异常过小 (%s bytes): %s\n' "${WAV_BYTES}" "${ACTIVE_WAV}" >> "${SAMPLE_LOG}"
      SAMPLE_OK=false
    fi
  fi
fi

if [[ "${SAMPLE_OK}" == "true" ]]; then
  record_step_status "3.sample" "pass" "0" "${ACTIVE_WAV}" "素材就绪 ($(basename "${ACTIVE_WAV}"))"
else
  record_step_status "3.sample" "fail" "1" "${SAMPLE_LOG}" "素材生成或校验失败 (详见 03-sample.log)"
fi

# ==============================================================================
# 4. 采集自检: CaptureDemo --self-check (期间后台 afplay 播放素材)
# ==============================================================================
CAPTURE_LOG="${LOG_DIR}/04-capture.log"
: > "${CAPTURE_LOG}"

if [[ ! -x "${CAPTURE_DEMO_BIN}" ]]; then
  record_step_status "4.capture" "fail" "1" "${CAPTURE_REPORT_JSON}" "未找到可执行的 CaptureDemo 二进制"
elif [[ "${SAMPLE_OK}" != "true" ]]; then
  record_step_status "4.capture" "skip" "0" "${CAPTURE_REPORT_JSON}" "因步骤 3 素材准备失败跳过采集自检"
else
  start_background_afplay "${ACTIVE_WAV}"
  CAPTURE_EXIT=0
  "${CAPTURE_DEMO_BIN}" --self-check --duration 15 --out-dir "${CAPTURE_OUT_DIR}" --expect-remote >> "${CAPTURE_LOG}" 2>&1 || CAPTURE_EXIT=$?
  stop_background_afplay
  if [[ "${CAPTURE_EXIT}" -eq 0 && -f "${CAPTURE_REPORT_JSON}" ]]; then
    record_step_status "4.capture" "pass" "0" "${CAPTURE_REPORT_JSON}" "CaptureDemo --self-check 完成"
  else
    record_step_status "4.capture" "fail" "${CAPTURE_EXIT}" "${CAPTURE_REPORT_JSON}" "CaptureDemo 退出码 ${CAPTURE_EXIT} (详见 capture-report.json / 04-capture.log)"
  fi
fi

# ==============================================================================
# 5. 转写自检: ASRDemo --self-check 素材 --reference 文本 --engine both
# ==============================================================================
ASR_LOG="${LOG_DIR}/05-asr.log"
: > "${ASR_LOG}"

if [[ ! -x "${ASR_DEMO_BIN}" ]]; then
  record_step_status "5.asr" "fail" "1" "${ASR_REPORT_JSON}" "未找到可执行的 ASRDemo 二进制"
elif [[ "${SAMPLE_OK}" != "true" ]]; then
  record_step_status "5.asr" "skip" "0" "${ASR_REPORT_JSON}" "因步骤 3 素材准备失败跳过转写自检"
else
  ASR_EXIT=0
  ASR_CMD=(
    "${ASR_DEMO_BIN}"
    --self-check "${ACTIVE_WAV}"
    --reference "${ACTIVE_TXT}"
    --engine both
    --work-dir "${ASR_WORK_DIR}"
    --report "${ASR_REPORT_JSON}"
  )
  if [[ ${#TRANSCRIPT_FLAGS[@]} -gt 0 ]]; then
    ASR_CMD+=("${TRANSCRIPT_FLAGS[@]}")
  fi
  "${ASR_CMD[@]}" >> "${ASR_LOG}" 2>&1 || ASR_EXIT=$?
  if [[ "${ASR_EXIT}" -eq 0 && -f "${ASR_REPORT_JSON}" ]]; then
    record_step_status "5.asr" "pass" "0" "${ASR_REPORT_JSON}" "ASRDemo --self-check --engine both 完成"
  else
    record_step_status "5.asr" "fail" "${ASR_EXIT}" "${ASR_REPORT_JSON}" "ASRDemo 退出码 ${ASR_EXIT} (详见 asr-report.json / 05-asr.log)"
  fi
fi

# ==============================================================================
# 6. App 自检: Scribe --self-check --save-audio --expected-text (期间 afplay 播放素材)
# ==============================================================================
APP_LOG="${LOG_DIR}/06-app.log"
: > "${APP_LOG}"

if [[ ! -x "${APP_BIN}" ]]; then
  record_step_status "6.app" "fail" "1" "${APP_REPORT_JSON}" "未找到可执行的 Scribe.app 二进制"
elif [[ "${SAMPLE_OK}" != "true" ]]; then
  record_step_status "6.app" "skip" "0" "${APP_REPORT_JSON}" "因步骤 3 素材准备失败跳过 App 自检"
else
  ensure_scribe_stopped >> "${APP_LOG}" 2>&1 || true
  start_background_afplay "${ACTIVE_WAV}"
  APP_EXIT=0
  APP_CMD=(
    "${APP_BIN}"
    --self-check
    --work-dir "${APP_WORK_DIR}"
    --duration 15
    --save-audio
    --expected-text "${ACTIVE_TXT}"
  )
  if [[ ${#TRANSCRIPT_FLAGS[@]} -gt 0 ]]; then
    APP_CMD+=("${TRANSCRIPT_FLAGS[@]}")
  fi
  "${APP_CMD[@]}" >> "${APP_LOG}" 2>&1 || APP_EXIT=$?
  stop_background_afplay
  if [[ -f "${APP_WORK_DIR}/app-report.json" ]]; then
    cp "${APP_WORK_DIR}/app-report.json" "${APP_REPORT_JSON}"
  fi
  if [[ "${APP_EXIT}" -eq 0 && -f "${APP_REPORT_JSON}" ]]; then
    record_step_status "6.app" "pass" "0" "${APP_REPORT_JSON}" "Scribe --self-check --save-audio 完成"
  else
    record_step_status "6.app" "fail" "${APP_EXIT}" "${APP_REPORT_JSON}" "Scribe --self-check 退出码 ${APP_EXIT} (详见 app-report.json / 06-app.log)"
  fi
fi

# ==============================================================================
# 7. 强杀恢复: Scribe --self-check --crash-after 8 (至少 8s 且 >= 1 条 final 落盘后再强杀, 上限 38s), 确认进程被杀, 再 --self-check-recover
# ==============================================================================
RECOVER_LOG="${LOG_DIR}/07-recover.log"
: > "${RECOVER_LOG}"

if [[ ! -x "${APP_BIN}" ]]; then
  record_step_status "7.recover" "fail" "1" "${RECOVER_REPORT_JSON}" "未找到可执行的 Scribe.app 二进制"
elif [[ "${SAMPLE_OK}" != "true" ]]; then
  record_step_status "7.recover" "skip" "0" "${RECOVER_REPORT_JSON}" "因步骤 3 素材准备失败跳过强杀恢复自检"
else
  ensure_scribe_stopped >> "${RECOVER_LOG}" 2>&1 || true
  start_background_afplay "${ACTIVE_WAV}"
  CRASH_EXIT=0
  "${APP_BIN}" \
    --self-check \
    --work-dir "${CRASH_WORK_DIR}" \
    --duration 20 \
    --save-audio \
    --crash-after 8 >> "${RECOVER_LOG}" 2>&1 || CRASH_EXIT=$?
  stop_background_afplay

  # SIGKILL 退出码通常为 137 (128 + 9)，且进程应当已不存在
  PROCESS_GONE=true
  if pgrep -x Scribe >/dev/null 2>&1; then
    PROCESS_GONE=false
    ensure_scribe_stopped >> "${RECOVER_LOG}" 2>&1 || true
  fi

  if [[ "${CRASH_EXIT}" -eq 0 || "${PROCESS_GONE}" != "true" ]]; then
    record_step_status "7.recover" "fail" "1" "${RECOVER_REPORT_JSON}" "第一阶段 --crash-after 8 未按预期被 SIGKILL 终止 (exit=${CRASH_EXIT}, processGone=${PROCESS_GONE})"
  else
    RECOVER_EXIT=0
    RECOVER_CMD=(
      "${APP_BIN}"
      --self-check-recover
      --work-dir "${CRASH_WORK_DIR}"
    )
    if [[ ${#TRANSCRIPT_FLAGS[@]} -gt 0 ]]; then
      RECOVER_CMD+=("${TRANSCRIPT_FLAGS[@]}")
    fi
    "${RECOVER_CMD[@]}" >> "${RECOVER_LOG}" 2>&1 || RECOVER_EXIT=$?
    if [[ -f "${CRASH_WORK_DIR}/app-report.json" ]]; then
      cp "${CRASH_WORK_DIR}/app-report.json" "${RECOVER_REPORT_JSON}"
    fi
    if [[ "${RECOVER_EXIT}" -eq 0 && -f "${RECOVER_REPORT_JSON}" ]]; then
      record_step_status "7.recover" "pass" "0" "${RECOVER_REPORT_JSON}" "强杀 (exit=${CRASH_EXIT}) 与 --self-check-recover 验证通过"
    else
      record_step_status "7.recover" "fail" "${RECOVER_EXIT}" "${RECOVER_REPORT_JSON}" "--self-check-recover 退出码 ${RECOVER_EXIT} (详见 recover-report.json / 07-recover.log)"
    fi
  fi
fi

# ==============================================================================
# 8. 可选 --speaker-test: 不戴耳机外放素材, 记录 crosstalk.droppedCount 与 me 侧 final
# ==============================================================================
SPEAKER_LOG="${LOG_DIR}/08-speaker.log"
: > "${SPEAKER_LOG}"

if [[ "${SPEAKER_TEST}" != "true" ]]; then
  record_step_status "8.speaker" "skip" "0" "${SPEAKER_REPORT_JSON}" "未启用 --speaker-test，跳过外放串音测试"
elif [[ ! -x "${APP_BIN}" ]]; then
  record_step_status "8.speaker" "fail" "1" "${SPEAKER_REPORT_JSON}" "未找到可执行的 Scribe.app 二进制"
elif [[ "${SAMPLE_OK}" != "true" ]]; then
  record_step_status "8.speaker" "skip" "0" "${SPEAKER_REPORT_JSON}" "因步骤 3 素材准备失败跳过外放串音测试"
else
  ensure_scribe_stopped >> "${SPEAKER_LOG}" 2>&1 || true
  start_background_afplay "${ACTIVE_WAV}"
  SPEAKER_EXIT=0
  SPEAKER_CMD=(
    "${APP_BIN}"
    --self-check
    --work-dir "${SPEAKER_WORK_DIR}"
    --duration 15
    --save-audio
    --expected-text "${ACTIVE_TXT}"
  )
  if [[ ${#TRANSCRIPT_FLAGS[@]} -gt 0 ]]; then
    SPEAKER_CMD+=("${TRANSCRIPT_FLAGS[@]}")
  fi
  "${SPEAKER_CMD[@]}" >> "${SPEAKER_LOG}" 2>&1 || SPEAKER_EXIT=$?
  stop_background_afplay
  if [[ -f "${SPEAKER_WORK_DIR}/app-report.json" ]]; then
    cp "${SPEAKER_WORK_DIR}/app-report.json" "${SPEAKER_REPORT_JSON}"
  fi
  if [[ "${SPEAKER_EXIT}" -eq 0 && -f "${SPEAKER_REPORT_JSON}" ]]; then
    record_step_status "8.speaker" "pass" "0" "${SPEAKER_REPORT_JSON}" "外放串音测试完成"
  else
    record_step_status "8.speaker" "fail" "${SPEAKER_EXIT}" "${SPEAKER_REPORT_JSON}" "外放串音测试退出码 ${SPEAKER_EXIT} (详见 speaker-report.json / 08-speaker.log)"
  fi
fi

# ==============================================================================
# 8b. 可选 --speaker-aec: 外放 VPIO 防回声对照 (--mic-source vpio), 同素材
# ==============================================================================
SPEAKER_AEC_LOG="${LOG_DIR}/08b-speaker-aec.log"
: > "${SPEAKER_AEC_LOG}"

if [[ "${SPEAKER_AEC}" != "true" ]]; then
  record_step_status "8b.speaker_aec" "skip" "0" "${SPEAKER_AEC_REPORT_JSON}" "未启用 --speaker-aec，跳过 VPIO 防回声对照"
elif [[ ! -x "${APP_BIN}" ]]; then
  record_step_status "8b.speaker_aec" "fail" "1" "${SPEAKER_AEC_REPORT_JSON}" "未找到可执行的 Scribe.app 二进制"
elif [[ "${SAMPLE_OK}" != "true" ]]; then
  record_step_status "8b.speaker_aec" "skip" "0" "${SPEAKER_AEC_REPORT_JSON}" "因步骤 3 素材准备失败跳过 VPIO 防回声对照"
else
  ensure_scribe_stopped >> "${SPEAKER_AEC_LOG}" 2>&1 || true
  start_background_afplay "${ACTIVE_WAV}"
  SPEAKER_AEC_EXIT=0
  SPEAKER_AEC_CMD=(
    "${APP_BIN}"
    --self-check
    --work-dir "${SPEAKER_AEC_WORK_DIR}"
    --duration 15
    --save-audio
    --mic-source vpio
    --expected-text "${ACTIVE_TXT}"
  )
  if [[ ${#TRANSCRIPT_FLAGS[@]} -gt 0 ]]; then
    SPEAKER_AEC_CMD+=("${TRANSCRIPT_FLAGS[@]}")
  fi
  "${SPEAKER_AEC_CMD[@]}" >> "${SPEAKER_AEC_LOG}" 2>&1 || SPEAKER_AEC_EXIT=$?
  stop_background_afplay
  if [[ -f "${SPEAKER_AEC_WORK_DIR}/app-report.json" ]]; then
    cp "${SPEAKER_AEC_WORK_DIR}/app-report.json" "${SPEAKER_AEC_REPORT_JSON}"
  fi
  if [[ "${SPEAKER_AEC_EXIT}" -eq 0 && -f "${SPEAKER_AEC_REPORT_JSON}" ]]; then
    record_step_status "8b.speaker_aec" "pass" "0" "${SPEAKER_AEC_REPORT_JSON}" "VPIO 防回声对照测试完成"
  else
    record_step_status "8b.speaker_aec" "fail" "${SPEAKER_AEC_EXIT}" "${SPEAKER_AEC_REPORT_JSON}" "VPIO 防回声对照退出码 ${SPEAKER_AEC_EXIT} (详见 speaker-aec-report.json / 08b-speaker-aec.log)"
  fi
fi

# ==============================================================================
# 9. 汇总: 生成 summary.json 与 summary.txt，终端只打印汇总表；有 fail 退出码为 1
# ==============================================================================
OVERALL_EXIT=0
python3 - "${OUT_DIR}" "${STEP_STATUS_TSV}" "${ENV_INFO_TXT}" "${SUMMARY_JSON}" "${SUMMARY_TXT}" "${INCLUDE_TRANSCRIPT}" <<'PY' || OVERALL_EXIT=$?
import datetime
import json
import os
import sys

out_dir, steps_tsv, env_txt, summary_json_path, summary_txt_path, include_transcript_str = sys.argv[1:7]
include_transcript = include_transcript_str == "true"

env_lines = []
if os.path.isfile(env_txt):
    with open(env_txt, "r", encoding="utf-8") as f:
        env_lines = [line.rstrip() for line in f if line.strip()]

sw_vers_info = {}
xcode_info = []
codesign_info = {}
section = ""
for line in env_lines:
    if line.startswith("=== ") and line.endswith(" ==="):
        section = line.strip("= ").lower()
        continue
    if "sw_vers" in section and ":" in line:
        k, v = line.split(":", 1)
        sw_vers_info[k.strip()] = v.strip()
    elif "xcodebuild" in section:
        xcode_info.append(line.strip())
    elif "codesign" in section and "=" in line:
        k, v = line.split("=", 1)
        codesign_info[k.strip()] = v.strip()

steps = []
with open(steps_tsv, "r", encoding="utf-8") as f:
    for raw in f:
        raw = raw.rstrip("\n")
        if not raw:
            continue
        parts = raw.split("\t")
        while len(parts) < 5:
            parts.append("")
        step_id, status, exit_code_str, report_file, note = parts[:5]
        steps.append({
            "step": step_id,
            "status": status,
            "exitCode": int(exit_code_str) if exit_code_str.lstrip("-").isdigit() else 1,
            "reportFile": report_file,
            "note": note,
        })

report_specs = [
    ("4.capture", "CaptureDemo", os.path.join(out_dir, "capture", "capture-report.json")),
    ("5.asr", "ASRDemo", os.path.join(out_dir, "asr-report.json")),
    ("6.app", "ScribeApp(record)", os.path.join(out_dir, "app-report.json")),
    ("7.recover", "ScribeApp(recover)", os.path.join(out_dir, "recover-report.json")),
    ("8.speaker", "ScribeApp(speaker)", os.path.join(out_dir, "speaker-report.json")),
    ("8b.speaker_aec", "ScribeApp(vpio)", os.path.join(out_dir, "speaker-aec-report.json")),
]

step_map = {s["step"]: s for s in steps}

total_pass = 0
total_fail = 0
total_skip = 0

all_checks = []
suite_summaries = []
failed_items = []
skipped_items = []
speaker_metrics = None
speaker_aec_metrics = None


def truncate_text(text, limit=80):
    if not isinstance(text, str):
        return None
    normalized = " ".join(text.split())
    if len(normalized) <= limit:
        return normalized
    return normalized[: max(0, limit - 3)] + "..."


def extract_speaker_metrics(rep, checks):
    dropped = None
    me_final = None
    remote_final = None
    me_dbfs = None
    remote_dbfs = None
    quiet_me = None
    ncc_peak = None
    mic_source = None

    for c in checks:
        cid = c.get("id")
        val = c.get("value")
        if cid == "crosstalk.droppedCount":
            dropped = val
        elif cid == "segments.me.final":
            me_final = val.get("finalCount") if isinstance(val, dict) else val
        elif cid == "segments.remote.final":
            remote_final = val.get("finalCount") if isinstance(val, dict) else val
        elif cid == "mic_remote_leakage" and isinstance(val, dict):
            mic_source = val.get("mic_source")
            me_dbfs = val.get("me_dbfs")
            remote_dbfs = val.get("remote_dbfs")
            quiet_me = val.get("active_remote_quiet_me_dbfs")
            ncc_peak = val.get("ncc_peak")

    metrics = {
        "mic_source": mic_source,
        "crosstalkDroppedCount": dropped,
        "meFinalCount": me_final,
        "remoteFinalCount": remote_final,
        "me_dbfs": me_dbfs,
        "remote_dbfs": remote_dbfs,
        "quiet_me": quiet_me,
        "ncc_peak": ncc_peak,
    }
    if include_transcript:
        transcript = rep.get("transcript")
        if isinstance(transcript, dict) and isinstance(transcript.get("me"), str):
            metrics["transcript_me"] = truncate_text(transcript["me"], 80)
        else:
            metrics["transcript_me"] = None
    return metrics

# 先统计前置步骤 (1.env, 2.build, 3.sample)
for pre_step_id in ("1.env", "2.build", "3.sample"):
    st = step_map.get(pre_step_id)
    if not st:
        continue
    s_status = st["status"]
    p = 1 if s_status == "pass" else 0
    fa = 1 if s_status == "fail" else 0
    sk = 1 if s_status == "skip" else 0
    total_pass += p
    total_fail += fa
    total_skip += sk
    suite_summaries.append({
        "step": pre_step_id,
        "tool": pre_step_id,
        "status": s_status,
        "durationSec": 0.0,
        "pass": p,
        "fail": fa,
        "skip": sk,
        "note": st["note"],
    })
    check_entry = {
        "id": f"{pre_step_id}",
        "status": s_status,
        "value": st["exitCode"],
        "threshold": 0,
        "detail": st["note"],
    }
    all_checks.append(check_entry)
    if s_status == "fail":
        failed_items.append((pre_step_id, st["note"]))
    elif s_status == "skip":
        skipped_items.append((pre_step_id, st["note"]))

# 再解析步骤 4~8 的 JSON 报告
for step_id, label, report_path in report_specs:
    st = step_map.get(step_id, {"status": "skip", "exitCode": 0, "note": "未执行"})
    if os.path.isfile(report_path):
        try:
            with open(report_path, "r", encoding="utf-8") as rf:
                rep = json.load(rf)
            checks = rep.get("checks", [])
            dur = float(rep.get("durationSec", 0.0))
            p = sum(1 for c in checks if c.get("status") == "pass")
            fa = sum(1 for c in checks if c.get("status") == "fail")
            sk = sum(1 for c in checks if c.get("status") == "skip")
            if st["status"] == "fail" and fa == 0:
                # 进程非零退出但报告中无 fail 项时，补记一条进程级 fail
                fa += 1
                failed_items.append((f"{step_id}.exitCode", st["note"]))
            suite_status = "fail" if fa > 0 else ("skip" if (p == 0 and sk > 0) else "pass")
            total_pass += p
            total_fail += fa
            total_skip += sk
            suite_summaries.append({
                "step": step_id,
                "tool": label,
                "status": suite_status,
                "durationSec": round(dur, 2),
                "pass": p,
                "fail": fa,
                "skip": sk,
                "reportPath": os.path.relpath(report_path, out_dir),
                "note": st["note"],
            })
            for c in checks:
                cid = f"{step_id}:{c.get('id', 'unknown')}"
                c_status = c.get("status", "fail")
                c_detail = c.get("detail", "")
                all_checks.append({
                    "id": cid,
                    "status": c_status,
                    "value": c.get("value"),
                    "threshold": c.get("threshold"),
                    "detail": c_detail,
                })
                if c_status == "fail":
                    failed_items.append((cid, c_detail))
                elif c_status == "skip":
                    skipped_items.append((cid, c_detail))

            if step_id == "8.speaker":
                speaker_metrics = extract_speaker_metrics(rep, checks)
            elif step_id == "8b.speaker_aec":
                speaker_aec_metrics = extract_speaker_metrics(rep, checks)
        except Exception as exc:
            total_fail += 1
            err_msg = f"解析报告失败 ({os.path.basename(report_path)}): {exc}"
            suite_summaries.append({
                "step": step_id,
                "tool": label,
                "status": "fail",
                "durationSec": 0.0,
                "pass": 0,
                "fail": 1,
                "skip": 0,
                "note": err_msg,
            })
            all_checks.append({
                "id": step_id,
                "status": "fail",
                "value": None,
                "threshold": None,
                "detail": err_msg,
            })
            failed_items.append((step_id, err_msg))
    else:
        s_status = st["status"]
        if s_status == "skip":
            total_skip += 1
            suite_summaries.append({
                "step": step_id,
                "tool": label,
                "status": "skip",
                "durationSec": 0.0,
                "pass": 0,
                "fail": 0,
                "skip": 1,
                "note": st["note"],
            })
            all_checks.append({
                "id": step_id,
                "status": "skip",
                "value": None,
                "threshold": None,
                "detail": st["note"],
            })
            skipped_items.append((step_id, st["note"]))
        else:
            total_fail += 1
            err_msg = f"{st['note']} (未生成报告 {os.path.basename(report_path)})"
            suite_summaries.append({
                "step": step_id,
                "tool": label,
                "status": "fail",
                "durationSec": 0.0,
                "pass": 0,
                "fail": 1,
                "skip": 0,
                "note": err_msg,
            })
            all_checks.append({
                "id": step_id,
                "status": "fail",
                "value": None,
                "threshold": None,
                "detail": err_msg,
            })
            failed_items.append((step_id, err_msg))

total_duration = round(sum(s.get("durationSec", 0.0) for s in suite_summaries), 2)
overall_status = "FAIL" if total_fail > 0 else "PASS"

quiet_me_diff_db = None
if (
    speaker_metrics is not None
    and speaker_aec_metrics is not None
    and isinstance(speaker_metrics.get("quiet_me"), (int, float))
    and isinstance(speaker_aec_metrics.get("quiet_me"), (int, float))
):
    quiet_me_diff_db = round(speaker_aec_metrics["quiet_me"] - speaker_metrics["quiet_me"], 2)

speaker_comparison = None
if speaker_metrics is not None or speaker_aec_metrics is not None:
    speaker_comparison = {
        "note": "KI-13: VPIO .min ducking 仍降 8-10 dB，无法关闭；外放大时仍可能漏音",
        "scstream": speaker_metrics,
        "vpio": speaker_aec_metrics,
        "quiet_me_diff_db": quiet_me_diff_db,
    }

summary_payload = {
    "tool": "selfcheck.sh",
    "version": 1,
    "startedAt": datetime.datetime.now(datetime.timezone.utc).isoformat(),
    "durationSec": total_duration,
    "overallStatus": overall_status.lower(),
    "counts": {
        "pass": total_pass,
        "fail": total_fail,
        "skip": total_skip,
        "total": total_pass + total_fail + total_skip,
    },
    "environment": {
        "swVers": sw_vers_info,
        "xcodebuild": xcode_info,
        "codesign": codesign_info,
    },
    "suites": suite_summaries,
    "speakerTest": speaker_metrics,
    "speakerAecTest": speaker_aec_metrics,
    "speakerComparison": speaker_comparison,
    "checks": all_checks,
}

with open(summary_json_path, "w", encoding="utf-8") as jf:
    json.dump(summary_payload, jf, ensure_ascii=False, indent=2)
    jf.write("\n")

# Copy summary.json to report.json as well for top-level compatibility
report_alias_path = os.path.join(out_dir, "report.json")
with open(report_alias_path, "w", encoding="utf-8") as rf:
    json.dump(summary_payload, rf, ensure_ascii=False, indent=2)
    rf.write("\n")

macos_ver = sw_vers_info.get("ProductVersion", "unknown")
macos_build = sw_vers_info.get("BuildVersion", "")
xcode_ver = " / ".join(xcode_info) if xcode_info else "unknown"
auth_str = codesign_info.get("Authority", "unknown")
team_str = codesign_info.get("TeamIdentifier", "unknown")

lines = []
lines.append("==============================================================================")
lines.append(f"Scribe Self-Check Summary [{overall_status}]  ({os.path.basename(out_dir)})")
lines.append("==============================================================================")
lines.append(f"macOS     : {macos_ver} ({macos_build}) | Xcode: {xcode_ver}")
lines.append(f"Signature : Authority={auth_str} | TeamIdentifier={team_str}")
lines.append(f"Output Dir: {out_dir}")
lines.append("------------------------------------------------------------------------------")
lines.append(f"{'Step':<15} {'Suite':<20} {'Status':<8} {'Pass':>5} {'Fail':>5} {'Skip':>5} {'Time(s)':>8}")
lines.append("------------------------------------------------------------------------------")
for s in suite_summaries:
    lines.append(
        f"{s['step']:<15} {s['tool']:<20} {s['status'].upper():<8} "
        f"{s['pass']:>5} {s['fail']:>5} {s['skip']:>5} {s['durationSec']:>8.2f}"
    )
lines.append("------------------------------------------------------------------------------")
lines.append(
    f"{'TOTAL':<15} {'All Checks':<20} {overall_status:<8} "
    f"{total_pass:>5} {total_fail:>5} {total_skip:>5} {total_duration:>8.2f}"
)
lines.append("==============================================================================")

if speaker_metrics is not None:
    lines.append(
        f"[Speaker Test (T-16)] crosstalk.droppedCount={speaker_metrics['crosstalkDroppedCount']}, "
        f"segments.me.final={speaker_metrics['meFinalCount']}, "
        f"segments.remote.final={speaker_metrics['remoteFinalCount']}"
    )

if speaker_comparison is not None:
    def fmt_metric(metrics, key, fmt_str, unit=""):
        if metrics is None:
            return "n/a"
        val = metrics.get(key)
        if isinstance(val, (int, float)):
            return f"{val:{fmt_str}}{unit}"
        return "n/a"

    diff_str = f"{quiet_me_diff_db:+.2f} dB" if quiet_me_diff_db is not None else "n/a"
    lines.append("[Speaker Comparison (KI-13: VPIO .min ducking 仍降 8-10 dB，无法关闭；外放大时仍可能漏音)]")
    lines.append(f"  {'Metric':<14} {'scstream (8)':<18} {'vpio (8b)':<18} {'Diff (vpio-sc)':<16}")
    lines.append(
        f"  {'me_dbfs':<14} "
        f"{fmt_metric(speaker_metrics, 'me_dbfs', '.1f', ' dBFS'):<18} "
        f"{fmt_metric(speaker_aec_metrics, 'me_dbfs', '.1f', ' dBFS'):<18} "
        f"{'-':<16}"
    )
    lines.append(
        f"  {'remote_dbfs':<14} "
        f"{fmt_metric(speaker_metrics, 'remote_dbfs', '.1f', ' dBFS'):<18} "
        f"{fmt_metric(speaker_aec_metrics, 'remote_dbfs', '.1f', ' dBFS'):<18} "
        f"{'-':<16}"
    )
    lines.append(
        f"  {'quiet_me':<14} "
        f"{fmt_metric(speaker_metrics, 'quiet_me', '.1f', ' dBFS'):<18} "
        f"{fmt_metric(speaker_aec_metrics, 'quiet_me', '.1f', ' dBFS'):<18} "
        f"{diff_str:<16}"
    )
    lines.append(
        f"  {'ncc_peak':<14} "
        f"{fmt_metric(speaker_metrics, 'ncc_peak', '.3f'):<18} "
        f"{fmt_metric(speaker_aec_metrics, 'ncc_peak', '.3f'):<18} "
        f"{'-':<16}"
    )
    if include_transcript:
        sc_tr = (speaker_metrics or {}).get("transcript_me")
        vp_tr = (speaker_aec_metrics or {}).get("transcript_me")
        lines.append(f"  transcript.me (scstream, <=80字): {sc_tr if sc_tr is not None else 'n/a'}")
        lines.append(f"  transcript.me (vpio, <=80字)    : {vp_tr if vp_tr is not None else 'n/a'}")

if failed_items:
    lines.append("Failures:")
    for cid, detail in failed_items[:12]:
        lines.append(f"  [FAIL] {cid}: {detail}")
    if len(failed_items) > 12:
        lines.append(f"  ... and {len(failed_items) - 12} more failure(s) (see summary.json)")

if skipped_items:
    lines.append("Skipped:")
    for cid, detail in skipped_items[:6]:
        lines.append(f"  [SKIP] {cid}: {detail}")
    if len(skipped_items) > 6:
        lines.append(f"  ... and {len(skipped_items) - 6} more skipped check(s) (see summary.json)")

summary_text = "\n".join(lines) + "\n"
with open(summary_txt_path, "w", encoding="utf-8") as tf:
    tf.write(summary_text)

sys.stdout.write(summary_text)
sys.exit(1 if total_fail > 0 else 0)
PY

exit "${OVERALL_EXIT}"
