#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

ENV_FILE="${SCRIPT_DIR}/release.env"
LOG_DIR="${REPO_ROOT}/Release/logs"
DRY_RUN=false
TARGET=""

usage() {
  cat <<'EOF'
用法: Scripts/notarize.sh [选项] <待公证文件(.app / .dmg / .zip / .pkg)>

选项:
  --dry-run      仅打印将执行的命令，不提交公证
  --env <path>   指定环境变量文件（默认: Scripts/release.env）
  -h, --help     显示帮助
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run)
      DRY_RUN=true
      shift
      ;;
    --env)
      ENV_FILE="$2"
      shift 2
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    -*)
      printf '未知参数: %s\n' "$1" >&2
      usage >&2
      exit 1
      ;;
    *)
      if [[ -n "${TARGET}" ]]; then
        printf '错误: 仅接受一个待公证目标，多余参数: %s\n' "$1" >&2
        exit 1
      fi
      TARGET="$1"
      shift
      ;;
  esac
done

if [[ -z "${TARGET}" ]]; then
  printf '错误: 请指定待公证文件路径（.app 或 .dmg）\n' >&2
  usage >&2
  exit 1
fi

if [[ -f "${ENV_FILE}" ]]; then
  # shellcheck disable=SC1090
  source "${ENV_FILE}"
fi

NOTARY_PROFILE="${NOTARY_PROFILE:-}"

if [[ "${DRY_RUN}" != "true" ]]; then
  if [[ ! -e "${TARGET}" ]]; then
    printf '错误: 目标不存在: %s\n' "${TARGET}" >&2
    exit 1
  fi
  if [[ -z "${NOTARY_PROFILE}" ]]; then
    cat >&2 <<EOF
错误: 缺少 NOTARY_PROFILE 配置。
请先使用以下命令将凭据存入钥匙串：
  xcrun notarytool store-credentials "ScribeNotary" --apple-id "<apple-id>" --team-id "<team-id>" --password "<app-specific-password>"
并在 ${ENV_FILE} 中设置：
  NOTARY_PROFILE="ScribeNotary"
EOF
    exit 1
  fi
fi

PROFILE_DISPLAY="${NOTARY_PROFILE:-<NOTARY_PROFILE>}"
BASENAME="$(basename "${TARGET}")"
TIMESTAMP="$(date +%Y%m%d-%H%M%S)"
LOG_FILE="${LOG_DIR}/notarize-${BASENAME}-${TIMESTAMP}.log"

SUBMIT_FILE="${TARGET}"
TEMP_ZIP=""
cleanup() {
  if [[ -n "${TEMP_ZIP}" && -f "${TEMP_ZIP}" ]]; then
    rm -f "${TEMP_ZIP}"
  fi
}
trap cleanup EXIT

if [[ "${TARGET}" == *.app ]]; then
  TEMP_ZIP="/tmp/scribe-notarize-${TIMESTAMP}.zip"
  SUBMIT_FILE="${TEMP_ZIP}"
fi

if [[ "${DRY_RUN}" == "true" ]]; then
  printf '[dry-run] mkdir -p %q\n' "${LOG_DIR}"
  if [[ -n "${TEMP_ZIP}" ]]; then
    printf '[dry-run] ditto -c -k --keepParent %q %q\n' "${TARGET}" "${SUBMIT_FILE}"
  fi
  printf '[dry-run] xcrun notarytool submit %q --keychain-profile %q --wait --output-format json\n' \
    "${SUBMIT_FILE}" "${PROFILE_DISPLAY}"
  printf '[dry-run] (若失败) xcrun notarytool log <SUBMISSION_ID> --keychain-profile %q %q\n' \
    "${PROFILE_DISPLAY}" "${LOG_DIR}/notary-log-<SUBMISSION_ID>.json"
  printf '[dry-run] xcrun stapler staple %q\n' "${TARGET}"
  printf '[dry-run] xcrun stapler validate %q\n' "${TARGET}"
  if [[ "${TARGET}" == *.app ]]; then
    printf '[dry-run] spctl --assess --type execute -vv %q\n' "${TARGET}"
  else
    printf '[dry-run] spctl --assess --type open --context context:primary-signature -vv %q\n' "${TARGET}"
  fi
  printf '[dry-run] 日志将保存至: %s\n' "${LOG_FILE}"
  exit 0
fi

mkdir -p "${LOG_DIR}"
exec > >(tee -a "${LOG_FILE}") 2>&1

printf '==> 公证目标: %s\n' "${TARGET}"
printf '==> 日志文件: %s\n' "${LOG_FILE}"

if [[ -n "${TEMP_ZIP}" ]]; then
  printf '==> 打包 .app 为临时 ZIP 用于提交: %s\n' "${SUBMIT_FILE}"
  ditto -c -k --keepParent "${TARGET}" "${SUBMIT_FILE}"
fi

printf '==> 提交公证 (profile=%s)...\n' "${NOTARY_PROFILE}"
SUBMIT_JSON=""
SUBMIT_EXIT=0
SUBMIT_JSON="$(xcrun notarytool submit "${SUBMIT_FILE}" --keychain-profile "${NOTARY_PROFILE}" --wait --output-format json)" || SUBMIT_EXIT=$?
printf '%s\n' "${SUBMIT_JSON}"

SUBMISSION_ID="$(printf '%s' "${SUBMIT_JSON}" | python3 -c '
import json, sys
try:
    data = json.load(sys.stdin)
    print(data.get("id", ""))
except Exception:
    print("")
')"
STATUS="$(printf '%s' "${SUBMIT_JSON}" | python3 -c '
import json, sys
try:
    data = json.load(sys.stdin)
    print(data.get("status", ""))
except Exception:
    print("")
')"

if [[ "${SUBMIT_EXIT}" -ne 0 || "${STATUS}" != "Accepted" ]]; then
  printf '错误: 公证失败 (exit=%s, status=%s)\n' "${SUBMIT_EXIT}" "${STATUS:-unknown}" >&2
  if [[ -n "${SUBMISSION_ID}" ]]; then
    NOTARY_LOG_JSON="${LOG_DIR}/notary-log-${SUBMISSION_ID}.json"
    printf '==> 自动拉取 notarytool 日志: %s\n' "${NOTARY_LOG_JSON}"
    xcrun notarytool log "${SUBMISSION_ID}" --keychain-profile "${NOTARY_PROFILE}" "${NOTARY_LOG_JSON}" || true
    if [[ -f "${NOTARY_LOG_JSON}" ]]; then
      cat "${NOTARY_LOG_JSON}"
    fi
  fi
  exit 1
fi

printf '==> 装订公证票据 (staple)...\n'
xcrun stapler staple "${TARGET}"
xcrun stapler validate "${TARGET}"

printf '==> Gatekeeper 评估 (spctl)...\n'
if [[ "${TARGET}" == *.app ]]; then
  spctl --assess --type execute -vv "${TARGET}"
else
  spctl --assess --type open --context context:primary-signature -vv "${TARGET}"
fi

printf '==> 公证与校验全部通过\n'
