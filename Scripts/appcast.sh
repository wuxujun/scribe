#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

ENV_FILE="${SCRIPT_DIR}/release.env"
ARCHIVES_DIR="${REPO_ROOT}/Release/build"
OUTPUT_XML="${REPO_ROOT}/Release/appcast.xml"
DRY_RUN=false
CLI_SPARKLE_BIN=""

usage() {
  cat <<'EOF'
用法: Scripts/appcast.sh [选项]

选项:
  --dry-run             仅打印将执行的命令，不生成 appcast.xml
  --sparkle-bin <dir>   指定 Sparkle CLI 工具目录（含 generate_appcast）
  --archives <dir>      指定包含 .dmg / .zip 更新包的目录（默认: Release/build）
  --output <file>       指定输出的 appcast.xml 路径（默认: Release/appcast.xml）
  --env <path>          指定环境变量文件（默认: Scripts/release.env）
  -h, --help            显示帮助
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run)
      DRY_RUN=true
      shift
      ;;
    --sparkle-bin)
      CLI_SPARKLE_BIN="$2"
      shift 2
      ;;
    --archives)
      ARCHIVES_DIR="$2"
      shift 2
      ;;
    --output)
      OUTPUT_XML="$2"
      shift 2
      ;;
    --env)
      ENV_FILE="$2"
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

if [[ -f "${ENV_FILE}" ]]; then
  # shellcheck disable=SC1090
  source "${ENV_FILE}"
fi

SPARKLE_BIN_DIR="${CLI_SPARKLE_BIN:-${SPARKLE_BIN_DIR:-}}"
SPARKLE_KEY_ACCOUNT="${SPARKLE_KEY_ACCOUNT:-}"
DOWNLOAD_URL_PREFIX="${DOWNLOAD_URL_PREFIX:-}"

resolve_generate_appcast() {
  if [[ -n "${SPARKLE_BIN_DIR}" && -x "${SPARKLE_BIN_DIR}/generate_appcast" ]]; then
    printf '%s\n' "${SPARKLE_BIN_DIR}/generate_appcast"
    return 0
  fi

  if command -v generate_appcast >/dev/null 2>&1; then
    command -v generate_appcast
    return 0
  fi

  local candidate=""
  for root in "${REPO_ROOT}/.build/artifacts" "${HOME}/Library/Developer/Xcode/DerivedData"; do
    if [[ -d "${root}" ]]; then
      candidate="$(find "${root}" -name generate_appcast -type f -perm +111 2>/dev/null | head -n 1 || true)"
      if [[ -n "${candidate}" ]]; then
        printf '%s\n' "${candidate}"
        return 0
      fi
    fi
  done

  return 1
}

GENERATE_APPCAST_BIN=""
if GENERATE_APPCAST_BIN="$(resolve_generate_appcast)"; then
  :
elif [[ "${DRY_RUN}" == "true" ]]; then
  GENERATE_APPCAST_BIN="<SPARKLE_BIN_DIR>/generate_appcast"
else
  cat >&2 <<EOF
错误: 未找到 Sparkle 的 generate_appcast 工具。
请先完成以下任一操作：
  1. 在 ${ENV_FILE} 中设置 SPARKLE_BIN_DIR（例如解压 Sparkle 2.10.1 发布包后的 bin 目录，或 DerivedData/.../Sparkle/bin）；
  2. 通过 --sparkle-bin <dir> 传入工具目录；
  3. 将 generate_appcast 加入 PATH。
EOF
  exit 1
fi

if [[ "${DRY_RUN}" != "true" && ! -d "${ARCHIVES_DIR}" ]]; then
  printf '错误: 更新包目录不存在: %s\n' "${ARCHIVES_DIR}" >&2
  exit 1
fi

CMD=("${GENERATE_APPCAST_BIN}")
if [[ -n "${SPARKLE_KEY_ACCOUNT}" ]]; then
  CMD+=(--account "${SPARKLE_KEY_ACCOUNT}")
fi
if [[ -n "${DOWNLOAD_URL_PREFIX}" ]]; then
  CMD+=(--download-url-prefix "${DOWNLOAD_URL_PREFIX}")
fi
CMD+=(-o "${OUTPUT_XML}" "${ARCHIVES_DIR}")

if [[ "${DRY_RUN}" == "true" ]]; then
  printf '[dry-run]'
  printf ' %q' "${CMD[@]}"
  printf '\n'
  exit 0
fi

mkdir -p "$(dirname "${OUTPUT_XML}")"
printf '==> 生成 appcast: %s\n' "${OUTPUT_XML}"
"${CMD[@]}"
printf '==> 完成: %s\n' "${OUTPUT_XML}"
