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

resolve_expected_sparkle_version() {
  local resolved_file=""
  for candidate in \
    "${REPO_ROOT}/App/Scribe.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved" \
    "${REPO_ROOT}/Package.resolved"; do
    if [[ -f "${candidate}" ]] && grep -qi '"sparkle"' "${candidate}"; then
      resolved_file="${candidate}"
      break
    fi
  done

  if [[ -z "${resolved_file}" ]]; then
    printf '错误: 未在 Package.resolved 中找到 Sparkle 依赖记录。\n' >&2
    return 1
  fi

  local version=""
  version="$(python3 - "${resolved_file}" <<'PY'
import json, sys
path = sys.argv[1]
with open(path, "r", encoding="utf-8") as f:
    data = json.load(f)
pins = data.get("pins", [])
if not pins and "object" in data:
    pins = data["object"].get("pins", [])
for pin in pins:
    identity = (pin.get("identity") or pin.get("package") or "").lower()
    location = (pin.get("location") or pin.get("repositoryURL") or "").lower()
    if identity == "sparkle" or "sparkle" in location:
        ver = pin.get("state", {}).get("version")
        if ver:
            print(ver)
            sys.exit(0)
sys.exit(1)
PY
  )" || true

  if [[ -z "${version}" ]]; then
    printf '错误: 无法从 %s 解析 Sparkle 版本号。\n' "${resolved_file}" >&2
    return 1
  fi

  printf '%s\n' "${version}"
}

detect_generate_appcast_version() {
  local bin_path="$1"
  local bin_dir
  bin_dir="$(cd "$(dirname "${bin_path}")" && pwd)"
  local parent_dir
  parent_dir="$(cd "${bin_dir}/.." && pwd)"

  local plist=""
  for candidate in \
    "${parent_dir}/Sparkle.xcframework/macos-arm64_x86_64/Sparkle.framework/Resources/Info.plist" \
    "${parent_dir}/Sparkle.xcframework/macos-arm64_x86_64/Sparkle.framework/Versions/B/Resources/Info.plist" \
    "${parent_dir}/Sparkle.framework/Resources/Info.plist" \
    "${parent_dir}/Sparkle.framework/Versions/B/Resources/Info.plist"; do
    if [[ -f "${candidate}" ]]; then
      plist="${candidate}"
      break
    fi
  done

  if [[ -z "${plist}" && -d "${parent_dir}/Sparkle.xcframework" ]]; then
    plist="$(find "${parent_dir}/Sparkle.xcframework" -name Info.plist -path '*/Sparkle.framework/*' -type f 2>/dev/null | head -n 1 || true)"
  fi

  local ver=""
  if [[ -n "${plist}" && -f "${plist}" ]]; then
    ver="$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "${plist}" 2>/dev/null || true)"
    if [[ -n "${ver}" ]]; then
      printf '%s\n' "${ver}"
      return 0
    fi
  fi

  if [[ -f "${parent_dir}/CHANGELOG" ]]; then
    ver="$(grep -m 1 -E '^#[[:space:]]+[0-9]+\.[0-9]+(\.[0-9]+)?' "${parent_dir}/CHANGELOG" | sed -E 's/^#[[:space:]]+([0-9]+\.[0-9]+(\.[0-9]+)?).*/\1/' || true)"
    if [[ -n "${ver}" ]]; then
      printf '%s\n' "${ver}"
      return 0
    fi
  fi

  return 1
}

verify_sparkle_version() {
  local bin_path="$1"
  local expected_version
  expected_version="$(resolve_expected_sparkle_version)"

  local actual_version=""
  if ! actual_version="$(detect_generate_appcast_version "${bin_path}")" || [[ -z "${actual_version}" ]]; then
    cat >&2 <<EOF
错误: 无法识别 generate_appcast 所属的 Sparkle 版本: ${bin_path}
请确保 SPARKLE_BIN_DIR 指向完整的 Sparkle 发布包或 SPM artifacts 中的 bin 目录（父目录包含 Sparkle.xcframework 或 CHANGELOG）。
App 依赖的 Sparkle 版本: ${expected_version}
EOF
    exit 1
  fi

  if [[ "${actual_version}" != "${expected_version}" ]]; then
    cat >&2 <<EOF
错误: generate_appcast 所属 Sparkle 版本 (${actual_version}) 与 App 依赖版本 (${expected_version}) 不一致。
  generate_appcast 路径: ${bin_path}
  期望 Sparkle 版本 (Package.resolved): ${expected_version}
请更新 SPARKLE_BIN_DIR 或 --sparkle-bin 指向 Sparkle ${expected_version} 的 bin 目录。
EOF
    exit 1
  fi
}

find_scribe_dry_run_generate_appcast() {
  local candidate=""
  local search_roots=(
    "${REPO_ROOT}/build/SourcePackages/artifacts"
    "${REPO_ROOT}/.build/artifacts"
  )

  if [[ -d "${HOME}/Library/Developer/Xcode/DerivedData" ]]; then
    while IFS= read -r d; do
      if [[ -d "${d}/SourcePackages/artifacts" ]]; then
        search_roots+=("${d}/SourcePackages/artifacts")
      else
        search_roots+=("${d}")
      fi
    done < <(find "${HOME}/Library/Developer/Xcode/DerivedData" -maxdepth 1 -mindepth 1 -type d \( -name "Scribe-*" -o -name "Scribe" \) 2>/dev/null | sort)
  fi

  for root in "${search_roots[@]}"; do
    if [[ -d "${root}" ]]; then
      candidate="$(find "${root}" -name generate_appcast -type f -perm -111 2>/dev/null | head -n 1 || true)"
      if [[ -n "${candidate}" ]]; then
        printf '%s\n' "${candidate}"
        return 0
      fi
    fi
  done

  return 1
}

GENERATE_APPCAST_BIN=""
if [[ -n "${SPARKLE_BIN_DIR}" ]]; then
  if [[ ! -x "${SPARKLE_BIN_DIR}/generate_appcast" ]]; then
    printf '错误: 指定的 SPARKLE_BIN_DIR 下未找到可执行的 generate_appcast: %s/generate_appcast\n' "${SPARKLE_BIN_DIR}" >&2
    exit 1
  fi
  GENERATE_APPCAST_BIN="${SPARKLE_BIN_DIR}/generate_appcast"
  verify_sparkle_version "${GENERATE_APPCAST_BIN}"
elif [[ "${DRY_RUN}" == "true" ]]; then
  if GENERATE_APPCAST_BIN="$(find_scribe_dry_run_generate_appcast)"; then
    verify_sparkle_version "${GENERATE_APPCAST_BIN}"
  else
    _="$(resolve_expected_sparkle_version)"
    GENERATE_APPCAST_BIN="<SPARKLE_BIN_DIR>/generate_appcast"
  fi
else
  cat >&2 <<EOF
错误: 未配置 SPARKLE_BIN_DIR（正式运行禁止自动搜索 DerivedData）。
请先完成以下任一操作：
  1. 在 ${ENV_FILE} 中显式设置 SPARKLE_BIN_DIR（例如 ${REPO_ROOT}/build/SourcePackages/artifacts/sparkle/Sparkle/bin 或解压 Sparkle 发布包后的 bin 目录）；
  2. 通过 --sparkle-bin <dir> 传入工具目录。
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
